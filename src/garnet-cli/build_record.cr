require "json"
require "compress/zip"
require "file_utils"
require "./build_profile"
require "./prerequisites"
require "./report"

module Garnet::CLI
  # Where an output's bytes go: code (executables, libraries, WebAssembly),
  # assets (the project content the build ships) and everything else.
  class SizeReport
    include JSON::Serializable

    # How many of the largest files `#files` lists.
    LIMIT = 200
    # Extensions of code files: libraries, WebAssembly and its loader.
    CODE_EXTENSIONS = {".dylib", ".so", ".dll", ".exe", ".wasm", ".js", ".a"}

    record Entry, path : String, bytes : Int64, category : String, kind : String do
      include JSON::Serializable
    end

    getter total : Int64 = 0_i64
    getter code : Int64 = 0_i64
    getter assets : Int64 = 0_i64
    getter other : Int64 = 0_i64
    # Asset bytes by kind (the file extension without its dot, or `other`).
    getter kinds : Hash(String, Int64) = {} of String => Int64
    # The largest files, largest first.
    getter files : Array(Entry) = [] of Entry
    # How many files the output holds.
    getter count : Int32 = 0

    def initialize
    end

    # Measures *output* (a file, folder, `.app` or `.apk`): *asset_roots*
    # are the folder names assets are staged under inside the package
    # (relative to its content folder) and *executable* the player's name.
    def self.measure(output : String, asset_roots : Array(String), executable : String) : SizeReport
      report = new
      if output.ends_with?(".apk") && File.file?(output)
        Compress::Zip::File.open(output) do |zip|
          zip.entries.each do |entry|
            next if entry.dir?
            content = entry.filename.starts_with?("assets/") ? entry.filename[7..] : nil
            report.add(entry.filename, entry.uncompressed_size.to_i64, classify(entry.filename, content, asset_roots, executable))
          end
        end
      elsif File.file?(output)
        report.add(File.basename(output), File.size(output).to_i64, "code")
      elsif Dir.exists?(output)
        content_prefix = File.exists?(File.join(output, "Contents", "Info.plist")) ? "Contents/Resources/" : ""
        walk(output, "") do |relative, bytes, executable_bit|
          content = relative.starts_with?(content_prefix) ? relative[content_prefix.size..] : nil
          category = classify(relative, content, asset_roots, executable)
          category = "code" if category == "other" && executable_bit && !relative.includes?("/Resources/")
          report.add(relative, bytes, category)
        end
      end
      report.finish
    end

    # Adds the asset files under each of *roots* (absolute), as a build that
    # reads its content from the project directory does.
    def add_assets(roots : Array(String), rules : ContentRules) : self
      roots.each do |root|
        next unless Dir.exists?(root)
        SizeReport.walk(root, "") do |relative, bytes, _executable|
          next if relative.ends_with?(".garnet.json") || !rules.ships?(relative)
          add("#{File.basename(root)}/#{relative}", bytes, "assets")
        end
      end
      finish
    end

    protected def add(path : String, bytes : Int64, category : String) : Nil
      @total += bytes
      @count += 1
      case category
      when "code"   then @code += bytes
      when "assets" then @assets += bytes
      else               @other += bytes
      end
      kind = File.extname(path).lchop('.').downcase.presence || "other"
      @kinds[kind] = (@kinds[kind]? || 0_i64) + bytes if category == "assets"
      @files << Entry.new(path, bytes, category, kind)
    end

    protected def finish : self
      @files.sort_by! { |entry| {-entry.bytes, entry.path} }
      @files = @files.first(LIMIT)
      self
    end

    private def self.classify(path : String, content : String?, asset_roots : Array(String), executable : String) : String
      name = File.basename(path)
      return "assets" if content && asset_roots.any? { |root| content.starts_with?("#{root}/") }
      # A web build's preloaded files.
      return "assets" if File.extname(name) == ".data"
      return "code" if CODE_EXTENSIONS.includes?(File.extname(name).downcase)
      return "code" if name == executable || name == "#{executable}.exe" || path.includes?("/MacOS/") || path.includes?("/Frameworks/")
      return "code" if path.starts_with?("lib/") && name.ends_with?(".so")
      "other"
    end

    protected def self.walk(dir : String, prefix : String, &block : String, Int64, Bool ->) : Nil
      Dir.each_child(dir) do |name|
        path = File.join(dir, name)
        relative = prefix.empty? ? name : "#{prefix}/#{name}"
        next if File.symlink?(path)
        if Dir.exists?(path)
          walk(path, relative, &block)
        elsif File.file?(path)
          info = File.info(path)
          block.call(relative, info.size.to_i64, info.permissions.owner_execute?)
        end
      end
    end
  end

  # The record of one build: what was built and how, whether it worked, its
  # diagnostics, prerequisite checks, size breakdown and timings. Written
  # as `report.json` beside the build's `build.log` (see `BuildRecord`).
  class BuildReport
    include JSON::Serializable

    VERSION = 1

    property version : Int32 = VERSION
    property id : String
    property profile : String
    property label : String
    property project : String
    property target : String
    property platform : String
    property os : String?
    property device : String?
    property backend : String
    property configuration : String
    property? profiling : Bool
    # Whether this was a validation build (type-checked, nothing written).
    property? validation : Bool
    # `running`, `succeeded`, `failed`, `blocked` (a prerequisite failed)
    # or `cancelled`.
    property status : String
    property started_at : String
    property seconds : Float64 = 0.0
    # The built package or executable.
    property output : String?
    # The zip of the output, when the profile archives it.
    property archive : String?
    property problems : Array(Report::Problem) = [] of Report::Problem
    property warnings : Array(Report::Problem) = [] of Report::Problem
    property checks : Array(Prerequisites::Check) = [] of Prerequisites::Check
    property size : SizeReport?
    property timings : JSON::Any?
    # The CLI command that builds the same thing.
    property command : Array(String) = [] of String

    def initialize(@id, @profile, @label, @project, @target, @platform, @os, @device, @backend, @configuration, @profiling,
                   @validation, @status, @started_at)
    end

    def succeeded? : Bool
      status == "succeeded"
    end
  end

  # A project's build history: one folder per build under
  # `.garnet/release/builds/<id>`, holding `build.log` as the build runs and
  # `report.json` once it ends. Ids sort by time:
  # `<profile>-<yyyymmdd>-<hhmmss>-<milliseconds>-<4 hex>`.
  module BuildRecord
    DIRECTORY = File.join(".garnet", "release", "builds")
    LOG       = "build.log"
    REPORT    = "report.json"

    # The history folder of *project*.
    def self.directory(project : Project) : String
      project.path(DIRECTORY)
    end

    # The folder of build *id*.
    def self.path(project : Project, id : String) : String
      raise Error.new("Invalid build id #{id.inspect}") unless valid_id?(id)
      File.join(directory(project), id)
    end

    def self.valid_id?(id : String) : Bool
      Project.full_match?(id, "^[a-z0-9][a-z0-9_-]*$")
    end

    # A new id for a build of *profile* at *time*.
    def self.new_id(profile : String, time : Time = Time.local) : String
      "#{profile}-#{time.to_s("%Y%m%d-%H%M%S-%L")}-#{Random::Secure.hex(2)}"
    end

    # The ids of recorded builds, newest first, of *profile* only when given.
    def self.ids(project : Project, profile : String? = nil) : Array(String)
      dir = directory(project)
      return [] of String unless Dir.exists?(dir)
      ids = Dir.children(dir).select { |name| valid_id?(name) && Dir.exists?(File.join(dir, name)) }
      ids.select! { |id| id.starts_with?("#{profile}-") && id[(profile.size + 1)..].matches?(/\A\d{8}-\d{6}-\d{3}-[0-9a-f]{4}\z/) } if profile
      ids.sort_by! { |id| id[-20..]? || id }.reverse!
    end

    # The report of build *id*; nil while it has none (it is running, or
    # its process was stopped before it wrote one).
    def self.report?(project : Project, id : String) : BuildReport?
      file = File.join(path(project, id), REPORT)
      return unless File.file?(file)
      BuildReport.from_json(File.read(file))
    rescue JSON::ParseException | JSON::SerializableError
      nil
    end

    # The report of build *id*; raises `Error` when there is none.
    def self.report(project : Project, id : String) : BuildReport
      report?(project, id) || raise Error.new("No report for build #{id}")
    end

    # The newest finished report, of *profile* when given.
    def self.latest(project : Project, profile : String? = nil) : BuildReport?
      ids(project, profile).each do |id|
        report = report?(project, id)
        return report if report && report.status != "running"
      end
      nil
    end

    # The log of build *id* ("" before it starts).
    def self.log(project : Project, id : String) : String
      file = File.join(path(project, id), LOG)
      File.file?(file) ? File.read(file).scrub : ""
    end

    # Writes *report* to its build folder.
    def self.write(project : Project, report : BuildReport) : Nil
      dir = path(project, report.id)
      Dir.mkdir_p(dir)
      temporary = File.join(dir, "#{REPORT}.tmp")
      File.write(temporary, report.to_pretty_json + "\n")
      File.rename(temporary, File.join(dir, REPORT))
    end

    # Marks a build whose process was stopped as cancelled, keeping what
    # its report already says. Returns the report.
    def self.cancel(project : Project, id : String) : BuildReport?
      report = report?(project, id) || return
      return report unless report.status == "running"
      report.status = "cancelled"
      write(project, report)
      report
    end

    # Deletes build *id*'s record (not its output).
    def self.delete(project : Project, id : String) : Nil
      FileUtils.rm_rf(path(project, id))
    end
  end
end
