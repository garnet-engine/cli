require "option_parser"
require "./bundle"
require "./doctor"
require "./requires"
require "./scaffold"
require "./tools"
require "./report"
require "./project_schema"
require "./l10n"
require "./bake"
require "./profile_build"
require "./profile_pull"

module Garnet::CLI
  VERSION = {{ read_file("#{__DIR__}/../../shard.yml").lines.find(&.starts_with?("version: ")).gsub(/^version: /, "").strip }}

  USAGE = <<-TEXT
    Usage: garnet COMMAND [options]

    Project commands (run inside a project, or pass --project DIR):
      new NAME [--dir DIR] [--app-id ID]   Create a project
      run [--target T] [--release] [--profiling [--session FILE]] [-- ARGS]
                                            --profiling records a profile session (default
                                            .garnet/profiles/<target>-<time>.gprof)
      run --profile ID [--profiling [--session FILE]] [--build-id BUILD] [-- ARGS]
                                            Build profile ID, then run it (desktop here, iOS in
                                            the booted simulator, Android over adb, web served)
      run --build BUILD [--session FILE] [-- ARGS]
                                            Run a recorded build from the history
      edit [--target T] [--release] [--profile NAME] [SCENE] [-- ARGS]
                                            Open the editor; NAME is one of editor.profiles
                                            (default editor.profile). Falls back to the last
                                            good editor build when a rebuild fails
      scene [--target T] [--release] COMMAND
                                            Run a scene command in the project's editor build:
                                            list | validate | apply FILE [--dry-run] | build PROFILE |
                                            schema scene|operations, each with [--scene ID]; prints JSON
      asset [--target T] [--release] COMMAND
                                            Run an asset command in the project's editor build:
                                            list [--kind K] | kinds | import PATH [--kind K] [--id ID] |
                                            move ID PATH | reimport ID | settings ID [KEY=VALUE ...] |
                                            apply ID FILE [--dry-run] [--revision N] |
                                            apply --batch FILE [--dry-run] | validate [ID] |
                                            schema KIND [--operations | --errors] [--schema NAME] |
                                            find QUERY | operations FILE [--dry-run] [--revision N] |
                                            problems [QUERY] | migrate;
                                            prints JSON. --dry-run checks edits without saving;
                                            --batch applies a transaction file to several
                                            documents, all or none; --errors lists the error
                                            codes documents of KIND report; operations applies
                                            asset operations (moves, folders, labels, presets,
                                            files) as one step; problems runs the validators;
                                            migrate drops default settings from sidecars
      build [--target T] [--release] [--profiling] [-o FILE] [--json] [--timings]
                                            --profiling: release build with the profile
                                            session recorder (-Dgarnet_profile)
      build --profile ID [--validate] [--profiling] [--build-id BUILD] [--json]
                                            Build saved profile release/profiles/ID.profile.json
                                            and record it in .garnet/release/builds; --validate
                                            checks prerequisites and type-checks only; --json
                                            prints the build report
      release list | show ID | new ID [--target T] [--label L] | check ID |
              history [ID] | report [BUILD] [--profile ID] | schema   [--json]
                                            Saved build profiles, their prerequisites (with
                                            fix-it hints) and the build history and reports
      test [--target T] [--release] [SPEC ...]
      bundle [--target T] [--profiling] [--executable FILE] [-o OUT.app] [--pak | --no-pak] [--force]
      profile pull [--platform android|ios|ios-simulator] [--device ID] [--out DIR] [--latest] [--json]
                                            Copy profile sessions a profiling build recorded
                                            on a device into .garnet/profiles (adb, devicectl
                                            or simctl; the platform is detected when one is
                                            connected)
      validate [--json]                     Check garnet.project.json
      schema project                        Print the JSON Schema of garnet.project.json

    Assets:
      pak pack DIR OUT [--compression lz4|none] [--manifest FILE] [--include-sidecars] [--json]
      pak list ARCHIVE [--json]
      pak verify ARCHIVE [--json]
      pak unpack ARCHIVE DIR [--no-verify] [--json]
                                            Create, inspect, verify and extract .pak asset archives
      shaders build [DIR ...] [--check]     Compile Slang shaders (DIR holds shaders.json)
      l10n extract [--project DIR] [--format json|po] [-o FILE]
                                            Extract localization keys from scenes and .ui.json files
      bake lightmap INPUT.json [-o FILE] [--probes FILE] [--width N] [--height N] [--samples N] [--bounces N] [--json]
                                            Headlessly bake a lightmap and optional SH9 probe volume

    Toolchain and workspace:
      doctor [vulkan|ios|web|android|all]   Check installed tools
      env [SCOPE] [--natives]               Print CRYSTAL_PATH for a scope
      natives [SCOPE] [--force]             Build stale native libraries
      deps graph [SCOPE]                    Print the dependency graph
      deps check [--project DIR] [--strict] Check requires against declarations
      deps fetch [SCOPE]                    Fetch missing remote shards
      deps update [NAME...]                 Pull the latest commits of fetched shards
      version

    SCOPE is any mix of --project DIR [--target T], --shard NAME and --for PATH
    (the shard or project owning PATH). --no-dev skips the roots'
    development_dependencies. The default scope is the current project.
    TEXT

  # Parsed scope options shared by env, natives and deps.
  class Scope
    property projects = [] of String
    property shards = [] of String
    property paths = [] of String
    property target : String? = nil
    property development = true

    # Adds the scope options to *parser*.
    def bind(parser : OptionParser) : Nil
      parser.on("--project DIR", "Project directory") { |dir| projects << dir }
      parser.on("--target NAME", "Project target") { |name| @target = name }
      parser.on("--shard NAME", "Shard name") { |name| shards << name }
      parser.on("--for PATH", "Shard or project owning PATH") { |path| paths << path }
      parser.on("--no-dev", "Skip development_dependencies") { @development = false }
    end

    def empty? : Bool
      projects.empty? && shards.empty? && paths.empty?
    end

    # The root shards this scope names.
    def roots(context : Context) : Array(ShardManifest)
      roots = [] of ShardManifest
      projects.each do |dir|
        project = Project.load(dir)
        roots << project.root(project.target(target))
      end
      shards.each { |name| roots << context.shard(name) }
      roots.concat(context.roots_for_paths(paths, target))
      roots.uniq(&.name)
    end
  end

  # Entry point. Returns the process exit status.
  def self.run(arguments : Array(String), output : IO = STDOUT, errors : IO = STDERR) : Int32
    arguments = arguments.dup
    command = arguments.shift?
    case command
    when nil, "help", "-h", "--help"
      output.puts USAGE
      command ? 0 : 2
    when "version", "--version"
      output.puts "garnet #{VERSION}"
      0
    when "new"      then new_project(arguments, output)
    when "build"    then build(arguments, output)
    when "release"  then release(arguments, output)
    when "run"      then run_project(arguments)
    when "edit"     then edit_project(arguments)
    when "scene"    then scene(arguments)
    when "asset"    then asset(arguments)
    when "test"     then test(arguments)
    when "bundle"   then bundle(arguments, output)
    when "validate" then validate(arguments, output)
    when "doctor"   then Doctor.new(arguments).report(output) ? 0 : 1
    when "env"      then env(arguments, output)
    when "natives"  then natives(arguments, output)
    when "deps"     then deps(arguments, output)
    when "shaders"  then shaders(arguments)
    when "pak"      then pak(arguments, output)
    when "l10n"     then l10n(arguments, output)
    when "bake"     then bake(arguments, output)
    when "profile"  then profile(arguments, output)
    when "schema"   then schema(arguments, output)
    else
      errors.puts "garnet: unknown command #{command.inspect}\n\n#{USAGE}"
      2
    end
  rescue error : Error
    errors.puts "garnet: #{error.message}"
    1
  rescue error : OptionParser::Exception
    errors.puts "garnet: #{error.message}"
    2
  end

  # Loads the project from --project, GARNET_PROJECT, or the nearest one above the working directory.
  def self.load_project(dir : String?) : Project
    dir ||= ENV["GARNET_PROJECT"]? || Project.find(Dir.current) ||
            raise Error.new("No #{Project::FILENAME} here or above; pass --project DIR or run garnet new")
    Project.load(dir)
  end

  private def self.parse(arguments : Array(String), banner : String, & : OptionParser ->) : Array(String)
    rest = [] of String
    parser = OptionParser.new do |options|
      options.banner = banner
      yield options
      options.unknown_args { |before, after| rest.concat(before); rest.concat(after) }
      options.invalid_option { |flag| raise OptionParser::InvalidOption.new(flag) }
    end
    parser.parse(arguments)
    rest
  end

  private def self.new_project(arguments, output) : Int32
    dir = nil
    app_id = nil
    rest = parse(arguments, "garnet new NAME [--dir DIR] [--app-id ID]") do |options|
      options.on("--dir DIR", "Directory to create (default: NAME)") { |value| dir = value }
      options.on("--app-id ID", "Bundle identifier") { |value| app_id = value }
    end
    name = rest.first? || raise Error.new("garnet new needs a project name")
    chosen = dir
    target = File.expand_path(chosen.nil? ? name : chosen)
    root = Context.root(File.dirname(target))
    # Record the checkout when it is a near relative (../garnet); otherwise
    # rely on GARNET_HOME or this tool's own checkout rather than an absolute path.
    relative = ::Path[root].relative_to(target)
    near = relative.parts.count("..") < ::Path[target].parts.size - 1
    garnet = Workspace.find_root(File.dirname(target)) || !near ? nil : relative.to_s
    Scaffold.create(name, target, app_id, garnet)
    output.puts "Created #{target}"
    output.puts "Next: cd #{::Path[target].relative_to(Dir.current)} && garnet run"
    0
  end

  private def self.build(arguments, output) : Int32
    project_dir = nil
    target = nil
    release = false
    out_file = nil
    json = false
    timings = false
    profiling = false
    profile_id = nil
    validate = false
    build_id = nil
    parse(arguments, "garnet build [--target T] [--release] [--profiling] [-o FILE] [--json] [--timings]") do |options|
      options.on("--project DIR", "Project directory") { |value| project_dir = value }
      options.on("--target NAME", "Target") { |value| target = value }
      options.on("--release", "Optimised build") { release = true }
      options.on("--profiling", PROFILING_HELP) { release = profiling = true }
      options.on("-o FILE", "--output FILE", "Output path") { |value| out_file = value }
      options.on("--json", "Print one JSON result, with compiler errors by file, line and column") { json = true }
      options.on("--timings", "Record each compiler phase's time and memory to timings.json") { timings = true }
      options.on("--profile ID", "Build saved profile ID") { |value| profile_id = value }
      options.on("--validate", "With --profile: check prerequisites and type-check only") { validate = true }
      options.on("--build-id BUILD", "With --profile: the history id to record the build as") { |value| build_id = value }
    end
    if name = profile_id
      if target || release && !profiling || out_file || timings
        raise OptionParser::InvalidOption.new("--profile sets the target, configuration and output; drop --target, --release, -o and --timings")
      end
      return build_profile(load_project(project_dir), name, validate, profiling, build_id, json, output)
    end
    raise OptionParser::InvalidOption.new("--validate and --build-id need --profile") if validate || build_id
    return build_json(project_dir, target, release, out_file, output, timings, profiling) if json
    builder = Builder.new(load_project(project_dir), target)
    builder.timings = timings
    builder.profiling = profiling
    output.puts builder.build(release, out_file)
    0
  end

  PROFILING_HELP = "Optimised build that records a profile session (-Dgarnet_profile)"

  # `garnet build --profile ID`: builds a saved profile and records it.
  # Prints the output path, or with *json* the report. Exits 1 unless the
  # build succeeded.
  private def self.build_profile(project : Project, id : String, validate : Bool, profiling : Bool, build_id : String?,
                                 json : Bool, output : IO) : Int32
    profile = BuildProfile.load(project, id)
    profile = profile.with_profiling if profiling
    report = ProfileBuild.new(project, profile, validate: validate, id: build_id, output: json ? IO::Memory.new : STDERR).run
    if json
      output.puts report.to_json
    elsif report.succeeded?
      output.puts validate ? "#{profile.id}: validated (build #{report.id})" : report.output
    else
      report.problems.each { |problem| output.puts problem_line(problem) }
    end
    report.succeeded? ? 0 : 1
  end

  private def self.problem_line(problem : Report::Problem) : String
    where = problem.file.try { |file| "#{file}:#{problem.line}:#{problem.column}: " } || ""
    "#{where}#{problem.code}: #{problem.message}"
  end

  # `garnet release ...`: saved build profiles and the build history.
  private def self.release(arguments, output) : Int32
    project_dir = nil
    json = false
    target = nil
    label = nil
    for_profile = nil
    rest = parse(arguments, "garnet release list | show ID | new ID | check ID | history [ID] | report [BUILD] | schema") do |options|
      options.on("--project DIR", "Project directory") { |value| project_dir = value }
      options.on("--json", "Print JSON") { json = true }
      options.on("--target NAME", "new: the project target") { |value| target = value }
      options.on("--label TEXT", "new: the name shown in the editor") { |value| label = value }
      options.on("--profile ID", "report: the newest build of profile ID") { |value| for_profile = value }
    end
    command = rest.shift? || raise Error.new("garnet release needs a command: list, show, new, check, history, report or schema")
    return (output.puts BuildProfile.schema.to_pretty_json; 0) if command == "schema"
    project = load_project(project_dir)
    case command
    when "list"
      rows = BuildProfile.ids(project).map do |id|
        profile = BuildProfile.load(project, id)
        {"id" => JSON::Any.new(id), "label" => JSON::Any.new(profile.label), "target" => JSON::Any.new(profile.target),
         "platform" => JSON::Any.new(profile.platform(project)), "valid" => JSON::Any.new(true)}
      rescue error : ProfileError
        {"id" => JSON::Any.new(id), "valid" => JSON::Any.new(false), "problems" => JSON.parse(error.problems.to_json)}
      end
      if json
        output.puts rows.to_json
      else
        rows.each { |row| output.puts row["valid"].as_bool ? "#{row["id"]}\t#{row["label"]}\t#{row["target"]} (#{row["platform"]})" : "#{row["id"]}\tinvalid" }
      end
      0
    when "show"
      id = rest.shift? || raise Error.new("garnet release show needs a profile id")
      output.puts BuildProfile.load(project, id).to_json
      0
    when "new"
      id = rest.shift? || raise Error.new("garnet release new needs a profile id")
      output.puts BuildProfile.create(project, id, target, label)
      0
    when "check"
      id = rest.shift? || raise Error.new("garnet release check needs a profile id")
      profile = BuildProfile.load(project, id)
      root = Context.root(project.dir, project) rescue nil
      checks = Prerequisites.new(project, profile, workspace_root: root).checks
      if json
        output.puts({"profile" => id, "ready" => Prerequisites.ready?(checks), "checks" => checks}.to_json)
      else
        checks.each do |check|
          mark = check.ok ? "ok  " : (check.severity == "error" ? "FAIL" : "warn")
          output.puts "[#{mark}] #{check.name}: #{check.message}"
          output.puts "       #{check.code}: #{check.hint}" if !check.ok && check.hint
        end
      end
      Prerequisites.ready?(checks) ? 0 : 1
    when "history"
      reports = BuildRecord.ids(project, rest.shift?).compact_map { |id| BuildRecord.report?(project, id) }
      if json
        output.puts reports.to_json
      else
        reports.each { |report| output.puts "#{report.id}\t#{report.status}\t#{report.seconds}s\t#{report.output}" }
      end
      0
    when "report"
      report = if id = rest.shift?
                 BuildRecord.report(project, id)
               else
                 BuildRecord.latest(project, for_profile) || raise Error.new("No recorded builds#{for_profile.try { |name| " of #{name}" }}")
               end
      output.puts json ? report.to_json : report.to_pretty_json
      report.succeeded? ? 0 : 1
    else
      raise Error.new("Unknown garnet release command #{command.inspect}")
    end
  rescue error : ProfileError
    raise Error.new(error.message || "Invalid build profile")
  end

  # `garnet build --json`: build output is captured and summarized as
  # `{success, project, target, release, profiling, output | problems, log}`.
  private def self.build_json(project_dir, target, release, out_file, output, timings = false, profiling = false) : Int32
    log = IO::Memory.new
    project = load_project(project_dir)
    builder = Builder.new(project, target, Context.open(project, output: log))
    builder.compiler_json = true
    builder.timings = timings
    builder.profiling = profiling
    started = Time.instant
    result = {"project" => JSON::Any.new(project.name), "target" => JSON::Any.new(builder.target.name), "release" => JSON::Any.new(release),
              "profiling" => JSON::Any.new(profiling)}
    begin
      path = builder.build(release, out_file)
      result["success"] = JSON::Any.new(true)
      result["output"] = JSON::Any.new(path)
      status = 0
    rescue error : Error
      problems = Report.compiler_errors(log.to_s)
      problems = [Report::Problem.new("build_failed", error.message || "Build failed")] if problems.empty?
      result["success"] = JSON::Any.new(false)
      result["problems"] = JSON.parse(problems.to_json)
      result["log"] = JSON::Any.new(Report.tail(log.to_s))
      status = 1
    end
    result["seconds"] = JSON::Any.new((Time.instant - started).total_seconds.round(2))
    timings_file = builder.timings_path(release)
    result["timings"] = JSON.parse(File.read(timings_file)) if timings && File.exists?(timings_file)
    output.puts result.to_json
    status
  end

  private def self.schema(arguments, output) : Int32
    unless arguments == ["project"]
      raise OptionParser::InvalidOption.new("garnet schema needs a format: project (scene and operation schemas come from `garnet scene schema`)")
    end
    output.puts ProjectSchema.build.to_pretty_json
    0
  end

  private def self.run_project(arguments) : Int32
    split = arguments.index("--")
    program = split ? arguments[(split + 1)..] : [] of String
    own = split ? arguments[0...split] : arguments
    project_dir = nil
    target = nil
    release = false
    profiling = false
    session = nil
    profile_id = nil
    build_id = nil
    record_id = nil
    parse(own, "garnet run [--target T] [--release] [--profiling [--session FILE]] [-- ARGS]") do |options|
      options.on("--project DIR", "Project directory") { |value| project_dir = value }
      options.on("--target NAME", "Target") { |value| target = value }
      options.on("--release", "Optimised build") { release = true }
      options.on("--profiling", PROFILING_HELP) { release = profiling = true }
      options.on("--session FILE", "Where --profiling writes the session") { |value| session = value }
      options.on("--profile ID", "Build saved profile ID, then run it") { |value| profile_id = value }
      options.on("--build BUILD", "Run recorded build BUILD") { |value| build_id = value }
      options.on("--build-id BUILD", "With --profile: the history id to record the build as") { |value| record_id = value }
    end
    if profile_id || build_id
      raise OptionParser::InvalidOption.new("--profile and --build exclude --target and --release") if target || release && !profiling
      raise OptionParser::InvalidOption.new("--build-id needs --profile") if record_id && !profile_id
      return run_recorded(load_project(project_dir), profile_id, build_id, profiling, session, program, record_id)
    end
    raise OptionParser::InvalidOption.new("--session needs --profiling") if session && !profiling
    builder = Builder.new(load_project(project_dir), target)
    builder.profiling = profiling
    builder.run(program, release, session)
  end

  # `garnet run --profile ID` (build, then run) or `--build BUILD` (run a
  # recorded build). A profiling build records its session.
  private def self.run_recorded(project : Project, profile_id : String?, build_id : String?, profiling : Bool,
                                session : String?, program : Array(String), record_id : String? = nil) : Int32
    report = if id = build_id
               raise OptionParser::InvalidOption.new("--build runs a recorded build; drop --profiling") if profiling
               BuildRecord.report(project, id)
             else
               profile = BuildProfile.load(project, profile_id || raise Error.new("garnet run needs --profile or --build"))
               profile = profile.with_profiling if profiling
               ProfileBuild.new(project, profile, id: record_id).run
             end
    unless report.succeeded?
      report.problems.each { |problem| STDERR.puts problem_line(problem) }
      return 1
    end
    if report.profiling? && report.platform == "desktop"
      session ||= File.join(Context.ignored_dir(project.path(".garnet")), "profiles", "#{report.profile}-#{Time.local.to_s("%Y%m%d-%H%M%S")}.gprof")
    elsif session
      raise OptionParser::InvalidOption.new("--session needs a profiling desktop build")
    end
    Launcher.new(project, report).run(program, session.try { |path| File.expand_path(path) })
  end

  private def self.edit_project(arguments) : Int32
    split = arguments.index("--")
    program = split ? arguments[(split + 1)..] : [] of String
    own = split ? arguments[0...split] : arguments
    project_dir = nil
    target = nil
    window_host = nil
    release = false
    profile_name = nil
    rest = parse(own, "garnet edit [--target T] [--host HOST] [--release] [--profile NAME] [SCENE] [-- ARGS]") do |options|
      options.on("--project DIR", "Project directory") { |value| project_dir = value }
      options.on("--target NAME", "Target") { |value| target = value }
      options.on("--host HOST", "Desktop window host (auto, appkit, win32, wayland, sdl3, glfw)") { |value| window_host = value }
      options.on("--release", "Optimised editor build") { release = true }
      options.on("--profile NAME", "Editor role profile from editor.profiles") { |value| profile_name = value }
    end
    project = load_project(project_dir)
    profile = project.select_editor_profile(profile_name)
    Builder.new(project, project.editor_target(target, window_host: window_host)).edit(rest + program, release, profile)
  end

  # `garnet scene` options come before the scene command; everything from
  # the command on is passed to the editor build unchanged.
  SCENE_OPTIONS = {"--project" => true, "--target" => true, "--host" => true, "--release" => false}

  private def self.scene(arguments) : Int32
    split = 0
    while (flag = arguments[split]?) && SCENE_OPTIONS.has_key?(flag)
      split += SCENE_OPTIONS[flag] ? 2 : 1
    end
    command = arguments[split..]? || [] of String
    raise Error.new("garnet scene needs a command: list, validate, apply FILE [--dry-run], build PROFILE or schema scene|operations") if command.empty?
    project_dir = nil
    target = nil
    window_host = nil
    release = false
    extra = parse(arguments[0, split], "garnet scene [--project DIR] [--target T] [--host HOST] [--release] COMMAND") do |options|
      options.on("--project DIR", "Project directory") { |value| project_dir = value }
      options.on("--target NAME", "Target") { |value| target = value }
      options.on("--host HOST", "Desktop window host (auto, appkit, win32, wayland, sdl3, glfw)") { |value| window_host = value }
      options.on("--release", "Optimised editor build") { release = true }
    end
    raise Error.new("Unexpected arguments #{extra.join(" ")}") unless extra.empty?
    project = load_project(project_dir)
    Builder.new(project, project.editor_target(target, window_host: window_host)).scene(command, release)
  end

  # `garnet asset ...`: the asset commands of the editor build's headless
  # mode (see `Editor::Headless`), with the project's importers linked.
  private def self.asset(arguments) : Int32
    split = 0
    while (flag = arguments[split]?) && SCENE_OPTIONS.has_key?(flag)
      split += SCENE_OPTIONS[flag] ? 2 : 1
    end
    command = arguments[split..]? || [] of String
    raise Error.new("garnet asset needs a command: list, kinds, import PATH, move ID PATH, reimport ID, settings ID [KEY=VALUE ...], apply ID FILE [--dry-run], apply --batch FILE [--dry-run], validate [ID], schema KIND [--operations | --errors], find QUERY, operations FILE [--dry-run], problems [QUERY] or migrate") if command.empty?
    project_dir = nil
    target = nil
    window_host = nil
    release = false
    extra = parse(arguments[0, split], "garnet asset [--project DIR] [--target T] [--host HOST] [--release] COMMAND") do |options|
      options.on("--project DIR", "Project directory") { |value| project_dir = value }
      options.on("--target NAME", "Target") { |value| target = value }
      options.on("--host HOST", "Desktop window host (auto, appkit, win32, wayland, sdl3, glfw)") { |value| window_host = value }
      options.on("--release", "Optimised editor build") { release = true }
    end
    raise Error.new("Unexpected arguments #{extra.join(" ")}") unless extra.empty?
    project = load_project(project_dir)
    Builder.new(project, project.editor_target(target, window_host: window_host)).scene(["asset"] + command, release)
  end

  private def self.test(arguments) : Int32
    project_dir = nil
    target = nil
    release = false
    files = parse(arguments, "garnet test [--target T] [--release] [SPEC ...]") do |options|
      options.on("--project DIR", "Project directory") { |value| project_dir = value }
      options.on("--target NAME", "Target") { |value| target = value }
      options.on("--release", "Optimised build") { release = true }
    end
    Builder.new(load_project(project_dir), target).test(files, release)
  end

  private def self.bundle(arguments, output) : Int32
    project_dir = nil
    target = nil
    executable = nil
    out_file = nil
    force = false
    profiling = false
    pak_override = nil.as(Bool?)
    parse(arguments, "garnet bundle [--target T] [--profiling] [--executable FILE] [-o OUT.app] [--pak | --no-pak] [--force]") do |options|
      options.on("--project DIR", "Project directory") { |value| project_dir = value }
      options.on("--target NAME", "Desktop target") { |value| target = value }
      options.on("--executable FILE", "Bundle this executable instead of building") { |value| executable = value }
      options.on("-o OUT.app", "--output OUT.app", "Bundle path") { |value| out_file = value }
      options.on("--pak", "Pack runtime assets into Resources/assets.pak") { pak_override = true }
      options.on("--no-pak", "Ship loose runtime asset directories (overrides assets.pak)") { pak_override = false }
      options.on("--force", "Replace an existing bundle") { force = true }
      options.on("--profiling", "Bundle a build that records a profile session (-Dgarnet_profile)") { profiling = true }
    end
    builder = Builder.new(load_project(project_dir), target)
    builder.profiling = profiling
    output.puts Bundler.new(builder).bundle(out_file, executable, force, pak: pak_override)
    0
  end

  private def self.pak(arguments, output) : Int32
    subcommand = arguments.shift?
    case subcommand
    when "pack"   then pak_pack(arguments, output)
    when "list"   then pak_list(arguments, output)
    when "verify" then pak_verify(arguments, output)
    when "unpack" then pak_unpack(arguments, output)
    else
      raise OptionParser::InvalidOption.new("garnet pak needs a subcommand: pack, list, verify or unpack")
    end
  end

  private def self.pak_pack(arguments, output) : Int32
    compression = Pak::Compression::LZ4
    manifest_path = nil.as(String?)
    include_sidecars = false
    json = false
    rest = parse(arguments, "garnet pak pack DIR OUTPUT [--compression lz4|none] [--manifest FILE] [--include-sidecars] [--json]") do |options|
      options.on("--compression MODE", "lz4 (default) or none") { |value| compression = Pak::Compression.parse_name(value) }
      options.on("--manifest FILE", "Embed FILE as manifest.json inside the archive") { |value| manifest_path = value }
      options.on("--include-sidecars", "Include .garnet.json sidecar files") { include_sidecars = true }
      options.on("--json", "Print archive summary as JSON") { json = true }
    end
    raise OptionParser::InvalidOption.new("garnet pak pack needs DIR and OUTPUT") unless rest.size == 2
    entries = Pak.pack(rest[0], rest[1], compression: compression, manifest_path: manifest_path, exclude_sidecars: !include_sidecars)
    if json
      output.puts({"output" => File.expand_path(rest[1]), "entries" => entries}.to_json)
    else
      stored = entries.sum(0_u64, &.stored_size)
      original = entries.sum(0_u64, &.original_size)
      output.puts "garnet: packed #{entries.size} files into #{rest[1]} (#{stored} bytes stored, #{original} bytes original)"
    end
    0
  end

  private def self.pak_list(arguments, output) : Int32
    json = false
    rest = parse(arguments, "garnet pak list ARCHIVE [--json]") do |options|
      options.on("--json", "Print entries as JSON") { json = true }
    end
    raise OptionParser::InvalidOption.new("garnet pak list needs ARCHIVE") unless rest.size == 1
    entries = Pak.list(rest[0])
    if json
      output.puts({"archive" => File.expand_path(rest[0]), "entries" => entries}.to_json)
    else
      entries.each do |entry|
        output.puts "#{entry.compression.label}\t#{entry.stored_size}\t#{entry.original_size}\t#{entry.path}"
      end
    end
    0
  end

  private def self.pak_verify(arguments, output) : Int32
    json = false
    rest = parse(arguments, "garnet pak verify ARCHIVE [--json]") do |options|
      options.on("--json", "Print verification result as JSON") { json = true }
    end
    raise OptionParser::InvalidOption.new("garnet pak verify needs ARCHIVE") unless rest.size == 1
    entries = Pak.verify(rest[0])
    if json
      output.puts({"archive" => File.expand_path(rest[0]), "verified" => true, "entries" => entries.size}.to_json)
    else
      output.puts "garnet: verified #{entries.size} entries in #{rest[0]}"
    end
    0
  end

  private def self.pak_unpack(arguments, output) : Int32
    verify = true
    json = false
    rest = parse(arguments, "garnet pak unpack ARCHIVE DIR [--no-verify] [--json]") do |options|
      options.on("--no-verify", "Skip SHA-256 verification while extracting") { verify = false }
      options.on("--json", "Print extraction summary as JSON") { json = true }
    end
    raise OptionParser::InvalidOption.new("garnet pak unpack needs ARCHIVE and DIR") unless rest.size == 2
    entries = Pak.unpack(rest[0], rest[1], verify: verify)
    if json
      output.puts({"archive" => File.expand_path(rest[0]), "destination" => File.expand_path(rest[1]), "entries" => entries.size}.to_json)
    else
      output.puts "garnet: unpacked #{entries.size} entries into #{rest[1]}"
    end
    0
  end

  private def self.validate(arguments, output) : Int32
    project_dir = nil
    json = false
    parse(arguments, "garnet validate [--project DIR] [--json]") do |options|
      options.on("--project DIR", "Project directory") { |value| project_dir = value }
      options.on("--json", "Print one JSON result with each problem's path") { json = true }
    end
    return validate_json(project_dir, output) if json
    project = load_project(project_dir)
    context = Context.open(project)
    project.targets.each_value do |target|
      graph = context.graph([project.root(target)], strict: true)
      output.puts "#{target.name}: #{graph.shards.size - 1} shards"
    end
    output.puts "#{File.join(project.dir, Project::FILENAME)} is valid (schema #{Project::SCHEMA_VERSION})"
    0
  end

  # `garnet validate --json`: `{valid, file, targets}` or `{valid: false, problems}`.
  private def self.validate_json(project_dir, output) : Int32
    dir = project_dir || ENV["GARNET_PROJECT"]? || Project.find(Dir.current)
    file = dir.try { |path| File.join(path, Project::FILENAME) }
    begin
      project = load_project(project_dir)
      context = Context.open(project, output: IO::Memory.new)
      targets = project.targets.values.to_h do |target|
        {target.name, JSON::Any.new((context.graph([project.root(target)], strict: true).shards.size - 1).to_i64)}
      end
      output.puts({"valid" => JSON::Any.new(true), "file" => JSON::Any.new(file), "schema" => JSON::Any.new(Project::SCHEMA_VERSION.to_i64),
                   "targets" => JSON::Any.new(targets)}.to_json)
      0
    rescue error : ProjectError
      output.puts({"valid" => false, "file" => file, "problems" => Report.manifest_problems(error, file || Project::FILENAME)}.to_json)
      1
    rescue error : Error
      output.puts({"valid" => false, "file" => file, "problems" => [Report::Problem.new("invalid_project", error.message || "Invalid project", file: file)]}.to_json)
      1
    end
  end

  # `garnet profile pull`: copies sessions off a device into the project.
  private def self.profile(arguments, output) : Int32
    unless arguments.shift? == "pull"
      raise OptionParser::InvalidOption.new("garnet profile needs a subcommand: pull")
    end
    project_dir = nil.as(String?)
    platform = nil.as(ProfilePull::Platform?)
    device = nil.as(String?)
    destination = nil.as(String?)
    latest = false
    json = false
    parse(arguments, "garnet profile pull [--project DIR] [--platform P] [--device ID] [--out DIR] [--latest] [--json]") do |options|
      options.on("--project DIR", "Project directory") { |value| project_dir = value }
      options.on("--platform NAME", "android, ios or ios-simulator (detected when omitted)") { |value| platform = ProfilePull::Platform.parse(value) }
      options.on("--device ID", "adb serial, device UDID or simulator UDID") { |value| device = value }
      options.on("--out DIR", "Destination (default .garnet/profiles)") { |value| destination = value }
      options.on("--latest", "Only the newest session") { latest = true }
      options.on("--json", "Print the pulled sessions as JSON") { json = true }
    end
    project = load_project(project_dir)
    chosen = platform
    puller = ProfilePull.new(project, chosen || ProfilePull.detect, device.as(String?), destination: destination.as(String?))
    pulled = puller.pull(latest: latest)
    if json
      output.puts({"platform" => puller.platform.label, "device" => puller.device, "sessions" => pulled}.to_json)
    else
      pulled.each { |session| output.puts "garnet: pulled #{session.source} → #{session.path} (#{session.bytes} bytes)" }
    end
    0
  end

  # Runs the shader compiler tool, which `ToolBuilder` builds on first use.
  private def self.shaders(arguments) : Int32
    unless arguments.first? == "build"
      raise OptionParser::InvalidOption.new("garnet shaders needs a subcommand: build [DIR ...] [--check]")
    end
    context = Context.open
    includes = shader_includes(arguments, context).flat_map { |dir| ["--include", dir] }
    ToolBuilder.new(context).run("garnet-shader-compiler", "garnet-shaders", arguments + includes)
  end

  # The `shaders` directories of the dependencies of the project or shard
  # owning each shader directory in *arguments*, so programs can import
  # engine modules such as `garnet.lighting` without listing paths.
  def self.shader_includes(arguments : Array(String), context : Context) : Array(String)
    dirs = [] of String
    skip = false
    arguments[1..].each do |argument|
      if skip
        skip = false
      elsif argument == "--include"
        skip = true
      elsif !argument.starts_with?("-")
        dirs << argument
      end
    end
    dirs << "shaders" if dirs.empty?
    dirs.flat_map do |dir|
      shader_dir = File.expand_path(dir)
      # The nearer of the enclosing project and shard owns the directory.
      project_dir = Project.find(shader_dir)
      owner = context.workspace.owner?(shader_dir)
      root = if project_dir && (owner.nil? || project_dir.size >= owner.dir.size)
               Project.load(project_dir).combined_root
             else
               owner
             end
      next [] of String unless root
      context.graph([root], development: true).shards.compact_map do |shard|
        candidate = File.join(shard.dir, "shaders")
        candidate if candidate != shader_dir && Dir.exists?(candidate)
      end
    end.uniq
  end

  private def self.scope_roots(scope : Scope, context : Context) : Array(ShardManifest)
    if scope.empty?
      dir = ENV["GARNET_PROJECT"]? || Project.find(Dir.current) || raise Error.new("Give a scope: --project, --shard or --for")
      scope.projects << dir
    end
    scope.roots(context)
  end

  private def self.env(arguments, output) : Int32
    scope = Scope.new
    build_natives = false
    plain = false
    parse(arguments, "garnet env [SCOPE] [--natives] [--plain]") do |options|
      scope.bind(options)
      options.on("--natives", "Also build stale native libraries") { build_natives = true }
      options.on("--plain", "Print the bare CRYSTAL_PATH value") { plain = true }
    end
    context = Context.open
    graph = context.graph(scope_roots(scope, context), scope.development)
    context.build_natives(graph) if build_natives
    path = context.crystal_path(graph)
    output.puts(plain ? path : "export CRYSTAL_PATH=#{Process.quote_posix(path)}")
    0
  end

  private def self.natives(arguments, output) : Int32
    scope = Scope.new
    force = false
    parse(arguments, "garnet natives [SCOPE] [--force]") do |options|
      scope.bind(options)
      options.on("--force", "Rebuild even when up to date") { force = true }
    end
    context = Context.open(output: output)
    graph = context.graph(scope_roots(scope, context), scope.development)
    ran = context.build_natives(graph, force)
    output.puts "#{ran.size} of #{NativeBuilder.plan(graph.shards).size} native builds ran"
    0
  end

  private def self.deps(arguments, output) : Int32
    action = arguments.shift? || "graph"
    case action
    when "graph"
      scope = Scope.new
      parse(arguments, "garnet deps graph [SCOPE]") { |options| scope.bind(options) }
      context = Context.open
      graph = context.graph(scope_roots(scope, context), scope.development)
      graph.shards.each do |shard|
        children = graph.edges[shard.name]? || [] of String
        output.puts "#{shard.name}#{shard.version.try { |version| " #{version}" }}#{children.empty? ? "" : " -> #{children.join(", ")}"}"
      end
      graph.missing.each { |missing| output.puts "MISSING #{missing}" }
      graph.missing.empty? ? 0 : 1
    when "check"
      deps_check(arguments, output)
    when "fetch"
      scope = Scope.new
      parse(arguments, "garnet deps fetch [SCOPE]") { |options| scope.bind(options) }
      context = Context.open
      graph = context.graph(scope_roots(scope, context), scope.development)
      output.puts "#{graph.shards.size} shards resolved, #{graph.missing.size} missing"
      graph.missing.empty? ? 0 : 1
    when "update"
      names = parse(arguments, "garnet deps update [NAME...]") { }
      updates = Context.open.update_fetched(names)
      updates.each { |update| output.puts "#{update.name}: #{update.summary}" }
      updates.any?(&.failed?) ? 1 : 0
    else
      raise Error.new("Unknown deps action #{action.inspect}; use graph, check, fetch or update")
    end
  end

  # Checks requires in every workspace shard (and each project given)
  # against declared dependencies.
  private def self.deps_check(arguments, output) : Int32
    projects = [] of String
    strict = false
    only = [] of String
    parse(arguments, "garnet deps check [--project DIR] [--shard NAME] [--strict]") do |options|
      options.on("--project DIR", "Also check a project's sources") { |value| projects << value }
      options.on("--shard NAME", "Check only this shard") { |value| only << value }
      options.on("--strict", "Fail on indirect (transitive-only) uses too") { strict = true }
    end
    context = Context.open(output: output)
    checker = Requires::Checker.new(context.workspace, CrystalPath.stdlib_dirs(context.base_path))
    findings = [] of Requires::Finding
    missing = [] of String
    shards = only.empty? ? context.workspace.top_level : only.map { |name| context.shard(name) }
    shards.each do |shard|
      runtime = DependencyGraph.new(context.workspace, [shard], development: false, fetch: ->(requirement : Requirement) { context.fetch(requirement) })
      development = DependencyGraph.new(context.workspace, [shard], development: true, fetch: ->(requirement : Requirement) { context.fetch(requirement) })
      development.missing.each { |entry| missing << "#{shard.name}: missing dependency #{entry}" }
      direct = shard.dependencies.map(&.name)
      sources = Host.glob(File.join(shard.dir, "src", "**", "*.cr")).sort
      findings.concat(checker.check(shard.name, shard.name, uses(sources), direct, runtime))
      extra = %w[spec examples tools samples].flat_map { |sub| Host.glob(File.join(shard.dir, sub, "**", "*.cr")) }
      extra.reject! { |file| Path[file].parts.includes?("lib") || nested_project?(file, shard.dir) }
      # Follow relative requires, so example code a spec loads from a nested project counts too.
      _, extra_uses = Requires.closure(extra.sort)
      findings.concat(checker.check("#{shard.name} (spec/examples)", shard.name, extra_uses, direct + shard.development_dependencies.map(&.name), development))
    end
    projects.each do |dir|
      project = Project.load(dir)
      # Targets often differ only in flag-guarded requires the scanner cannot
      # evaluate, so check the sources of every target against their union.
      root = project.combined_root
      graph = DependencyGraph.new(context.workspace, [root], development: true, fetch: ->(requirement : Requirement) { context.fetch(requirement) })
      graph.missing.each { |entry| missing << "#{project.name}: missing dependency #{entry}" }
      entries = project.targets.values.map { |target| project.path(target.entry || project.entry) }.uniq
      entries += project.specs.flat_map { |pattern| spec_files(project, pattern) }
      _, found = Requires.closure(entries)
      findings.concat(checker.check(project.name, root.name, found, root.dependencies.map(&.name) + root.development_dependencies.map(&.name), graph))
    end
    root = context.workspace.root + File::SEPARATOR
    report = findings.uniq { |finding| {finding.kind, finding.scope, finding.use.name, finding.provider} }
    errors = report.count { |finding| finding.kind != :indirect || strict } + missing.size
    missing.uniq.each { |line| output.puts "MISSING  #{line}" }
    report.each do |finding|
      label = finding.kind == :indirect && !strict ? "indirect" : "ERROR   "
      output.puts "#{label} #{finding.to_s.gsub(root, "")}"
    end
    output.puts "#{shards.size} shards and #{projects.size} projects checked: #{errors} problems"
    errors == 0 ? 0 : 1
  end

  private def self.l10n(arguments : Array(String), output : IO) : Int32
    sub = arguments.shift?
    unless sub == "extract"
      raise Error.new("Usage: garnet l10n extract [--project DIR] [--format json|po] [-o FILE]")
    end
    project_dir = nil.as(String?)
    format = "json"
    out_path = nil.as(String?)
    locale = "en"
    parse(arguments, "Usage: garnet l10n extract [--project DIR] [--format json|po] [--locale TAG] [-o FILE]") do |options|
      options.on("--project DIR", "Project directory") { |dir| project_dir = dir }
      options.on("--format FMT", "Output format: json or po") { |fmt| format = fmt }
      options.on("--locale TAG", "Locale header for .po output") { |tag| locale = tag }
      options.on("-o FILE", "--output FILE", "Write output to FILE instead of stdout") { |file| out_path = file }
    end
    project = load_project(project_dir)
    entries = L10nExtractor.extract(project)
    rendered = case format
               when "json" then L10nExtractor.format_json(entries)
               when "po"   then L10nExtractor.format_po(entries, locale)
               else             raise Error.new("Unsupported l10n format #{format.inspect} (expected json or po)")
               end
    if path = out_path
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, rendered)
    else
      output.puts rendered
    end
    0
  end

  private def self.bake(arguments : Array(String), output : IO) : Int32
    sub = arguments.shift?
    unless sub == "lightmap"
      raise Error.new("Usage: garnet bake lightmap INPUT.json [-o FILE] [--probes FILE] [--width N] [--height N] [--samples N] [--bounces N] [--json]")
    end
    out_path = nil.as(String?)
    probes_path = nil.as(String?)
    width = 32
    height = 32
    samples = 16
    bounces = 1
    dilation = 2
    json_out = false
    rest = parse(arguments, "Usage: garnet bake lightmap INPUT.json [options]") do |options|
      options.on("-o FILE", "--output FILE", "Output lightmap JSON file") { |file| out_path = file }
      options.on("--probes FILE", "Also bake and write a garnet-probe-volume-v1 JSON file") { |file| probes_path = file }
      options.on("--width N", "Lightmap width in texels (default 32)") { |val| width = val.to_i }
      options.on("--height N", "Lightmap height in texels (default 32)") { |val| height = val.to_i }
      options.on("--samples N", "Indirect hemisphere samples per texel (default 16)") { |val| samples = val.to_i }
      options.on("--bounces N", "Indirect diffuse bounce count (default 1)") { |val| bounces = val.to_i }
      options.on("--dilation N", "Gutter dilation passes (default 2)") { |val| dilation = val.to_i }
      options.on("--json", "Print structured JSON summary") { json_out = true }
    end
    input_path = rest.shift? || raise Error.new("garnet bake lightmap requires an INPUT.json file")
    selected_out = out_path
    target_path = selected_out || "#{input_path.sub(/\.json\z/, "")}.lightmap.json"
    scene = LightmapBakerCLI.load_scene(input_path)
    opts = LightmapBakerCLI::BakeOptions.new(width: width, height: height, samples: samples,
      bounces: bounces, dilation: dilation)
    summary = LightmapBakerCLI.bake(scene, opts, target_path, probes_path)
    if json_out
      output.puts(JSON.build do |json|
        json.object do
          json.field "schema", LightmapBakerCLI::LIGHTMAP_SCHEMA
          json.field "output", summary.output_path
          json.field "probes", summary.probes_path
          json.field "width", summary.width
          json.field "height", summary.height
          json.field "lit_texels", summary.lit_texels
          json.field "probe_count", summary.probe_count
          json.field "mean_luminance", summary.mean_luminance
        end
      end)
    else
      output.puts "Baked #{summary.width}x#{summary.height} lightmap (#{summary.lit_texels} lit texels) -> #{summary.output_path}"
      output.puts "Baked #{summary.probe_count} SH9 probes -> #{summary.probes_path}" if summary.probes_path
    end
    0
  end

  private def self.uses(files : Array(String)) : Array(Requires::Use)
    files.flat_map do |file|
      Requires.scan(File.read(file)).reject { |(name, _)| Requires.relative?(name) }.map { |(name, line)| Requires::Use.new(name, file, line) }
    end
  end

  # Whether *file* belongs to a project nested in a shard (checked with --project instead).
  private def self.nested_project?(file : String, shard_dir : String) : Bool
    (dir = Project.find(file)) ? dir != File.expand_path(shard_dir) && Host.inside?(dir, shard_dir) : false
  end

  private def self.spec_files(project : Project, pattern : String) : Array(String)
    path = project.path(pattern)
    if pattern.includes?('*')
      Host.glob(path).sort
    elsif Dir.exists?(path)
      Host.glob(File.join(path, "**", "*_spec.cr")).sort
    else
      [path]
    end
  end
end
