require "json"
require "./project"
require "./android"

module Garnet::CLI
  # Copies profiling sessions (`.gprof` files) that a profiling build
  # (`garnet build --profiling`) recorded on a device into the project's
  # `.garnet/profiles`, where the editor's Profiler finds them.
  #
  # - **Android**: the recorder writes to the app's files directory
  #   (`files/game`). `adb run-as` reads it, which needs a debuggable app;
  #   profiling builds are.
  # - **iOS device**: the recorder writes to the app's `Documents`;
  #   `xcrun devicectl` lists and copies the app data container.
  # - **iOS simulator**: `xcrun simctl get_app_container` gives the
  #   container's path on this Mac.
  #
  # This only reads files the game wrote. It never talks to a running game.
  class ProfilePull
    # Where sessions are pulled to, relative to the project.
    DESTINATION = File.join(".garnet", "profiles")

    enum Platform
      Android
      IOS
      IOSSimulator

      # The platform for a `--platform` value: `android`, `ios` or
      # `ios-simulator` (also `simulator`).
      def self.parse(text : String) : Platform
        case text.downcase
        when "android"                                     then Android
        when "ios", "iphone", "ipad"                       then IOS
        when "ios-simulator", "simulator", "ios_simulator" then IOSSimulator
        else
          raise Error.new("Unknown platform #{text.inspect}: use android, ios or ios-simulator")
        end
      end

      def label : String
        ios_simulator? ? "ios-simulator" : to_s.downcase
      end
    end

    # The result of running a tool: its exit status and output.
    record Result, status : Int32, output : String, error : String do
      def success? : Bool
        status == 0
      end
    end

    # Runs external tools. Specs substitute one that answers from fixtures.
    class Runner
      # Runs *command* with *arguments* and captures its output.
      def run(command : String, arguments : Array(String)) : Result
        output = IO::Memory.new
        error = IO::Memory.new
        status = Process.run(command, arguments, output: output, error: error)
        Result.new(status.exit_code? || 1, output.to_s, error.to_s)
      rescue ex : File::NotFoundError | IO::Error
        Result.new(127, "", "#{command}: #{ex.message}")
      end

      # Runs *command* and writes its standard output to *path*.
      def run_to_file(command : String, arguments : Array(String), path : String) : Result
        error = IO::Memory.new
        status = File.open(path, "wb") { |file| Process.run(command, arguments, output: file, error: error) }
        Result.new(status.exit_code? || 1, "", error.to_s)
      rescue ex : File::NotFoundError | IO::Error
        Result.new(127, "", "#{command}: #{ex.message}")
      end
    end

    # A pulled session: where it was on the device and where it is now.
    record Pulled, source : String, path : String, bytes : Int64 do
      include JSON::Serializable
    end

    getter project : Project
    getter platform : Platform
    # The device serial (adb), UDID or name (devicectl, simctl), or `nil`
    # for the only connected device (`booted` for the simulator).
    getter device : String?
    # Where pulled sessions go.
    getter destination : String

    def initialize(@project : Project, @platform : Platform, @device : String? = nil, *,
                   destination : String? = nil, @runner : Runner = Runner.new, @env : ENV.class | Hash(String, String) = ENV)
      @destination = destination || File.join(@project.dir, DESTINATION)
    end

    # The platform with a connected device or booted simulator, checked in
    # that order: Android, iOS device, iOS simulator. Raises when there is
    # none, or more than one kind.
    def self.detect(runner : Runner = Runner.new, env = ENV) : Platform
      found = [] of Platform
      adb_result = runner.run(adb_path(env), ["devices"])
      found << Platform::Android if adb_result.success? && !android_devices(adb_result.output).empty?
      found << Platform::IOS unless connected_ios_devices(runner).empty?
      booted = runner.run("xcrun", ["simctl", "list", "devices", "booted"])
      found << Platform::IOSSimulator if booted.success? && booted.output.includes?("(Booted)")
      case found.size
      when 1 then found.first
      when 0 then raise Error.new("No device found: connect an Android device (adb) or iPhone, or boot a simulator; or pass --platform")
      else        raise Error.new("Several devices found (#{found.map(&.label).join(", ")}); pass --platform")
      end
    end

    # The session files on the device, oldest first.
    def list : Array(String)
      names = case @platform
              in .android?       then list_android
              in .ios?           then list_ios
              in .ios_simulator? then list_simulator
              end
      names.select(&.ends_with?(".gprof")).sort!
    end

    # Copies the device's sessions (only the newest with *latest*) into
    # `#destination`, keeping their names, and returns what it copied.
    # Raises `Error` with the tool's message when a step fails.
    def pull(*, latest : Bool = false) : Array(Pulled)
      names = list
      raise Error.new("No profile sessions on the #{@platform.label} device for #{@project.app_id}. Record one with a profiling build (garnet build --profiling)") if names.empty?
      names = [names.last] if latest
      Dir.mkdir_p(@destination)
      names.map { |name| copy(name) }
    end

    # The Android package of the project's app.
    def package : String
      Android.package(@project.app_id)
    end

    # Where the Android recorder writes, relative to the app's data
    # directory (`run-as`'s working directory).
    ANDROID_DIRECTORY = "files/game"
    # Where the iOS recorder writes, inside the app's data container.
    IOS_DIRECTORY = "Documents"

    private def copy(name : String) : Pulled
      target = File.join(@destination, name)
      partial = "#{target}.part"
      source = case @platform
               in .android?       then copy_android(name, partial)
               in .ios?           then copy_ios(name, partial)
               in .ios_simulator? then copy_simulator(name, partial)
               end
      File.rename(partial, target)
      Pulled.new(source, target, File.size(target).to_i64)
    ensure
      partial.try { |path| File.delete?(path) }
    end

    private def list_android : Array(String)
      result = adb(["shell", "run-as", package, "ls", ANDROID_DIRECTORY])
      if !result.success? || result.output.includes?("run-as:")
        message = (result.error + result.output).strip
        hint = message.includes?("not debuggable") ? " Profiling builds are debuggable; reinstall one (garnet build --profiling)." : ""
        raise Error.new("Can't list #{package}'s sessions with adb: #{message}#{hint}")
      end
      result.output.split(/\s+/).reject(&.empty?)
    end

    private def copy_android(name : String, path : String) : String
      source = "#{ANDROID_DIRECTORY}/#{name}"
      result = @runner.run_to_file(ProfilePull.adb_path(@env), device_flag + ["exec-out", "run-as", package, "cat", source], path)
      raise Error.new("adb couldn't copy #{source}: #{result.error.strip}") unless result.success?
      "#{package}:#{source}"
    end

    private def adb(arguments : Array(String)) : Result
      @runner.run(ProfilePull.adb_path(@env), device_flag + arguments)
    end

    private def device_flag : Array(String)
      (serial = @device) ? ["-s", serial] : [] of String
    end

    # `adb` from the Android SDK's platform-tools, else from `PATH`.
    def self.adb_path(env = ENV) : String
      if sdk = Android.sdk(env)
        tool = File.join(sdk, "platform-tools", {% if flag?(:win32) %}"adb.exe"{% else %}"adb"{% end %})
        return tool if File.file?(tool)
      end
      "adb"
    end

    # The serials of the devices in `adb devices` *output* that are ready.
    def self.android_devices(output : String) : Array(String)
      output.lines.compact_map do |line|
        fields = line.split
        fields[0] if fields.size >= 2 && fields[1] == "device"
      end
    end

    private def list_ios : Array(String)
      json = File.tempname("garnet-devicectl", ".json")
      begin
        result = @runner.run("xcrun", ["devicectl", "device", "info", "files", "--device", ios_device,
                                       "--domain-type", "appDataContainer", "--domain-identifier", @project.app_id,
                                       "--subdirectory", IOS_DIRECTORY, "--json-output", json])
        raise Error.new("devicectl couldn't list #{@project.app_id}'s Documents: #{(result.error + result.output).strip}") unless result.success?
        ProfilePull.devicectl_files(File.read(json))
      ensure
        File.delete?(json)
      end
    end

    # The session file names in a `devicectl device info files
    # --json-output` document: every string under `result` that names a
    # `.gprof` file (its path, relative path or URL), so the listing survives
    # changes to the document's shape across Xcode versions.
    def self.devicectl_files(json : String) : Array(String)
      result = ProfilePull.parse_devicectl(json)["result"]?
      return [] of String unless result
      names = Set(String).new
      collect_sessions(result, names)
      names.to_a
    end

    private def self.collect_sessions(value : JSON::Any, names : Set(String)) : Nil
      if text = value.as_s?
        name = File.basename(text.sub(/^file:\/\//, "").rstrip('/'))
        names << name if name.ends_with?(".gprof")
      elsif array = value.as_a?
        array.each { |item| collect_sessions(item, names) }
      elsif hash = value.as_h?
        hash.each_value { |item| collect_sessions(item, names) }
      end
    end

    # Parses devicectl's JSON output. Device records hold 64-bit unsigned
    # ECIDs that don't fit `Int64`, so integers of 19 or more digits are
    # read as strings.
    def self.parse_devicectl(json : String) : JSON::Any
      JSON.parse(json.gsub(/(?<=[:\[,])(\s*)(\d{19,})(?=\s*[,}\]])/) { "#{$1}\"#{$2}\"" })
    end

    # The UDIDs of the paired, connected physical iPhones and iPads in a
    # `devicectl list devices --json-output` document.
    def self.ios_devices(json : String) : Array(String)
      devices = parse_devicectl(json)["result"]?.try(&.["devices"]?).try(&.as_a?) || return [] of String
      devices.compact_map do |device|
        hardware = device["hardwareProperties"]?
        connection = device["connectionProperties"]?
        next unless hardware && connection
        next unless hardware["reality"]?.try(&.as_s?) == "physical"
        next unless {"iPhone", "iPad"}.includes?(hardware["deviceType"]?.try(&.as_s?))
        next unless connection["pairingState"]?.try(&.as_s?) == "paired" && connection["tunnelState"]?.try(&.as_s?) == "connected"
        hardware["udid"]?.try(&.as_s?)
      end
    end

    # The physical iOS devices devicectl sees connected now.
    def self.connected_ios_devices(runner : Runner) : Array(String)
      json = File.tempname("garnet-devicectl", ".json")
      begin
        result = runner.run("xcrun", ["devicectl", "list", "devices", "--json-output", json])
        return [] of String unless result.success? && File.exists?(json)
        ios_devices(File.read(json))
      ensure
        File.delete?(json)
      end
    end

    private def copy_ios(name : String, path : String) : String
      source = "#{IOS_DIRECTORY}/#{name}"
      result = @runner.run("xcrun", ["devicectl", "device", "copy", "from", "--device", ios_device,
                                     "--domain-type", "appDataContainer", "--domain-identifier", @project.app_id,
                                     "--source", source, "--destination", path])
      raise Error.new("devicectl couldn't copy #{source}: #{(result.error + result.output).strip}") unless result.success? && File.exists?(path)
      "#{@project.app_id}:#{source}"
    end

    private def ios_device : String
      if device = @device
        return device
      end
      connected = ProfilePull.connected_ios_devices(@runner)
      return @device = connected.first if connected.size == 1
      raise Error.new(connected.empty? ? "No connected iPhone or iPad; connect one or pass --device UDID" : "Several iOS devices are connected (#{connected.join(", ")}); pass --device UDID")
    end

    private def list_simulator : Array(String)
      dir = File.join(simulator_container, IOS_DIRECTORY)
      return [] of String unless Dir.exists?(dir)
      Dir.children(dir)
    end

    private def copy_simulator(name : String, path : String) : String
      source = File.join(simulator_container, IOS_DIRECTORY, name)
      File.copy(source, path)
      source
    end

    private def simulator_container : String
      @simulator_container ||= begin
        result = @runner.run("xcrun", ["simctl", "get_app_container", @device || "booted", @project.app_id, "data"])
        raise Error.new("simctl found no #{@project.app_id} on the #{@device || "booted"} simulator: #{result.error.strip}") unless result.success?
        result.output.strip
      end
    end

    @simulator_container : String? = nil
  end
end
