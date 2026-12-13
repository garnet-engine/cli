require "./spec_helper"

describe Garnet::CLI::Notices do
  it "collects shard and vendored native notices" do
    with_tree({
      "audio/LICENSE"                                  => "MIT",
      "audio/native/vendor/miniaudio/LICENSE"          => "PD",
      "audio/native/vendor/miniaudio/extras/x/COPYING" => "too deep",
      "audio/native/vendor/notes.txt"                  => "",
      "layout/native/vendor/LICENSE"                   => "yoga",
      "layout/native/vendor/yoga/README"               => "",
    }) do |root|
      Garnet::CLI::Notices.vendored(File.join(root, "audio"), depth: 2).should eq ["native/vendor/miniaudio"]
      Garnet::CLI::Notices.vendored(File.join(root, "layout")).should eq ["native/vendor"]
      shards = ["audio", "layout"].map { |name| Garnet::CLI::ShardManifest.new("garnet-#{name}", File.join(root, name)) }
      shards << Garnet::CLI::ShardManifest.new("project:Game", root)
      licenses = File.join(root, "out")
      Garnet::CLI::Notices.collect(shards, licenses).should eq ["garnet-audio", "garnet-layout"]
      File.read(File.join(licenses, "garnet-audio/LICENSE")).should eq "MIT"
      File.read(File.join(licenses, "garnet-audio/native/vendor/miniaudio/LICENSE")).should eq "PD"
      File.read(File.join(licenses, "garnet-layout/native/vendor/LICENSE")).should eq "yoga"
    end
  end
end

describe Garnet::CLI::Bundler do
  it "leaves a loadable runtime project in Resources when build inputs are filtered out" do
    with_tree({
      "garnet.project.json" => %({"schema":1,"name":"Tide","app_id":"org.example.tide","entry":"main.cr","assets":{"roots":["."]},"scenes":{"paths":["scenes/sea.json"],"start":"sea"},"targets":{"metal":{"platform":"desktop","backend":"metal"},"gl":{"platform":"desktop","backend":"gl"}}}),
      "main.cr"             => "",
      "scenes/sea.json"     => "{}",
    }) do |root|
      project = Garnet::CLI::Project.load(root)
      builder = Garnet::CLI::Builder.new(project, "metal")
      builder.content_rules = Garnet::CLI::ContentRules.new(includes: ["scenes/**"], compression: "none")
      resources = File.join(root, ".dist/Resources")
      Garnet::CLI::Bundler.new(builder).stage_content(resources)
      File.exists?(File.join(resources, "main.cr")).should be_false
      runtime = Garnet::CLI::Project.load(resources)
      runtime.targets.keys.should eq(["metal"])
      runtime.start_scene.should eq("sea")
      runtime.custom_entry?.should be_nil
    end
  end

  it "writes an escaped Info.plist from the project" do
    project = Garnet::CLI::Project.parse(%({"schema": 1, "name": "Salt & Sea", "app_id": "org.example.salt", "executable": "Salt",
      "entry": "main.cr", "icon": "art/Salt.icns", "targets": {"desktop": {}}}), "/game", check_files: false)
    plist = Garnet::CLI::Bundler.info_plist(project)
    plist.should contain "<key>CFBundleName</key><string>Salt &amp; Sea</string>"
    plist.should contain "<key>CFBundleExecutable</key><string>Salt</string>"
    plist.should contain "<key>CFBundleIdentifier</key><string>org.example.salt</string>"
    plist.should contain "<key>CFBundleShortVersionString</key><string>0.1.0</string>"
    plist.should contain "<key>CFBundleIconFile</key><string>Salt.icns</string>"
    plist.should_not contain "NSMicrophoneUsageDescription"
    Garnet::CLI::Bundler.entitlements(project).should be_nil
  end

  it "declares microphone access only when the project opts in" do
    project = Garnet::CLI::Project.parse(%({"schema": 1, "name": "Voice", "app_id": "org.example.voice", "entry": "main.cr",
      "permissions": {"microphone": "Voice chat & commands"}, "targets": {"desktop": {}}}), "/game", check_files: false)
    plist = Garnet::CLI::Bundler.info_plist(project)
    plist.should contain "<key>NSMicrophoneUsageDescription</key><string>Voice chat &amp; commands</string>"
    plist.should end_with "</dict>\n</plist>\n"

    ios = <<-PLIST
      <?xml version="1.0" encoding="UTF-8"?>
      <plist version="1.0">
      <dict>
        <key>CFBundleName</key><string>Voice</string>
      </dict>
      </plist>
      PLIST
    added = Garnet::CLI::Bundler.add_usage_descriptions(ios, project)
    added.should contain "  <key>NSMicrophoneUsageDescription</key><string>Voice chat &amp; commands</string>\n</dict>"
    # A plist that already says why keeps its own text.
    Garnet::CLI::Bundler.add_usage_descriptions(added.sub("Voice chat &amp; commands", "Custom"), project).should_not contain "Voice chat"
    expect_raises(Garnet::CLI::Error, /XML property list/) { Garnet::CLI::Bundler.add_usage_descriptions("bplist00", project) }
    plain = Garnet::CLI::Project.parse(%({"schema": 1, "name": "Quiet", "app_id": "org.example.quiet", "entry": "main.cr",
      "targets": {"desktop": {}}}), "/game", check_files: false)
    Garnet::CLI::Bundler.add_usage_descriptions(ios, plain).should eq ios

    Garnet::CLI::Bundler.entitlements(project).to_s.should contain "<key>com.apple.security.device.audio-input</key><true/>"
    with_tree({"custom.plist" => "<plist><dict></dict></plist>"}) do |work|
      output = IO::Memory.new
      # Ad-hoc signing has no hardened runtime, so it needs no entitlements.
      Garnet::CLI::Bundler.entitlement_options(project, false, work, nil, output).should be_empty
      options = Garnet::CLI::Bundler.entitlement_options(project, true, work, nil, output)
      options.should eq ["--entitlements", File.join(work, "entitlements.plist")]
      File.read(options[1]).should contain "audio-input"
      Garnet::CLI::Bundler.entitlement_options(plain, true, work, nil, output).should be_empty
      custom = File.join(work, "custom.plist")
      Garnet::CLI::Bundler.entitlement_options(project, true, work, custom, output).should eq ["--entitlements", custom]
      output.to_s.should contain "lacks com.apple.security.device.audio-input"
    end
  end
end

describe Garnet::CLI::Doctor do
  it "compares the Crystal version" do
    Garnet::CLI::Doctor.crystal_ok?("Crystal 1.19.1 (2026-01-20)\n").should be_true
    Garnet::CLI::Doctor.crystal_ok?("Crystal 1.20.0").should be_true
    Garnet::CLI::Doctor.crystal_ok?("Crystal 1.18.2").should be_false
    Garnet::CLI::Doctor.crystal_ok?("nonsense").should be_false
  end

  it "checks only the web toolchain for doctor web" do
    names = Garnet::CLI::Doctor.new(["web"]).checks.map(&.name)
    names.should contain("emcc")
    names.should contain("rust wasm32-unknown-emscripten")
    names.none?(&.starts_with?("pkg-config")).should be_true
    Garnet::CLI::Doctor.new(["vulkan"]).checks.map(&.name).should contain({{ flag?(:win32) ? "GLFW (glfw3dll.lib)" : "pkg-config glfw3" }})
  end
end

describe Garnet::CLI do
  it "prints usage and rejects unknown commands" do
    output = IO::Memory.new
    errors = IO::Memory.new
    Garnet::CLI.run(["help"], output, errors).should eq 0
    output.to_s.should contain "garnet COMMAND"
    Garnet::CLI.run(["frobnicate"], output, errors).should eq 2
    errors.to_s.should contain "unknown command"
  end
end

describe Garnet::CLI::Bundler do
  it "copies asset roots without dot folders and finds tracked assets" do
    root = File.tempname("garnet-bundle-root")
    Dir.mkdir_p(File.join(root, ".garnet", "artifacts"))
    Dir.mkdir_p(File.join(root, "textures"))
    File.write(File.join(root, ".garnet", "artifacts", "big"), "x")
    File.write(File.join(root, "textures", "wood.png"), "png")
    File.write(File.join(root, "textures", "wood.png.garnet.json"), "{}")
    File.write(File.join(root, "notes.txt"), "keep")
    destination = File.join(root, "dist", "Game.app", "Resources")
    Garnet::CLI::Bundler.copy_tree(root, destination)
    File.read(File.join(destination, "textures", "wood.png")).should eq "png"
    File.exists?(File.join(destination, "notes.txt")).should be_true
    Dir.exists?(File.join(destination, ".garnet")).should be_false
    Dir.exists?(File.join(destination, "dist")).should be_false # not into itself
    Garnet::CLI::Bundler.tracked?(root).should be_true
    Garnet::CLI::Bundler.tracked?(File.join(root, ".garnet")).should be_false
  ensure
    FileUtils.rm_rf(root) if root
  end

  it "writes a staging tool that links the importer shards" do
    tool = Garnet::CLI::Bundler.stage_tool(["garnet-graphics-stb"])
    tool.should contain(%(require "garnet-content"))
    tool.should contain(%(require "garnet-graphics-stb"))
    tool.should contain("platforms: ARGV[2..]")
  end
end
