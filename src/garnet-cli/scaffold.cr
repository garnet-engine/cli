require "json"
require "./project"

module Garnet::CLI
  # Creates a new data-driven project from the templates in cli/templates/new.
  #
  # The templates are plain files with `__NAME__`, `__MODULE__` and
  # `__FILE__` placeholders, embedded at compile time. New projects run out of
  # the box via `garnet run` (`Garnet::DefaultPlugins`) and `garnet edit`
  # (`Garnet::Editor::Host`) with zero custom runner boilerplate.
  module Scaffold
    TEMPLATES = {
      "src/__FILE__.cr"                        => {{ read_file("#{__DIR__}/../../templates/new/game.cr.template") }},
      "scenes/main.scene.json"                 => {{ read_file("#{__DIR__}/../../templates/new/main.scene.json.template") }},
      "scenes/main.scene.json.garnet.json"     => {{ read_file("#{__DIR__}/../../templates/new/main.scene.json.garnet.json.template") }},
      "spec/__FILE___spec.cr"                  => {{ read_file("#{__DIR__}/../../templates/new/spec.cr.template") }},
      ".gitignore"                             => {{ read_file("#{__DIR__}/../../templates/new/gitignore.template") }},
      "README.md"                              => {{ read_file("#{__DIR__}/../../templates/new/README.md.template") }},
      "shard.yml"                              => {{ read_file("#{__DIR__}/../../templates/new/shard.yml.template") }},
    }

    # Names derived from a project name: display name, Crystal module, file stem.
    record Names, display : String, module_name : String, file : String, executable : String

    # Derives template names from *name*, such as `star-pilot` → `StarPilot`, `star_pilot`.
    def self.names(name : String) : Names
      words = name.split(/[^A-Za-z0-9]+/).reject(&.empty?)
      raise Error.new("Project name #{name.inspect} needs at least one letter or digit") if words.empty?
      module_name = words.map(&.camelcase).join
      module_name = "Game#{module_name}" unless module_name[0].letter?
      file = words.map(&.underscore).join('_')
      Names.new(name, module_name, file, module_name)
    end

    # The garnet.project.json written for a new project.
    def self.project_json(names : Names, app_id : String, garnet : String?) : String
      document = {
        "schema"         => JSON::Any.new(Project::SCHEMA_VERSION.to_i64),
        "name"           => JSON::Any.new(names.display),
        "app_id"         => JSON::Any.new(app_id),
        "version"        => JSON::Any.new("0.1.0"),
        "executable"     => JSON::Any.new(names.executable),
        "handlers"       => JSON::Any.new([JSON::Any.new("src/#{names.file}.cr")]),
        "dependencies"   => JSON::Any.new([JSON::Any.new("garnet-engine")]),
        "assets"         => JSON::Any.new({"roots" => JSON::Any.new([JSON::Any.new("scenes")])}),
        "scenes"         => JSON::Any.new({
          "paths" => JSON::Any.new([JSON::Any.new("scenes/main.scene.json")]),
          "start" => JSON::Any.new("#{names.file}.main"),
        }),
        "specs"          => JSON::Any.new([JSON::Any.new("spec")]),
        "targets"        => JSON::Any.new({
          "desktop-gl"    => JSON::Any.new({"platform" => JSON::Any.new("desktop"), "backend" => JSON::Any.new("gl")}),
          "desktop-metal" => JSON::Any.new({"platform" => JSON::Any.new("desktop"), "backend" => JSON::Any.new("metal")}),
        }),
        "default_target" => JSON::Any.new("desktop-gl"),
      }
      document["garnet"] = JSON::Any.new(garnet) if garnet
      document.to_pretty_json + "\n"
    end

    # Writes a project named *name* into *dir*, which must not exist or be empty.
    # *garnet* is recorded when the project is outside the checkout it uses.
    def self.create(name : String, dir : String, app_id : String? = nil, garnet : String? = nil) : String
      dir = File.expand_path(dir)
      if Dir.exists?(dir) && !Dir.empty?(dir)
        raise Error.new("#{dir} already exists and is not empty")
      elsif File.exists?(dir)
        raise Error.new("#{dir} already exists")
      end
      names = names(name)
      app_id ||= "org.example.#{names.file.delete('_')}"
      Dir.mkdir_p(File.join(dir, "assets"))
      File.write(File.join(dir, "assets", ".keep"), "")
      TEMPLATES.each do |path, template|
        target = File.join(dir, path.gsub("__FILE__", names.file))
        Dir.mkdir_p(File.dirname(target))
        File.write(target, render(template, names))
      end
      File.write(File.join(dir, Project::FILENAME), project_json(names, app_id, garnet))
      Project.load(dir) # validate what was written
      dir
    end

    # Substitutes placeholders in *template*.
    def self.render(template : String, names : Names) : String
      template.gsub("__NAME__", names.display).gsub("__MODULE__", names.module_name).gsub("__FILE__", names.file)
    end
  end
end
