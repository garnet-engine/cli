require "digest/sha256"
require "./build"

module Garnet::CLI
  # Builds and runs workspace tools: executable `targets` that a shard
  # declares in its shard.yml.
  #
  # Tools such as the shader compiler link native libraries the CLI itself
  # must not depend on, so the CLI compiles them on demand from the same
  # dependency graph, native builds and caches it uses for games. A tool is
  # rebuilt only when the sources, manifests or native inputs of its graph
  # change.
  class ToolBuilder
    def initialize(@context : Context)
    end

    # Builds (when stale) and returns the executable for *target* of *shard_name*.
    def executable(shard_name : String, target : String) : String
      shard = @context.shard(shard_name)
      main = shard.targets[target]? ||
             raise Error.new("#{shard_name} declares no target #{target} (targets: #{shard.targets.keys.join(", ")})")
      graph = @context.graph([shard], development: false, strict: true)
      @context.build_natives(graph)
      dir = File.join(@context.state_dir, "tools", shard_name)
      output = Host.executable(File.join(dir, target))
      stamp = "#{output}.stamp"
      signature = ToolBuilder.signature(graph.shards)
      return output if File::Info.executable?(output) && File.file?(stamp) && File.read(stamp) == signature
      Dir.mkdir_p(dir)
      @context.output.puts "garnet: building #{target} from #{shard_name}"
      arguments = ["build", Path[shard.dir, main].normalize.to_s, "-o", output]
      Builder.host_link_flags.each { |flag| arguments << "--link-flags=#{flag}" }
      STDERR.puts "tool builder: resolving compiler paths"
      environment = @context.environment(graph, File.join(@context.state_dir, "crystal-cache", "tools", shard_name))
      STDERR.puts "tool builder: starting compiler"
      status = run_crystal_build(arguments, environment, dir, shard.dir)
      STDERR.puts "tool builder: compiler returned"
      raise Error.new("Building #{target} failed (exit #{status.exit_code? || "signal"})") unless status.success?
      File.write(stamp, signature)
      output
    rescue error : File::NotFoundError
      raise Error.new("Cannot run crystal: #{error.message}")
    end

    # Redirects to a file rather than anonymous pipes when capturing into a
    # non-FD IO (such as `IO::Memory`), avoiding Windows handle-inheritance
    # hangs from background MSVC helpers (`mspdbsrv.exe`, `vctip.exe`).
    private def run_crystal_build(arguments : Array(String), environment : Hash(String, String),
                                  dir : String, chdir : String) : Process::Status
      if @context.output.is_a?(IO::FileDescriptor)
        return Process.run("crystal", arguments, env: environment, chdir: chdir,
          output: @context.output, error: @context.output)
      end
      log_path = File.join(dir, ".build-#{Process.pid}-#{Random::Secure.hex(4)}.log")
      begin
        status = File.open(log_path, "w") do |file|
          Process.run("crystal", arguments, env: environment, chdir: chdir, output: file, error: file)
        end
        STDERR.puts "tool builder: collecting log"
        @context.output << File.read(log_path) if File.file?(log_path)
        status
      ensure
        begin
          File.delete?(log_path)
        rescue IO::Error
          # Ignore Windows sharing violation if a background MSVC helper holds the handle.
        end
      end
    end

    # Runs *target* of *shard_name* with *arguments*, sharing this process's
    # standard streams, and returns its exit status.
    def run(shard_name : String, target : String, arguments : Array(String)) : Int32
      executable = executable(shard_name, target)
      status = Process.run(executable, arguments, input: Process::Redirect::Inherit,
        output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
      status.exit_code? || 1
    end

    # A digest of every shard's manifest, sources and native build inputs.
    def self.signature(shards : Enumerable(ShardManifest)) : String
      digest = Digest::SHA256.new
      shards.each do |shard|
        digest << shard.name << "\n"
        manifest = File.join(shard.dir, ShardManifest::FILENAME)
        digest << File.read(manifest) if File.file?(manifest)
        shard.src_dir.try { |src| digest << NativeBuilder.fingerprint(src) }
        if command = shard.postinstall
          digest << NativeBuilder.fingerprint(NativeBuilder.input_dir(command, shard.dir))
        end
      end
      digest.hexfinal
    end
  end
end
