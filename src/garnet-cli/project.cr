require "json"
require "./manifest"
require "./editor_profile"

module Garnet::CLI
  # Raised when a garnet.project.json is unreadable or invalid. Lists every problem found.
  class ProjectError < Error
    getter problems : Array(String)

    def initialize(@problems : Array(String), file : String)
      super("#{file} is invalid:\n" + problems.map { |problem| "  - #{problem}" }.join('\n'))
    end
  end

  # A build target in a project: which platform and graphics backend, with
  # extra shards and compiler flags.
  class ProjectTarget
    PLATFORMS    = {"desktop", "ios", "web", "android"}
    BACKENDS     = {"gl", "vulkan", "metal", "d3d12"}
    WINDOW_HOSTS = {"auto", "appkit", "win32", "wayland", "sdl3", "glfw"}
    # Android: `android:screenOrientation` values a target may request.
    ORIENTATIONS = {"unspecified", "landscape", "portrait", "sensorLandscape", "sensorPortrait", "fullSensor", "userLandscape", "userPortrait"}
    # Android: the oldest API level Garnet builds for (Android 10).
    MINIMUM_ANDROID_API = 29

    getter name : String
    # `desktop` (the host OS through GLFW or AppKit), `ios`, `web`
    # (WebAssembly and WebGL2 through Emscripten and the `web` package), or
    # `android` (an arm64 NativeActivity APK with GLES 3).
    getter platform : String
    # `gl`, `vulkan`, `metal` or `d3d12`. The build defines `-Dgarnet_backend_<backend>`.
    getter backend : String
    # Overrides the project entry file, relative to the project directory.
    getter entry : String?
    # Shards this target needs in addition to the project's.
    getter dependencies : Array(String)
    # Extra `crystal build` arguments, usually `-D` flags.
    getter flags : Array(String)
    # Extra linker flags, each passed as `--link-flags`.
    getter link_flags : Array(String)
    # iOS: Info.plist to install in the app.
    getter info_plist : String?
    # iOS: Objective-C host compiled into the app. Android: a C
    # NativeActivity host replacing the engine's `native/android/host.c`.
    getter host : String?
    # iOS: frameworks to link.
    getter frameworks : Array(String)
    # iOS and Android: extra link inputs (archives, sources or `-l` flags).
    getter link : Array(String)
    # iOS: minimum OS version. Android: minimum API level (`minSdkVersion`).
    getter deployment_target : String
    # Web: files bundled into the page's virtual file system, each
    # `SOURCE@DESTINATION` with *SOURCE* relative to the project directory.
    getter preload : Array(String)
    # Web: the page title (the project name by default).
    getter title : String?
    # Web: a custom Emscripten shell page instead of the web package's.
    getter shell : String?
    # Android: the API level the app targets (`targetSdkVersion`).
    getter target_sdk : Int32
    # Android: the activity's `screenOrientation`.
    getter orientation : String
    # Android: an AndroidManifest.xml used instead of the generated one.
    getter manifest : String?
    # Desktop windowing host: `auto`, `appkit`, `win32`, `wayland`, `sdl3`, or `glfw`.
    getter window_host : String

    def initialize(@name, @platform = "desktop", @backend = "gl", @entry = nil,
                   @dependencies = [] of String, @flags = [] of String, @link_flags = [] of String,
                   @info_plist = nil, @host = nil, @frameworks = [] of String, @link = [] of String,
                   @deployment_target = "18.0", @preload = [] of String, @title = nil, @shell = nil,
                   @target_sdk = 35, @orientation = "unspecified", @manifest = nil,
                   @window_host = "auto")
    end

    # The minimum OS version a target on *platform* gets by default.
    def self.default_deployment_target(platform : String) : String
      platform == "android" ? MINIMUM_ANDROID_API.to_s : "18.0"
    end

    # The flag that names this target's backend to `flag?` checks.
    def backend_flag : String
      "-Dgarnet_backend_#{backend}"
    end

    # Resolves `"auto"` to the concrete desktop window host for the current OS
    # and graphics backend (`appkit` for macOS Metal, `win32` on Windows,
    # `wayland` on Linux when `WAYLAND_DISPLAY` is set, else `glfw`).
    def resolved_window_host : String
      return window_host unless window_host == "auto"
      {% if flag?(:darwin) %}
        backend == "metal" ? "appkit" : "glfw"
      {% elsif flag?(:win32) %}
        "win32"
      {% elsif flag?(:linux) %}
        ENV["WAYLAND_DISPLAY"]?.presence ? "wayland" : "glfw"
      {% else %}
        "glfw"
      {% end %}
    end

    # The compile-time `-D` flag selecting this target's desktop window host.
    def host_flag : String
      "-Dgarnet_host_#{resolved_window_host}"
    end

    # The `garnet-platform-*` shard implementing this target's window host.
    def host_shard : String
      "garnet-platform-#{resolved_window_host}"
    end

    def ios? : Bool
      platform == "ios"
    end

    def web? : Bool
      platform == "web"
    end

    def android? : Bool
      platform == "android"
    end

    # Android: the minimum API level as a number.
    def min_sdk : Int32
      deployment_target.to_i? || MINIMUM_ANDROID_API
    end

    # A copy of this target with *name*, *backend*, *flags*, *preload*, and
    # *window_host* in place of its own, for a build profile's renderer,
    # variant, defines, filtered web content, or editor defaults.
    def with(*, name : String = @name, backend : String = @backend, flags : Array(String) = @flags,
             preload : Array(String) = @preload, window_host : String = @window_host) : ProjectTarget
      ProjectTarget.new(name, @platform, backend, @entry, @dependencies, flags, @link_flags, @info_plist, @host, @frameworks,
        @link, @deployment_target, preload, @title, @shell, @target_sdk, @orientation, @manifest, window_host)
    end
  end

  # A garnet.project.json: what a game is, where its code and content live,
  # and how to build it for each target. See docs/project.md.
  class Project
    FILENAME = "garnet.project.json"
    # The schema version this tool reads. Bump on incompatible changes.
    SCHEMA_VERSION = 1
    # Prefix of the synthetic shard name that stands for a project in a dependency graph.
    ROOT_PREFIX = "project:"

    KEYS        = {"$schema", "schema", "name", "app_id", "version", "build", "executable", "entry", "handlers", "components", "plugins", "editor", "garnet", "dependencies", "assets", "resources", "scenes", "icon", "specs", "targets", "default_target", "permissions"}
    TARGET_KEYS = {"platform", "backend", "window_host", "entry", "dependencies", "flags", "link_flags", "info_plist", "host", "frameworks", "link", "deployment_target",
                   "preload", "title", "shell", "target_sdk", "orientation", "manifest"}
    EDITOR_KEYS = {"entry", "dependencies", "flags", "plugins", "profiles", "profile"}
    # Platform permissions a project can opt into under `permissions`, each
    # with the usage description shown when the system asks the player.
    PERMISSIONS = {"microphone"}
    # Keys of one `editor.profiles` entry.
    PROFILE_KEYS = {"label", "modes", "plugins"}
    # Value formats, shared by the parser and `ProjectSchema`.
    APP_ID     = "^[A-Za-z][A-Za-z0-9-]*(\\.[A-Za-z0-9-]+)+$"
    VERSION    = "^\\d+\\.\\d+\\.\\d+$"
    BUILD      = "^\\d+(\\.\\d+)*$"
    EXECUTABLE = "^[A-Za-z0-9][A-Za-z0-9_.-]*$"
    TARGET     = "^[a-z0-9][a-z0-9_-]*$"
    PROFILE    = "^[a-z0-9][a-z0-9_-]*$"

    # Whether all of *text* matches *pattern*, one of the `^...$` formats
    # above (anchored strictly, unlike `$`, which accepts a trailing newline).
    def self.full_match?(text : String, pattern : String) : Bool
      text.matches?(Regex.new("\\A(?:#{pattern[1...-1]})\\z"))
    end

    # Directory containing the project file. Absolute.
    getter dir : String
    getter name : String
    # Reverse-DNS bundle identifier.
    getter app_id : String
    getter version : String
    # Build number, CFBundleVersion.
    getter build : String
    # Executable file name inside a bundle.
    getter executable : String
    # Program entry file, relative to `dir`. Empty when using the synthesized default runner.
    getter entry : String
    # Optional Crystal handler files (defining `@[SceneData::Component]` / `@[SceneData::Action]`)
    # automatically required by synthesized `garnet run` and `garnet edit` runners.
    getter handlers : Array(String)
    # Optional Crystal component files or directories (e.g. `src/components`)
    # hot-loaded dynamically into the editor without rebuilding it.
    getter components : Array(String)
    # Optional Crystal gameplay plugin files or directories (e.g. `src/plugins`)
    # hot-loaded dynamically into the editor Preview without rebuilding it.
    getter plugins : Array(String)
    # Optional custom editor entry file, relative to `dir`.
    getter editor_entry : String?
    # Extra shards needed only by the editor build, such as editor plugin
    # bundles. The synthesized editor runner requires each by name.
    getter editor_dependencies : Array(String)
    # Project files compiled only into the editor build, such as editor
    # modes and plugins (`@[Garnet::Editor::Mode]`, `@[Garnet::Editor::Plugin]`).
    getter editor_plugins : Array(String)
    # Extra compiler flags for the editor build.
    getter editor_flags : Array(String)
    # Editor role profiles (`editor.profiles`), in file order.
    getter editor_profiles : Array(EditorProfile)
    # The profile `garnet edit` uses without `--profile` (`editor.profile`).
    getter default_editor_profile : String?
    # Garnet checkout, relative to `dir`, when the project lives outside one.
    getter garnet : String?
    # Shard names the game requires directly.
    getter dependencies : Array(String)
    # Directories of runtime content, relative to `dir`.
    getter asset_roots : Array(String)
    # A Garnet::Content version-1 source manifest (assets.source.json), if the game uses one.
    getter asset_manifest : String?
    # Whether assets are embedded at compile time instead of shipped as files.
    getter assets_embedded : Bool
    # Whether runtime assets are packed into a single `assets.pak` archive when bundling.
    getter assets_pak : Bool
    # Extra files copied into the bundle's resources: `from` (project-relative) to `to` (resources-relative).
    getter resources : Array({String, String})
    # Scene files, for the editor and default runner.
    getter scene_paths : Array(String)
    getter start_scene : String?
    # macOS `.icns` icon.
    getter icon : String?
    # Spec files, directories or globs run by `garnet test`.
    getter specs : Array(String)
    getter targets : Hash(String, ProjectTarget)
    getter default_target : String
    # Opted-in platform permissions (see `PERMISSIONS`) and the usage
    # description of each, from `permissions`.
    getter permissions : Hash(String, String)

    def initialize(@dir, @name, @app_id, @version, @build, @executable, @entry, @garnet,
                   @dependencies, @asset_roots, @asset_manifest, @assets_embedded, @resources,
                   @scene_paths, @start_scene, @icon, @specs, @targets, @default_target,
                   @handlers = [] of String, @editor_entry = nil,
                   @editor_dependencies = [] of String, @editor_flags = [] of String,
                   @editor_plugins = [] of String, @editor_profiles = [] of EditorProfile,
                   @default_editor_profile = nil, @permissions = {} of String => String,
                   @assets_pak = false, @components = [] of String, @plugins = [] of String)
    end

    # Component directories or files to watch and dynamically load in the
    # editor: explicit `components` paths when configured, otherwise any
    # conventional `src/components` or `components` directory that exists.
    def component_roots : Array(String)
      unless @components.empty?
        return @components.map { |path| File.expand_path(path, @dir) }
      end
      ["src/components", "components"].compact_map do |candidate|
        full = File.join(@dir, candidate)
        full if Dir.exists?(full)
      end
    end

    # Gameplay plugin directories or files to watch and dynamically hot-load
    # in the editor Preview: explicit `plugins` paths when configured, otherwise
    # any conventional `src/plugins` or `plugins` directory that exists.
    def plugin_roots : Array(String)
      unless @plugins.empty?
        return @plugins.map { |path| File.expand_path(path, @dir) }
      end
      ["src/plugins", "plugins"].compact_map do |candidate|
        full = File.join(@dir, candidate)
        full if Dir.exists?(full)
      end
    end

    # Why the game records from the microphone, when it opted in with
    # `permissions.microphone`. Bundles then declare microphone access:
    # `NSMicrophoneUsageDescription` on macOS and iOS, `RECORD_AUDIO` on
    # Android.
    def microphone_usage : String?
      permissions["microphone"]?
    end

    # The editor profile named *name*, or `nil`.
    def editor_profile?(name : String) : EditorProfile?
      editor_profiles.find { |profile| profile.name == name }
    end

    # The profile `garnet edit` runs with: *requested* (from `--profile`),
    # else `editor.profile`, else none. Raises `Error` listing the valid
    # names when *requested* is not a profile.
    def select_editor_profile(requested : String? = nil) : EditorProfile?
      name = requested || default_editor_profile
      return nil unless name
      editor_profile?(name) || raise Error.new(unknown_profile_message(name))
    end

    private def unknown_profile_message(name : String) : String
      if editor_profiles.empty?
        "#{FILENAME} defines no editor profiles; add \"editor\": {\"profiles\": {...}} to use --profile #{name}"
      else
        "#{FILENAME} has no editor profile #{name.inspect}; profiles are #{editor_profiles.join(", ", &.name)}"
      end
    end

    # Returns the authored custom entry file, or `nil` when omitted (default runner mode).
    def custom_entry? : String?
      entry.empty? ? nil : entry
    end

    # Loads and validates `dir/garnet.project.json`.
    def self.load(dir : String) : Project
      path = File.join(File.expand_path(dir), FILENAME)
      parse(File.read(path), File.dirname(path), path)
    rescue error : File::Error
      raise Error.new("Cannot read #{path}: #{error.message}")
    end

    # Walks up from *start* to the nearest directory with a project file.
    def self.find(start : String) : String?
      dir = File.expand_path(start)
      dir = File.dirname(dir) unless Dir.exists?(dir)
      loop do
        return dir if File.file?(File.join(dir, FILENAME))
        parent = File.dirname(dir)
        return nil if parent == dir
        dir = parent
      end
    end

    # Parses and validates *source* for a project in *dir*. Raises
    # `ProjectError` listing every problem. With *check_files* off, paths are
    # not checked against the filesystem.
    def self.parse(source : String, dir : String, label : String = FILENAME, check_files : Bool = true) : Project
      document = begin
        JSON.parse(source)
      rescue error : JSON::ParseException
        raise ProjectError.new(["not valid JSON: #{error.message}"], label)
      end
      parser = Parser.new(document, File.expand_path(dir), check_files)
      parser.project || raise ProjectError.new(parser.problems, label)
    end

    # The target named *name*, or the default target.
    def target(name : String? = nil) : ProjectTarget
      key = name || default_target
      targets[key]? || raise Error.new("#{FILENAME} has no target #{key.inspect}; targets are #{targets.keys.join(", ")}")
    end

    # The target `garnet edit` (and `garnet scene` / `garnet asset`) builds
    # with. An explicit *name* is always honoured; otherwise on macOS a desktop
    # Metal target is preferred (or derived from the default desktop target) so
    # the editor presents natively via Metal instead of OpenGL. An optional
    # *window_host* (`--host`) overrides the target's `window_host`.
    def editor_target(name : String? = nil, *, window_host : String? = nil) : ProjectTarget
      selected = if name
                   target(name)
                 else
                   base = target(nil)
                   {% if flag?(:darwin) %}
                     if base.platform == "desktop" && base.backend != "metal"
                       targets.values.find { |candidate| candidate.platform == "desktop" && candidate.backend == "metal" } ||
                         base.with(name: "#{base.name}-metal", backend: "metal")
                     else
                       base
                     end
                   {% else %}
                     base
                   {% end %}
                 end
      if host = window_host
        unless ProjectTarget::WINDOW_HOSTS.includes?(host)
          raise Error.new("unknown window host #{host.inspect}; expected one of #{ProjectTarget::WINDOW_HOSTS.join(", ")}")
        end
        return selected.with(name: "#{selected.name}-#{host}", window_host: host) unless host == selected.window_host
      end
      selected
    end

    # *relative* resolved against the project directory.
    def path(relative : String) : String
      File.expand_path(relative, dir)
    end

    # The shard name standing for this project in a dependency graph.
    def root_name : String
      "#{ROOT_PREFIX}#{name}"
    end

    # A synthetic shard rooting this project's dependency graph for *target*:
    # the project's and target's shards, plus any dependencies in a shard.yml
    # next to the project file.
    def root(target : ProjectTarget) : ShardManifest
      base = dependencies + target.dependencies
      if custom_entry?.nil? && target.entry.nil?
        base = base + ["garnet-engine", "garnet-scene-data"]
      end
      if base.includes?("garnet-engine") && target.android?
        base = base + ["garnet-renderer-gl"]
      elsif base.includes?("garnet-engine") && !target.ios?
        case target.backend
        when "metal"
          base = base + ["garnet-renderer-metal", "appkit", "garnet-platform-glfw", "garnet-renderer-gl"]
        when "vulkan"
          base = base + ["garnet-platform-glfw-vulkan", "garnet-platform-glfw", "garnet-renderer-gl"]
        when "d3d12"
          base = base + ["garnet-platform-glfw-d3d12", "garnet-platform-glfw", "garnet-renderer-gl"]
        else
          base = base + ["garnet-platform-glfw", "garnet-renderer-gl"]
        end
      end
      requirements = base.uniq.map { |shard| Requirement.new(shard) }
      development = [] of Requirement
      local = File.join(dir, ShardManifest::FILENAME)
      if File.file?(local)
        manifest = ShardManifest.load(dir)
        requirements += manifest.dependencies
        development = manifest.development_dependencies
      end
      ShardManifest.new(root_name, dir, version: version, dependencies: requirements, development_dependencies: development)
    end

    # A synthetic shard rooting the project's dependency graph for `garnet edit`.
    def editor_root(target : ProjectTarget) : ShardManifest
      renderer_shard = target.backend == "metal" ? "garnet-renderer-metal" : "garnet-renderer-gl"
      extra = [
        "garnet-scene-data",
        "garnet-graphics-stb",
        "garnet-platform",
        target.host_shard,
        "garnet-text-harfbuzz",
        "harfbuzz",
        "garnet-jobs",
        renderer_shard,
      ] + editor_dependencies
      base = (dependencies + target.dependencies + extra).uniq
      requirements = base.map { |shard| Requirement.new(shard) }
      development = [] of Requirement
      local = File.join(dir, ShardManifest::FILENAME)
      if File.file?(local)
        manifest = ShardManifest.load(dir)
        requirements += manifest.dependencies
        development = manifest.development_dependencies
      end
      ShardManifest.new("#{root_name}:editor", dir, version: version, dependencies: requirements, development_dependencies: development)
    end

    # A root covering every target's dependencies, for checks that cannot
    # tell which flag-guarded requires apply to which target.
    def combined_root : ShardManifest
      root(ProjectTarget.new("all", dependencies: targets.values.flat_map(&.dependencies)))
    end

    # Validates a parsed JSON document, collecting problems rather than stopping at the first.
    private class Parser
      getter problems = [] of String

      def initialize(@document : JSON::Any, @dir : String, @check_files : Bool)
      end

      def project : Project?
        object = @document.as_h?
        unless object
          problems << "the top level must be an object"
          return nil
        end
        unknown(object, KEYS, "")
        schema = object["schema"]?
        if schema.nil?
          problems << "schema: required; use #{SCHEMA_VERSION}"
        elsif schema.as_i? != SCHEMA_VERSION
          problems << "schema: version #{schema.to_json} is not supported; this tool reads version #{SCHEMA_VERSION}"
        end
        name = string(object, "name", required: true) || ""
        problems << "name: must not be blank" if name.blank? && object.has_key?("name")
        app_id = string(object, "app_id", required: true) || ""
        if object.has_key?("app_id") && !Project.full_match?(app_id, APP_ID)
          problems << "app_id: expected a reverse-DNS identifier such as org.example.game"
        end
        version = string(object, "version") || "0.1.0"
        problems << "version: expected MAJOR.MINOR.PATCH" unless Project.full_match?(version, VERSION)
        build = string(object, "build") || "1"
        problems << "build: expected digits and dots" unless Project.full_match?(build, BUILD)
        executable = string(object, "executable") || name.gsub(/[^A-Za-z0-9]/, "")
        if !name.blank? && !Project.full_match?(executable, EXECUTABLE)
          problems << "executable: expected letters, digits, '_', '.' or '-'"
        end
        handlers = handler_list(object["handlers"]?)
        handlers.each { |h| file("handlers", h) }
        components = string_or_array(object["components"]?, "components")
        if @check_files
          components.each do |c|
            path = File.expand_path(c, @dir)
            unless File.exists?(path)
              problems << "components: #{c.inspect} does not exist"
            end
          end
        end
        plugins = string_or_array(object["plugins"]?, "plugins")
        if @check_files
          plugins.each do |p|
            path = File.expand_path(p, @dir)
            unless File.exists?(path)
              problems << "plugins: #{p.inspect} does not exist"
            end
          end
        end
        editor = editor_config(object["editor"]?)
        scene_paths, start_scene = scenes(object["scenes"]?)
        has_declarative_entry = !handlers.empty? || !scene_paths.empty? || !start_scene.nil? || object.has_key?("scenes")
        entry = string(object, "entry", required: !has_declarative_entry) || ""
        file("entry", entry) if object.has_key?("entry") && !entry.empty?
        garnet = string(object, "garnet")
        dependencies = strings(object, "dependencies")
        asset_roots, asset_manifest, embedded, pak = assets(object["assets"]?)
        resources = resource_list(object["resources"]?)
        icon = string(object, "icon")
        file("icon", icon) if icon
        specs = object.has_key?("specs") ? strings(object, "specs") : (Dir.exists?(File.join(@dir, "spec")) ? ["spec"] : [] of String)
        targets = target_map(object["targets"]?)
        permissions = permission_map(object["permissions"]?)
        default_target = string(object, "default_target") || targets.keys.first? || ""
        if !targets.empty? && !targets.has_key?(default_target)
          problems << "default_target: #{default_target.inspect} is not one of the targets"
        end
        return nil unless problems.empty?
        Project.new(@dir, name, app_id, version, build, executable, entry, garnet, dependencies,
          asset_roots, asset_manifest, embedded, resources, scene_paths, start_scene, icon, specs,
          targets, default_target, handlers, editor[:entry], editor[:dependencies], editor[:flags], editor[:plugins],
          editor[:profiles], editor[:profile], permissions, pak, components, plugins)
      end

      # `permissions`: permission name to the usage description players see.
      private def permission_map(node : JSON::Any?) : Hash(String, String)
        result = {} of String => String
        return result if node.nil?
        object = node.as_h?
        unless object
          problems << "permissions: expected an object mapping #{PERMISSIONS.join(", ")} to a usage description"
          return result
        end
        object.each do |name, value|
          unless PERMISSIONS.includes?(name)
            problems << "permissions.#{name}: unknown permission; known: #{PERMISSIONS.join(", ")}"
            next
          end
          text = value.as_s?
          if text.nil? || text.blank?
            problems << "permissions.#{name}: expected the usage description shown when the system asks the player"
          else
            result[name] = text
          end
        end
        result
      end

      private def unknown(object : Hash(String, JSON::Any), allowed, prefix : String) : Nil
        object.each_key do |key|
          problems << "#{prefix}#{key}: unknown field" unless allowed.includes?(key)
        end
      end

      private def string(object : Hash(String, JSON::Any), key : String, prefix = "", required = false) : String?
        value = object[key]?
        if value.nil? || value.raw.nil?
          problems << "#{prefix}#{key}: required" if required
          return nil
        end
        value.as_s? || begin
          problems << "#{prefix}#{key}: expected a string"
          nil
        end
      end

      private def strings(object : Hash(String, JSON::Any), key : String, prefix = "") : Array(String)
        value = object[key]?
        return [] of String if value.nil?
        items = value.as_a?
        if items && items.all?(&.as_s?)
          items.map(&.as_s)
        else
          problems << "#{prefix}#{key}: expected an array of strings"
          [] of String
        end
      end

      private def file(field : String, relative : String, directory = false) : Nil
        return unless @check_files
        path = File.expand_path(relative, @dir)
        exists = directory ? Dir.exists?(path) : File.file?(path)
        problems << "#{field}: #{relative} does not exist" unless exists
      end

      private def assets(node : JSON::Any?) : {Array(String), String?, Bool, Bool}
        return {[] of String, nil, false, false} unless node
        object = node.as_h?
        unless object
          problems << "assets: expected an object"
          return {[] of String, nil, false, false}
        end
        unknown(object, {"roots", "manifest", "embedded", "pak"}, "assets.")
        roots = strings(object, "roots", "assets.")
        roots.each { |root| file("assets.roots", root, directory: true) }
        manifest = string(object, "manifest", "assets.")
        file("assets.manifest", manifest) if manifest
        embedded = object["embedded"]?
        if embedded && embedded.as_bool?.nil?
          problems << "assets.embedded: expected true or false"
        end
        pak = object["pak"]?
        if pak && pak.as_bool?.nil?
          problems << "assets.pak: expected true or false"
        end
        {roots, manifest, embedded.try(&.as_bool?) || false, pak.try(&.as_bool?) || false}
      end

      private def resource_list(node : JSON::Any?) : Array({String, String})
        return [] of {String, String} unless node
        entries = node.as_a?
        unless entries
          problems << "resources: expected an array of {\"from\", \"to\"} objects"
          return [] of {String, String}
        end
        entries.each_with_index.compact_map do |entry, index|
          object = entry.as_h?
          prefix = "resources[#{index}]."
          unless object
            problems << "resources[#{index}]: expected an object"
            next
          end
          unknown(object, {"from", "to"}, prefix)
          from = string(object, "from", prefix, required: true)
          to = string(object, "to", prefix) || from.try { |path| File.basename(path) }
          next unless from && to
          file("#{prefix}from", from)
          if to.starts_with?('/') || to.split('/').includes?("..")
            problems << "#{prefix}to: must stay inside the bundle's resources"
          end
          {from, to}
        end.to_a
      end

      private def handler_list(node : JSON::Any?) : Array(String)
        string_or_array(node, "handlers")
      end

      private def string_or_array(node : JSON::Any?, field_name : String) : Array(String)
        return [] of String if node.nil? || node.raw.nil?
        if single = node.as_s?
          return [single]
        end
        if items = node.as_a?
          if items.all?(&.as_s?)
            return items.map(&.as_s)
          end
        end
        problems << "#{field_name}: expected a path string or an array of strings"
        [] of String
      end

      private alias EditorConfig = NamedTuple(entry: String?, dependencies: Array(String), flags: Array(String),
        plugins: Array(String), profiles: Array(EditorProfile), profile: String?)

      private def editor_config(node : JSON::Any?) : EditorConfig
        empty = {entry: nil, dependencies: [] of String, flags: [] of String, plugins: [] of String,
                 profiles: [] of EditorProfile, profile: nil}
        return empty if node.nil? || node.raw.nil?
        object = node.as_h?
        unless object
          problems << "editor: expected an object"
          return empty
        end
        unknown(object, EDITOR_KEYS, "editor.")
        ed_entry = string(object, "entry", "editor.")
        file("editor.entry", ed_entry) if ed_entry
        ed_flags = strings(object, "flags", "editor.")
        ed_flags.each { |flag| problems << "editor.flags: #{flag.inspect} is not a compiler option" unless flag.starts_with?('-') }
        ed_plugins = strings(object, "plugins", "editor.")
        ed_plugins.each { |plugin| file("editor.plugins", plugin) }
        if ed_entry && !ed_plugins.empty?
          problems << "editor.plugins: a custom editor.entry must require its own plugins"
        end
        profiles = editor_profiles(object["profiles"]?)
        {entry: ed_entry, dependencies: strings(object, "dependencies", "editor."), flags: ed_flags, plugins: ed_plugins,
         profiles: profiles, profile: default_profile(object, profiles)}
      end

      # `editor.profiles`: profile name to `{"label", "modes", "plugins"}`.
      private def editor_profiles(node : JSON::Any?) : Array(EditorProfile)
        return [] of EditorProfile if node.nil? || node.raw.nil?
        object = node.as_h?
        unless object
          problems << "editor.profiles: expected an object mapping profile names to {\"label\", \"modes\", \"plugins\"}"
          return [] of EditorProfile
        end
        object.compact_map { |name, value| editor_profile(name, value) }
      end

      private def editor_profile(name : String, value : JSON::Any) : EditorProfile?
        prefix = "editor.profiles.#{name}"
        unless Project.full_match?(name, PROFILE)
          problems << "#{prefix}: names use lower-case letters, digits, '-' and '_'"
        end
        fields = value.as_h?
        unless fields
          problems << "#{prefix}: expected an object with \"modes\" and \"plugins\""
          return nil
        end
        unknown(fields, PROFILE_KEYS, "#{prefix}.")
        label = string(fields, "label", "#{prefix}.")
        problems << "#{prefix}.label: must not be blank" if label.try(&.blank?)
        modes = profile_ids(fields, "modes", prefix)
        plugins = profile_ids(fields, "plugins", prefix)
        EditorProfile.new(name, label, modes, plugins)
      end

      # A profile's `modes` or `plugins`: non-blank, distinct ids.
      private def profile_ids(fields : Hash(String, JSON::Any), key : String, prefix : String) : Array(String)
        ids = strings(fields, key, "#{prefix}.")
        problems << "#{prefix}.#{key}: ids must not be blank" if ids.any?(&.blank?)
        if duplicate = ids.find { |id| ids.count(id) > 1 }
          problems << "#{prefix}.#{key}: #{duplicate.inspect} is listed twice"
        end
        ids
      end

      # `editor.profile`: the default profile, which must be one of *profiles*.
      private def default_profile(object : Hash(String, JSON::Any), profiles : Array(EditorProfile)) : String?
        name = string(object, "profile", "editor.")
        return nil unless name
        return name if profiles.any? { |profile| profile.name == name }
        if profiles.empty?
          problems << "editor.profile: #{name.inspect} needs editor.profiles to define it"
        else
          problems << "editor.profile: #{name.inspect} is not one of the profiles (#{profiles.join(", ", &.name)})"
        end
        name
      end

      private def scenes(node : JSON::Any?) : {Array(String), String?}
        return {[] of String, nil} unless node
        object = node.as_h?
        unless object
          problems << "scenes: expected an object"
          return {[] of String, nil}
        end
        unknown(object, {"paths", "start"}, "scenes.")
        {strings(object, "paths", "scenes."), string(object, "start", "scenes.")}
      end

      # Reads and checks the Android-only target fields: the target API
      # level, the orientation and a custom manifest.
      private def android_fields(fields : Hash(String, JSON::Any), prefix : String, platform : String,
                                 deployment : String) : {Int32, String, String?}
        target_sdk = 35
        if node = fields["target_sdk"]?
          target_sdk = node.as_i? || 0
          problems << "#{prefix}target_sdk: expected an API level of at least #{ProjectTarget::MINIMUM_ANDROID_API}" if target_sdk < ProjectTarget::MINIMUM_ANDROID_API
        end
        orientation = string(fields, "orientation", prefix) || "unspecified"
        unless ProjectTarget::ORIENTATIONS.includes?(orientation)
          problems << "#{prefix}orientation: expected one of #{ProjectTarget::ORIENTATIONS.join(", ")}"
        end
        manifest = string(fields, "manifest", prefix)
        file("#{prefix}manifest", manifest) if manifest
        if platform == "android"
          level = deployment.to_i?
          if level.nil? || level < ProjectTarget::MINIMUM_ANDROID_API
            problems << "#{prefix}deployment_target: Android needs an API level of at least #{ProjectTarget::MINIMUM_ANDROID_API}"
          elsif level > target_sdk
            problems << "#{prefix}deployment_target: API level #{level} is above target_sdk #{target_sdk}"
          end
        end
        {target_sdk, orientation, manifest}
      end

      private def target_map(node : JSON::Any?) : Hash(String, ProjectTarget)
        result = {} of String => ProjectTarget
        object = node.try(&.as_h?)
        if object.nil? || object.empty?
          problems << "targets: required; name at least one target"
          return result
        end
        object.each do |name, value|
          prefix = "targets.#{name}."
          unless Project.full_match?(name, TARGET)
            problems << "targets.#{name}: names use lower-case letters, digits, '-' and '_'"
          end
          fields = value.as_h?
          unless fields
            problems << "targets.#{name}: expected an object"
            next
          end
          unknown(fields, TARGET_KEYS, prefix)
          platform = string(fields, "platform", prefix) || "desktop"
          problems << "#{prefix}platform: expected one of #{ProjectTarget::PLATFORMS.join(", ")}" unless ProjectTarget::PLATFORMS.includes?(platform)
          backend = string(fields, "backend", prefix) || (platform == "ios" ? "metal" : "gl")
          problems << "#{prefix}backend: expected one of #{ProjectTarget::BACKENDS.join(", ")}" unless ProjectTarget::BACKENDS.includes?(backend)
          window_host = string(fields, "window_host", prefix) || "auto"
          problems << "#{prefix}window_host: expected one of #{ProjectTarget::WINDOW_HOSTS.join(", ")}" unless ProjectTarget::WINDOW_HOSTS.includes?(window_host)
          problems << "#{prefix}backend: iOS targets use metal" if platform == "ios" && backend != "metal"
          problems << "#{prefix}backend: web targets use gl (WebGL2)" if platform == "web" && backend != "gl"
          problems << "#{prefix}backend: Android targets use gl (GLES 3)" if platform == "android" && backend != "gl"
          preload = strings(fields, "preload", prefix)
          preload.each do |item|
            source, _, destination = item.partition('@')
            if source.empty? || destination.empty?
              problems << "#{prefix}preload: #{item.inspect} should be SOURCE@DESTINATION"
            else
              if @check_files && !File.exists?(File.expand_path(source, @dir))
                problems << "#{prefix}preload: #{source} does not exist"
              end
            end
          end
          shell = string(fields, "shell", prefix)
          file("#{prefix}shell", shell) if shell
          entry = string(fields, "entry", prefix)
          file("#{prefix}entry", entry) if entry
          flags = strings(fields, "flags", prefix)
          flags.each { |flag| problems << "#{prefix}flags: #{flag.inspect} is not a compiler option" unless flag.starts_with?('-') }
          info_plist = string(fields, "info_plist", prefix)
          file("#{prefix}info_plist", info_plist) if info_plist
          host = string(fields, "host", prefix)
          file("#{prefix}host", host) if host
          if platform == "ios"
            problems << "#{prefix}info_plist: required for iOS" unless info_plist
            problems << "#{prefix}host: required for iOS" unless host
          end
          deployment = string(fields, "deployment_target", prefix) || ProjectTarget.default_deployment_target(platform)
          target_sdk, orientation, manifest = android_fields(fields, prefix, platform, deployment)
          result[name] = ProjectTarget.new(name, platform, backend, entry,
            strings(fields, "dependencies", prefix), flags, strings(fields, "link_flags", prefix),
            info_plist, host, strings(fields, "frameworks", prefix), strings(fields, "link", prefix),
            deployment, preload, string(fields, "title", prefix), shell, target_sdk, orientation, manifest,
            window_host)
        end
        result
      end
    end
  end
end
