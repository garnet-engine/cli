require "./spec_helper"

private alias Pull = Garnet::CLI::ProfilePull

# Answers tool calls from canned results and records them.
private class FakeRunner < Garnet::CLI::ProfilePull::Runner
  getter calls = [] of Array(String)
  # Results by the first arguments that match, in order.
  getter results = [] of {Array(String), Pull::Result}
  # Bytes `run_to_file` writes, by the file name at the end of the command.
  property files = {} of String => Bytes
  # JSON `--json-output` files receive, by command (`list` or `files`).
  property json = {} of String => String

  def run(command : String, arguments : Array(String)) : Pull::Result
    call = [command] + arguments
    @calls << call
    if index = arguments.index("--json-output")
      kind = arguments.includes?("files") ? "files" : "list"
      @json[kind]?.try { |text| File.write(arguments[index + 1], text) }
    end
    if destination = arguments.index("--destination")
      source = arguments[arguments.index!("--source") + 1]
      @files[File.basename(source)]?.try { |bytes| File.write(arguments[destination + 1], bytes) }
    end
    found = @results.find { |(prefix, _)| call[0, prefix.size] == prefix }
    found ? found[1] : Pull::Result.new(1, "", "unexpected call #{call.join(" ")}")
  end

  def run_to_file(command : String, arguments : Array(String), path : String) : Pull::Result
    @calls << [command] + arguments
    bytes = @files[File.basename(arguments.last)]? || return Pull::Result.new(1, "", "no such file")
    File.write(path, bytes)
    Pull::Result.new(0, "", "")
  end
end

private def pull_project : Garnet::CLI::Project
  source = %({"schema": 1, "name": "Voice", "app_id": "org.example.9-lives", "entry": "main.cr", "targets": {"phone": {"platform": "android"}}})
  Garnet::CLI::Project.parse(source, Dir.tempdir, check_files: false)
end

private def ok(output = "") : Pull::Result
  Pull::Result.new(0, output, "")
end

private def with_destination(&)
  dir = File.join(Dir.tempdir, "garnet-pull-#{Random::Secure.hex(6)}")
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

private ENV_WITHOUT_SDK = {} of String => String

describe Garnet::CLI::ProfilePull do
  it "pulls an Android app's sessions with adb run-as" do
    with_destination do |dir|
      runner = FakeRunner.new
      runner.results << {["adb", "-s", "emulator-5554", "shell", "run-as", "org.example._9_lives", "ls", "files/game"],
                         ok("garnet-profile-20261204-101500.gprof\nassets.json\ngarnet-profile-20261203-090000.gprof\n")}
      runner.files["garnet-profile-20261204-101500.gprof"] = "GPRF-new".to_slice
      runner.files["garnet-profile-20261203-090000.gprof"] = "GPRF-old".to_slice
      puller = Pull.new(pull_project, :android, "emulator-5554", destination: dir, runner: runner, env: ENV_WITHOUT_SDK)
      puller.list.should eq(["garnet-profile-20261203-090000.gprof", "garnet-profile-20261204-101500.gprof"])
      pulled = puller.pull
      pulled.map(&.source).should eq(["org.example._9_lives:files/game/garnet-profile-20261203-090000.gprof",
                                      "org.example._9_lives:files/game/garnet-profile-20261204-101500.gprof"])
      File.read(File.join(dir, "garnet-profile-20261204-101500.gprof")).should eq("GPRF-new")
      pulled.last.bytes.should eq(8)
      runner.calls.last.should eq(["adb", "-s", "emulator-5554", "exec-out", "run-as", "org.example._9_lives", "cat",
                                   "files/game/garnet-profile-20261204-101500.gprof"])
      Dir.children(dir).none?(&.ends_with?(".part")).should be_true

      latest = puller.pull(latest: true)
      latest.map(&.path).should eq([File.join(dir, "garnet-profile-20261204-101500.gprof")])
    end
  end

  it "explains when the Android app isn't debuggable or has no sessions" do
    runner = FakeRunner.new
    runner.results << {["adb", "shell"], ok("run-as: package not debuggable: org.example._9_lives\n")}
    puller = Pull.new(pull_project, :android, destination: Dir.tempdir, runner: runner, env: ENV_WITHOUT_SDK)
    expect_raises(Garnet::CLI::Error, /not debuggable.*Profiling builds are debuggable/) { puller.pull }

    runner.results.clear
    runner.results << {["adb", "shell"], ok("assets.json\n")}
    expect_raises(Garnet::CLI::Error, /No profile sessions on the android device for org.example.9-lives/) { puller.pull }
  end

  it "lists and copies an iOS device's Documents with devicectl" do
    with_destination do |dir|
      runner = FakeRunner.new
      runner.json["list"] = {result: {devices: [
        {hardwareProperties:   {reality: "physical", deviceType: "iPhone", udid: "00008130-0004"},
         connectionProperties: {pairingState: "paired", tunnelState: "connected"}},
        {hardwareProperties:   {reality: "simulated", deviceType: "iPhone", udid: "8EE9CA0C"},
         connectionProperties: {pairingState: "paired", tunnelState: "connected"}},
      ]}}.to_json
      runner.json["files"] = {result: {files: [
        {name: "Documents/garnet-profile-20261204-101500.gprof", type: "file"},
        {url: "file:///private/var/mobile/Containers/Data/Application/X/Documents/saves.json"},
      ]}}.to_json
      runner.results << {["xcrun", "devicectl", "list"], ok}
      runner.results << {["xcrun", "devicectl", "device", "info", "files"], ok}
      runner.results << {["xcrun", "devicectl", "device", "copy", "from"], ok}
      runner.files["garnet-profile-20261204-101500.gprof"] = "GPRF-ios".to_slice
      puller = Pull.new(pull_project, :ios, destination: dir, runner: runner)
      pulled = puller.pull
      pulled.map(&.source).should eq(["org.example.9-lives:Documents/garnet-profile-20261204-101500.gprof"])
      File.read(pulled.first.path).should eq("GPRF-ios")
      puller.device.should eq("00008130-0004")
      copy = runner.calls.last
      copy[0, 5].should eq(["xcrun", "devicectl", "device", "copy", "from"])
      copy.should contain("appDataContainer")
      copy[copy.index!("--domain-identifier") + 1].should eq("org.example.9-lives")
    end
  end

  it "copies from a booted simulator's app container" do
    with_destination do |dir|
      container = File.join(dir, "container")
      Dir.mkdir_p(File.join(container, "Documents"))
      File.write(File.join(container, "Documents", "garnet-profile-1.gprof"), "GPRF-sim")
      File.write(File.join(container, "Documents", "notes.txt"), "x")
      runner = FakeRunner.new
      runner.results << {["xcrun", "simctl", "get_app_container", "booted", "org.example.9-lives", "data"], ok("#{container}\n")}
      pulled_to = File.join(dir, "out")
      pulled = Pull.new(pull_project, :ios_simulator, destination: pulled_to, runner: runner).pull
      pulled.map(&.path).should eq([File.join(pulled_to, "garnet-profile-1.gprof")])
      File.read(pulled.first.path).should eq("GPRF-sim")

      runner.results.clear
      runner.results << {["xcrun", "simctl"], Pull::Result.new(2, "", "No such app")}
      expect_raises(Garnet::CLI::Error, /simctl found no org.example.9-lives on the booted simulator/) do
        Pull.new(pull_project, :ios_simulator, destination: pulled_to, runner: runner).pull
      end
    end
  end

  it "detects the one platform with a device" do
    runner = FakeRunner.new
    runner.results << {["adb", "devices"], ok("List of devices attached\nemulator-5554\tdevice\nR58M\tunauthorized\n\n")}
    runner.results << {["xcrun", "devicectl"], Pull::Result.new(1, "", "")}
    runner.results << {["xcrun", "simctl"], ok("== Devices ==\n")}
    Pull.detect(runner, ENV_WITHOUT_SDK).should eq(Pull::Platform::Android)

    runner.results[2] = {["xcrun", "simctl"], ok("    JJ iPhone 16 Pro (8EE9CA0C) (Booted) \n")}
    expect_raises(Garnet::CLI::Error, /Several devices found \(android, ios-simulator\)/) { Pull.detect(runner, ENV_WITHOUT_SDK) }

    runner.results[0] = {["adb", "devices"], ok("List of devices attached\n\n")}
    Pull.detect(runner, ENV_WITHOUT_SDK).should eq(Pull::Platform::IOSSimulator)

    runner.results[2] = {["xcrun", "simctl"], ok("")}
    expect_raises(Garnet::CLI::Error, /No device found/) { Pull.detect(runner, ENV_WITHOUT_SDK) }
  end

  it "parses platforms and tool output" do
    Pull::Platform.parse("Android").should eq(Pull::Platform::Android)
    Pull::Platform.parse("simulator").label.should eq("ios-simulator")
    expect_raises(Garnet::CLI::Error, /Unknown platform "tvos"/) { Pull::Platform.parse("tvos") }
    Pull.android_devices("List of devices attached\nA\tdevice\nB\toffline\n").should eq(["A"])
    Pull.devicectl_files(%({"result": {"items": [{"path": "/a/b/x.gprof"}, {"path": "/a/y.txt"}]}})).should eq(["x.gprof"])
    Pull.devicectl_files(%({"error": {}})).should be_empty
    watch = <<-JSON
      {"result": {"devices": [{"hardwareProperties": {"reality": "physical", "deviceType": "Watch", "udid": "W"},
        "connectionProperties": {"pairingState": "paired", "tunnelState": "connected"}}]}}
      JSON
    Pull.ios_devices(watch).should be_empty
    Pull.adb_path({"ANDROID_HOME" => "/nonexistent"}).should eq("adb")
    # devicectl reports 64-bit unsigned ECIDs.
    ipad = <<-JSON
      {"result": {"devices": [{"hardwareProperties": {"ecid": 16185388706136047662, "reality": "physical",
        "deviceType": "iPad", "udid": "U"}, "connectionProperties": {"pairingState": "paired", "tunnelState": "connected"}}]}}
      JSON
    Pull.ios_devices(ipad).should eq(["U"])
  end

  it "runs as garnet profile pull" do
    output = IO::Memory.new
    errors = IO::Memory.new
    Garnet::CLI.run(["profile"], output, errors).should eq(2)
    errors.to_s.should contain("garnet profile needs a subcommand: pull")
    Garnet::CLI.run(["profile", "pull", "--platform", "tvos"], output, errors).should eq(1)
    errors.to_s.should contain("Unknown platform")
  end
end
