require "./spec_helper"

private def tree
  {
    "cli/shard.yml"                         => shard_yml("garnet-cli"),
    "std/json.cr"                           => "",
    "ui/shard.yml"                          => shard_yml("garnet-ui", {"garnet-scene" => "path: ../scene"}),
    "ui/src/garnet-ui.cr"                   => "require \"garnet-scene\"\nrequire \"garnet-math/vector\"\nrequire \"./garnet-ui/**\"\n",
    "ui/src/garnet-ui/ios.cr"               => "",
    "scene/shard.yml"                       => shard_yml("garnet-scene", {"garnet-math" => "path: ../math"}),
    "scene/src/garnet-scene.cr"             => "",
    "math/shard.yml"                        => shard_yml("garnet-math"),
    "math/src/garnet-math/vector/vector.cr" => "",
    "game/main.cr"                          => "require \"json\"\nrequire \"./parts/*\"\n  require \"garnet-ui/ios\"\n# require \"commented\" is fine\nrequire \"{{name}}\"\n",
    "game/parts/a.cr"                       => "require \"../shared\"\nrequire \"mystery\"\n",
    "game/shared.cr"                        => "require \"garnet-ui\"\n",
  }
end

describe Garnet::CLI::Requires do
  it "scans quoted requires with line numbers and skips macro interpolation" do
    Garnet::CLI::Requires.scan("require \"a\"\n  require \"b/c\"\nx = 1 # require \"d\"\nrequire \"{{e}}\"\n").should eq [{"a", 1}, {"b/c", 2}]
  end

  it "matches files as the compiler does" do
    with_tree(tree) do |root|
      src = File.join(root, "math/src")
      Garnet::CLI::Requires.provides?(src, "garnet-math/vector").should be_true
      Garnet::CLI::Requires.provides?(File.join(root, "ui/src"), "garnet-ui/**").should be_true
      Garnet::CLI::Requires.provides?(src, "garnet-math/matrix").should be_false
    end
  end

  it "follows relative and glob requires from entry files" do
    with_tree(tree) do |root|
      files, uses = Garnet::CLI::Requires.closure([File.join(root, "game/main.cr")])
      files.map { |file| Path[file].relative_to(root).to_posix.to_s }.should eq ["game/main.cr", "game/parts/a.cr", "game/shared.cr"]
      uses.map(&.name).should eq ["json", "garnet-ui/ios", "mystery", "garnet-ui"]
    end
  end

  it "classifies undeclared, indirect, unresolved and standard-library uses" do
    with_tree(tree) do |root|
      workspace = Garnet::CLI::Workspace.new(root)
      checker = Garnet::CLI::Requires::Checker.new(workspace, [File.join(root, "std")])
      ui = workspace.shards["garnet-ui"]
      graph = Garnet::CLI::DependencyGraph.new(workspace, [ui], development: false)
      uses = Garnet::CLI::Requires.scan(File.read(File.join(root, "ui/src/garnet-ui.cr"))).map { |(name, line)| Garnet::CLI::Requires::Use.new(name, "garnet-ui.cr", line) }
      uses << Garnet::CLI::Requires::Use.new("json", "x.cr", 1)
      uses << Garnet::CLI::Requires::Use.new("nowhere", "x.cr", 2)
      uses.reject! { |use| Garnet::CLI::Requires.relative?(use.name) }
      findings = checker.check("garnet-ui", "garnet-ui", uses, ["garnet-scene"], graph)
      findings.map { |finding| {finding.kind, finding.use.name} }.should eq [{:indirect, "garnet-math/vector"}, {:unresolved, "nowhere"}]
      findings.first.to_s.should contain "only an indirect dependency"

      scene_only = Garnet::CLI::DependencyGraph.new(workspace, [workspace.shards["garnet-scene"]], development: false)
      undeclared = checker.check("game", "game", [Garnet::CLI::Requires::Use.new("garnet-ui", "g.cr", 1)], [] of String, scene_only)
      undeclared.first.kind.should eq :undeclared
    end
  end

  it "finds the shards a build's require closure reaches" do
    with_tree(tree.merge({
      "editor/shard.yml"              => shard_yml("garnet-editor"),
      "editor/src/garnet-editor.cr"   => "",
      "scene/src/garnet-scene.cr"     => "require \"./garnet-scene/*\"\n",
      "scene/src/garnet-scene/one.cr" => "{% if flag?(:never) %}\n  require \"garnet-math/vector\"\n{% end %}\n",
    })) do |root|
      workspace = Garnet::CLI::Workspace.new(root)
      reached = Garnet::CLI::Requires.reachable_shards([File.join(root, "game", "main.cr")], workspace.shards.values)
      reached.to_a.sort.should eq ["garnet-math", "garnet-scene", "garnet-ui"]
    end
  end
end
