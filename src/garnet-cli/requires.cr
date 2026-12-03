require "./graph"
require "./host"

module Garnet::CLI
  # Finds `require` statements and the shards that satisfy them, to check
  # that shard.yml and project files declare what the code uses.
  module Requires
    # A non-relative require in *file* at *line*.
    record Use, name : String, file : String, line : Int32

    # A require whose provider is not declared where it is used.
    record Finding, kind : Symbol, scope : String, use : Use, provider : String? do
      def to_s(io : IO) : Nil
        io << scope << ": " << use.file << ':' << use.line << " requires " << use.name.inspect
        case kind
        when :undeclared then io << ", provided by " << provider << ", which is not a dependency"
        when :indirect   then io << ", provided by " << provider << ", which is only an indirect dependency"
        when :unresolved then io << ", which no known shard or the standard library provides"
        end
      end
    end

    # The quoted paths of `require` lines in *source*, with line numbers.
    # Interpolated macro requires are skipped.
    def self.scan(source : String) : Array({String, Int32})
      result = [] of {String, Int32}
      source.each_line.with_index(1) do |line, number|
        next unless match = line.match(/\A\s*require\s+"([^"]+)"/)
        name = match[1]
        result << {name, number} unless name.includes?("{{")
      end
      result
    end

    # Whether *name* is relative (`./x`, `../x`).
    def self.relative?(name : String) : Bool
      name.starts_with?("./") || name.starts_with?("../")
    end

    # Whether directory *base* satisfies `require "name"` as the compiler
    # would: `name.cr`, `name/<last>.cr`, or a directory for glob requires.
    def self.provides?(base : String, name : String) : Bool
      if name.ends_with?("/*") || name.ends_with?("/**")
        return Dir.exists?(File.join(base, name.rchop("/**").rchop("/*")))
      end
      name = name.rchop(".cr")
      File.file?(File.join(base, "#{name}.cr")) || File.file?(File.join(base, name, "#{File.basename(name)}.cr"))
    end

    # Files reached from *entries* through relative requires, entries included.
    # Non-relative requires found along the way are returned as uses.
    def self.closure(entries : Array(String)) : {Array(String), Array(Use)}
      seen = Set(String).new
      uses = [] of Use
      pending = entries.map { |entry| File.expand_path(entry) }
      until pending.empty?
        file = pending.shift
        next if seen.includes?(file) || !File.file?(file)
        seen << file
        scan(File.read(file)).each do |(name, line)|
          if relative?(name)
            pending.concat(expand(File.dirname(file), name))
          else
            uses << Use.new(name, file, line)
          end
        end
      end
      {seen.to_a.sort, uses}
    end

    # The files `require "name"` loads, relative to *dir*.
    def self.expand(dir : String, name : String) : Array(String)
      if name.ends_with?("/**")
        Host.glob(File.join(File.expand_path(name.rchop("/**"), dir), "**", "*.cr")).sort
      elsif name.ends_with?("/*")
        Host.glob(File.join(File.expand_path(name.rchop("/*"), dir), "*.cr")).sort
      else
        path = File.expand_path(name.rchop(".cr"), dir)
        [path + ".cr", File.join(path, "#{File.basename(path)}.cr")].select { |candidate| File.file?(candidate) }.first(1)
      end
    end

    # The names of the *shards* whose source files the require closure of
    # *entries* reaches: relative requires are followed, and each other
    # require is resolved to the shard whose `src` provides it, whose files
    # are then followed in turn. Like `.scan`, it reads require lines without
    # evaluating macros, so flag-guarded requires count as reached.
    def self.reachable_shards(entries : Array(String), shards : Enumerable(ShardManifest)) : Set(String)
      sources = shards.compact_map { |shard| shard.src_dir.try { |src| {shard.name, src} } }
      reached = Set(String).new
      followed = Set(String).new
      pending = entries
      until pending.empty?
        files, uses = closure(pending)
        followed.concat(files)
        pending = [] of String
        uses.each do |use|
          name, src = sources.find { |(_, dir)| provides?(dir, use.name) } || next
          reached << name
          expand(src, "./#{use.name}").each { |file| pending << file unless followed.includes?(file) }
        end
      end
      reached
    end

    # Matches uses to providers and reports those the declared graph lacks.
    class Checker
      def initialize(@workspace : Workspace, @stdlib : Array(String))
      end

      # The shard providing `require "name"`, :stdlib, or nil when unknown.
      def provider(name : String) : ShardManifest | Symbol | Nil
        return :stdlib if @stdlib.any? { |dir| Requires.provides?(dir, name) }
        @workspace.shards.values.sort_by(&.name).find do |shard|
          (src = shard.src_dir) && Requires.provides?(src, name)
        end
      end

      # Checks *uses* made by code belonging to *owner*, whose direct
      # dependencies are *direct* and whose transitive closure is *graph*.
      def check(scope : String, owner : String, uses : Array(Use), direct : Array(String), graph : DependencyGraph) : Array(Finding)
        reachable = graph.names.to_set
        uses.compact_map do |use|
          found = provider(use.name)
          case found
          when :stdlib
            nil
          when ShardManifest
            next if found.name == owner || direct.includes?(found.name)
            Finding.new(reachable.includes?(found.name) ? :indirect : :undeclared, scope, use, found.name)
          else
            Finding.new(:unresolved, scope, use, nil)
          end
        end
      end
    end
  end
end
