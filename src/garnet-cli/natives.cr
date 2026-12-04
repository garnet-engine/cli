require "digest/sha256"
require "file_utils"
require "./manifest"
require "./host"

module Garnet::CLI
  # One shard's native build: its shard.yml `scripts.postinstall`, run in
  # the shard directory.
  record NativeStep, shard : String, dir : String, command : String, input : String do
    # A stable key for the stamp file, unique per input directory.
    def key : String
      "#{shard}-#{Digest::SHA256.hexdigest(input)[0, 12]}"
    end
  end

  # Plans and runs native builds for the shards in a dependency graph.
  #
  # Native builds come from each shard's `scripts.postinstall`, the same
  # command `shards install` runs, so a new shard with a native library is
  # handled without editing the tool. A step is skipped when a stamp records
  # the fingerprint of its input directory, outputs included, taken after its
  # last successful run.
  class NativeBuilder
    # Directory names never fingerprinted.
    IGNORED = {".git", ".DS_Store"}

    # The steps for *shards*, in the given order.
    def self.plan(shards : Enumerable(ShardManifest)) : Array(NativeStep)
      shards.compact_map do |shard|
        next unless command = shard.postinstall
        NativeStep.new(shard.name, shard.dir, command, input_dir(command, shard.dir))
      end
    end

    # The directory a postinstall command builds from: the argument of
    # `make -C`, `cmake -S`, a leading `cd`, or the directory of cmake's
    # `-P` script or cargo's `--manifest-path`. Otherwise the shard directory.
    def self.input_dir(command : String, shard_dir : String) : String
      words = command.split(/\s+/).reject(&.empty?)
      relative = words.each_index.compact_map { |index| input_argument(words, index) }.first?
      File.expand_path(relative || ".", shard_dir)
    end

    # The input directory named by the word at *index* of *words*, if any.
    private def self.input_argument(words : Array(String), index : Int32) : String?
      word, following = words[index], words[index + 1]?
      case word
      when "-C", "-S"
        following
      when "-P"
        following.try { |script| File.dirname(script) } if words[0, index].includes?("cmake")
      when "--manifest-path"
        following.try { |path| File.dirname(path) }
      when "cd"
        following if index == 0
      else
        File.dirname(word.lchop("--manifest-path=")) if word.starts_with?("--manifest-path=")
      end
    end

    # A digest of every file's relative path, size and modification time
    # under *dir*. Missing directories fingerprint as empty.
    def self.fingerprint(dir : String) : String
      digest = Digest::SHA256.new
      entries = [] of String
      collect(dir, "", entries)
      entries.sort!.each { |entry| digest << entry << "\n" }
      digest.hexfinal
    end

    private def self.collect(root : String, relative : String, entries : Array(String)) : Nil
      path = relative.empty? ? root : File.join(root, relative)
      return unless Dir.exists?(path)
      Dir.each_child(path) do |child|
        next if IGNORED.includes?(child)
        child_relative = relative.empty? ? child : File.join(relative, child)
        full = File.join(root, child_relative)
        info = File.info?(full, follow_symlinks: false)
        next unless info
        if info.directory?
          collect(root, child_relative, entries)
        else
          entries << "#{child_relative}\t#{info.size}\t#{info.modification_time.to_unix_ns}"
        end
      end
    end

    # Cargo's linker for each MSVC target, when an MSVC environment is
    # loaded (*env* has `VCToolsInstallDir`) and no linker is set yet.
    #
    # Git Bash puts its own `/usr/bin/link.exe` (coreutils' `link`) ahead of
    # MSVC's on `PATH`, so cargo build scripts fail to link when a native
    # build runs from bash. Naming MSVC's `link.exe` explicitly avoids that.
    def self.msvc_linkers(env : Hash(String, String), exists : String -> Bool = ->(path : String) { File.file?(path) }) : Hash(String, String)
      linkers = {} of String => String
      tools = env["VCToolsInstallDir"]? || return linkers
      {
        "X86_64_PC_WINDOWS_MSVC"  => {"Hostx64", "x64"},
        "AARCH64_PC_WINDOWS_MSVC" => {"HostARM64", "arm64"},
      }.each do |target, (host, arch)|
        variable = "CARGO_TARGET_#{target}_LINKER"
        next if env.has_key?(variable)
        candidates = [host, host == "HostARM64" ? "Hostx64" : "HostARM64"].map { |dir| File.join(tools, "bin", dir, arch, "link.exe") }
        if linker = candidates.find { |path| exists.call(path) }
          linkers[variable] = linker
        end
      end
      linkers
    end

    # *stamps* is the directory that holds one stamp file per step.
    def initialize(@stamps : String, @output : IO = STDERR, @force = false)
    end

    # The stamp contents that would make *step* current right now.
    def signature(step : NativeStep) : String
      "#{step.command}\n#{NativeBuilder.fingerprint(step.input)}\n"
    end

    # Whether *step* must run.
    def stale?(step : NativeStep) : Bool
      return true if @force
      stamp = stamp_path(step)
      !File.file?(stamp) || File.read(stamp) != signature(step)
    end

    # Runs each stale step and records its stamp. Returns the steps that ran.
    #
    # With *required*, a failing step for a shard not in it only warns: the
    # build does not link that shard's native library (see
    # `Requires.reachable_shards`), so a toolchain missing for it (such as
    # `make` on Windows) does not stop the build.
    def build(steps : Enumerable(NativeStep), required : Set(String)? = nil) : Array(NativeStep)
      ran = [] of NativeStep
      steps.each do |step|
        next unless stale?(step)
        @output.puts "garnet: building native library for #{step.shard}: #{step.command}"
        environment = {} of String => String
        environment["MAKEFLAGS"] = "-j#{::System.cpu_count}" unless ENV.has_key?("MAKEFLAGS")
        {% if flag?(:win32) %}
          environment.merge!(NativeBuilder.msvc_linkers(ENV.to_h))
        {% end %}
        status = Host.shell(step.command, chdir: step.dir, env: environment, output: @output, error: @output)
        unless status.success?
          message = "Native build for #{step.shard} failed: #{step.command} (in #{step.dir})"
          raise Error.new(message) if required.nil? || required.includes?(step.shard)
          @output.puts "garnet: warning: #{message}; continuing, since this build requires nothing from #{step.shard}"
          next
        end
        FileUtils.mkdir_p(@stamps)
        File.write(stamp_path(step), signature(step))
        ran << step
      end
      ran
    end

    private def stamp_path(step : NativeStep) : String
      File.join(@stamps, "#{step.key}.stamp")
    end
  end
end
