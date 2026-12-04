require "./spec_helper"

describe Garnet::CLI::Workspace do
  it "indexes vendored lib/ installs that symlink back to each other without looping" do
    names = (1..16).map { |index| "shard#{index}" }
    files = {"cli/shard.yml" => shard_yml("garnet-cli")}
    names.each { |name| files["#{name}/shard.yml"] = shard_yml(name) }
    with_tree(files) do |root|
      # Every shard's lib/ links to every shard, itself included, the way a
      # worktree with path overrides looks: a cycle at every level.
      names.each do |name|
        Dir.mkdir_p(File.join(root, name, "lib"))
        names.each { |other| File.symlink(File.join("..", "..", other), File.join(root, name, "lib", other)) }
      end
      workspace = nil
      elapsed = Time.measure { workspace = Garnet::CLI::Workspace.new(root) }
      elapsed.should be < 5.seconds
      shards = workspace.not_nil!.shards
      names.each { |name| shards[name].dir.should eq(File.join(root, name)) }
    end
  end

  it "survives a lib/ that links to its own shard" do
    with_tree({"cli/shard.yml" => shard_yml("garnet-cli"), "solo/shard.yml" => shard_yml("solo")}) do |root|
      Dir.mkdir_p(File.join(root, "solo", "lib"))
      File.symlink("..", File.join(root, "solo", "lib", "solo"))
      Garnet::CLI::Workspace.new(root).shards["solo"].dir.should eq(File.join(root, "solo"))
    end
  end

  it "still finds installs nested in a vendored shard's own lib/" do
    files = {
      "cli/shard.yml"                     => shard_yml("garnet-cli"),
      "app/shard.yml"                     => shard_yml("app"),
      "app/lib/outer/shard.yml"           => shard_yml("outer"),
      "app/lib/outer/lib/inner/shard.yml" => shard_yml("inner"),
    }
    with_tree(files) do |root|
      Garnet::CLI::Workspace.new(root).shards["inner"].dir.should eq(File.join(root, "app", "lib", "outer", "lib", "inner"))
    end
  end
end
