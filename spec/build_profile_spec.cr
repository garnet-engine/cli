require "./spec_helper"

private alias CLI = Garnet::CLI

# A Garnet checkout (just `cli/shard.yml`) holding project `game/`: a
# one-file program, a scene asset `level` and a dev asset.
private def with_game(entry = %(puts "hello from \#{ARGV.join(' ')}"), &)
  project = {
    "schema" => 1, "name" => "Kite", "app_id" => "org.example.kite", "executable" => "kite", "entry" => "main.cr",
    "assets" => {"roots" => ["assets"]},
    "targets" => {
      "desktop" => {"platform" => "desktop", "backend" => "gl", "flags" => ["-Dkite"]},
      "phone"   => {"platform" => "ios", "backend" => "metal", "info_plist" => "Info.plist", "host" => "host.m"},
      "android" => {"platform" => "android", "backend" => "gl"},
      "browser" => {"platform" => "web", "preload" => ["assets@/assets"]},
    },
    "default_target" => "desktop",
  }
  with_tree({
    "cli/shard.yml"                      => shard_yml("garnet-cli"),
    "game/garnet.project.json"           => project.to_json,
    "game/main.cr"                       => entry,
    "game/Info.plist"                    => "<plist/>",
    "game/host.m"                        => "",
    "game/assets/level.json"             => %({"version": 1}),
    "game/assets/level.json.garnet.json" => %({"guid": "0b6f8f5e-1c1c-4d2a-9a4e-3f1d8c2b7a10", "kind": "scene", "id": "level"}),
    "game/assets/dev/notes.txt"          => "x" * 40,
    "game/assets/textures/hero.png"      => "p" * 100,
    "game/assets/textures/hero.psd"      => "s" * 1000,
  }) do |root|
    yield CLI::Project.load(File.join(root, "game")), root
  end
end

# The value, failing the example when it is nil.
private def present(value : T?) : T forall T
  value.nil? ? fail("expected a value") : value
end

private def write_profile(project : CLI::Project, id : String, document) : Nil
  path = CLI::BuildProfile.path(project, id)
  Dir.mkdir_p(File.dirname(path))
  File.write(path, document.to_json)
end

private def codes(problems) : Array(String)
  problems.map { |problem| "#{problem.code} #{problem.path}" }
end

# Checks that stand in for a machine where everything is installed.
private def passing_checks : Proc(Array(CLI::Prerequisites::Check))
  -> { [CLI::Prerequisites::Check.new("missing_toolchain", "Crystal", true, "error", "Crystal 1.19.1")] }
end

describe CLI::BuildProfile do
  it "reads a profile, with defaults for what it leaves out" do
    with_game do |project|
      profile = CLI::BuildProfile.parse(%({"target": "desktop", "variant": "demo", "defines": ["-Dfast"], "scene": "level"}), "mac", project)
      profile.label.should eq "mac"
      profile.configuration.should eq "release"
      profile.release?.should be_true
      profile.package?.should be_true
      profile.archive.should eq "none"
      profile.content.default?.should be_true
      profile.output_directory(project).should eq File.join(project.dir, ".garnet", "release", "output", "mac")
      target = profile.resolve(project)
      target.flags.should eq ["-Dkite", "-Dfast", "-Dgarnet_variant_demo"]
      target.backend.should eq "gl"
      project.target("desktop").flags.should eq ["-Dkite"]
    end
  end

  it "reports every problem with a code and the path of the value" do
    with_game do |project|
      tree = JSON.parse(<<-JSON)
        {"target": "console", "os": "amiga", "configuration": "fast", "profiling": "yes", "defines": ["fast"],
         "variant": "Demo", "content": {"include": [], "exclude": ["/abs"], "compression": "lzma"},
         "output": {"archive": "rar", "directory": "../outside"}, "colour": "red"}
        JSON
      codes(CLI::BuildProfile.problems(tree, "Bad Name", project)).should eq [
        "invalid_value ", "unknown_key colour", "invalid_value os", "invalid_value variant", "invalid_value configuration",
        "invalid_value profiling", "invalid_value defines.0", "invalid_value content.include", "invalid_value content.compression",
        "invalid_value content.exclude.0", "invalid_value output.archive", "invalid_value output.directory",
        "unknown_target target",
      ]
      expect_raises(CLI::ProfileError, /target: required/) { CLI::BuildProfile.parse("{}", "x") }
      expect_raises(CLI::ProfileError, /not valid JSON/) { CLI::BuildProfile.parse("{", "x") }
    end
  end

  it "checks the renderer, OS and device against the target's platform" do
    with_game do |project|
      problems = ->(text : String) { codes(CLI::BuildProfile.problems(JSON.parse(text), "p", project)) }
      problems.call(%({"target": "phone", "backend": "gl"})).should eq ["invalid_backend backend"]
      problems.call(%({"target": "desktop", "os": "windows", "backend": "metal"})).should eq ["invalid_backend backend"]
      problems.call(%({"target": "desktop", "os": "windows", "backend": "d3d12"})).should be_empty
      problems.call(%({"target": "phone", "os": "macos"})).should eq ["invalid_value os"]
      problems.call(%({"target": "desktop", "device": "simulator"})).should eq ["invalid_value device"]
      problems.call(%({"target": "phone", "device": "simulator"})).should be_empty
    end
  end

  it "creates, lists and loads profiles in release/profiles" do
    with_game do |project|
      CLI::BuildProfile.ids(project).should be_empty
      path = CLI::BuildProfile.create(project, "phone-sim", "phone", "Phone (simulator)")
      path.should eq File.join(project.dir, "release", "profiles", "phone-sim.profile.json")
      document = JSON.parse(File.read(path))
      document["device"].should eq "simulator"
      document["content"]["include"].should eq ["**"]
      CLI::BuildProfile.create(project, "mac")
      JSON.parse(File.read(CLI::BuildProfile.path(project, "mac")))["os"].should eq CLI::Host.os
      CLI::BuildProfile.ids(project).should eq ["mac", "phone-sim"]
      CLI::BuildProfile.load(project, "phone-sim").label.should eq "Phone (simulator)"
      expect_raises(CLI::Error, /already exists/) { CLI::BuildProfile.create(project, "mac") }
      expect_raises(CLI::Error, /profiles are mac, phone-sim/) { CLI::BuildProfile.load(project, "pc") }
      expect_raises(CLI::Error, /lower-case/) { CLI::BuildProfile.create(project, "Mac") }
      CLI::BuildProfile.reference("mac").should eq "release/profiles/mac.profile.json"
      CLI::BuildProfile.id_of("release/profiles/mac.profile.json").should eq "mac"
      CLI::BuildProfile.id_of("assets/mac.profile.json").should be_nil
      CLI::BuildProfile.schema["properties"]["content"]["properties"]["compression"]["enum"].should eq ["platform", "none"]
    end
  end
end

describe CLI::ContentRules do
  it "ships what an include matches and no exclude does" do
    rules = CLI::ContentRules.new(["**"], ["dev/**", "**/*.psd"])
    rules.ships?("textures/hero.png").should be_true
    rules.ships?("hero.psd").should be_false
    rules.ships?("textures/hero.psd").should be_false
    rules.ships?("dev/notes.txt").should be_false
    CLI::ContentRules.new(["textures/*"]).ships?("textures/hero.png").should be_true
    CLI::ContentRules.new(["textures/*"]).ships?("level.json").should be_false
  end

  it "removes what doesn't ship from a staged folder" do
    with_game do |project|
      staged = File.join(project.dir, "staged")
      CLI::Bundler.copy_tree(File.join(project.dir, "assets"), staged)
      CLI::ContentRules.new(["**"], ["dev/**", "**/*.psd"]).filter(staged).should eq ["dev/notes.txt", "textures/hero.psd"]
      Dir.exists?(File.join(staged, "dev")).should be_false
      File.exists?(File.join(staged, "textures", "hero.png")).should be_true
    end
  end
end

describe CLI::Prerequisites do
  it "names what a profile is missing on this machine, with fix-it hints" do
    with_game do |project|
      none = ->(_command : String, _arguments : Array(String)) { nil.as(String?) }
      crystal = ->(command : String, _arguments : Array(String)) { command == "crystal" ? "Crystal 1.19.1 (2026-01-01)" : nil }

      other = CLI::Host.os == "windows" ? "linux" : "windows"
      desktop = CLI::BuildProfile.parse(%({"target": "desktop", "os": "#{other}", "scene": "nowhere"}), "pc", project)
      checks = CLI::Prerequisites.new(project, desktop, env: {} of String => String, probe: none).checks
      checks.reject(&.ok).map(&.code).should eq ["missing_toolchain", "unknown_scene", "unsupported_host"]
      present(checks.find!(&.code.==("unsupported_host")).hint).should contain "garnet build --profile pc"
      CLI::Prerequisites.ready?(checks).should be_false

      found = CLI::BuildProfile.parse(%({"target": "desktop", "scene": "level"}), "here", project)
      CLI::Prerequisites.new(project, found, env: {} of String => String, probe: crystal, host: CLI::Host.os).checks
        .find!(&.code.==("unknown_scene")).ok.should be_true

      mac = CLI::BuildProfile.parse(%({"target": "desktop", "os": "macos"}), "mac", project)
      unsigned = CLI::Prerequisites.new(project, mac, env: {} of String => String, probe: crystal, host: "macos").checks
      unsigned.find!(&.code.==("unsigned")).severity.should eq "warning"
      present(unsigned.find!(&.code.==("missing_library")).hint).should contain "brew install glfw"
      # A game whose dependencies don't reach garnet-platform-glfw doesn't need GLFW.
      plain = CLI::Prerequisites.new(project, mac, env: {} of String => String, probe: crystal, host: "macos",
        workspace_root: File.dirname(project.dir)).checks
      plain.map(&.name).should_not contain "GLFW"
      signed = CLI::Prerequisites.new(project, mac, env: {"GARNET_MACOS_SIGN_IDENTITY" => "Developer ID Application: Kite",
                                                          "GARNET_MACOS_ENTITLEMENTS"  => "/nowhere.plist"}, probe: crystal, host: "macos").checks
      signed.reject(&.ok).map(&.code).should contain "missing_signing_identity"
      signed.reject(&.ok).map(&.code).should contain "missing_entitlements"

      phone = CLI::BuildProfile.parse(%({"target": "phone", "device": "device"}), "phone", project)
      ios = CLI::Prerequisites.new(project, phone, env: {"GARNET_IOS_SIGN_IDENTITY" => "Apple Development: Kite"}, probe: crystal, host: "macos").checks
      ios.reject(&.ok).map(&.code).should eq ["missing_toolchain", "missing_sdk", "missing_toolchain", "missing_toolchain",
                                              "missing_signing_identity", "missing_provisioning_profile"]
      CLI::Prerequisites.new(project, phone, env: {} of String => String, probe: crystal, host: "linux").checks
        .reject(&.ok).map(&.code).should eq ["unsupported_host"]

      android = CLI::BuildProfile.parse(%({"target": "android"}), "droid", project)
      broken = CLI::Prerequisites.new(project, android, env: {"GARNET_ANDROID_KEYSTORE" => "/k.jks"}, probe: crystal).checks
      broken.find!(&.code.==("missing_signing_identity")).message.should contain "GARNET_ANDROID_KEYSTORE_PASSWORD"
      debug = CLI::Prerequisites.new(project, android, env: {} of String => String, probe: crystal).checks
      debug.find!(&.code.==("unsigned")).message.should contain "debug key"

      web = CLI::BuildProfile.parse(%({"target": "browser"}), "web", project)
      CLI::Prerequisites.new(project, web, env: {} of String => String, probe: crystal, workspace_root: project.dir).checks
        .reject(&.ok).map(&.name).should eq ["Emscripten", "Web package", "curl"]
    end
  end
end

describe CLI::SizeReport do
  it "splits a macOS bundle into code, assets and other files" do
    with_tree({
      "Kite.app/Contents/Info.plist"                  => "plist",
      "Kite.app/Contents/MacOS/kite"                  => "c" * 500,
      "Kite.app/Contents/Frameworks/libglfw.3.dylib"  => "l" * 300,
      "Kite.app/Contents/Resources/assets/a/b.png"    => "p" * 200,
      "Kite.app/Contents/Resources/assets/level.json" => "j" * 20,
      "Kite.app/Contents/Resources/Licenses/LICENSE"  => "t" * 10,
    }) do |root|
      report = CLI::SizeReport.measure(File.join(root, "Kite.app"), ["assets"], "kite")
      {report.total, report.code, report.assets, report.other, report.count}.should eq({1035, 800, 220, 15, 6})
      report.kinds.should eq({"png" => 200, "json" => 20})
      report.files.first.path.should eq "Contents/MacOS/kite"
      report.files.map(&.category).first(3).should eq ["code", "code", "assets"]
    end
  end

  it "reads an APK's entries" do
    with_tree({} of String => String) do |root|
      apk = File.join(root, "kite.apk")
      File.open(apk, "w") do |file|
        Compress::Zip::Writer.open(file) do |zip|
          zip.add("lib/arm64-v8a/libmain.so", "m" * 400)
          zip.add("assets/assets/hero.ktx2", "k" * 100)
          zip.add("AndroidManifest.xml", "x" * 10)
        end
      end
      report = CLI::SizeReport.measure(apk, ["assets"], "kite")
      {report.code, report.assets, report.other}.should eq({400, 100, 10})
      report.kinds.should eq({"ktx2" => 100})
    end
  end
end

describe CLI::Builder do
  it "builds iOS for the simulator or a device" do
    CLI::Builder.ios_sdk(true).should eq "iphonesimulator"
    CLI::Builder.ios_triple("aarch64", "18.0", true).should eq "aarch64-apple-ios18.0-simulator"
    CLI::Builder.ios_triple("arm64", "18.0", false).should eq "arm64-apple-ios18.0"
  end

  it "type-checks each platform the way it compiles" do
    with_game do |project, root|
      context = CLI::Context.new(CLI::Workspace.open(root), IO::Memory.new)
      phone = CLI::Builder.new(project, "phone", context)
      phone.ios_simulator = true
      phone.check_arguments(true).should contain "aarch64-apple-ios18.0-simulator"
      phone.check_arguments(true).should contain "--no-codegen"
      CLI::Builder.new(project, "android", context).check_arguments(false).should contain "aarch64-linux-android29"
      CLI::Builder.new(project, "browser", context).check_arguments(false).should contain "wasm32-unknown-wasi"
      desktop = CLI::Builder.new(project, "desktop", context).check_arguments(false)
      desktop.should_not contain "--cross-compile"
      desktop.should contain "-Dkite"
    end
  end
end

describe CLI::Packager do
  it "zips with each OS's archiver" do
    CLI::Packager.zip_command("/out/Kite.app", "/out/Kite.zip", "macos").should eq({"ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", "/out/Kite.app", "/out/Kite.zip"], "/out"})
    CLI::Packager.zip_command("/out/kite", "/out/kite.zip", "linux").should eq({"zip", ["-qry", "/out/kite.zip", "kite"], "/out"})
    CLI::Packager.zip_command("/out/kite", "/out/kite.zip", "windows")[0].should eq "tar"
  end
end

describe CLI::ProfileBuild do
  it "validates, builds, records and runs a profile, as garnet build --profile does" do
    with_game do |project, root|
      write_profile(project, "here", {"target" => "desktop", "configuration" => "debug", "variant" => "demo",
                                      "content" => {"exclude" => ["dev/**", "**/*.psd"]}, "output" => {"package" => false}})
      profile = CLI::BuildProfile.load(project, "here")
      workspace = CLI::Workspace.open(root)

      check = CLI::ProfileBuild.new(project, profile, validate: true, output: IO::Memory.new, workspace: workspace, checks: passing_checks).run
      check.status.should eq "succeeded"
      check.validation?.should be_true
      check.output.should be_nil
      CLI::BuildRecord.log(project, check.id).should contain "garnet: checking Kite"

      report = CLI::ProfileBuild.new(project, profile, output: IO::Memory.new, workspace: workspace, checks: passing_checks).run
      report.status.should eq "succeeded"
      output = present(report.output)
      output.should eq CLI::Host.executable(File.join(project.dir, ".garnet", "release", "output", "here", "kite"))
      File.exists?(output).should be_true
      size = present(report.size)
      (size.code > 0).should be_true
      # A bare executable reads the project's content: the rules leave out dev/ and .psd files.
      size.assets.should eq 114
      size.kinds.should eq({"png" => 100, "json" => 14})
      present(report.timings)["phases"].as_a.should_not be_empty
      report.command.should eq ["garnet", "build", "--project", project.dir, "--profile", "here"]

      CLI::BuildRecord.ids(project, "here").should eq [report.id, check.id].sort.reverse!
      present(CLI::BuildRecord.latest(project, "here")).id.should eq report.id
      present(CLI::BuildRecord.report(project, report.id).size).assets.should eq 114

      log = IO::Memory.new
      CLI::Launcher.new(project, report, log).run(["a", "b"]).should eq 0
      log.to_s.should contain "hello from a b"
      expect_raises(CLI::Error, /validation build/) { CLI::Launcher.new(project, check, log).run }
      expect_raises(CLI::Error, /profiling builds/) { CLI::Launcher.new(project, report, log).run([] of String, "/tmp/x.gprof") }
    end
  end

  it "records compiler errors by file and line, and blocking prerequisites" do
    with_game("puts undefined_thing\n") do |project, root|
      write_profile(project, "here", {"target" => "desktop", "configuration" => "debug", "output" => {"package" => false}})
      profile = CLI::BuildProfile.load(project, "here")
      workspace = CLI::Workspace.open(root)
      report = CLI::ProfileBuild.new(project, profile, validate: true, output: IO::Memory.new, workspace: workspace, checks: passing_checks).run
      report.status.should eq "failed"
      problem = report.problems.first
      problem.code.should eq "compile_error"
      present(problem.file).should end_with "main.cr"
      {problem.line, problem.column}.should eq({1, 6})
      problem.message.should contain "undefined_thing"

      blocked = CLI::ProfileBuild.new(project, profile, output: IO::Memory.new, workspace: workspace, checks: -> {
        [CLI::Prerequisites::Check.new("missing_sdk", "Vulkan", false, "error", "no loader", "Install the Vulkan SDK")]
      }).run
      blocked.status.should eq "blocked"
      blocked.problems.map(&.code).should eq ["missing_sdk"]
      CLI::BuildRecord.log(project, blocked.id).should contain "Install the Vulkan SDK"
    end
  end

  it "runs as garnet build --profile and garnet release from the command line" do
    with_game do |project|
      printed = IO::Memory.new
      CLI.run(["release", "new", "here", "--project", project.dir, "--target", "desktop"], printed, IO::Memory.new).should eq 0
      CLI.run(["release", "list", "--project", project.dir, "--json"], printed.tap(&.clear), IO::Memory.new).should eq 0
      JSON.parse(printed.to_s)[0]["platform"].should eq "desktop"
      CLI.run(["release", "check", "here", "--project", project.dir, "--json"], printed.tap(&.clear), IO::Memory.new)
      JSON.parse(printed.to_s)["checks"].as_a.map(&.["name"].as_s).should contain "Output folder"

      status = CLI.run(["build", "--project", project.dir, "--profile", "here", "--validate", "--build-id", "here-check", "--json"], printed.tap(&.clear), IO::Memory.new)
      report = CLI::BuildReport.from_json(printed.to_s)
      report.id.should eq "here-check"
      status.should eq(report.succeeded? ? 0 : 1)
      CLI.run(["release", "report", "here-check", "--project", project.dir, "--json"], printed.tap(&.clear), IO::Memory.new)
      CLI::BuildReport.from_json(printed.to_s).id.should eq "here-check"
      CLI.run(["release", "history", "--project", project.dir], printed.tap(&.clear), IO::Memory.new).should eq 0
      printed.to_s.should contain "here-check"

      errors = IO::Memory.new
      CLI.run(["build", "--project", project.dir, "--profile", "here", "--target", "desktop"], printed, errors).should eq 2
      errors.to_s.should contain "--profile sets the target"
      CLI.run(["build", "--validate"], printed, errors.tap(&.clear)).should eq 2
    end
  end
end
