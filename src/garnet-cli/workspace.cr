require "./manifest"

module Garnet::CLI
  # Every shard the tool can see: the top-level shards of a Garnet checkout,
  # vendored `lib/` installs beneath them, remote dependencies fetched into
  # `.garnet/deps`, and directories named by `GARNET_SHARD_PATH`.
  #
  # Discovery is by directory scan, so a new top-level shard is picked up
  # without editing any list.
  class Workspace
    # Marker that identifies a Garnet checkout root.
    MARKER = File.join("cli", "shard.yml")

    # The Garnet checkout root. Absolute.
    getter root : String
    # Shards by name. The first discovered wins, in the order top-level,
    # extra paths, fetched dependencies, vendored `lib/` installs.
    getter shards = {} of String => ShardManifest
    @by_dir = {} of String => ShardManifest

    # Indexes *root*. *extra_paths* are shard directories or directories of
    # shard directories, searched after the top level.
    def initialize(root : String, extra_paths : Array(String) = [] of String)
      @root = File.expand_path(root)
      scan_children(@root)
      extra_paths.each do |path|
        path = File.expand_path(path)
        File.file?(File.join(path, ShardManifest::FILENAME)) ? add(path) : scan_children(path)
      end
      scan_children(deps_dir)
      scanned = Set(String).new
      @by_dir.values.dup.each { |manifest| scan_vendored(manifest.dir, scanned: scanned) }
    end

    # Indexes the checkout containing this tool, plus `GARNET_SHARD_PATH`.
    def self.open(root : String) : Workspace
      new(root, ENV["GARNET_SHARD_PATH"]?.try { |value| Host.split_path(value) } || [] of String)
    end

    # Walks up from *start* to the first directory containing `cli/shard.yml`.
    def self.find_root(start : String) : String?
      dir = File.expand_path(start)
      loop do
        return dir if File.file?(File.join(dir, MARKER))
        parent = File.dirname(dir)
        return nil if parent == dir
        dir = parent
      end
    end

    # Directory for tool state: native build stamps, fetched dependencies, the CLI binary.
    def state_dir : String
      File.join(root, ".garnet")
    end

    # Where remote dependencies are cloned.
    def deps_dir : String
      File.join(state_dir, "deps")
    end

    # The shard whose shard.yml is in *dir*, if indexed.
    def at?(dir : String) : ShardManifest?
      @by_dir[File.expand_path(dir)]?
    end

    # Registers the shard in *dir*, returning the existing entry if already indexed.
    def add(dir : String) : ShardManifest
      dir = File.expand_path(dir)
      @by_dir[dir]? || begin
        manifest = ShardManifest.load(dir)
        @by_dir[dir] = manifest
        @shards[manifest.name] ||= manifest
        manifest
      end
    end

    # The shard installed in *dir*, a `lib/` entry.
    private def installed(dir : String) : ShardManifest
      linked = linked?(dir) if File.symlink?(dir)
      linked || at?(dir) || add(dir)
    end

    # The indexed shard whose directory is *dir* after following symlinks.
    # `shards install` links path dependencies into `lib/`; resolving such a
    # link to the workspace checkout it points at keeps one copy of the shard
    # in the graph, so Crystal never loads its files under two paths.
    private def linked?(dir : String) : ShardManifest?
      real = File.realpath(dir)
      @by_dir.each do |indexed, manifest|
        return manifest if indexed != dir && File.exists?(indexed) && File.realpath(indexed) == real
      end
      nil
    end

    # The nearest shard containing *path*, walking up but not above the root
    # of the shard tree that holds it.
    def owner?(path : String) : ShardManifest?
      dir = File.expand_path(path)
      dir = File.dirname(dir) unless Dir.exists?(dir)
      loop do
        if File.file?(File.join(dir, ShardManifest::FILENAME))
          return at?(dir) || add(dir)
        end
        parent = File.dirname(dir)
        return nil if parent == dir
        dir = parent
      end
    end

    # Finds the shard satisfying *requirement* as declared by *from*.
    #
    # Path requirements resolve relative to the declaring shard. Remote
    # requirements look first in the declarer's `lib/` (where `shards install`
    # puts them), then by name. If a path does not exist the name is tried,
    # so a shard checked out elsewhere and listed in `GARNET_SHARD_PATH`
    # still satisfies it.
    def resolve?(requirement : Requirement, from : ShardManifest?) : ShardManifest?
      base = from.try(&.dir) || root
      if path = requirement.path
        dir = File.expand_path(path, base)
        if File.file?(File.join(dir, ShardManifest::FILENAME))
          manifest = at?(dir) || add(dir)
          return manifest if manifest.name == requirement.name
        end
      elsif requirement.remote_url
        installed = File.join(base, "lib", requirement.name)
        return installed(installed) if File.file?(File.join(installed, ShardManifest::FILENAME))
      end
      @shards[requirement.name]?
    end

    # Every top-level shard in the checkout, sorted by directory name.
    def top_level : Array(ShardManifest)
      @by_dir.values.select { |shard| File.dirname(shard.dir) == root }.sort_by(&.dir)
    end

    private def scan_children(dir : String) : Nil
      return unless Dir.exists?(dir)
      Dir.children(dir).sort.each do |child|
        next if child.starts_with?('.')
        path = File.join(dir, child)
        add(path) if File.file?(File.join(path, ShardManifest::FILENAME))
      end
    end

    # Indexes the `lib/` installs under *dir*, and theirs, a few levels deep.
    #
    # Worktrees and `shards install` with path overrides fill `lib/` with
    # symlinks back to sibling checkouts, whose own `lib/` folders link back
    # again. Each real directory is scanned once (*scanned* holds resolved
    # paths), so cycles end at once instead of multiplying with every level.
    private def scan_vendored(dir : String, depth = 0, scanned = Set(String).new) : Nil
      return if depth > 3
      vendor = File.join(dir, "lib")
      return unless Dir.exists?(vendor)
      return unless scanned.add?(real_path(vendor))
      Dir.children(vendor).sort.each do |child|
        path = File.join(vendor, child)
        next unless File.file?(File.join(path, ShardManifest::FILENAME))
        add(path)
        scan_vendored(path, depth + 1, scanned)
      end
    end

    # The path of *path* with every symlink resolved. `File.realpath` can
    # leave directory symlinks in place on Windows, which would make each
    # trip around a `lib/` cycle look like a new directory, so links are
    # also resolved one component at a time.
    private def real_path(path : String) : String
      resolved = begin
        File.realpath(path)
      rescue File::Error
        File.expand_path(path)
      end
      resolve_links(resolved)
    end

    private def resolve_links(path : String, hops = 0) : String
      return path if hops > 40
      parts = Path[path].parts
      current = Path[parts.first]
      parts.each_with_index do |part, index|
        next if index == 0
        current = current / part
        next unless File.symlink?(current.to_s)
        target = File.readlink(current.to_s)
        base = Path[File.expand_path(target, current.parent.to_s)]
        rest = parts[(index + 1)..]
        return resolve_links(rest.reduce(base) { |acc, piece| acc / piece }.to_s, hops + 1)
      rescue File::Error
        return path
      end
      current.normalize.to_s
    end
  end
end
