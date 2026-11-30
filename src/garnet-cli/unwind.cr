require "./natives"

module Garnet::CLI
  # Links macOS executables whose native libraries use more exception
  # personality routines than compact unwind info can encode.
  #
  # ld64's compact unwind format holds at most three personality routines per
  # image. Crystal, C++ (`__gxx_personality_v0`), Objective-C
  # (`__objc_personality_v0`) and Rust (`rust_eh_personality`) make four, so a
  # Metal desktop build with physics3d and yoga fails to link. Linking with
  # `-Wl,-no_compact_unwind` alone is not enough: LLVM emits only compact
  # unwind info for Crystal code on Apple platforms, so every Crystal `raise`
  # then aborts with END_OF_STACK. Instead the build asks Crystal for LLVM IR,
  # compiles it with the matching `llc --emit-dwarf-unwind=always`, and links
  # with `-no_compact_unwind`, so every frame has DWARF unwind info.
  module Unwind
    # Personality routines compact unwind info can encode per image.
    COMPACT_LIMIT = 3

    # Crystal's personality routine, present in every Crystal program.
    CRYSTAL = "___crystal_personality"

    # The linker flag the DWARF-unwind link adds.
    LINK_FLAG = "-Wl,-no_compact_unwind"

    # Directories never searched for native archives.
    SKIPPED_DIRS = {".git", "CMakeFiles", "incremental", ".fingerprint"}

    # Returns the personality routines among *symbols* (as `nm` prints them).
    def self.personalities(symbols : Enumerable(String)) : Set(String)
      symbols.each_with_object(Set(String).new) do |symbol, found|
        found << symbol if symbol.matches?(/\A_+[A-Za-z0-9_]*personality(_v\d+)?\z/)
      end
    end

    # Reports whether a program using *personalities* (Crystal's included)
    # needs the DWARF-unwind link.
    def self.exceeds_compact?(personalities : Set(String)) : Bool
      (personalities | Set{CRYSTAL}).size > COMPACT_LIMIT
    end

    # Static archives produced by the native builds of *shards*.
    def self.archives(shards : Enumerable(ShardManifest)) : Array(String)
      NativeBuilder.plan(shards).flat_map { |step| archives_in(step.input) }.uniq
    end

    # Static archives under *dir*, skipping VCS and build-system bookkeeping.
    def self.archives_in(dir : String) : Array(String)
      found = [] of String
      return found unless Dir.exists?(dir)
      Dir.each_child(dir) do |child|
        path = File.join(dir, child)
        if File.directory?(path)
          found.concat(archives_in(path)) unless SKIPPED_DIRS.includes?(child) || File.symlink?(path)
        elsif child.ends_with?(".a")
          found << path
        end
      end
      found
    end

    # Personality routines referenced or defined by *archives*, read with `nm`.
    def self.archive_personalities(archives : Enumerable(String)) : Set(String)
      found = Set(String).new
      archives.each do |archive|
        output = IO::Memory.new
        # nm exits nonzero when it cannot parse embedded bitcode (Rust
        # archives built by a newer LLVM) but still lists the symbols.
        Process.run("nm", ["-gj", archive], output: output, error: Process::Redirect::Close)
        found.concat(personalities(output.to_s.lines.map(&.strip)))
      rescue File::NotFoundError
        break
      end
      found
    end

    # The `crystal build` arguments that emit LLVM IR and print the link
    # command instead of linking. *base* is the path without extension.
    def self.compile_arguments(entry : String, base : String, host_target : String, release : Bool,
                               flags : Array(String), link_flags : Array(String)) : Array(String)
      arguments = ["build", entry, "--cross-compile", "--target", host_target, "--emit", "llvm-ir", "-o", base]
      arguments << "--release" if release
      arguments.concat(flags)
      (link_flags + [LINK_FLAG]).each { |flag| arguments << "--link-flags=#{flag}" }
      arguments
    end

    # The `llc` arguments that compile *base*`.ll` with DWARF unwind info.
    def self.llc_arguments(base : String, release : Bool) : Array(String)
      ["-filetype=obj", release ? "-O3" : "-O0", "--emit-dwarf-unwind=always", "#{base}.ll", "-o", "#{base}.dwarf.o"]
    end

    # Rewrites the link command Crystal printed for *base* to link
    # *base*`.dwarf.o` into *output*.
    def self.link_command(printed : String, base : String, output : String) : String
      object = Process.quote_posix("#{base}.o")
      target = "-o #{Process.quote_posix(base)} "
      line = printed.lines.map(&.strip).reverse.find { |candidate| candidate.includes?(object) && candidate.includes?(target) }
      raise Error.new("Crystal did not print a link command for #{base}") unless line
      line.sub(object, Process.quote_posix("#{base}.dwarf.o")).sub(target, "-o #{Process.quote_posix(output)} ")
    end

    # Parses the LLVM major version and default target from `crystal --version`.
    def self.crystal_toolchain(version_text : String) : {Int32, String}
      major = version_text[/^LLVM: (\d+)/m, 1]?.try(&.to_i) || raise Error.new("Cannot read Crystal's LLVM version")
      target = version_text[/^Default target: (\S+)/m, 1]? || raise Error.new("Cannot read Crystal's default target")
      {major, target}
    end

    # Candidate `llc` executables for LLVM *major*, most specific first.
    def self.llc_candidates(major : Int32, env = ENV) : Array(String)
      candidates = [] of String
      env["GARNET_LLC"]?.try { |path| candidates << path }
      {"/opt/homebrew/opt", "/usr/local/opt"}.each do |prefix|
        candidates << "#{prefix}/llvm@#{major}/bin/llc"
      end
      Process.find_executable("llc-#{major}").try { |path| candidates << path }
      {"/opt/homebrew/opt", "/usr/local/opt"}.each { |prefix| candidates << "#{prefix}/llvm/bin/llc" }
      Process.find_executable("llc").try { |path| candidates << path }
      candidates
    end

    # The first `llc` whose LLVM major version is *major*.
    def self.find_llc(major : Int32) : String
      llc_candidates(major).each do |path|
        next unless File::Info.executable?(path)
        output = IO::Memory.new
        status = Process.run(path, ["--version"], output: output, error: Process::Redirect::Close)
        return path if status.success? && output.to_s.matches?(/LLVM version #{major}\./)
      end
      raise Error.new("This build needs llc from LLVM #{major} (the version Crystal uses) to emit DWARF unwind info. " \
                      "Install it (brew install llvm@#{major}) or set GARNET_LLC")
    end
  end
end
