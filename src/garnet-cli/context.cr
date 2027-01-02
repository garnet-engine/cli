require "./graph"
require "./crystal_path"
require "./natives"
require "./project"

module Garnet::CLI
  # Where the Garnet checkout this binary was built from lives, if it still does.
  BUILT_ROOT = File.expand_path("../../..", __DIR__)

  # Resolved environment for one invocation: the Garnet checkout, its shard
  # index, and helpers to turn a scope into a dependency graph and a
  # build environment.
  class Context
    getter workspace : Workspace
    getter output : IO

    def initialize(@workspace : Workspace, @output : IO = STDERR, @offline : Bool = ENV["GARNET_OFFLINE"]? == "1")
    end

    # Finds the Garnet checkout: `GARNET_HOME`, then a project's `garnet`
    # field, then the nearest checkout above *start*, then the checkout this
    # tool was built from.
    def self.root(start : String = Dir.current, project : Project? = nil) : String
      if home = ENV["GARNET_HOME"]?
        return File.expand_path(home) if File.file?(File.join(home, Workspace::MARKER))
        raise Error.new("GARNET_HOME=#{home} is not a Garnet checkout (no #{Workspace::MARKER})")
      end
      if project && (relative = project.garnet)
        path = project.path(relative)
        return path if File.file?(File.join(path, Workspace::MARKER))
        raise Error.new("#{Project::FILENAME}: garnet #{relative} is not a Garnet checkout")
      end
      Workspace.find_root(start) || (BUILT_ROOT if File.file?(File.join(BUILT_ROOT, Workspace::MARKER))) ||
        raise Error.new("Cannot find a Garnet checkout. Set GARNET_HOME or add \"garnet\" to #{Project::FILENAME}")
    end

    # A context for *project* (or the working directory).
    def self.open(project : Project? = nil, output : IO = STDERR) : Context
      new(Workspace.open(root(project.try(&.dir) || Dir.current, project)), output)
    end

    @base_path : String?

    # The compiler's default CRYSTAL_PATH.
    def base_path : String
      @base_path ||= CrystalPath.default
    end

    # Resolves *roots* and warns about requirements nothing satisfies.
    def graph(roots : Array(ShardManifest), development : Bool = true, strict : Bool = false) : DependencyGraph
      graph = DependencyGraph.new(workspace, roots, development, ->(requirement : Requirement) { fetch(requirement) })
      graph.missing.each do |missing|
        if strict
          raise Error.new("Missing dependency #{missing}")
        else
          output.puts "garnet: warning: missing dependency #{missing}"
        end
      end
      graph
    end

    # CRYSTAL_PATH for *graph*.
    def crystal_path(graph : DependencyGraph) : String
      CrystalPath.compute(base_path, graph.shards)
    end

    # Builds stale native libraries for *graph*. With *required*, failures
    # of other shards' native builds only warn (see `NativeBuilder#build`).
    def build_natives(graph : DependencyGraph, force = false, required : Set(String)? = nil) : Array(NativeStep)
      NativeBuilder.new(File.join(state_dir, "natives"), output, force).build(NativeBuilder.plan(graph.shards), required)
    end

    # Ensures the workspace state directory exists and is ignored by git.
    def state_dir : String
      Context.ignored_dir(workspace.state_dir)
    end

    # Creates *dir* holding a `.gitignore` that ignores everything in it.
    def self.ignored_dir(dir : String) : String
      Dir.mkdir_p(dir)
      ignore = File.join(dir, ".gitignore")
      File.write(ignore, "*\n") unless File.exists?(ignore)
      dir
    end

    # Clones a remote requirement into `.garnet/deps/<name>` at its pinned revision.
    def fetch(requirement : Requirement) : ShardManifest?
      url = requirement.remote_url
      return nil if url.nil? || @offline
      destination = File.join(workspace.deps_dir, requirement.name)
      return workspace.add(destination) if File.file?(File.join(destination, ShardManifest::FILENAME))
      Dir.mkdir_p(File.join(state_dir, "deps"))
      temporary = "#{destination}.partial-#{Process.pid}"
      output.puts "garnet: fetching #{requirement.name} from #{url}#{requirement.revision.try { |revision| " at #{revision}" }}"
      begin
        git(["clone", "--quiet", url, temporary])
        if revision = requirement.revision
          git(["-C", temporary, "checkout", "--quiet", revision])
        end
        File.rename(temporary, destination)
      ensure
        FileUtils.rm_rf(temporary) if Dir.exists?(temporary)
      end
      workspace.add(destination)
    rescue error : Error | File::Error
      output.puts "garnet: warning: could not fetch #{requirement.name}: #{error.message}. Set GARNET_SHARD_PATH to a checkout of it to build offline"
      nil
    end

    # The outcome of updating one fetched shard.
    record DependencyUpdate, name : String, summary : String, failed : Bool = false do
      def failed? : Bool
        failed
      end
    end

    # Pulls the latest commits into the shards `#fetch` cloned under
    # `.garnet/deps` (all of them, or those in *names*). A checkout on a
    # branch fast-forwards to its remote; one pinned to a commit or tag
    # (a detached HEAD) stays as it is. Native libraries rebuild on the next
    # build because their inputs changed.
    def update_fetched(names : Array(String) = [] of String) : Array(DependencyUpdate)
      dir = workspace.deps_dir
      return [] of DependencyUpdate unless Dir.exists?(dir)
      children = Dir.children(dir).select { |child| Dir.exists?(File.join(dir, child, ".git")) }.sort!
      unknown = names - children
      raise Error.new("No fetched shard named #{unknown.join(", ")} in #{dir}") unless unknown.empty?
      children.select! { |child| names.includes?(child) } unless names.empty?
      children.map { |child| update_checkout(child, File.join(dir, child)) }
    end

    private def update_checkout(name : String, checkout : String) : DependencyUpdate
      branch = git_output(["-C", checkout, "symbolic-ref", "--quiet", "--short", "HEAD"])
      return DependencyUpdate.new(name, "pinned at #{git_output(["-C", checkout, "rev-parse", "--short", "HEAD"]) || "?"}, left as is") unless branch
      before = git_output(["-C", checkout, "rev-parse", "--short", "HEAD"])
      git(["-C", checkout, "pull", "--ff-only", "--quiet"])
      after = git_output(["-C", checkout, "rev-parse", "--short", "HEAD"])
      DependencyUpdate.new(name, before == after ? "#{branch} already at #{after}" : "#{branch} #{before} -> #{after}")
    rescue error : Error
      DependencyUpdate.new(name, error.message || "update failed", failed: true)
    end

    # The trimmed standard output of a git command, or nil when it fails.
    private def git_output(arguments : Array(String)) : String?
      io = IO::Memory.new
      status = Process.run("git", arguments, output: io, error: Process::Redirect::Close)
      status.success? ? io.to_s.strip.presence : nil
    rescue File::NotFoundError | IO::Error
      nil
    end

    private def git(arguments : Array(String)) : Nil
      status = Process.run("git", arguments, output: Process::Redirect::Close, error: output)
      raise Error.new("git #{arguments.first} failed") unless status.success?
    rescue error : File::NotFoundError | IO::Error
      raise Error.new("cannot run git: #{error.message}")
    end

    # Roots for a list of paths: each path's nearest project file or shard.
    # Paths inside a project use its default target unless *target* is given.
    def roots_for_paths(paths : Array(String), target : String? = nil) : Array(ShardManifest)
      paths.compact_map do |path|
        expanded = File.expand_path(path)
        project_dir = Project.find(expanded)
        shard = workspace.owner?(expanded)
        if project_dir && (shard.nil? || project_dir.size >= shard.dir.size)
          project = Project.load(project_dir)
          project.root(project.target(target))
        else
          shard || begin
            output.puts "garnet: warning: #{path} is not inside a shard or project"
            nil
          end
        end
      end.uniq(&.name)
    end

    # The shard named *name*, or an error.
    def shard(name : String) : ShardManifest
      workspace.shards[name]? || raise Error.new("No shard named #{name} in #{workspace.root}")
    end

    # Build environment for compiling *entry* with a graph, with
    # `CRYSTAL_CACHE_DIR` defaulting to *cache* (see `Host.compiler_cache`).
    def environment(graph : DependencyGraph, cache : String, entry : String, *, single_module : Bool = false) : Hash(String, String)
      {
        "CRYSTAL_PATH"      => crystal_path(graph),
        "CRYSTAL_CACHE_DIR" => Host.compiler_cache(cache, entry, single_module: single_module),
      }
    end
  end
end
