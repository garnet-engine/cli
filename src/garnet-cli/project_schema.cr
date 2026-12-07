require "json"
require "./project"

module Garnet::CLI
  # The JSON Schema (draft 2020-12) of `garnet.project.json`, from the same
  # keys, formats and choices `Project` validates, for editors and agents.
  # `garnet schema project` prints it; a project can point `$schema` at a
  # saved copy for completion in its editor.
  module ProjectSchema
    DIALECT = "https://json-schema.org/draft/2020-12/schema"

    def self.build : JSON::Any
      JSON.parse(JSON.build do |json|
        json.object do
          json.field "$schema", DIALECT
          json.field "$id", "https://garnet-engine.dev/schemas/garnet.project.json"
          json.field "title", "Garnet project"
          json.field "type", "object"
          json.field "required", %w[schema name app_id targets]
          json.field "additionalProperties", false
          json.field "properties" do
            json.object do
              json.field("$schema") { string(json, "A JSON Schema for editor completion") }
              json.field("schema") { json.object { json.field "const", Project::SCHEMA_VERSION } }
              json.field("name") { string(json, "Display name, used for the bundle name", min_length: 1, nullable: false) }
              json.field("app_id") { string(json, "Reverse-DNS bundle identifier, such as org.example.game", pattern: Project::APP_ID, nullable: false) }
              json.field("version") { string(json, "MAJOR.MINOR.PATCH (default 0.1.0)", pattern: Project::VERSION) }
              json.field("build") { string(json, "Build number (default 1)", pattern: Project::BUILD) }
              json.field("executable") { string(json, "Executable name (default: name without spaces or punctuation)", pattern: Project::EXECUTABLE) }
              json.field("entry") { string(json, "The Crystal file to compile; data-driven projects may omit it") }
              json.field("handlers") do
                json.object do
                  json.field "description", "Files defining annotated components and actions, required by generated runners"
                  json.field "anyOf" do
                    json.array do
                      json.object { json.field "type", "string" }
                      strings(json, nil)
                    end
                  end
                end
              end
              json.field("components") do
                json.object do
                  json.field "description", "Pure-data component directories or files hot-loaded dynamically into the editor"
                  json.field "anyOf" do
                    json.array do
                      json.object { json.field "type", "string" }
                      strings(json, nil)
                    end
                  end
                end
              end
              json.field("plugins") do
                json.object do
                  json.field "description", "Gameplay plugin directories or files hot-loaded dynamically into the editor Preview"
                  json.field "anyOf" do
                    json.array do
                      json.object { json.field "type", "string" }
                      strings(json, nil)
                    end
                  end
                end
              end
              json.field("editor") { editor(json) }
              json.field("garnet") { string(json, "Path to the Garnet checkout, for projects outside one") }
              json.field("dependencies") { strings(json, "Shards the game requires directly") }
              json.field("assets") { assets(json) }
              json.field("resources") { resources(json) }
              json.field("scenes") do
                closed_object(json, "Scene files and the starting scene") do
                  json.field("paths") { strings(json, nil) }
                  json.field("start") { string(json, "Startup scene: an asset ID, GUID or path") }
                end
              end
              json.field("icon") { string(json, "macOS .icns icon") }
              json.field("specs") { strings(json, "Spec files, directories or globs for garnet test") }
              json.field("targets") { targets(json) }
              json.field("default_target") { string(json, "The target used without --target (default: the first)") }
              json.field("permissions") { permissions(json) }
            end
          end
        end
      end)
    end

    private def self.permissions(json : JSON::Builder) : Nil
      closed_object(json, "Platform permissions the game opts into, each with the usage description shown when the system asks the player") do
        json.field("microphone") do
          string(json, "Why the game records audio. Adds NSMicrophoneUsageDescription to macOS and iOS bundles, " \
                       "RECORD_AUDIO to generated Android manifests, and the audio-input entitlement to hardened macOS bundles",
            min_length: 1, nullable: false)
        end
      end
    end

    private def self.editor(json : JSON::Builder) : Nil
      closed_object(json, "The project's editor build (garnet edit)") do
        json.field("entry") { string(json, "A custom editor entry that calls Garnet::Editor::Host.run and requires its own plugins") }
        json.field("dependencies") { strings(json, "Shards only the editor uses, such as editor plugin bundles") }
        json.field("plugins") { strings(json, "Project files compiled only into the editor: modes, plugin kinds and plugins") }
        json.field("flags") { flags(json) }
        json.field("profiles") { editor_profiles(json) }
        json.field("profile") { string(json, "The editor profile garnet edit uses without --profile; one of profiles", pattern: Project::PROFILE) }
      end
    end

    private def self.editor_profiles(json : JSON::Builder) : Nil
      json.object do
        json.field "type", "object"
        json.field "description", "Editor role profiles for garnet edit --profile: the modes and plugins each shows"
        json.field "propertyNames" { json.object { json.field "pattern", Project::PROFILE } }
        json.field "additionalProperties" do
          closed_object(json, "An editor profile") do
            json.field("label") { string(json, "Display name (default: the profile name)", min_length: 1) }
            json.field("modes") { ids(json, "Editor mode ids, such as scenes, data, code and assets; empty or missing shows all") }
            json.field("plugins") { ids(json, "Editor plugin ids; empty or missing enables all") }
          end
        end
      end
    end

    private def self.ids(json : JSON::Builder, description : String) : Nil
      json.object do
        json.field "type", "array"
        json.field "description", description
        json.field "uniqueItems", true
        json.field("items") { json.object { json.field "type", "string"; json.field "minLength", 1 } }
      end
    end

    private def self.assets(json : JSON::Builder) : Nil
      closed_object(json, "Runtime content") do
        json.field("roots") { strings(json, "Directories of runtime content") }
        json.field("manifest") { string(json, "A version 1 Garnet::Content source manifest") }
        json.field("embedded") { json.object { json.field "type", "boolean" } }
        json.field("pak") do
          json.object do
            json.field "type", "boolean"
            json.field "description", "Pack staged runtime assets into Resources/assets.pak when bundling"
          end
        end
      end
    end

    private def self.resources(json : JSON::Builder) : Nil
      json.object do
        json.field "type", "array"
        json.field "description", "Extra files for the bundle's resources"
        json.field "items" do
          closed_object(json, nil, required: %w[from]) do
            json.field("from") { string(json, "A project path", nullable: false) }
            json.field("to") { string(json, "A resources path (default: the file name)") }
          end
        end
      end
    end

    private def self.targets(json : JSON::Builder) : Nil
      json.object do
        json.field "type", "object"
        json.field "minProperties", 1
        json.field "propertyNames" { json.object { json.field "pattern", Project::TARGET } }
        json.field "additionalProperties" do
          closed_object(json, "A build target") do
            json.field("platform") { choices(json, ProjectTarget::PLATFORMS, "desktop (default), ios, web or android") }
            json.field("backend") { choices(json, ProjectTarget::BACKENDS, "Graphics backend (desktop default gl; iOS uses metal; web and Android use gl)") }
            json.field("window_host") { choices(json, ProjectTarget::WINDOW_HOSTS, "Desktop window host (auto, appkit, win32, wayland, sdl3, or glfw)") }
            json.field("entry") { string(json, "This target's entry file") }
            json.field("dependencies") { strings(json, "Extra shards for this target") }
            json.field("flags") { flags(json) }
            json.field("link_flags") { strings(json, "Extra linker flags") }
            json.field("info_plist") { string(json, "Info.plist (required for iOS)") }
            json.field("host") { string(json, "The native host source (required for iOS; Android defaults to the engine's)") }
            json.field("frameworks") { strings(json, "Apple frameworks to link") }
            json.field("link") { strings(json, "Extra native sources to compile and link") }
            json.field("deployment_target") { string(json, "Minimum OS version (iOS default 18.0) or Android API level (default 29)") }
            json.field("preload") { strings(json, "Web: SOURCE@DESTINATION files bundled into the page's file system") }
            json.field("title") { string(json, "Web: the page title (the project name by default)") }
            json.field("shell") { string(json, "Web: a custom Emscripten shell page") }
            json.field("target_sdk") do
              json.object do
                json.field "type", "integer"
                json.field "minimum", ProjectTarget::MINIMUM_ANDROID_API
                json.field "description", "Android: targetSdkVersion (default 35)"
              end
            end
            json.field("orientation") { choices(json, ProjectTarget::ORIENTATIONS, "Android: the activity's screenOrientation") }
            json.field("manifest") { string(json, "Android: an AndroidManifest.xml instead of the generated one") }
          end
        end
      end
    end

    private def self.closed_object(json : JSON::Builder, description : String?, *, required = [] of String, &) : Nil
      json.object do
        json.field "type", "object"
        json.field "description", description if description
        json.field "required", required unless required.empty?
        json.field "additionalProperties", false
        json.field("properties") { json.object { yield } }
      end
    end

    # An optional string field: `null` counts as absent, as `Project` reads it.
    private def self.string(json : JSON::Builder, description : String?, *, pattern : String? = nil, min_length : Int32? = nil,
                            nullable : Bool = true) : Nil
      json.object do
        if nullable
          json.field "type", %w[string null]
        else
          json.field "type", "string"
        end
        json.field "description", description if description
        json.field "pattern", pattern if pattern
        json.field "minLength", min_length if min_length
      end
    end

    private def self.strings(json : JSON::Builder, description : String?) : Nil
      json.object do
        json.field "type", "array"
        json.field "description", description if description
        json.field("items") { json.object { json.field "type", "string" } }
      end
    end

    private def self.flags(json : JSON::Builder) : Nil
      json.object do
        json.field "type", "array"
        json.field "description", "Extra compiler options"
        json.field("items") { json.object { json.field "type", "string"; json.field "pattern", "^-" } }
      end
    end

    private def self.choices(json : JSON::Builder, values : Enumerable(String), description : String) : Nil
      json.object do
        json.field "enum", values.to_a
        json.field "description", description
      end
    end
  end
end
