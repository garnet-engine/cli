require "./spec_helper"

private def run_git(dir : String, *arguments : String) : String
  io = IO::Memory.new
  status = Process.run("git", ["-c", "user.name=Spec", "-c", "user.email=spec@example.com", "-c", "init.defaultBranch=main", "-c", "commit.gpgsign=false"] + arguments.to_a,
    chdir: dir, output: io, error: io)
  raise "git #{arguments.join(" ")} failed: #{io}" unless status.success?
  io.to_s.strip
end

private def commit(dir : String, file : String, text : String) : String
  File.write(File.join(dir, file), text)
  run_git(dir, "add", "-A")
  run_git(dir, "commit", "-q", "-m", file)
  run_git(dir, "rev-parse", "--short", "HEAD")
end

describe "Garnet::CLI::Context#update_fetched" do
  it "fast-forwards fetched shards on a branch and leaves pinned ones" do
    with_tree({"cli/shard.yml" => shard_yml("garnet-cli")}) do |root|
      upstream = File.join(root, "upstream")
      Dir.mkdir_p(upstream)
      run_git(upstream, "init", "-q")
      first = commit(upstream, "shard.yml", "name: tracked\nversion: 0.1.0\n")
      deps = File.join(root, ".garnet", "deps")
      Dir.mkdir_p(deps)
      run_git(deps, "clone", "-q", upstream, "tracked")
      run_git(deps, "clone", "-q", upstream, "pinned")
      run_git(File.join(deps, "pinned"), "checkout", "-q", first)
      second = commit(upstream, "native.c", "int x;\n")

      context = Garnet::CLI::Context.new(Garnet::CLI::Workspace.open(root), IO::Memory.new)
      updates = context.update_fetched

      updates.map(&.name).should eq ["pinned", "tracked"]
      updates.none?(&.failed?).should be_true
      updates[0].summary.should eq "pinned at #{first}, left as is"
      updates[1].summary.should eq "main #{first} -> #{second}"
      File.exists?(File.join(deps, "tracked", "native.c")).should be_true
      File.exists?(File.join(deps, "pinned", "native.c")).should be_false
      context.update_fetched(["tracked"]).map(&.summary).should eq ["main already at #{second}"]
      expect_raises(Garnet::CLI::Error, /No fetched shard named missing/) { context.update_fetched(["missing"]) }
    end
  end
end
