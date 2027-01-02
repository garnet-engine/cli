require "./context"
require "./unwind"
require "./timings"
require "./editor_session"
require "./android_build"
require "./windows_runtime"
require "./requires"
require "./build_profile"

module Garnet::CLI
  # Compiles a project target, runs it, and runs its specs.
  class Builder
    getter project : Project
    getter target : ProjectTarget
    getter context : Context

    def initialize(@project : Project, target : String? = nil, @context : Context = Context.open(project))
      @target = project.target(target)
    end

    # A builder for *target* as given, such as a build profile's resolved
    # target (see `BuildProfile#resolve`).
    def initialize(@project : Project, @target : ProjectTarget, @context : Context = Context.open(project))
    end

    # Variables added to the environment of every command the build runs,
    # such as `GARNET_BUILD_SCENE` for a build profile's startup scene.
    getter environment_overrides = {} of String => String

    # Which assets packages ship (see `ContentRules`); nil ships them all as imported.
    property content_rules : ContentRules? = nil

    # iOS: build for the simulator rather than a device.
    property? ios_simulator = false

    @graph : DependencyGraph?

    # The project's dependency graph for this target.
    def graph : DependencyGraph
      @graph ||= context.graph([project.root(target)])
    end

    # Default executable location: `.garnet/build/<target>-<variant>/<executable>`
    # (`<executable>.exe` on Windows), where the variant is `debug`,
    # `release` or `profile` (see `#variant`).
    def default_output(release : Bool) : String
      Host.executable(File.join(project_state, "build", "#{target.name}-#{variant(release)}", project.executable))
    end

    # Whether builds include the profiling session recorder
    # (`-Dgarnet_profile`), for `garnet build --profiling`. Profiling builds
    # are optimised like release builds, so pass `release: true` with it.
    property? profiling = false

    # `profile` for profiling builds, else `release` or `debug`.
    def variant(release : Bool) : String
      profiling? ? "profile" : (release ? "release" : "debug")
    end

    # Execution context flags passed automatically to all native (non-web)
    # builds so Garnet's parallel ECS, `Jobs`, and `OwnerThread` (`Isolated`)
    # run on Crystal's execution context runtime.
    EXECUTION_CONTEXT_FLAGS = ["-Dpreview_mt", "-Dexecution_context"]

    # The target's Crystal flags, plus execution context flags on native
    # (non-web) targets and `-Dgarnet_profile` for profiling builds.
    def build_flags : Array(String)
      flags = [] of String
      flags.concat(EXECUTION_CONTEXT_FLAGS) unless target.web?
      flags.concat(target.flags)
      flags << PROFILE_FLAG if profiling?
      flags.uniq
    end

    # The flag that compiles in the profiling session recorder.
    PROFILE_FLAG = "-Dgarnet_profile"

    # Where `garnet run --profiling` records sessions by default.
    def profile_session_path(time : Time = Time.local) : String
      File.join(project_state, "profiles", "#{target.name}-#{time.to_s("%Y%m%d-%H%M%S")}.gprof")
    end

    # The project's ignored state directory.
    def project_state : String
      Context.ignored_dir(project.path(".garnet"))
    end

    # Linker search paths for common native package locations on this host.
    # On Windows (MSVC's `link.exe`) only the Vulkan SDK's `Lib`; libraries
    # are found through `CRYSTAL_LIBRARY_PATH` there.
    def self.host_link_flags : Array(String)
      flags = [] of String
      {% if flag?(:win32) %}
        if sdk = ENV["VULKAN_SDK"]?
          flags << "/LIBPATH:#{File.join(sdk, "Lib")}"
        end
        return flags
      {% end %}
      {% if flag?(:darwin) %}
        flags << "-L/opt/homebrew/lib" if Dir.exists?("/opt/homebrew/lib")
      {% end %}
      if Dir.exists?("/usr/local/lib")
        flags << "-L/usr/local/lib" << "-Wl,-rpath,/usr/local/lib"
      end
      if sdk = ENV["VULKAN_SDK"]?
        flags << "-L#{sdk}/lib" << "-Wl,-rpath,#{sdk}/lib"
      end
      flags
    end

    # The `crystal build` arguments for this target, without the command.
    # Whether the compiler reports errors as JSON (`crystal build -f json`),
    # for `garnet build --json`.
    property? compiler_json = false
    # Whether `#build` records compile timings (`crystal build --stats`) to
    # `#timings_path`, for `garnet build --timings`.
    property? timings = false

    def compile_arguments(entry : String, output : String, release : Bool) : Array(String)
      arguments = ["build", entry, "-o", output]
      arguments.concat(["-f", "json"]) if compiler_json?
      arguments << "--stats" if timings?
      arguments << "--release" if release
      arguments << target.backend_flag
      arguments.concat(build_flags)
      (Builder.host_link_flags + target.link_flags).each { |flag| arguments << "--link-flags=#{flag}" }
      arguments
    end

    # The entry file for this target. Absolute.
    # When neither the target nor the project specifies a custom `"entry"`,
    # synthesizes a zero-code default runner in `.garnet/generated/runner.cr`.
    def entry : String
      if custom = target.entry || project.custom_entry?
        project.path(custom)
      else
        synthesize_runner
      end
    end

    # How a runner generated in *dir* requires the project file *path*:
    # Crystal resolves only relative (`./`, `../`) or CRYSTAL_PATH requires,
    # not absolute paths.
    private def runner_require(path : String, dir : String) : String
      relative = ::Path[File.expand_path(path)].relative_to(File.expand_path(dir)).to_posix.to_s
      relative.starts_with?("../") ? relative : "./#{relative}"
    end

    # Synthesizes a default `Garnet::App.run` runner for data-driven projects
    # that omit `"entry"`. Only rewrites the file when its contents change so
    # Crystal's incremental build cache stays warm.
    def synthesize_runner : String
      dir = File.join(project_state, "generated")
      Dir.mkdir_p(dir)
      path = File.join(dir, "runner.cr")
      source = String.build do |io|
        io << "# Generated by `garnet` for #{project.name}. Do not edit.\n"
        io << "require \"garnet-graphics-stb\"\n" if project.dependencies.includes?("garnet-graphics-stb")
        io << "require \"garnet-model-gltf\"\n" if project.dependencies.includes?("garnet-model-gltf")
        io << "require \"garnet-behaviors\"\n" if project.dependencies.includes?("garnet-behaviors")
        io << "require \"garnet-engine/" << (target.android? ? "android" : "desktop") << "\"\n"
        project.handlers.each do |handler|
          io << "require " << runner_require(project.path(handler), dir).inspect << '\n'
        end
        # On Android the host exports the extracted game files' directory
        # as GARNET_PROJECT, which the runner resolves.
        project_dir = target.android? ? "nil" : project.dir.inspect
        io << "\nGarnet::App.run(project_dir: " << project_dir << ") do |registry|\n"
        io << "  registry.register_all\n"
        io << "end\n"
      end
      File.write(path, source) unless File.file?(path) && File.read(path) == source
      path
    end

    # Synthesizes a default `Garnet::Editor::Host.run` entry for `garnet edit`
    # when the project does not declare `"editor": {"entry": ...}`.
    def synthesize_editor_runner : String
      dir = File.join(project_state, "generated")
      Dir.mkdir_p(dir)
      path = File.join(dir, "editor_runner.cr")
      source = String.build do |io|
        io << "# Generated by `garnet edit` for #{project.name}. Do not edit.\n"
        io << "require \"garnet-graphics-stb\"\n"
        io << "require \"garnet-model-gltf\"\n" if project.dependencies.includes?("garnet-model-gltf")
        io << "require \"garnet-behaviors\"\n" if project.dependencies.includes?("garnet-behaviors")
        io << "require \"garnet-scene-data/editor/host\"\n"
        project.handlers.each do |handler|
          io << "require " << runner_require(project.path(handler), dir).inspect << '\n'
        end
        # Editor plugin bundles and the project's own editor plugins: their
        # annotated modes and plugins are discovered at compile time.
        project.editor_dependencies.each do |dependency|
          io << "require " << dependency.inspect << '\n'
        end
        project.editor_plugins.each do |plugin|
          io << "require " << runner_require(project.path(plugin), dir).inspect << '\n'
        end
        io << "\nscene_arg = ARGV.first?.try { |arg| arg.starts_with?(\"--\") ? nil : arg }\n"
        io << "Garnet::Editor::Host.run(project_dir: " << project.dir.inspect << ", scene: scene_arg) do |registry|\n"
        io << "  registry.register_all\n"
        io << "end\n"
      end
      File.write(path, source) unless File.file?(path) && File.read(path) == source
      path
    end

    # Where `#build_editor` installs the editor executable by default.
    def editor_output(release : Bool) : String
      Host.executable(File.join(project_state, "build", "#{target.name}-editor-#{release ? "release" : "debug"}", "#{project.executable}-editor"))
    end

    # Builds the Garnet Editor for this project and returns its executable path.
    #
    # The compiler writes into a `staging` directory next to the output, and
    # a successful build is moved over the output (with its `.dSYM`), so a
    # failed build leaves the previous editor in place. A failed build
    # raises `EditorBuildFailed` holding everything the build printed.
    def build_editor(release : Bool = false, output : String? = nil) : String
      raise Error.new("garnet edit supports desktop targets; #{target.name} is #{target.platform}") unless target.platform == "desktop"
      ed_output = Host.executable(File.expand_path(output || editor_output(release)))
      staged = File.join(File.dirname(ed_output), "staging", File.basename(ed_output))
      Dir.mkdir_p(File.dirname(staged))
      log = IO::Memory.new
      begin
        with_build_log(log) { compile_editor(staged, release) }
      rescue error : Error
        raise EditorBuildFailed.new(error.message || "the editor build failed", log.to_s)
      end
      Builder.install(staged, ed_output)
      {% if flag?(:win32) %}
        deploy_runtime(ed_output)
      {% end %}
      ed_output
    end

    # Moves the executable *staged* over *output*, with its `.dSYM` bundle
    # or `.pdb` file when there is one. The rename is atomic on one
    # filesystem.
    def self.install(staged : String, output : String) : Nil
      File.rename(staged, output)
      symbols = "#{staged}.dSYM"
      if Dir.exists?(symbols)
        FileUtils.rm_rf("#{output}.dSYM")
        File.rename(symbols, "#{output}.dSYM")
      end
      pdb = "#{staged.rchop(File.extname(staged))}.pdb"
      File.rename(pdb, "#{output.rchop(File.extname(output))}.pdb") if File.file?(pdb)
    end

    # Load the optional Workshop plugin from this Garnet checkout only.
    # A separate entry also works with project-owned editor.entry files,
    # without changing a game's graph or rewriting the project's sources.
    def editor_inputs(*, agent = ENV["GARNET_EDITOR_AGENT"]? != "0") : Tuple(Array(ShardManifest), String)
      roots = [project.editor_root(target)]
      entry = project.editor_entry.try { |rel| project.path(rel) } || synthesize_editor_runner
      workspace = context.workspace
      plugin = workspace.at?(File.join(workspace.root, "editor-agent"))
      return {roots, entry} unless agent && plugin && plugin.name == "garnet-editor-agent"
      roots << plugin
      dir = File.join(project_state, "generated")
      Dir.mkdir_p(dir)
      path = File.join(dir, "workshop.cr")
      source = "# Generated by garnet edit. Do not edit.\nrequire \"garnet-editor-agent\"\nrequire #{runner_require(entry, dir).inspect}\n"
      File.write(path, source) unless File.file?(path) && File.read(path) == source
      {roots, path}
    end

    private def compile_editor(ed_output : String, release : Bool) : Nil
      roots, ed_entry = editor_inputs
      ed_graph = context.graph(roots)
      context.build_natives(ed_graph)
      environment = context.environment(ed_graph, File.join(project_state, "cache", "#{target.name}-editor"), ed_entry, single_module: release)
      context.output.puts "garnet: building editor for #{project.name} (#{target.name}, #{target.resolved_window_host}, #{release ? "release" : "debug"})"
      args = ["build", ed_entry, "-o", ed_output]
      args << "--release" if release
      args << target.backend_flag
      args << target.host_flag
      args.concat(build_flags)
      project.editor_flags.each { |flag| args << flag unless args.includes?(flag) }
      (Builder.host_link_flags + target.link_flags).each { |flag| args << "--link-flags=#{flag}" }
      needs_dwarf = {% if flag?(:darwin) %}
                      Unwind.exceeds_compact?(Unwind.archive_personalities(Unwind.archives(ed_graph.shards)))
                    {% else %}
                      false
                    {% end %}
      if needs_dwarf
        link_with_dwarf_unwind(ed_entry, ed_output, release, environment, extra_flags: [target.host_flag] + project.editor_flags)
      else
        run!("crystal", args, environment)
      end
    end

    # While the block runs, everything commands print (standard output and
    # error) is also copied to *log*.
    private def with_build_log(log : IO, &) : Nil
      previous = @build_log
      @build_log = log
      begin
        yield
      ensure
        @build_log = previous
      end
    end

    @build_log : IO?

    # Builds then opens the Garnet Editor for this project with *profile*,
    # returning its exit status. See `EditorSession` for the last good
    # editor, the crash fallback and the restart loop.
    def edit(arguments : Array(String) = [] of String, release : Bool = false, profile : EditorProfile? = nil) : Int32
      backend = EditorBackend.new(self, release)
      EditorSession.new(backend, File.expand_path(editor_output(release)), project_state, arguments, profile, context.output).run
    end

    # Builds the editor in place and runs it as a child process with the
    # terminal attached, for `EditorSession`.
    class EditorBackend < EditorSession::Backend
      def initialize(@builder : Builder, @release : Bool)
      end

      def build : Nil
        @builder.build_editor(@release)
      end

      def launch(executable : String, arguments : Array(String), environment : Hash(String, String?),
                 stable_after : Time::Span, on_stable : ->) : EditorExit
        started = Time.instant
        process = Process.new(executable, arguments, env: environment, chdir: @builder.project.dir,
          input: Process::Redirect::Inherit, output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
        finished = false
        spawn do
          sleep stable_after
          on_stable.call unless finished
        end
        status = process.wait
        finished = true
        EditorExit.new(status.exit_code?, status.exit_signal?.try(&.value), Time.instant - started)
      rescue error : File::NotFoundError | IO::Error
        raise Error.new("Cannot run #{executable}: #{error.message}")
      end
    end

    # Builds the editor and runs a headless scene command in it (see
    # `Garnet::Editor::Headless`), returning its exit status. The command's
    # JSON goes to standard output; build progress to standard error.
    def scene(command : Array(String), release : Bool = false) : Int32
      executable = build_editor(release)
      status = Process.run(executable, ["--headless"] + command, chdir: project.dir, input: Process::Redirect::Inherit,
        output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
      status.exit_code? || 1
    end

    # Builds the target and returns the executable (for iOS, the .app; for
    # the web, the page's directory; for Android, the signed .apk).
    def build(release : Bool = false, output : String? = nil) : String
      return build_ios(release, output, ios_simulator?) if target.ios?
      return build_web(release, output) if target.web?
      return AndroidBuild.new(self).build(release, output) if target.android?
      output = Host.executable(File.expand_path(output || default_output(release)))
      Dir.mkdir_p(File.dirname(output))
      context.build_natives(graph, required: Requires.reachable_shards([entry], graph.shards))
      environment = context.environment(graph, File.join(project_state, "cache", target.name), entry, single_module: release)
      context.output.puts "garnet: building #{project.name} (#{target.name}, #{variant(release)})"
      started = Time.instant
      transcript = IO::Memory.new
      if dwarf_unwind?
        link_with_dwarf_unwind(entry, output, release, environment, extra_flags: timings? ? ["--stats"] : [] of String,
          transcript: transcript)
      else
        run!("crystal", compile_arguments(entry, output, release), environment, transcript: timings? ? transcript : nil)
      end
      write_timings(transcript.to_s, release, (Time.instant - started).total_seconds) if timings?
      {% if flag?(:win32) %}
        deploy_runtime(output)
      {% end %}
      output
    end

    # Copies the DLLs *executable* imports beside it (see `WindowsRuntime`),
    # searching where Crystal does, and warns about any it cannot find.
    def deploy_runtime(executable : String) : WindowsRuntime::Deployment
      library_path = capture("crystal", ["env", "CRYSTAL_LIBRARY_PATH"]).strip
      compiler = Process.find_executable("crystal").try { |path| File.dirname(path) }
      search = WindowsRuntime.search_dirs(library_path, compiler, ENV["PATH"]? || "")
      windows = ENV["SystemRoot"]? || "C:\\Windows"
      redist = WindowsRuntime.redist_dirs(ENV["VCToolsRedistDir"]?, Host.visual_studio)
      deployment = WindowsRuntime.deploy(executable, search, [File.join(windows, "System32"), windows], redist)
      deployment.copied.each { |path| context.output.puts "garnet: copied #{File.basename(path)} beside #{File.basename(executable)}" }
      unless deployment.missing.empty?
        context.output.puts "garnet: warning: #{File.basename(executable)} needs #{deployment.missing.join(", ")}, found in no " \
                            "CRYSTAL_LIBRARY_PATH or PATH directory; copy them beside it"
      end
      deployment
    end

    # Where `#build` writes compile timings for *release* builds of this target.
    def timings_path(release : Bool) : String
      File.join(project_state, "build", "#{target.name}-#{variant(release)}", "timings.json")
    end

    private def write_timings(transcript : String, release : Bool, seconds : Float64) : Nil
      path = timings_path(release)
      Dir.mkdir_p(File.dirname(path))
      document = Timings.document(transcript, project: project.name, target: target.name, release: release, seconds: seconds)
      File.write(path, document.to_pretty_json)
      context.output.puts "garnet: compile timings written to #{path}"
    end

    @dwarf_unwind : Bool?

    # Reports whether this macOS desktop build mixes more exception
    # personality routines than compact unwind info can encode, and so must
    # link with DWARF unwind info (see `Unwind`). Inspects the native archives
    # of the dependency graph; build natives first.
    def dwarf_unwind? : Bool
      cached = @dwarf_unwind
      return cached unless cached.nil?
      @dwarf_unwind = begin
        {% if flag?(:darwin) %}
          personalities = target.ios? ? Set(String).new : Unwind.archive_personalities(Unwind.archives(graph.shards))
          if Unwind.exceeds_compact?(personalities)
            routines = (personalities | Set{Unwind::CRYSTAL}).to_a.sort.join(", ")
            context.output.puts "garnet: #{routines} exceed macOS compact unwind; linking with DWARF unwind info"
            true
          else
            false
          end
        {% else %}
          false
        {% end %}
      end
    end

    # Compiles *entry* to LLVM IR, compiles that with `llc --emit-dwarf-unwind=always`
    # and links it with `-no_compact_unwind` into *output*. See `Unwind`.
    def link_with_dwarf_unwind(entry : String, output : String, release : Bool, environment : Hash(String, String),
                               *, extra_flags : Array(String) = [] of String, transcript : IO? = nil) : Nil
      major, host = Unwind.crystal_toolchain(capture("crystal", ["--version"]))
      llc = Unwind.find_llc(major)
      work = File.join(project_state, "build", "#{target.name}-#{variant(release)}-dwarf-unwind")
      Dir.mkdir_p(work)
      base = File.join(work, File.basename(output))
      flags = [target.backend_flag] + build_flags + extra_flags
      printed = capture("crystal", Unwind.compile_arguments(entry, base, host, release, flags,
        Builder.host_link_flags + target.link_flags), environment)
      transcript.try &.print(printed)
      run!(llc, Unwind.llc_arguments(base, release))
      run!("sh", ["-c", Unwind.link_command(printed, base, output)])
    end

    # Builds then runs the target with *arguments*, returning its exit status.
    # Profiling builds record their session to *session* (by default
    # `#profile_session_path`), passed to the game as `GARNET_PROFILE`.
    def run(arguments : Array(String), release : Bool = false, session : String? = nil) : Int32
      raise Error.new("garnet run supports desktop targets; use garnet build for #{target.name}") unless target.platform == "desktop"
      executable = build(release)
      environment = {} of String => String
      recorded = nil
      if profiling?
        recorded = File.expand_path(session || profile_session_path)
        Dir.mkdir_p(File.dirname(recorded))
        environment["GARNET_PROFILE"] = recorded
      end
      status = run_player_process(executable, arguments, environment, project.dir)
      if recorded
        context.output.puts File.exists?(recorded) ? "garnet: profile session: #{recorded}" : "garnet: no profile session was written to #{recorded}"
      end
      status.exit_code? || 1
    end

    private def run_player_process(executable : String, arguments : Array(String),
                                   environment : Hash(String, String), chdir : String) : Process::Status
      child = Process.new(executable, arguments, env: environment, chdir: chdir,
        input: Process::Redirect::Inherit, output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
      {% unless flag?(:win32) %}
        Signal::TERM.trap do
          child.terminate(graceful: true) unless child.terminated?
        rescue RuntimeError
        end
      {% end %}
      child.wait
    ensure
      {% unless flag?(:win32) %}
        Signal::TERM.reset
      {% end %}
    end

    # Runs the project's specs (or *files*) with this target's flags.
    def test(files : Array(String) = [] of String, release : Bool = false) : Int32
      patterns = files.empty? ? project.specs : files
      specs = patterns.flat_map do |pattern|
        path = project.path(pattern)
        pattern.includes?('*') ? Host.glob(path).sort : [path]
      end
      raise Error.new("No specs found. Add \"specs\" to #{Project::FILENAME} or a spec/ directory") if specs.empty?
      context.build_natives(graph)
      environment = context.environment(graph, File.join(project_state, "cache", "#{target.name}-spec"), project.path("spec"), single_module: release)
      return test_with_dwarf_unwind(specs, release, environment) if dwarf_unwind?
      arguments = ["spec"] + specs
      arguments << "--release" if release
      arguments << target.backend_flag
      arguments.concat(build_flags)
      (Builder.host_link_flags + target.link_flags).each { |flag| arguments << "--link-flags=#{flag}" }
      status = Process.run("crystal", arguments, env: environment, chdir: project.dir,
        output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
      status.exit_code? || 1
    end

    # Builds *specs* into one runner with DWARF unwind info and runs it.
    private def test_with_dwarf_unwind(specs : Array(String), release : Bool, environment : Hash(String, String)) : Int32
      work = File.join(project_state, "build", "#{target.name}-spec-dwarf-unwind")
      Dir.mkdir_p(work)
      runner = File.join(work, "spec_runner.cr")
      File.write(runner, String.build do |io|
        io << "require \"spec\"\n"
        specs.each { |spec| io << "require " << File.expand_path(spec).inspect << '\n' }
      end)
      executable = File.join(work, "specs")
      link_with_dwarf_unwind(runner, executable, release, environment)
      status = Process.run(executable, env: environment, chdir: project.dir,
        output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
      status.exit_code? || 1
    end

    # Cross-compiles for iOS and links an unsigned .app, as
    # scripts/build-ios-example does. Needs Xcode and `GARNET_IOS_GC_SOURCE`.
    # Shard natives are not cross-built; list iOS archives in the target's `link`.
    # Builds the web target into a directory of static files (`index.html`,
    # the `.wasm` and the bundled data) with the Garnet checkout's `web`
    # package, and returns the directory. Serve it over HTTP to play.
    def build_web(release : Bool, output : String?) : String
      script = web_script
      directory = File.expand_path(output || File.join(project_state, "build", "#{target.name}-#{variant(release)}"))
      context.output.puts "garnet: building #{project.name} for the web (#{target.name}, #{variant(release)})"
      run!(script, web_arguments(release, directory), web_environment)
      directory
    end

    # Tells `web/build-game` where the game's shards are: their sources, and
    # the native sources of the audio, Box2D and Rapier shards it compiles
    # for Emscripten. Works for shards fetched outside the checkout too.
    def web_environment : Hash(String, String)
      environment = {"GARNET_WEB_CRYSTAL_PATH" => context.crystal_path(graph)}
      {"kino-device" => "AUDIO", "garnet-physics" => "PHYSICS", "garnet-physics3d" => "PHYSICS3D"}.each do |shard, key|
        graph.shards.find(&.name.==(shard)).try { |found| environment["GARNET_WEB_#{key}_DIR"] = found.dir }
      end
      environment
    end

    # The `web/build-game` arguments for this web target.
    def web_arguments(release : Bool, directory : String) : Array(String)
      arguments = [] of String
      arguments << "--debug" unless release
      arguments << "--title" << (target.title || project.name)
      target.preload.each do |item|
        source, _, destination = item.partition('@')
        arguments << "--preload" << "#{project.path(source)}@#{destination}"
      end
      target.shell.try { |shell| arguments << "--shell" << project.path(shell) }
      build_flags.each { |flag| arguments << "--crystal-flag" << flag }
      arguments << "--crystal-flag" << target.backend_flag
      arguments << entry << directory
    end

    # The checkout's `web/build-game`.
    private def web_script : String
      script = File.join(context.workspace.root, "web", "build-game")
      return script if File::Info.executable?(script)
      raise Error.new("Web builds need the web package (garnet-engine/web) in the Garnet checkout at #{File.dirname(script)}; " \
                      "run `garnet doctor web` to check the toolchain")
    end

    def build_ios(release : Bool, output : String?, simulator : Bool = false) : String
      {% unless flag?(:darwin) %}
        raise Error.new("iOS builds require macOS and Xcode")
      {% end %}
      gc = ENV["GARNET_IOS_GC_SOURCE"]?.presence || fetch_checkout("ios", "bdwgc", Android::GC_REPOSITORY, Android::GC_VERSION, "CMakeLists.txt")
      work = File.join(project_state, "build", "#{target.name}-#{simulator ? "simulator-" : ""}#{variant(release)}")
      Dir.mkdir_p(work)
      app = File.expand_path(output || File.join(work, "#{project.executable}.app"))
      deployment = target.deployment_target
      sdk_name = Builder.ios_sdk(simulator)
      run!("cmake", ["-S", File.expand_path(gc), "-B", File.join(work, "gc"), "-DCMAKE_SYSTEM_NAME=iOS",
                     "-DCMAKE_OSX_SYSROOT=#{sdk_name}", "-DCMAKE_OSX_ARCHITECTURES=arm64", "-DCMAKE_OSX_DEPLOYMENT_TARGET=#{deployment}",
                     "-DCMAKE_BUILD_TYPE=Release", "-DBUILD_SHARED_LIBS=OFF", "-Denable_large_config=ON", "-Dbuild_cord=OFF",
                     "-Dbuild_tests=OFF", "-Denable_docs=OFF"])
      run!("cmake", ["--build", File.join(work, "gc"), "--target", "gc", "--parallel", ::System.cpu_count.to_s])
      base = context.base_path
      stdlib = base.split(':').last
      environment = {
        "CRYSTAL_PATH"      => CrystalPath.compute("#{base}:#{stdlib}/lib_c/aarch64-darwin", graph.shards),
        "CRYSTAL_CACHE_DIR" => ENV["CRYSTAL_CACHE_DIR"]? || File.join(work, "crystal-cache"),
      }
      object = File.join(work, project.executable)
      arguments = ["build", entry, "--cross-compile", "--target", Builder.ios_triple("aarch64", deployment, simulator),
                   "-Ddarwin", "-Dunix", "-Dios", target.backend_flag, "-o", object]
      arguments << "--release" if release
      arguments.concat(build_flags)
      run!("crystal", arguments, environment)
      Dir.mkdir_p(app)
      sdk = capture("xcrun", ["--sdk", sdk_name, "--show-sdk-path"]).strip
      link = ["--sdk", sdk_name, "clang", "-target", Builder.ios_triple("arm64", deployment, simulator), "-fobjc-arc", "-isysroot", sdk,
              "#{object}.o", project.path(target.host.not_nil!), File.join(work, "gc", "libgc.a")]
      {"UIKit", "QuartzCore", "Metal", "Foundation"}.each { |framework| link << "-framework" << framework }
      target.frameworks.each { |framework| link << "-framework" << framework }
      target.link.each { |item| link << (item.starts_with?('-') ? item : project.path(item)) }
      link.concat(["-lobjc", "-liconv", "-o", File.join(app, project.executable)])
      run!("xcrun", link)
      plist = File.read(project.path(target.info_plist.not_nil!))
      File.write(File.join(app, "Info.plist"), Bundler.add_usage_descriptions(plist, project))
      run!("plutil", ["-lint", File.join(app, "Info.plist")])
      sign_ios(app, simulator)
      app
    end

    # The Xcode SDK of iOS builds: `iphonesimulator` or `iphoneos`.
    def self.ios_sdk(simulator : Bool) : String
      simulator ? "iphonesimulator" : "iphoneos"
    end

    # The target triple of iOS builds for *arch* (`aarch64` for Crystal,
    # `arm64` for clang).
    def self.ios_triple(arch : String, deployment : String, simulator : Bool) : String
      "#{arch}-apple-ios#{deployment}#{simulator ? "-simulator" : ""}"
    end

    # Signs an iOS *app*: with `GARNET_IOS_SIGN_IDENTITY` (embedding the
    # `GARNET_IOS_PROVISION` profile and `GARNET_IOS_ENTITLEMENTS` when
    # set), else ad hoc for the simulator. A device app without an identity
    # stays unsigned, as `garnet-release` signs it later.
    def sign_ios(app : String, simulator : Bool, env = ENV) : Nil
      identity = env["GARNET_IOS_SIGN_IDENTITY"]?.presence
      return run!("codesign", ["--force", "--sign", "-", app]) if identity.nil? && simulator
      unless identity
        context.output.puts "garnet: the iOS app is unsigned; set GARNET_IOS_SIGN_IDENTITY and GARNET_IOS_PROVISION to sign it"
        return
      end
      if provision = env["GARNET_IOS_PROVISION"]?.presence
        File.copy(File.expand_path(provision), File.join(app, "embedded.mobileprovision"))
      end
      arguments = ["--force", "--sign", identity, "--timestamp=none"]
      env["GARNET_IOS_ENTITLEMENTS"]?.presence.try { |file| arguments << "--entitlements" << File.expand_path(file) }
      run!("codesign", arguments + [app])
    end

    # Clones release *version* of *repository* into the workspace state
    # under *group* once (such as Boehm GC for iOS and Android builds) and
    # returns its directory; *marker* is a file the checkout has.
    def fetch_checkout(group : String, name : String, repository : String, version : String, marker : String) : String
      dir = File.join(context.state_dir, group, version.starts_with?(name) ? version : "#{name}-#{version}")
      return dir if File.file?(File.join(dir, marker))
      FileUtils.rm_rf(dir)
      Dir.mkdir_p(File.dirname(dir))
      run!("git", ["clone", "--quiet", "--depth", "1", "--branch", version, repository, dir])
      dir
    end

    # The `crystal build --no-codegen` arguments that type-check this
    # target's program as its build would compile it, without generating
    # code or linking: a validation build.
    def check_arguments(release : Bool) : Array(String)
      arguments = ["build", entry, "--no-codegen", "-f", "json"]
      case target.platform
      when "ios"
        arguments.concat(["--cross-compile", "--target", Builder.ios_triple("aarch64", target.deployment_target, ios_simulator?),
                          "-Ddarwin", "-Dunix", "-Dios"])
      when "android"
        arguments.concat(["--cross-compile", "--target", "aarch64-linux-android#{target.min_sdk}"])
      when "web"
        arguments.concat(["--cross-compile", "--target", "wasm32-unknown-wasi"])
      end
      arguments << "--release" if release
      arguments << target.backend_flag
      arguments.concat(build_flags)
      arguments
    end

    # Type-checks the program (see `#check_arguments`); raises `Error`
    # when the compiler reports errors, which go to the context output as
    # JSON (see `Report.compiler_errors`).
    def check(release : Bool) : Nil
      environment = context.environment(graph, File.join(project_state, "cache", "#{target.name}-check"), entry, single_module: true)
      if target.ios?
        base = context.base_path
        environment["CRYSTAL_PATH"] = CrystalPath.compute("#{base}:#{base.split(':').last}/lib_c/aarch64-darwin", graph.shards)
      elsif target.web?
        environment["CRYSTAL_PATH"] = [environment["CRYSTAL_PATH"]?, File.join(context.workspace.root, "web", "src")].compact.join(Host::PATH_SEPARATOR)
      end
      context.output.puts "garnet: checking #{project.name} (#{target.name}, #{variant(release)})"
      run!("crystal", check_arguments(release), environment)
    end

    # Runs *command* in the project directory, printing to the context
    # output; raises `Error` when it fails.
    def run!(command : String, arguments : Array(String), environment = {} of String => String, *, transcript : IO? = nil) : Nil
      sinks = [context.output] of IO
      sinks << transcript if transcript
      @build_log.try { |log| sinks << log }
      status = Process.run(command, arguments, env: environment_overrides.merge(environment), chdir: project.dir,
        output: sinks.size == 1 ? context.output : IO::MultiWriter.new(sinks), error: errors_sink)
      raise Error.new("#{command} #{arguments.first} failed (exit #{status.exit_code? || "signal"})") unless status.success?
    rescue error : File::NotFoundError
      raise Error.new("Cannot run #{command}: #{error.message}")
    end

    # Standard error for commands: the context output, also copied to the
    # build log while one is recorded.
    private def errors_sink : IO
      log = @build_log
      log ? IO::MultiWriter.new(context.output, log) : context.output
    end

    private def capture(command : String, arguments : Array(String), environment = {} of String => String) : String
      io = IO::Memory.new
      status = Process.run(command, arguments, env: environment_overrides.merge(environment), chdir: project.dir, output: io, error: errors_sink)
      @build_log.try(&.print(io.to_s))
      raise Error.new("#{command} #{arguments.first? || ""} failed (exit #{status.exit_code? || "signal"})") unless status.success?
      io.to_s
    rescue error : File::NotFoundError
      raise Error.new("Cannot run #{command}: #{error.message}")
    end
  end
end
