require "./workspace"

module Garnet::CLI
  # A requirement no indexed or fetchable shard satisfies.
  record MissingDependency, requirement : Requirement, required_by : String do
    def to_s(io : IO) : Nil
      io << requirement.name << " (required by " << required_by
      if path = requirement.path
        io << " at path " << path
      elsif url = requirement.remote_url
        io << " from " << url
      end
      io << ')'
    end
  end

  # The transitive shard dependency graph of a set of roots.
  #
  # Roots contribute their `dependencies` and, when *development* is set,
  # their `development_dependencies`, as `shards install` does for the
  # top-level shard. Everything reached from there contributes runtime
  # dependencies only.
  class DependencyGraph
    # Reached shards in dependency order: each shard follows everything it
    # depends on. Ties break by name, so the order is deterministic.
    getter shards = [] of ShardManifest
    # Requirements nothing satisfied.
    getter missing = [] of MissingDependency
    # Direct edges by shard name, as resolved. Roots included.
    getter edges = {} of String => Array(String)

    @states = {} of String => Symbol

    # *fetch* is called for a remote requirement that is not yet present; it
    # returns the fetched shard or nil.
    def initialize(@workspace : Workspace, roots : Array(ShardManifest), development : Bool = true,
                   @fetch : Proc(Requirement, ShardManifest?)? = nil)
      # A root reached first as another root's dependency must still bring its
      # development dependencies, so membership (not visit order) decides.
      @development_roots = development ? roots.map(&.name).to_set : Set(String).new
      roots.sort_by(&.name).each { |root| visit(root, development) }
    end

    # The names of reached shards in dependency order.
    def names : Array(String)
      shards.map(&.name)
    end

    # Whether *name* was reached.
    def includes?(name : String) : Bool
      @states[name]? == :done && shards.any? { |shard| shard.name == name }
    end

    private def visit(shard : ShardManifest, development : Bool) : Nil
      return if @states.has_key?(shard.name)
      @states[shard.name] = :visiting
      requirements = shard.dependencies
      requirements += shard.development_dependencies if development || @development_roots.includes?(shard.name)
      children = [] of ShardManifest
      requirements.uniq(&.name).sort_by(&.name).each do |requirement|
        child = @workspace.resolve?(requirement, shard) || (requirement.remote_url && @fetch.try(&.call(requirement)))
        if child
          children << child
        else
          @missing << MissingDependency.new(requirement, shard.name)
        end
      end
      @edges[shard.name] = children.map(&.name)
      children.each { |child| visit(child, false) }
      @states[shard.name] = :done
      @shards << shard
    end
  end
end
