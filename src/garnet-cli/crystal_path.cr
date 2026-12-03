require "./manifest"
require "./host"

module Garnet::CLI
  # Builds CRYSTAL_PATH from a dependency graph instead of a hand-kept list.
  module CrystalPath
    # The compiler's built-in CRYSTAL_PATH, ignoring any CRYSTAL_PATH already
    # exported, so results do not depend on the caller's shell.
    def self.default : String
      output = IO::Memory.new
      environment = {"CRYSTAL_PATH" => nil.as(String?)}
      status = Process.run("crystal", ["env", "CRYSTAL_PATH"], env: environment, output: output, error: Process::Redirect::Inherit)
      raise Error.new("`crystal env CRYSTAL_PATH` failed; is Crystal installed?") unless status.success?
      output.to_s.strip
    rescue error : File::NotFoundError | IO::Error
      raise Error.new("Cannot run crystal: #{error.message}")
    end

    # *base* followed by the `src` directory of each shard, in the given
    # order, without duplicates. Shards without `src` are skipped. Entries
    # are separated by `Host::PATH_SEPARATOR`.
    def self.compute(base : String, shards : Enumerable(ShardManifest)) : String
      entries = Host.split_path(base)
      shards.each do |shard|
        next unless src = shard.src_dir
        entries << src unless entries.includes?(src)
      end
      entries.join(Host::PATH_SEPARATOR)
    end

    # The stdlib directories from a CRYSTAL_PATH value: its absolute entries.
    def self.stdlib_dirs(base : String) : Array(String)
      Host.split_path(base).select { |entry| Path[entry].absolute? && Dir.exists?(entry) }
    end
  end
end
