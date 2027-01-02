require "./spec_helper"

private VALID = <<-JSON
  {
    "schema": 1,
    "name": "Star Pilot",
    "app_id": "org.example.starpilot",
    "version": "1.2.3",
    "entry": "src/main.cr",
    "dependencies": ["garnet-ecs"],
    "assets": {"roots": ["assets"], "manifest": "assets.source.json"},
    "resources": [{"from": "README.md"}, {"from": "fonts/a.ttf", "to": "Fonts/a.ttf"}],
    "scenes": {"paths": ["scenes/intro.json"], "start": "scenes/intro.json"},
    "icon": "icon.icns",
    "targets": {
      "desktop": {"backend": "gl"},
      "metal": {"backend": "metal", "dependencies": ["garnet-renderer-metal"], "flags": ["-Dstar_metal"]},
      "phone": {"platform": "ios", "info_plist": "Info.plist", "host": "host.m", "frameworks": ["GameController"]}
    },
    "default_target": "desktop"
  }
  JSON

private def parse(source : String) : Garnet::CLI::Project
  Garnet::CLI::Project.parse(source, "/game", check_files: false)
end

private def problems(source : String) : Array(String)
  parse(source)
  [] of String
rescue error : Garnet::CLI::ProjectError
  error.problems
end

describe Garnet::CLI::Project do
  it "reads every field and fills defaults" do
    project = parse(VALID)
    project.name.should eq "Star Pilot"
    project.executable.should eq "StarPilot"
    project.build.should eq "1"
    project.path(project.entry).should eq File.expand_path("src/main.cr", "/game")
    project.asset_roots.should eq ["assets"]
    project.asset_manifest.should eq "assets.source.json"
    project.assets_embedded.should be_false
    project.resources.should eq [{"README.md", "README.md"}, {"fonts/a.ttf", "Fonts/a.ttf"}]
    project.start_scene.should eq "scenes/intro.json"
    project.target.name.should eq "desktop"
    metal = project.target("metal")
    metal.backend_flag.should eq "-Dgarnet_backend_metal"
    metal.flags.should eq ["-Dstar_metal"]
    phone = project.target("phone")
    phone.ios?.should be_true
    phone.backend.should eq "metal"
    phone.deployment_target.should eq "18.0"
  end

  it "roots a graph on the project's and the target's shards" do
    project = parse(VALID)
    project.root(project.target("metal")).dependencies.map(&.name).should eq ["garnet-ecs", "garnet-renderer-metal"]
    project.root(project.target).name.should eq "project:Star Pilot"
    project.combined_root.dependencies.map(&.name).should eq ["garnet-ecs", "garnet-renderer-metal"]
  end

  it "wires the d3d12 desktop backend and its shard repository" do
    d3d12 = parse(VALID.sub(
      %("dependencies": ["garnet-ecs"],),
      %("dependencies": ["garnet-engine"],),
    ).sub(
      %("desktop": {"backend": "gl"},),
      %("desktop": {"backend": "gl"}, "desktop-d3d12": {"platform": "desktop", "backend": "d3d12"},),
    ))
    target = d3d12.target("desktop-d3d12")
    target.backend.should eq "d3d12"
    target.backend_flag.should eq "-Dgarnet_backend_d3d12"
    d3d12.root(target).dependencies.map(&.name).should contain("garnet-platform-glfw-d3d12")
    Garnet::CLI::Requirement.engine_repository("d3d12").should eq("garnet-engine/d3d12.cr")
  end

  it "reads web targets and checks their backend and preloads" do
    web = %({"platform": "web", "entry": "web.cr", "title": "Star Pilot Web", "preload": ["assets@/assets"], "shell": "shell.html"})
    project = parse(VALID.sub(%("desktop": {"backend": "gl"},), %("desktop": {"backend": "gl"}, "browser": #{web},)))
    target = project.target("browser")
    target.web?.should be_true
    target.backend.should eq "gl"
    target.preload.should eq ["assets@/assets"]
    target.title.should eq "Star Pilot Web"
    target.shell.should eq "shell.html"
    bad = %({"platform": "web", "backend": "metal", "preload": ["assets"]})
    problems(VALID.sub(%("desktop": {"backend": "gl"},), %("desktop": {"backend": "gl"}, "browser": #{bad},))).should eq [
      "targets.browser.backend: web targets use gl (WebGL2)",
      "targets.browser.preload: \"assets\" should be SOURCE@DESTINATION",
    ]
  end

  it "compiles the profile session recorder into profiling builds" do
    dir = File.tempname("garnet-profile-project")
    Dir.mkdir_p(dir)
    File.write(File.join(dir, "main.cr"), "")
    File.write(File.join(dir, Garnet::CLI::Project::FILENAME), <<-JSON)
      {"schema": 1, "name": "Kite", "app_id": "org.example.kite", "entry": "main.cr",
       "targets": {"desktop": {"backend": "gl", "flags": ["-Dkite"]}, "browser": {"platform": "web"}}}
      JSON
    project = Garnet::CLI::Project.load(dir)
    builder = Garnet::CLI::Builder.new(project, "desktop")
    builder.variant(false).should eq "debug"
    builder.variant(true).should eq "release"
    builder.compile_arguments("main.cr", "out", true).should_not contain "-Dgarnet_profile"

    builder.profiling = true
    builder.variant(true).should eq "profile"
    builder.build_flags.should eq ["-Dpreview_mt", "-Dexecution_context", "-Dkite", "-Dgarnet_profile"]
    arguments = builder.compile_arguments("main.cr", "out", true)
    arguments.should contain "--release"
    arguments.should contain "-Dpreview_mt"
    arguments.should contain "-Dexecution_context"
    arguments.should contain "-Dgarnet_profile"
    builder.default_output(true).should contain(File.join("build", "desktop-profile"))
    builder.timings_path(true).should contain(File.join("build", "desktop-profile", "timings.json"))
    builder.profile_session_path(Time.local(2026, 12, 4, 9, 30, 5)).should end_with(File.join("profiles", "desktop-20261204-093005.gprof"))

    web = Garnet::CLI::Builder.new(project, "browser")
    web.profiling = true
    web.build_flags.should_not contain "-Dpreview_mt"
    web.build_flags.should_not contain "-Dexecution_context"
    web.web_arguments(true, "/out").each_cons_pair.any? { |flag, value| flag == "--crystal-flag" && value == "-Dgarnet_profile" }.should be_true
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  it "accepts --session only with --profiling" do
    errors = IO::Memory.new
    Garnet::CLI.run(["run", "--session", "x.gprof"], IO::Memory.new, errors).should eq 2
    errors.to_s.should contain "--session needs --profiling"
  end

  it "reads opted-in permissions with their usage descriptions" do
    parse(VALID).permissions.should be_empty
    parse(VALID).microphone_usage.should be_nil
    voice = parse(VALID.sub(%("default_target": "desktop"), %("default_target": "desktop", "permissions": {"microphone": "Voice chat"})))
    voice.microphone_usage.should eq "Voice chat"
    problems(VALID.sub(%("default_target": "desktop"), %("default_target": "desktop", "permissions": ["microphone"]))).should eq [
      "permissions: expected an object mapping microphone to a usage description",
    ]
    problems(VALID.sub(%("default_target": "desktop"), %("default_target": "desktop", "permissions": {"camera": "x", "microphone": " "}))).should eq [
      "permissions.camera: unknown permission; known: microphone",
      "permissions.microphone: expected the usage description shown when the system asks the player",
    ]
  end

  it "passes a web target's settings to the web package's build" do
    dir = File.tempname("garnet-web-project")
    Dir.mkdir_p(File.join(dir, "assets"))
    File.write(File.join(dir, "web.cr"), "")
    File.write(File.join(dir, Garnet::CLI::Project::FILENAME), <<-JSON)
      {"schema": 1, "name": "Kite", "app_id": "org.example.kite", "entry": "web.cr",
       "targets": {"browser": {"platform": "web", "preload": ["assets@/assets"], "flags": ["-Dkite_web"]}}}
      JSON
    builder = Garnet::CLI::Builder.new(Garnet::CLI::Project.load(dir), "browser")
    builder.web_arguments(false, "/out").should eq [
      "--debug", "--title", "Kite", "--preload", "#{File.join(dir, "assets")}@/assets",
      "--crystal-flag", "-Dkite_web", "--crystal-flag", "-Dgarnet_backend_gl", File.join(dir, "web.cr"), "/out",
    ]
    builder.web_arguments(true, "/out").first.should eq "--title"
    # Without audio or physics dependencies only the shard path is passed.
    environment = builder.web_environment
    environment.keys.should eq ["GARNET_WEB_CRYSTAL_PATH"]
    environment["GARNET_WEB_CRYSTAL_PATH"].should eq(builder.context.crystal_path(builder.graph))
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  it "passes the transitive Kino device bridge to web builds" do
    with_tree({
      "cli/shard.yml"            => shard_yml("garnet-cli"),
      "audio/shard.yml"          => shard_yml("garnet-audio", {"kino-device" => "path: ../device"}),
      "device/shard.yml"         => shard_yml("kino-device"),
      "game/garnet.project.json" => %({"schema":1,"name":"Kite","app_id":"org.example.kite","entry":"web.cr","dependencies":["garnet-audio"],"targets":{"browser":{"platform":"web"}}}),
      "game/web.cr"              => "",
    }) do |root|
      context = Garnet::CLI::Context.new(Garnet::CLI::Workspace.new(root))
      project = Garnet::CLI::Project.load(File.join(root, "game"))
      builder = Garnet::CLI::Builder.new(project, "browser", context)
      builder.web_environment["GARNET_WEB_AUDIO_DIR"].should eq(File.join(root, "device"))
    end
  end

  it "rejects an unknown target name" do
    expect_raises(Garnet::CLI::Error, /no target "web"/) { parse(VALID).target("web") }
  end

  it "selects Metal for the editor on macOS unless a target is named explicitly" do
    with_metal = parse(VALID)
    with_metal.editor_target("desktop").name.should eq "desktop"
    with_metal.editor_target("desktop").backend.should eq "gl"

    gl_only = parse(<<-JSON)
      {
        "schema": 1, "name": "GLOnly", "app_id": "org.example.glonly", "entry": "src/main.cr",
        "targets": {"desktop": {"backend": "gl"}},
        "default_target": "desktop"
      }
      JSON
    web_only = parse(<<-JSON)
      {
        "schema": 1, "name": "WebOnly", "app_id": "org.example.webonly", "entry": "src/main.cr",
        "targets": {"browser": {"platform": "web"}},
        "default_target": "browser"
      }
      JSON

    {% if flag?(:darwin) %}
      with_metal.editor_target.name.should eq "metal"
      with_metal.editor_target.backend.should eq "metal"
      with_metal.editor_root(with_metal.editor_target).dependencies.map(&.name).should contain "garnet-renderer-metal"

      derived = gl_only.editor_target
      derived.name.should eq "desktop-metal"
      derived.backend.should eq "metal"
      derived.backend_flag.should eq "-Dgarnet_backend_metal"
      gl_only.editor_root(derived).dependencies.map(&.name).should contain "garnet-renderer-metal"
    {% else %}
      with_metal.editor_target.name.should eq "desktop"
      with_metal.editor_target.backend.should eq "gl"
      gl_only.editor_target.name.should eq "desktop"
      gl_only.editor_target.backend.should eq "gl"
    {% end %}

    web_only.editor_target.name.should eq "browser"
    web_only.editor_target.backend.should eq "gl"

    sdl = with_metal.editor_target(window_host: "sdl3")
    sdl.window_host.should eq "sdl3"
    sdl.host_flag.should eq "-Dgarnet_host_sdl3"
    sdl.host_shard.should eq "garnet-platform-sdl3"
    with_metal.editor_root(sdl).dependencies.map(&.name).should contain "garnet-platform-sdl3"
    Garnet::CLI::Requirement.engine_repository("sdl3").should eq "garnet-engine/sdl3.cr"
    Garnet::CLI::Requirement.engine_repository("garnet-platform-wayland").should eq "garnet-engine/platform-wayland"

    expect_raises(Garnet::CLI::Error, /unknown window host/) { with_metal.editor_target(window_host: "x11") }

    custom_host = parse(VALID.sub(%("desktop": {"backend": "gl"},), %("desktop": {"backend": "gl", "window_host": "sdl3"},)))
    custom_host.target("desktop").window_host.should eq "sdl3"
    problems(VALID.sub(%("desktop": {"backend": "gl"},), %("desktop": {"backend": "gl", "window_host": "x11"},))).should eq [
      "targets.desktop.window_host: expected one of auto, appkit, win32, wayland, sdl3, glfw",
    ]
  end

  it "requires a supported schema version" do
    problems(VALID.sub(%("schema": 1), %("schema": 2))).should eq ["schema: version 2 is not supported; this tool reads version 1"]
    problems(VALID.sub(%("schema": 1,), "")).should eq ["schema: required; use 1"]
  end

  it "reports every problem at once" do
    broken = VALID
      .sub(%("org.example.starpilot"), %("starpilot"))
      .sub(%("1.2.3"), %("one"))
      .sub(%("backend": "gl"), %("backend": "directx"))
      .sub(%("default_target": "desktop"), %("default_target": "web", "colour": 1))
      .sub(%("to": "Fonts/a.ttf"), %("to": "../escape.ttf"))
    problems(broken).should eq [
      "colour: unknown field",
      "app_id: expected a reverse-DNS identifier such as org.example.game",
      "version: expected MAJOR.MINOR.PATCH",
      "resources[1].to: must stay inside the bundle's resources",
      "targets.desktop.backend: expected one of gl, vulkan, metal, d3d12",
      "default_target: \"web\" is not one of the targets",
    ]
  end

  it "requires iOS targets to name a plist and host, and to use Metal" do
    problems(VALID.sub(%("platform": "ios", "info_plist": "Info.plist", "host": "host.m"), %("platform": "ios", "backend": "gl"))).should eq [
      "targets.phone.backend: iOS targets use metal",
      "targets.phone.info_plist: required for iOS",
      "targets.phone.host: required for iOS",
    ]
  end

  it "reads Android targets with their defaults and fields" do
    android = parse(VALID.sub(%("desktop": {"backend": "gl"},), %("desktop": {"backend": "gl"}, "droid": {"platform": "android", "dependencies": ["garnet-engine"]}, "tv": {"platform": "android", "deployment_target": "31", "target_sdk": 34, "orientation": "sensorLandscape", "manifest": "AndroidManifest.xml"},)))
    droid = android.target("droid")
    droid.android?.should be_true
    droid.backend.should eq "gl"
    droid.min_sdk.should eq 29
    droid.target_sdk.should eq 35
    droid.orientation.should eq "unspecified"
    droid.manifest.should be_nil
    tv = android.target("tv")
    {tv.min_sdk, tv.target_sdk, tv.orientation, tv.manifest}.should eq({31, 34, "sensorLandscape", "AndroidManifest.xml"})
    android.root(droid).dependencies.map(&.name).should eq ["garnet-ecs", "garnet-engine", "garnet-renderer-gl"]
  end

  it "checks Android targets' backend, API levels and orientation" do
    problems(VALID.sub(%("desktop": {"backend": "gl"},), %("desktop": {"backend": "gl"}, "droid": {"platform": "android", "backend": "vulkan", "deployment_target": "21", "target_sdk": 20, "orientation": "sideways"},))).should eq [
      "targets.droid.backend: Android targets use gl (GLES 3)",
      "targets.droid.target_sdk: expected an API level of at least 29",
      "targets.droid.orientation: expected one of unspecified, landscape, portrait, sensorLandscape, sensorPortrait, fullSensor, userLandscape, userPortrait",
      "targets.droid.deployment_target: Android needs an API level of at least 29",
    ]
    problems(VALID.sub(%("desktop": {"backend": "gl"},), %("desktop": {"backend": "gl"}, "droid": {"platform": "android", "deployment_target": "34", "target_sdk": 33},))).should eq [
      "targets.droid.deployment_target: API level 34 is above target_sdk 33",
    ]
  end

  it "requires targets and the core fields" do
    problems(%({"schema": 1, "targets": {}})).should eq [
      "name: required", "app_id: required", "entry: required", "targets: required; name at least one target",
    ]
  end

  it "checks referenced files when loading from disk" do
    with_tree({"garnet.project.json" => VALID.sub(%("icon": "icon.icns",), "").sub(%(, "manifest": "assets.source.json"), ""), "src/main.cr" => "", "README.md" => "",
               "fonts/a.ttf" => "", "Info.plist" => "", "host.m" => ""}) do |root|
      error = expect_raises(Garnet::CLI::ProjectError) { Garnet::CLI::Project.load(root) }
      error.problems.should eq ["assets.roots: assets does not exist"]
      Dir.mkdir(File.join(root, "assets"))
      Garnet::CLI::Project.load(root).dir.should eq root
      Garnet::CLI::Project.find(File.join(root, "src")).should eq root
    end
  end

  it "reads editor profiles and the default profile" do
    project = parse(VALID.sub(%("icon": "icon.icns",), <<-JSON))
      "icon": "icon.icns",
      "editor": {
        "profiles": {
          "level": {"label": "Level design", "modes": ["scenes", "assets"], "plugins": ["waypoints"]},
          "code": {"modes": ["code"]},
          "everything": {}
        },
        "profile": "level"
      },
      JSON
    project.editor_profiles.map(&.name).should eq %w[level code everything]
    level = project.editor_profile?("level").should_not be_nil
    level.label.should eq "Level design"
    level.display_name.should eq "Level design"
    level.modes.should eq %w[scenes assets]
    level.plugins.should eq %w[waypoints]
    level.mode?("code").should be_false
    level.plugin?("waypoints").should be_true
    code = project.editor_profile?("code").should_not be_nil
    code.label.should be_nil
    code.display_name.should eq "code"
    code.plugins.should be_empty
    code.plugin?("anything").should be_true
    everything = project.editor_profile?("everything").should_not be_nil
    everything.mode?("data").should be_true
    project.editor_profile?("missing").should be_nil
    project.default_editor_profile.should eq "level"
  end

  it "has no editor profiles by default" do
    project = parse(VALID)
    project.editor_profiles.should be_empty
    project.default_editor_profile.should be_nil
    project.select_editor_profile.should be_nil
  end

  it "selects the requested editor profile, else the default" do
    project = parse(VALID.sub(%("icon": "icon.icns",), %("icon": "icon.icns", "editor": {"profiles": {"level": {}, "code": {}}, "profile": "code"},)))
    project.select_editor_profile.try(&.name).should eq "code"
    project.select_editor_profile("level").try(&.name).should eq "level"
    expect_raises(Garnet::CLI::Error, %(no editor profile "art"; profiles are level, code)) do
      project.select_editor_profile("art")
    end
    expect_raises(Garnet::CLI::Error, /defines no editor profiles/) { parse(VALID).select_editor_profile("art") }
  end

  it "validates editor profiles" do
    broken = VALID.sub(%("icon": "icon.icns",), <<-JSON)
      "icon": "icon.icns",
      "editor": {
        "profiles": {
          "Level Design": {"modes": ["scenes"]},
          "code": {"modes": "code", "plugins": ["a", "a", ""], "label": " ", "colour": 1},
          "art": []
        },
        "profile": "music"
      },
      JSON
    problems(broken).should eq [
      "editor.profiles.Level Design: names use lower-case letters, digits, '-' and '_'",
      "editor.profiles.code.colour: unknown field",
      "editor.profiles.code.label: must not be blank",
      "editor.profiles.code.modes: expected an array of strings",
      "editor.profiles.code.plugins: ids must not be blank",
      "editor.profiles.code.plugins: \"a\" is listed twice",
      "editor.profiles.art: expected an object with \"modes\" and \"plugins\"",
      "editor.profile: \"music\" is not one of the profiles (Level Design, code)",
    ]
    problems(VALID.sub(%("icon": "icon.icns",), %("icon": "icon.icns", "editor": {"profiles": [], "profile": "x"},))).should eq [
      "editor.profiles: expected an object mapping profile names to {\"label\", \"modes\", \"plugins\"}",
      "editor.profile: \"x\" needs editor.profiles to define it",
    ]
  end

  it "rejects an unknown garnet edit --profile before building" do
    with_tree({
      "garnet.project.json" => {
        "schema" => 1, "name" => "Profiles", "app_id" => "org.example.profiles", "scenes" => {"start" => "main"},
        "editor" => {"profiles" => {"level" => {"modes" => ["scenes"]}, "code" => {"modes" => ["code"]}}},
        "targets" => {"desktop" => {} of String => String},
      }.to_json,
    }) do |root|
      errors = IO::Memory.new
      Garnet::CLI.run(["edit", "--project", root, "--profile", "art"], IO::Memory.new, errors).should eq 1
      errors.to_s.should contain(%(no editor profile "art"; profiles are level, code))
    end
  end

  it "reports malformed JSON" do
    expect_raises(Garnet::CLI::ProjectError, /not valid JSON/) { parse("{") }
  end

  it "allows omitting entry for scene/handler projects and synthesizes default and editor runners" do
    with_tree({
      "garnet.project.json" => {
        "schema"   => 1,
        "name"     => "ZeroCode",
        "app_id"   => "org.example.zerocode",
        "handlers" => "src/handlers.cr",
        "scenes"   => {"start" => "scenes/main.scene.json"},
        "editor"   => {"dependencies" => ["garnet-audio"], "flags" => ["-Dpreview_mt"], "plugins" => ["editor/waypoints.cr"]},
        "targets"  => {"desktop" => {"platform" => "desktop", "backend" => "gl"}},
      }.to_json,
      "src/handlers.cr"     => "",
      "editor/waypoints.cr" => "",
    }) do |root|
      project = Garnet::CLI::Project.load(root)
      project.custom_entry?.should be_nil
      project.handlers.should eq(["src/handlers.cr"])
      project.editor_dependencies.should eq(["garnet-audio"])
      project.editor_flags.should eq(["-Dpreview_mt"])
      project.editor_plugins.should eq(["editor/waypoints.cr"])

      builder = Garnet::CLI::Builder.new(project)
      runner = builder.entry
      runner.should end_with(File.join(".garnet", "generated", "runner.cr"))
      File.read(runner).should contain(%(require "garnet-engine/desktop"))
      File.read(runner).should contain("src/handlers.cr")
      File.read(runner).should contain("Garnet::App.run")

      ed_runner = builder.synthesize_editor_runner
      ed_runner.should end_with(File.join(".garnet", "generated", "editor_runner.cr"))
      File.read(ed_runner).should contain(%(require "garnet-scene-data/editor/host"))
      File.read(ed_runner).should contain("Garnet::Editor::Host.run")
      # Editor plugin bundles and project editor plugins are compiled into the editor only.
      File.read(ed_runner).should contain(%(require "garnet-audio"))
      File.read(ed_runner).should contain(%(require "../../editor/waypoints.cr"))
      File.read(ed_runner).should contain(%(require "../../src/handlers.cr"))
      File.read(runner).should contain(%(require "../../src/handlers.cr"))
      File.read(runner).should_not contain("waypoints")
    end
  end

  it "validates editor plugins" do
    with_tree({
      "garnet.project.json" => {
        "schema" => 1, "name" => "Plugins", "app_id" => "org.example.plugins", "scenes" => {"start" => "main"},
        "editor" => {"plugins" => ["editor/missing.cr"]},
      }.to_json,
    }) do |root|
      error = expect_raises(Garnet::CLI::Error) { Garnet::CLI::Project.load(root) }
      error.message.to_s.should contain("editor.plugins")
    end
    with_tree({
      "garnet.project.json" => {
        "schema" => 1, "name" => "Plugins", "app_id" => "org.example.plugins", "scenes" => {"start" => "main"},
        "editor" => {"entry" => "editor.cr", "plugins" => ["tools.cr"]},
      }.to_json,
      "editor.cr" => "",
      "tools.cr"  => "",
    }) do |root|
      error = expect_raises(Garnet::CLI::Error) { Garnet::CLI::Project.load(root) }
      error.message.to_s.should contain("a custom editor.entry must require its own plugins")
    end
  end

  it "parses components paths and auto-discovers src/components" do
    project = parse(VALID.sub(%("icon": "icon.icns",), %("icon": "icon.icns", "components": ["src/game/components", "src/extra.cr"],)))
    project.components.should eq ["src/game/components", "src/extra.cr"]
    project.component_roots.should eq [
      File.expand_path("src/game/components", project.dir),
      File.expand_path("src/extra.cr", project.dir),
    ]

    with_tree({
      "garnet.project.json" => {
        "schema" => 1, "name" => "CompTest", "app_id" => "org.example.comptest",
        "scenes" => {"start" => "main"},
        "targets" => {"desktop" => {"backend" => "gl"}},
      }.to_json,
      "src/components/health.cr" => "",
    }) do |root|
      loaded = Garnet::CLI::Project.load(root)
      loaded.components.should be_empty
      loaded.component_roots.should eq [File.join(root, "src/components")]
    end
  end

  it "parses plugins paths and auto-discovers src/plugins" do
    project = parse(VALID.sub(%("icon": "icon.icns",), %("icon": "icon.icns", "plugins": ["src/gameplay/plugins", "src/extra_plugin.cr"],)))
    project.plugins.should eq ["src/gameplay/plugins", "src/extra_plugin.cr"]
    project.plugin_roots.should eq [
      File.expand_path("src/gameplay/plugins", project.dir),
      File.expand_path("src/extra_plugin.cr", project.dir),
    ]

    with_tree({
      "garnet.project.json" => {
        "schema" => 1, "name" => "PlugTest", "app_id" => "org.example.plugtest",
        "scenes" => {"start" => "main"},
        "targets" => {"desktop" => {"backend" => "gl"}},
      }.to_json,
      "src/plugins/spin.cr" => "",
    }) do |root|
      loaded = Garnet::CLI::Project.load(root)
      loaded.plugins.should be_empty
      loaded.plugin_roots.should eq [File.join(root, "src/plugins")]
    end
  end
end
