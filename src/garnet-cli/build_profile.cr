require "json"
require "./project"
require "./host"
require "./report"

module Garnet::CLI
  # Raised for an invalid build profile document. Lists every problem, each
  # with a stable code and the path of the offending value.
  class ProfileError < Error
    getter problems : Array(Report::Problem)

    def initialize(@problems : Array(Report::Problem), label : String)
      super("#{label} is invalid:\n" + problems.map { |problem| "  - #{problem.path}: #{problem.message}" }.join('\n'))
    end
  end

  # Which project assets a build ships and how: *include* and *exclude* are
  # globs over asset paths (relative to an asset root, `/`-separated, with
  # `**` for any depth); a file ships when it matches an include and no
  # exclude. *compression* is `platform` (each asset's import settings for
  # the build's platform, such as BC7 or ASTC KTX2 textures) or `none` (the
  # source files as they are, a quicker build for testing).
  struct ContentRules
    COMPRESSION = {"platform", "none"}

    getter includes : Array(String)
    getter excludes : Array(String)
    getter compression : String

    def initialize(@includes = ["**"], @excludes = [] of String, @compression = "platform")
    end

    # Whether these rules ship everything as imported.
    def default? : Bool
      includes == ["**"] && excludes.empty? && compression == "platform"
    end

    # Whether asset path *path* ships.
    def ships?(path : String) : Bool
      path = path.gsub('\\', '/')
      includes.any? { |glob| ContentRules.match?(glob, path) } && excludes.none? { |glob| ContentRules.match?(glob, path) }
    end

    # Deletes the files under *dir* (a staged asset root) that don't ship,
    # and the folders left empty. Returns the removed asset paths, sorted.
    def filter(dir : String) : Array(String)
      return [] of String unless Dir.exists?(dir)
      removed = [] of String
      prune(dir, "", removed)
      removed.sort!
    end

    # Whether *path* matches *glob*: `*` within one folder, `**` across any
    # number of folders (`**/x` also matches `x` at the top), `?` one
    # character.
    def self.match?(glob : String, path : String) : Bool
      return true if glob == "**"
      return true if glob.starts_with?("**/") && match?(glob[3..], path)
      File.match?(glob, path)
    end

    private def prune(dir : String, prefix : String, removed : Array(String)) : Nil
      Dir.each_child(dir) do |name|
        full = File.join(dir, name)
        relative = prefix.empty? ? name : "#{prefix}/#{name}"
        if Dir.exists?(full) && !File.symlink?(full)
          prune(full, relative, removed)
          Dir.delete(full) if Dir.empty?(full)
        elsif !ships?(relative)
          File.delete(full)
          removed << relative
        end
      end
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "include", includes
        json.field "exclude", excludes
        json.field "compression", compression
      end
    end
  end

  # A saved build profile: everything that decides what one build of the
  # project makes, kept as a project document at
  # `release/profiles/<id>.profile.json` so the editor's Release mode, the
  # CLI (`garnet build --profile ID`) and CI build it identically.
  #
  # ```json
  # {
  #   "schema": 1,
  #   "label": "macOS release",
  #   "target": "desktop-metal",
  #   "os": "macos",
  #   "backend": "metal",
  #   "scene": "level.intro",
  #   "variant": "demo",
  #   "configuration": "release",
  #   "profiling": false,
  #   "defines": ["-Dskip_intro"],
  #   "content": {"include": ["**"], "exclude": ["dev/**"], "compression": "platform"},
  #   "output": {"package": true, "archive": "zip", "directory": "dist/macos"}
  # }
  # ```
  #
  # * `target` names a `garnet.project.json` target, which gives the
  #   platform, entry, shards and flags. `backend` (the renderer) overrides
  #   the target's.
  # * `os` (desktop targets): the desktop the build is for, `macos`,
  #   `windows` or `linux`; desktop builds compile on that OS (CI runs a
  #   runner per OS). `device` (iOS targets): `device` or `simulator`.
  # * `scene` overrides the startup scene (`scenes.start`).
  # * `variant` names a build variant, compiled in as
  #   `-Dgarnet_variant_<variant>` for `flag?` checks; `defines` adds
  #   compiler flags.
  # * `configuration` is `debug` or `release`; `profiling` builds an
  #   optimised player with the profile session recorder.
  # * `content` holds the `ContentRules`.
  # * `output.package` makes the platform's package (a signed macOS `.app`,
  #   a folder with the executable and its content on Windows and Linux; iOS
  #   apps, Android APKs and web pages are always packages);
  #   `output.archive` (`none` or `zip`) also zips it; `output.directory`
  #   (project-relative) is where it goes, by default
  #   `.garnet/release/output/<id>`.
  class BuildProfile
    SCHEMA_VERSION = 1
    # Where profiles live, relative to the project directory and /-separated
    # (the prefix of their document references).
    DIRECTORY = "release/profiles"
    SUFFIX    = ".profile.json"
    ID        = Project::TARGET

    KEYS           = {"$schema", "schema", "label", "target", "os", "device", "backend", "scene", "variant", "configuration", "profiling", "defines", "content", "output"}
    CONTENT_KEYS   = {"include", "exclude", "compression"}
    OUTPUT_KEYS    = {"package", "archive", "directory"}
    OSES           = {"macos", "windows", "linux"}
    DEVICES        = {"device", "simulator"}
    CONFIGURATIONS = {"debug", "release"}
    ARCHIVES       = {"none", "zip"}
    VARIANT        = "^[a-z0-9][a-z0-9_]*$"
    # The backends each desktop OS can render with.
    DESKTOP_BACKENDS = {
      "macos"   => {"gl", "metal", "vulkan"},
      "windows" => {"gl", "vulkan", "d3d12"},
      "linux"   => {"gl", "vulkan"},
    }

    getter id : String
    getter label : String
    getter target : String
    getter os : String?
    getter device : String?
    getter backend : String?
    getter scene : String?
    getter variant : String?
    getter configuration : String
    getter? profiling : Bool
    getter defines : Array(String)
    getter content : ContentRules
    getter? package : Bool
    getter archive : String
    getter directory : String?

    def initialize(@id, @target, *, label : String? = nil, @os = nil, @device = nil, @backend = nil, @scene = nil, @variant = nil,
                   @configuration = "release", @profiling = false, @defines = [] of String, @content = ContentRules.new,
                   @package = true, @archive = "none", @directory = nil)
      @label = label || @id
    end

    # Whether the build is optimised: a release or profiling build.
    def release? : Bool
      configuration == "release" || profiling?
    end

    # This profile with profiling on, for "Run with profiling".
    def with_profiling : BuildProfile
      BuildProfile.new(id, target, label: label, os: os, device: device, backend: backend, scene: scene, variant: variant,
        configuration: configuration, profiling: true, defines: defines, content: content, package: package?,
        archive: archive, directory: directory)
    end

    # The project target this profile builds, with its backend and the
    # profile's variant and defines applied.
    def resolve(project : Project) : ProjectTarget
      base = project.target(target)
      flags = base.flags + defines
      variant.try { |name| flags << "-Dgarnet_variant_#{name}" }
      base.with(backend: backend || base.backend, flags: flags.uniq)
    end

    # The desktop OS of a desktop build: `os`, else the host's.
    def desktop_os : String
      os || Host.os
    end

    # The platform of *project*'s target for this profile.
    def platform(project : Project) : String
      project.target(target).platform
    end

    # Where builds of this profile go (absolute).
    def output_directory(project : Project) : String
      project.path(directory || File.join(".garnet", "release", "output", id))
    end

    # The file holding profile *id* in *project*.
    def self.path(project : Project, id : String) : String
      File.join(project.dir, "release", "profiles", "#{id}#{SUFFIX}")
    end

    # The project-relative path of profile *id*, `/`-separated, as the
    # editor names the document.
    def self.reference(id : String) : String
      "#{DIRECTORY}/#{id}#{SUFFIX}"
    end

    # The profile id of a project-relative *reference*, or nil when it
    # isn't a profile path.
    def self.id_of(reference : String) : String?
      reference = reference.gsub('\\', '/')
      return unless reference.starts_with?("#{DIRECTORY}/") && reference.ends_with?(SUFFIX)
      id = reference[(DIRECTORY.size + 1)...-SUFFIX.size]
      id if Project.full_match?(id, ID)
    end

    # The ids of *project*'s saved profiles, sorted.
    def self.ids(project : Project) : Array(String)
      dir = File.join(project.dir, "release", "profiles")
      return [] of String unless Dir.exists?(dir)
      Dir.children(dir).compact_map do |name|
        next unless name.ends_with?(SUFFIX)
        id = name.rchop(SUFFIX)
        id if Project.full_match?(id, ID)
      end.sort!
    end

    # Loads profile *id* of *project*. Raises `Error` when there is none and
    # `ProfileError` when it is invalid.
    def self.load(project : Project, id : String) : BuildProfile
      file = path(project, id)
      unless Project.full_match?(id, ID) && File.file?(file)
        known = ids(project)
        raise Error.new("No build profile #{id.inspect} in #{DIRECTORY}; " +
                        (known.empty? ? "create one with `garnet release new NAME --target TARGET`" : "profiles are #{known.join(", ")}"))
      end
      parse(File.read(file), id, project, reference(id))
    end

    # Parses and validates *source*, raising `ProfileError` listing every
    # problem. With *project*, the target, backend and OS are checked
    # against it too.
    def self.parse(source : String | JSON::Any, id : String, project : Project? = nil, label : String = reference(id)) : BuildProfile
      tree = source.is_a?(String) ? parse_json(source, label) : source
      parser = Parser.new(tree, id, project)
      profile = parser.profile
      raise ProfileError.new(parser.problems, label) unless profile && parser.problems.empty?
      profile
    end

    # The problems of *tree* as profile *id* of *project* (empty when valid).
    def self.problems(tree : JSON::Any, id : String, project : Project? = nil) : Array(Report::Problem)
      parser = Parser.new(tree, id, project)
      parser.profile
      parser.problems
    end

    private def self.parse_json(source : String, label : String) : JSON::Any
      JSON.parse(source)
    rescue error : JSON::ParseException
      raise ProfileError.new([Report::Problem.new("invalid_json", "not valid JSON: #{error.message}", "")], label)
    end

    # A new profile document for *target* of *project*, with every field
    # set to its default so it reads as documentation.
    def self.template(project : Project, id : String, target : String? = nil, label : String? = nil) : JSON::Any
      chosen = project.target(target)
      document = {
        "schema"        => JSON::Any.new(SCHEMA_VERSION.to_i64),
        "label"         => JSON::Any.new(label || id),
        "target"        => JSON::Any.new(chosen.name),
        "configuration" => JSON::Any.new("release"),
        "profiling"     => JSON::Any.new(false),
        "defines"       => JSON::Any.new([] of JSON::Any),
        "content"       => JSON.parse(ContentRules.new.to_json),
        "output"        => JSON::Any.new({"package" => JSON::Any.new(true), "archive" => JSON::Any.new("none")}),
      }
      document["os"] = JSON::Any.new(Host.os) if chosen.platform == "desktop"
      document["device"] = JSON::Any.new("simulator") if chosen.ios?
      JSON::Any.new(document)
    end

    # Writes a new profile *id* (from `.template`) and returns its path.
    # Raises `Error` if it exists.
    def self.create(project : Project, id : String, target : String? = nil, label : String? = nil) : String
      raise Error.new("Profile names use lower-case letters, digits, '-' and '_': #{id.inspect}") unless Project.full_match?(id, ID)
      file = path(project, id)
      raise Error.new("Build profile #{id} already exists: #{file}") if File.exists?(file)
      document = template(project, id, target, label)
      parse(document, id, project)
      Dir.mkdir_p(File.dirname(file))
      File.write(file, document.to_pretty_json + "\n")
      file
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "id", id
        json.field "label", label
        json.field "target", target
        json.field "os", os
        json.field "device", device
        json.field "backend", backend
        json.field "scene", scene
        json.field "variant", variant
        json.field "configuration", configuration
        json.field "profiling", profiling?
        json.field "defines", defines
        json.field "content", content
        json.field "output" do
          json.object do
            json.field "package", package?
            json.field "archive", archive
            json.field "directory", directory
          end
        end
      end
    end

    # Reads a profile tree, collecting problems.
    private class Parser
      getter problems = [] of Report::Problem

      def initialize(@tree : JSON::Any, @id : String, @project : Project?)
      end

      def profile : BuildProfile?
        problem("invalid_value", "", "names use lower-case letters, digits, '-' and '_'") unless Project.full_match?(@id, ID)
        object = @tree.as_h? || return problem("invalid_json", "", "expected a JSON object")
        unknown(object, KEYS, "")
        schema = object["schema"]?
        unless schema.nil? || schema.as_i64? == SCHEMA_VERSION
          problem("unsupported_version", "schema", "expected #{SCHEMA_VERSION}")
        end
        target = string(object, "target", required: true)
        label = string(object, "label")
        os = choice(object, "os", OSES)
        device = choice(object, "device", DEVICES)
        backend = choice(object, "backend", ProjectTarget::BACKENDS)
        scene = string(object, "scene")
        variant = variant(object)
        configuration = choice(object, "configuration", CONFIGURATIONS) || "release"
        profiling = flag(object, "profiling", "profiling") || false
        defines = defines(object)
        content = content_rules(object["content"]?)
        package, archive, directory = output(object["output"]?)
        check_target(target, os, device, backend) if target
        return unless target
        BuildProfile.new(@id, target, label: label.try(&.presence), os: os, device: device, backend: backend, scene: scene.try(&.presence),
          variant: variant, configuration: configuration, profiling: profiling, defines: defines, content: content,
          package: package, archive: archive, directory: directory.try(&.presence))
      end

      private def variant(object : Hash(String, JSON::Any)) : String?
        variant = string(object, "variant")
        if variant && !Project.full_match?(variant, VARIANT)
          problem("invalid_value", "variant", "use lower-case letters, digits and '_' (it becomes -Dgarnet_variant_#{variant})")
        end
        variant
      end

      private def defines(object : Hash(String, JSON::Any)) : Array(String)
        defines = strings(object, "defines", "defines")
        defines.each_with_index do |define, index|
          problem("invalid_value", "defines.#{index}", "expected a -D compiler flag") unless define.starts_with?("-D") && define.size > 2
        end
        defines
      end

      # The renderers a *target* build for *os* can use.
      private def backends(target : ProjectTarget, os : String?)
        case target.platform
        when "desktop" then DESKTOP_BACKENDS[os || Host.os]
        when "ios"     then {"metal"}
        else                {"gl"}
        end
      end

      # Checks the target and what the profile says about it.
      private def check_target(name : String, os : String?, device : String?, backend : String?) : Nil
        project = @project || return
        target = project.targets[name]? || return problem("unknown_target", "target",
          "#{Project::FILENAME} has no target #{name.inspect}; targets are #{project.targets.keys.join(", ")}")
        problem("invalid_value", "os", "only desktop targets choose an OS; #{name} is #{target.platform}") if os && target.platform != "desktop"
        problem("invalid_value", "device", "only iOS targets choose a device; #{name} is #{target.platform}") if device && !target.ios?
        chosen = backend || target.backend
        allowed = backends(target, os)
        unless allowed.includes?(chosen)
          where = target.platform == "desktop" ? (os || Host.os) : target.platform
          problem("invalid_backend", backend ? "backend" : "target", "#{where} builds render with #{allowed.join(" or ")}, not #{chosen}")
        end
      end

      private def content_rules(node : JSON::Any?) : ContentRules
        return ContentRules.new if node.nil?
        object = node.as_h? || (problem("invalid_value", "content", "expected an object"); return ContentRules.new)
        unknown(object, CONTENT_KEYS, "content.")
        includes = object.has_key?("include") ? strings(object, "include", "content.include") : ["**"]
        problem("invalid_value", "content.include", "list at least one glob (** ships everything)") if includes.empty? && object.has_key?("include")
        excludes = strings(object, "exclude", "content.exclude")
        compression = choice(object, "compression", ContentRules::COMPRESSION, "content.") || "platform"
        globs(includes, "include")
        globs(excludes, "exclude")
        ContentRules.new(includes, excludes, compression)
      end

      private def globs(globs : Array(String), key : String) : Nil
        globs.each_with_index do |glob, index|
          next unless glob.empty? || glob.starts_with?('/') || glob.includes?('\\') || glob.split('/').includes?("..")
          problem("invalid_value", "content.#{key}.#{index}", "expected a relative /-separated glob such as dev/** or **/*.psd")
        end
      end

      private def output(node : JSON::Any?) : {Bool, String, String?}
        return {true, "none", nil} if node.nil?
        object = node.as_h? || (problem("invalid_value", "output", "expected an object"); return {true, "none", nil})
        unknown(object, OUTPUT_KEYS, "output.")
        package = flag(object, "package", "output.package")
        archive = choice(object, "archive", ARCHIVES, "output.") || "none"
        directory = string(object, "directory", "output.")
        if directory && (directory.empty? || Path[directory].absolute? || Path[directory].parts.includes?(".."))
          problem("invalid_value", "output.directory", "expected a path inside the project, such as dist/macos")
        end
        {package.nil? ? true : package, archive, directory}
      end

      private def unknown(object : Hash(String, JSON::Any), allowed, prefix : String) : Nil
        object.each_key do |key|
          problem("unknown_key", "#{prefix}#{key}", "unknown key; known: #{allowed.reject(&.starts_with?('$')).join(", ")}") unless allowed.includes?(key)
        end
      end

      private def string(object : Hash(String, JSON::Any), key : String, prefix = "", required = false) : String?
        value = object[key]?
        if value.nil? || value.raw.nil?
          problem("missing_property", "#{prefix}#{key}", "required") if required
          return
        end
        value.as_s? || (problem("invalid_value", "#{prefix}#{key}", "expected a string"); nil)
      end

      private def choice(object : Hash(String, JSON::Any), key : String, allowed, prefix = "") : String?
        value = string(object, key, prefix) || return
        return value if allowed.includes?(value)
        problem("invalid_value", "#{prefix}#{key}", "expected one of #{allowed.join(", ")}")
      end

      private def flag(object : Hash(String, JSON::Any), key : String, path : String) : Bool?
        value = object[key]?
        return if value.nil? || value.raw.nil?
        value.as_bool?.tap { |found| problem("invalid_value", path, "expected true or false") if found.nil? }
      end

      private def strings(object : Hash(String, JSON::Any), key : String, path : String) : Array(String)
        value = object[key]?
        return [] of String if value.nil? || value.raw.nil?
        items = value.as_a? || (problem("invalid_value", path, "expected a list of strings"); return [] of String)
        items.each_with_index.compact_map do |item, index|
          item.as_s? || (problem("invalid_value", "#{path}.#{index}", "expected a string"); nil)
        end.to_a
      end

      private def problem(code : String, path : String, message : String) : Nil
        @problems << Report::Problem.new(code, message, path)
        nil
      end
    end

    # The JSON Schema of profile documents, for the editor and agents.
    def self.schema : JSON::Any
      JSON.parse(JSON.build do |json|
        json.object do
          json.field "$schema", "https://json-schema.org/draft/2020-12/schema"
          json.field "$id", "https://garnet-engine.dev/schemas/build-profile.json"
          json.field "title", "Garnet build profile"
          json.field "type", "object"
          json.field "required", ["target"]
          json.field "additionalProperties", false
          json.field "properties" do
            json.object do
              json.field("$schema") { json.object { json.field "type", "string" } }
              json.field("schema") { json.object { json.field "const", SCHEMA_VERSION } }
              text(json, "label", "Name shown in the editor")
              text(json, "target", "A garnet.project.json target")
              enum_field(json, "os", OSES, "Desktop targets: the OS the build is for (default: the host)")
              enum_field(json, "device", DEVICES, "iOS targets: device or simulator")
              enum_field(json, "backend", ProjectTarget::BACKENDS, "Renderer; overrides the target's backend")
              text(json, "scene", "Startup scene (asset ID, GUID or path); overrides scenes.start")
              json.field "variant" do
                json.object do
                  json.field "type", "string"
                  json.field "pattern", VARIANT
                  json.field "description", "Build variant, compiled in as -Dgarnet_variant_<variant>"
                end
              end
              enum_field(json, "configuration", CONFIGURATIONS, "debug or release")
              json.field("profiling") { json.object { json.field "type", "boolean"; json.field "description", "Optimised build with the profile session recorder" } }
              json.field("defines") { string_list(json, "Extra -D compiler flags") }
              json.field "content" do
                json.object do
                  json.field "type", "object"
                  json.field "additionalProperties", false
                  json.field "properties" do
                    json.object do
                      json.field("include") { string_list(json, "Globs of asset paths that ship (default **)") }
                      json.field("exclude") { string_list(json, "Globs of asset paths left out") }
                      enum_field(json, "compression", ContentRules::COMPRESSION, "platform: import settings per platform; none: source files")
                    end
                  end
                end
              end
              json.field "output" do
                json.object do
                  json.field "type", "object"
                  json.field "additionalProperties", false
                  json.field "properties" do
                    json.object do
                      json.field("package") { json.object { json.field "type", "boolean"; json.field "description", "Make the platform package" } }
                      enum_field(json, "archive", ARCHIVES, "Also zip the output")
                      text(json, "directory", "Project-relative output folder (default .garnet/release/output/<id>)")
                    end
                  end
                end
              end
            end
          end
        end
      end)
    end

    private def self.text(json : JSON::Builder, key : String, description : String) : Nil
      json.field(key) { json.object { json.field "type", "string"; json.field "description", description } }
    end

    private def self.enum_field(json : JSON::Builder, key : String, values, description : String) : Nil
      json.field(key) { json.object { json.field "enum", values.to_a; json.field "description", description } }
    end

    private def self.string_list(json : JSON::Builder, description : String) : Nil
      json.object do
        json.field "type", "array"
        json.field("items") { json.object { json.field "type", "string" } }
        json.field "description", description
      end
    end
  end
end
