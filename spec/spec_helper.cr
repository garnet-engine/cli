require "spec"
require "file_utils"
require "../src/garnet-cli"

# Builds a throwaway directory tree for a spec and removes it afterwards.
def with_tree(files : Hash(String, String), &)
  root = File.tempname("garnet-cli-spec")
  files.each do |path, contents|
    full = File.join(root, path)
    Dir.mkdir_p(File.dirname(full))
    File.write(full, contents)
  end
  Dir.mkdir_p(root)
  begin
    yield root
  ensure
    FileUtils.rm_rf(root)
  end
end

# A minimal shard.yml.
def shard_yml(name : String, dependencies = {} of String => String, development = {} of String => String, postinstall : String? = nil) : String
  String.build do |io|
    io << "name: " << name << "\nversion: 0.1.0\n"
    io << "scripts:\n  postinstall: " << postinstall << '\n' if postinstall
    {"dependencies" => dependencies, "development_dependencies" => development}.each do |key, entries|
      next if entries.empty?
      io << key << ":\n"
      entries.each { |dep, source| io << "  " << dep << ":\n    " << source << '\n' }
    end
  end
end
