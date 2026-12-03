require "./spec_helper"

private def tree
  {
    "cli/shard.yml"           => shard_yml("garnet-cli"),
    "base/shard.yml"          => shard_yml("garnet-base"),
    "base/src/garnet-base.cr" => "",
    "mid/shard.yml"           => shard_yml("garnet-mid", {"garnet-base" => "path: ../base"}, {"garnet-tooling" => "path: ../tooling"}),
    "mid/src/garnet-mid.cr"   => "",
    "tooling/shard.yml"       => shard_yml("garnet-tooling"),
    "top/shard.yml"           => shard_yml("garnet-top", {"garnet-mid" => "path: ../mid", "gone" => "path: ../gone"},
      {"garnet-base" => "path: ../base"}),
    "vendored/shard.yml"            => shard_yml("vendored", {"remote" => "github: example/remote"}),
    "vendored/lib/remote/shard.yml" => shard_yml("remote"),
  }
end

describe Garnet::CLI::DependencyGraph do
  it "orders shards after their dependencies and reports what is missing" do
    with_tree(tree) do |root|
      workspace = Garnet::CLI::Workspace.new(root)
      graph = Garnet::CLI::DependencyGraph.new(workspace, [workspace.shards["garnet-top"]])
      graph.names.should eq ["garnet-base", "garnet-mid", "garnet-top"]
      graph.edges["garnet-top"].should eq ["garnet-base", "garnet-mid"]
      graph.missing.map(&.requirement.name).should eq ["gone"]
      graph.missing.first.to_s.should contain "required by garnet-top at path ../gone"
    end
  end

  it "includes development dependencies of roots only" do
    with_tree(tree) do |root|
      workspace = Garnet::CLI::Workspace.new(root)
      mid = workspace.shards["garnet-mid"]
      Garnet::CLI::DependencyGraph.new(workspace, [mid]).names.should contain "garnet-tooling"
      Garnet::CLI::DependencyGraph.new(workspace, [mid], development: false).names.should_not contain "garnet-tooling"
      top = Garnet::CLI::DependencyGraph.new(workspace, [workspace.shards["garnet-top"]])
      top.names.should_not contain "garnet-tooling"
    end
  end

  it "keeps a root's development dependencies when another root reaches it first" do
    # garnet-alpha sorts before garnet-mid and depends on it, so garnet-mid is
    # first reached as a dependency before its own turn as a root.
    alpha = {"alpha/shard.yml" => shard_yml("garnet-alpha", {"garnet-mid" => "path: ../mid"})}
    with_tree(tree.merge(alpha)) do |root|
      workspace = Garnet::CLI::Workspace.new(root)
      graph = Garnet::CLI::DependencyGraph.new(workspace, [workspace.shards["garnet-mid"], workspace.shards["garnet-alpha"]])
      graph.names.should contain "garnet-tooling"
    end
  end

  it "resolves remote requirements from the declarer's lib directory" do
    with_tree(tree) do |root|
      workspace = Garnet::CLI::Workspace.new(root)
      graph = Garnet::CLI::DependencyGraph.new(workspace, [workspace.shards["vendored"]])
      graph.names.should eq ["remote", "vendored"]
      graph.shards.first.dir.should eq File.join(root, "vendored", "lib", "remote")
    end
  end

  it "treats a lib entry linked to a workspace checkout as that checkout" do
    with_tree({"cli/shard.yml"      => shard_yml("garnet-cli"),
               "color/shard.yml"    => shard_yml("garnet-color"),
               "color/src/a.cr"     => "",
               "gfx/shard.yml"      => shard_yml("garnet-gfx", {"garnet-color" => "github: example/color"}),
               "scene/shard.yml"    => shard_yml("garnet-scene", {"garnet-gfx" => "github: example/gfx", "garnet-color" => "github: example/color"}),
               "consumer/shard.yml" => shard_yml("consumer", {"garnet-color" => "path: ../color"})}) do |root|
      Dir.mkdir_p(File.join(root, "scene/lib"))
      Dir.mkdir_p(File.join(root, "gfx/lib"))
      File.symlink(File.join(root, "gfx"), File.join(root, "scene/lib/garnet-gfx"))
      File.symlink(File.join(root, "color"), File.join(root, "scene/lib/garnet-color"))
      File.symlink(File.join(root, "color"), File.join(root, "gfx/lib/garnet-color"))
      workspace = Garnet::CLI::Workspace.new(root)
      graph = Garnet::CLI::DependencyGraph.new(workspace, [workspace.shards["garnet-scene"], workspace.shards["consumer"]])
      graph.shards.select(&.name.==("garnet-color")).map(&.dir).should eq([File.join(root, "color")])
      graph.shards.find!(&.name.==("garnet-gfx")).dir.should eq(File.join(root, "gfx"))
    end
  end

  it "asks the fetcher for remote requirements it cannot find" do
    with_tree(tree.merge({"fetched/shard.yml"         => shard_yml("fetched", {"elsewhere" => "github: example/elsewhere"}),
                          "cache/elsewhere/shard.yml" => shard_yml("elsewhere")})) do |root|
      workspace = Garnet::CLI::Workspace.new(root)
      asked = [] of String
      fetch = ->(requirement : Garnet::CLI::Requirement) do
        asked << requirement.name
        workspace.add(File.join(root, "cache", requirement.name)).as(Garnet::CLI::ShardManifest?)
      end
      graph = Garnet::CLI::DependencyGraph.new(workspace, [workspace.shards["fetched"]], fetch: fetch)
      asked.should eq ["elsewhere"]
      graph.missing.should be_empty
    end
  end

  it "falls back to a shard of the same name when a path does not exist" do
    with_tree(tree.merge({"extra/garnet-gone/shard.yml" => shard_yml("gone")})) do |root|
      workspace = Garnet::CLI::Workspace.new(root, [File.join(root, "extra")])
      graph = Garnet::CLI::DependencyGraph.new(workspace, [workspace.shards["garnet-top"]])
      graph.missing.should be_empty
      graph.names.should contain "gone"
    end
  end
end

describe Garnet::CLI::Workspace do
  it "finds the checkout root and the shard owning a path" do
    with_tree(tree.merge({"mid/src/deep/file.cr" => ""})) do |root|
      Garnet::CLI::Workspace.find_root(File.join(root, "mid/src/deep")).should eq root
      workspace = Garnet::CLI::Workspace.new(root)
      workspace.owner?(File.join(root, "mid/src/deep/file.cr")).try(&.name).should eq "garnet-mid"
      workspace.top_level.map(&.name).should contain "garnet-base"
      workspace.top_level.map(&.name).should_not contain "remote"
    end
  end
end

describe Garnet::CLI::CrystalPath do
  it "appends each shard's src once, in graph order, after the base path" do
    with_tree(tree) do |root|
      workspace = Garnet::CLI::Workspace.new(root)
      graph = Garnet::CLI::DependencyGraph.new(workspace, [workspace.shards["garnet-top"]])
      sep = Garnet::CLI::Host::PATH_SEPARATOR
      base = File.join(root, "base", "src")
      path = Garnet::CLI::CrystalPath.compute("lib#{sep}/std#{sep}#{base}", graph.shards)
      # garnet-top has no src directory, so it adds nothing.
      path.should eq "lib#{sep}/std#{sep}#{base}#{sep}#{File.join(root, "mid", "src")}"
    end
  end

  it "keeps absolute entries as stdlib directories" do
    Garnet::CLI::CrystalPath.stdlib_dirs("lib#{Garnet::CLI::Host::PATH_SEPARATOR}#{Dir.current}").should eq [Dir.current]
  end
end
