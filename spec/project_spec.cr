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
    project.path(project.entry).should eq "/game/src/main.cr"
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

  it "rejects an unknown target name" do
    expect_raises(Garnet::CLI::Error, /no target "web"/) { parse(VALID).target("web") }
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
      "targets.desktop.backend: expected one of gl, vulkan, metal",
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
      runner.should end_with(".garnet/generated/runner.cr")
      File.read(runner).should contain(%(require "garnet-engine/desktop"))
      File.read(runner).should contain("src/handlers.cr")
      File.read(runner).should contain("Garnet::App.run")

      ed_runner = builder.synthesize_editor_runner
      ed_runner.should end_with(".garnet/generated/editor_runner.cr")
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
end
