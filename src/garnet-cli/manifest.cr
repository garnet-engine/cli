require "yaml"

# Base class for every error raised by Garnet shards.
#
# Each shard raises its own `Error` subclass (for example
# `Garnet::Physics::Error`), so `rescue Garnet::Error` catches any engine
# failure. `ArgumentError` stays reserved for invalid arguments. Shards that
# do not depend on one another each reopen this class with this same
# declaration, so whichever loads first defines it.
class Garnet::Error < Exception
end

module Garnet::CLI
  # Raised for user-facing tool failures. The message is printed without a backtrace.
  class Error < Garnet::Error
  end

  # One entry under `dependencies` or `development_dependencies` in a shard.yml,
  # or a shard name listed by a project.
  record Requirement,
    name : String,
    path : String? = nil,
    github : String? = nil,
    git : String? = nil,
    commit : String? = nil,
    tag : String? = nil,
    branch : String? = nil,
    version : String? = nil do
    # The git URL to fetch a remote requirement from, or nil for local ones.
    def remote_url : String?
      if repository = github
        "https://github.com/#{repository}.git"
      else
        git
      end
    end

    # The revision to check out after fetching, if one is pinned.
    def revision : String?
      commit || tag || branch
    end
  end

  # The parts of a shard.yml the tool needs: identity, dependency
  # declarations, licensing and the postinstall native build.
  class ShardManifest
    FILENAME = "shard.yml"

    # The shard name, for example `garnet-ui`.
    getter name : String
    # The directory holding shard.yml. Absolute and normalised.
    getter dir : String
    getter version : String?
    # The `crystal:` requirement string, if any.
    getter crystal : String?
    getter license : String?
    getter dependencies : Array(Requirement)
    getter development_dependencies : Array(Requirement)
    # `scripts.postinstall`, which builds the shard's native library.
    getter postinstall : String?
    # Executable `targets`: name to main file, relative to `dir`.
    getter targets : Hash(String, String)

    def initialize(@name, @dir, @version = nil, @crystal = nil, @license = nil,
                   @dependencies = [] of Requirement, @development_dependencies = [] of Requirement,
                   @postinstall = nil, @targets = {} of String => String)
    end

    # Loads `dir/shard.yml`.
    def self.load(dir : String) : ShardManifest
      dir = File.expand_path(dir)
      path = File.join(dir, FILENAME)
      parse(File.read(path), dir, path)
    rescue error : File::Error
      raise Error.new("Cannot read #{File.join(dir, FILENAME)}: #{error.message}")
    end

    # Parses shard.yml *source* for a shard rooted at *dir*. *label* names the
    # file in error messages.
    def self.parse(source : String, dir : String, label : String = FILENAME) : ShardManifest
      document = YAML.parse(source)
      raise Error.new("#{label}: expected a mapping") unless document.as_h?
      name = document["name"]?.try(&.as_s?) || raise Error.new("#{label}: missing name")
      postinstall = document["scripts"]?.try(&.["postinstall"]?).try(&.as_s?)
      new(name, File.expand_path(dir),
        version: string(document["version"]?),
        crystal: string(document["crystal"]?),
        license: string(document["license"]?),
        dependencies: requirements(document["dependencies"]?, label),
        development_dependencies: requirements(document["development_dependencies"]?, label),
        postinstall: postinstall,
        targets: targets(document["targets"]?, label))
    rescue error : YAML::ParseException
      raise Error.new("#{label}: #{error.message}")
    end

    private def self.string(value : YAML::Any?) : String?
      return nil unless value
      value.as_s? || value.raw.try(&.to_s)
    end

    private def self.targets(node : YAML::Any?, label : String) : Hash(String, String)
      targets = {} of String => String
      return targets unless node
      entries = node.as_h? || raise Error.new("#{label}: targets must be a mapping")
      entries.each do |key, spec|
        name = key.as_s
        main = spec.as_h?.try(&.[YAML::Any.new("main")]?).try(&.as_s?) ||
               raise Error.new("#{label}: target #{name} needs a main file")
        targets[name] = main
      end
      targets
    end

    private def self.requirements(node : YAML::Any?, label : String) : Array(Requirement)
      return [] of Requirement unless node && (entries = node.as_h?)
      entries.map do |key, spec|
        name = key.as_s
        fields = spec.as_h? || raise Error.new("#{label}: dependency #{name} must be a mapping")
        field = ->(field_name : String) { fields[YAML::Any.new(field_name)]?.try { |value| string(value) } }
        Requirement.new(name,
          path: field.call("path"), github: field.call("github"), git: field.call("git"),
          commit: field.call("commit"), tag: field.call("tag"), branch: field.call("branch"),
          version: field.call("version"))
      end
    end

    # The `src` directory added to CRYSTAL_PATH, or nil if the shard has none.
    def src_dir : String?
      path = File.join(dir, "src")
      path if Dir.exists?(path)
    end

    def to_s(io : IO) : Nil
      io << name
    end
  end
end
