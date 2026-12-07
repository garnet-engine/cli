require "http/server"
require "./bundle"
require "./build_record"

module Garnet::CLI
  # Builds a project with a saved `BuildProfile` and records the build in
  # the project's history (`BuildRecord`): the log as it runs, then a
  # `BuildReport` with the result, source-linked compiler diagnostics,
  # warnings, prerequisite checks, the size breakdown and timings.
  #
  # `garnet build --profile ID` runs it, and the editor's Release mode runs
  # that command, so a profile builds the same way from the editor, the
  # command line and CI.
  #
  # A validation build (*validate*) runs the prerequisite checks and
  # type-checks the program as the build would compile it
  # (`Builder#check`), without generating code, packaging or writing output.
  class ProfileBuild
    getter project : Project
    getter profile : BuildProfile
    getter id : String
    getter? validate : Bool

    # *workspace* is the Garnet checkout (by default the project's, see
    # `Context.root`); *checks*, when given, replaces the prerequisite
    # checks (specs use it to stand in for this machine).
    def initialize(@project : Project, @profile : BuildProfile, *, @validate : Bool = false, id : String? = nil,
                   @output : IO = STDERR, @workspace : Workspace? = nil,
                   @checks : Proc(Array(Prerequisites::Check))? = nil)
      @id = id || BuildRecord.new_id(@profile.id)
      raise Error.new("Invalid build id #{@id.inspect}") unless BuildRecord.valid_id?(@id)
    end

    # The CLI command that runs this build.
    def command : Array(String)
      arguments = ["garnet", "build", "--project", project.dir, "--profile", profile.id]
      arguments << "--validate" if validate?
      arguments << "--profiling" if profile.profiling?
      arguments
    end

    # Runs the build and returns its report. Failures are recorded, not
    # raised: check `BuildReport#status`.
    def run : BuildReport
      started = Time.instant
      directory = BuildRecord.path(project, id)
      Dir.mkdir_p(directory)
      target = profile.resolve(project)
      report = BuildReport.new(id, profile.id, profile.label, project.name, target.name, target.platform,
        target.platform == "desktop" ? profile.desktop_os : nil, target.ios? ? (profile.device || "device") : nil,
        target.backend, profile.configuration, profile.profiling?, validate?, "running", Time.local.to_rfc3339)
      report.command = command
      BuildRecord.write(project, report)
      log_path = File.join(directory, BuildRecord::LOG)
      builder = nil
      File.open(log_path, "w") do |log|
        log.sync = true
        output = IO::MultiWriter.new(log, @output)
        begin
          builder = attempt(report, target, directory, output)
        rescue error : Error
          output.puts "garnet: #{error.message}"
          report.status = "failed"
          log.flush
          report.problems = Report.compiler_errors(File.read(log_path).scrub)
          report.problems = [Report::Problem.new("build_failed", error.message || "The build failed")] if report.problems.empty?
        end
      end
      report.warnings = Report.warnings(File.read(log_path).scrub)
      report.seconds = (Time.instant - started).total_seconds.round(2)
      if (found = builder) && !validate? && target.platform == "desktop"
        file = found.timings_path(profile.release?)
        report.timings = JSON.parse(File.read(file)) if File.file?(file)
      end
      BuildRecord.write(project, report)
      report
    end

    # Checks prerequisites, then type-checks or builds into *report*;
    # returns the builder, nil when a prerequisite blocked the build.
    private def attempt(report : BuildReport, target : ProjectTarget, directory : String, output : IO) : Builder?
      workspace = @workspace || Workspace.open(Context.root(project.dir, project))
      report.checks = @checks.try(&.call) || Prerequisites.new(project, profile, workspace_root: workspace.root).checks
      blocking = report.checks.select(&.blocking?)
      unless blocking.empty?
        blocking.each { |check| output.puts "garnet: #{check.name}: #{check.message}#{check.hint.try { |hint| " (#{hint})" }}" }
        report.status = "blocked"
        report.problems = blocking.map { |check| Report::Problem.new(check.code, "#{check.name}: #{check.message}", "checks.#{check.name}") }
        return
      end
      builder = configure(Builder.new(project, target, Context.new(workspace, output)))
      if validate?
        builder.check(profile.release?)
      else
        File.delete?(builder.timings_path(profile.release?))
        built = produce(builder, target, directory)
        report.output = built
        report.archive = archive(built, output) if profile.archive == "zip"
        report.size = measure(built, target)
      end
      report.status = "succeeded"
      builder
    end

    private def configure(builder : Builder) : Builder
      builder.compiler_json = true
      builder.timings = builder.target.platform == "desktop"
      builder.profiling = profile.profiling?
      builder.ios_simulator = profile.device == "simulator"
      builder.content_rules = profile.content
      profile.scene.try { |scene| builder.environment_overrides["GARNET_BUILD_SCENE"] = scene }
      builder
    end

    # Builds and packages into the profile's output folder; returns the output.
    private def produce(builder : Builder, target : ProjectTarget, record : String) : String
      folder = profile.output_directory(project)
      Dir.mkdir_p(folder)
      release = profile.release?
      case target.platform
      when "ios"
        app = File.join(folder, "#{project.executable}.app")
        FileUtils.rm_rf(app)
        builder.build_ios(release, app, profile.device == "simulator")
      when "android"
        AndroidBuild.new(builder).build(release, File.join(folder, "#{project.executable}.apk"))
      when "web"
        web = Builder.new(project, web_target(target, record), builder.context)
        configure(web).build_web(release, File.join(folder, "web"))
      else
        staged = builder.build(release, File.join(record, "staging", project.executable))
        if profile.package? && profile.desktop_os == "macos"
          Bundler.new(builder).bundle(File.join(folder, "#{project.name}.app"), staged, replace: true)
        elsif profile.package?
          Packager.folder(builder, staged, File.join(folder, project.executable))
        else
          Packager.executable(staged, folder)
        end
      end
    end

    # The web target with its preloaded folders filtered by the content
    # rules, staged under the build's record.
    private def web_target(target : ProjectTarget, record : String) : ProjectTarget
      rules = profile.content
      return target if rules.default?
      preload = target.preload.map_with_index do |item, index|
        source, _, destination = item.partition('@')
        path = project.path(source)
        next item unless Dir.exists?(path)
        staged = File.join(record, "preload", index.to_s)
        FileUtils.rm_rf(staged)
        Bundler.copy_tree(path, staged)
        rules.filter(staged)
        "#{staged}@#{destination}"
      end
      target.with(preload: preload)
    end

    private def archive(output : String, log : IO) : String
      zip = "#{output.rchop('/')}.zip"
      Packager.zip(output, zip, log)
      zip
    end

    private def measure(output : String, target : ProjectTarget) : SizeReport
      roots = project.asset_roots.map { |root| File.basename(root) }
      report = SizeReport.measure(output, roots, project.executable)
      if target.platform == "desktop" && !profile.package?
        # A bare executable reads its content from the project.
        report.add_assets(project.asset_roots.map { |root| project.path(root) }, profile.content)
      end
      report
    end
  end

  # Desktop packages besides macOS bundles, and archives.
  module Packager
    # A Windows or Linux package: a folder *destination* with the
    # executable *staged* (and the DLLs deployed beside it), the project
    # file the runtime reads, the content (`Bundler#stage_content`, which
    # applies the content rules) and the shards' license notices. The
    # runtime finds the project file beside the executable.
    def self.folder(builder : Builder, staged : String, destination : String) : String
      FileUtils.rm_rf(destination)
      Dir.mkdir_p(destination)
      File.copy(staged, File.join(destination, File.basename(staged)))
      Dir.children(File.dirname(staged)).each do |name|
        next unless name.downcase.ends_with?(".dll")
        File.copy(File.join(File.dirname(staged), name), File.join(destination, name))
      end
      bundler = Bundler.new(builder)
      bundler.stage_content(destination)
      project = builder.project
      source = project.path(Project::FILENAME)
      File.write(File.join(destination, Project::FILENAME), Android.runtime_project(File.read(source), builder.target.name))
      Notices.collect(builder.graph.shards, File.join(destination, "Licenses"))
      destination
    end

    # A bare executable: *staged* (with its debug symbols and DLLs) copied
    # into *directory*. Returns the copied executable.
    def self.executable(staged : String, directory : String) : String
      destination = File.join(directory, File.basename(staged))
      FileUtils.rm_rf(destination)
      File.copy(staged, destination)
      symbols = "#{staged}.dSYM"
      if Dir.exists?(symbols)
        FileUtils.rm_rf("#{destination}.dSYM")
        FileUtils.cp_r(symbols, "#{destination}.dSYM")
      end
      Dir.children(File.dirname(staged)).each do |name|
        next unless name.downcase.ends_with?(".dll") || name.downcase.ends_with?(".pdb")
        File.copy(File.join(File.dirname(staged), name), File.join(directory, name))
      end
      destination
    end

    # The command that zips *source* (a file or folder) into *zip*.
    def self.zip_command(source : String, zip : String, os : String = Host.os) : {String, Array(String), String}
      parent, name = File.dirname(source), File.basename(source)
      case os
      when "macos"   then {"ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", source, zip], parent}
      when "windows" then {"tar", ["-a", "-c", "-f", zip, name], parent}
      else                {"zip", ["-qry", zip, name], parent}
      end
    end

    # Zips *source* into *zip*, replacing it.
    def self.zip(source : String, zip : String, log : IO) : Nil
      File.delete?(zip)
      command, arguments, directory = zip_command(source, zip)
      log.puts "garnet: archiving #{File.basename(source)} to #{zip}"
      status = Process.run(command, arguments, chdir: directory, output: log, error: log)
      raise Error.new("#{command} could not archive #{source}") unless status.success?
    rescue error : File::NotFoundError
      raise Error.new("Cannot run #{command}: #{error.message}")
    end
  end

  # Runs a recorded build: a desktop executable or package on this
  # machine, an iOS app in the booted simulator (or on a connected device
  # through `devicectl`), an Android APK through `adb`, or a web build from
  # a local web server.
  class Launcher
    def initialize(@project : Project, @report : BuildReport, @log : IO = STDERR)
    end

    # The executable a desktop build starts.
    def self.executable(output : String, executable : String) : String
      if output.ends_with?(".app") && Dir.exists?(output)
        File.join(output, "Contents", "MacOS", executable)
      elsif Dir.exists?(output)
        Host.executable(File.join(output, executable))
      else
        output
      end
    end

    # Starts the build with *arguments* and waits for it; returns its exit
    # status. A profiling build records its session to *session*.
    def run(arguments : Array(String) = [] of String, session : String? = nil) : Int32
      report = @report
      raise Error.new("Build #{report.id} #{report.status}; only successful builds run") unless report.succeeded?
      raise Error.new("Build #{report.id} was a validation build, which makes no output") if report.validation?
      output = report.output || raise Error.new("Build #{report.id} has no output")
      raise Error.new("The output of build #{report.id} is gone: #{output}") unless File.exists?(output)
      raise Error.new("Only profiling builds record a session; build with --profiling") if session && !report.profiling?
      case report.platform
      when "desktop" then desktop(output, arguments, session)
      when "ios"     then ios(output)
      when "android" then android(output)
      when "web"     then web(output)
      else                raise Error.new("Cannot run #{report.platform} builds")
      end
    end

    private def desktop(output : String, arguments : Array(String), session : String?) : Int32
      os = @report.os || Host.os
      raise Error.new("This #{os} build runs on #{os}; this machine runs #{Host.os}") unless os == Host.os
      executable = Launcher.executable(output, @project.executable)
      packaged = executable != output
      environment = {} of String => String
      environment["GARNET_PROJECT"] = @project.dir unless packaged
      if session
        Dir.mkdir_p(File.dirname(session))
        environment["GARNET_PROFILE"] = session
      end
      @log.puts "garnet: running #{executable}"
      child = Process.new(executable, arguments, env: environment, chdir: packaged ? File.dirname(executable) : @project.dir,
        input: Process::Redirect::Inherit, output: @log, error: @log)
      {% unless flag?(:win32) %}
        Signal::TERM.trap do
          child.terminate(graceful: true) unless child.terminated?
        rescue RuntimeError
        end
      {% end %}
      status = begin
        child.wait
      ensure
        {% unless flag?(:win32) %}
          Signal::TERM.reset
        {% end %}
      end
      if session
        @log.puts File.exists?(session) ? "garnet: profile session: #{session}" : "garnet: no profile session was written to #{session}"
      end
      status.exit_code? || 1
    end

    private def ios(app : String) : Int32
      if @report.device == "simulator"
        step("xcrun", ["simctl", "install", "booted", app], "Boot a simulator first: open -a Simulator (or xcrun simctl boot DEVICE)")
        step("xcrun", ["simctl", "launch", "--console-pty", "--terminate-running-process", "booted", @project.app_id], nil)
      else
        devices = capture("xcrun", ["devicectl", "list", "devices", "--hide-default-columns", "--columns", "Identifier", "--hide-headers"])
        device = devices.lines.map(&.strip).find(&.presence) ||
                 raise Error.new("No iOS device is connected; connect and pair one (xcrun devicectl list devices)")
        step("xcrun", ["devicectl", "device", "install", "app", "--device", device, app], "Sign the app for this device (GARNET_IOS_SIGN_IDENTITY, GARNET_IOS_PROVISION)")
        step("xcrun", ["devicectl", "device", "process", "launch", "--console", "--device", device, @project.app_id], nil)
      end
      0
    end

    private def android(apk : String) : Int32
      adb = Android.sdk.try { |sdk| File.join(sdk, "platform-tools", Host::WINDOWS ? "adb.exe" : "adb") }
      adb = "adb" unless adb && File.exists?(adb)
      step(adb, ["install", "-r", apk], "Connect a device with USB debugging, or start an emulator")
      step(adb, ["shell", "am", "start", "-W", "-n", "#{@project.app_id}/android.app.NativeActivity"], nil)
      0
    end

    # Serves the web build on a local port and opens it in the browser,
    # until the process is stopped.
    private def web(directory : String) : Int32
      MIME.register(".wasm", "application/wasm")
      server = HTTP::Server.new([HTTP::StaticFileHandler.new(directory, directory_listing: false)])
      address = server.bind_tcp("127.0.0.1", 0)
      url = "http://#{address}/"
      @log.puts "garnet: serving #{directory} at #{url}"
      opener = {% if flag?(:darwin) %} {"open", [url]} {% elsif flag?(:win32) %} {"cmd", ["/c", "start", url]} {% else %} {"xdg-open", [url]} {% end %}
      Process.run(opener[0], opener[1]) rescue nil
      server.listen
      0
    end

    private def step(command : String, arguments : Array(String), hint : String?) : Nil
      status = Process.run(command, arguments, output: @log, error: @log)
      return if status.success?
      raise Error.new("#{command} #{arguments.first(2).join(" ")} failed#{hint.try { |text| ": #{text}" }}")
    rescue error : File::NotFoundError
      raise Error.new("Cannot run #{command}: #{error.message}")
    end

    private def capture(command : String, arguments : Array(String)) : String
      io = IO::Memory.new
      Process.run(command, arguments, output: io, error: @log)
      io.to_s
    rescue error : File::NotFoundError
      raise Error.new("Cannot run #{command}: #{error.message}")
    end
  end
end
