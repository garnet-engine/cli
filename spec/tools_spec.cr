require "./spec_helper"

private def tool_workspace(main : String, &)
  with_tree({
    "cli/shard.yml"     => shard_yml("garnet-cli"),
    "tooly/shard.yml"   => "name: tooly\nversion: 0.1.0\ntargets:\n  tooly-run:\n    main: src/main.cr\n",
    "tooly/src/main.cr" => main,
  }) do |root|
    output = IO::Memory.new
    yield root, Garnet::CLI::ToolBuilder.new(Garnet::CLI::Context.new(Garnet::CLI::Workspace.open(root), output)), output
  end
end

describe Garnet::CLI::ToolBuilder do
  it "builds a shard's target once and rebuilds when its sources change" do
    tool_workspace(%(puts "first"\nexit 4\n)) do |root, tools, log|
      STDERR.puts "tool target: compiling the tool"
      executable = tools.executable("tooly", "tooly-run")
      executable.should eq(Garnet::CLI::Host.executable(File.join(root, ".garnet", "tools", "tooly", "tooly-run")))
      STDERR.puts "tool target: running the tool"
      io = IO::Memory.new
      Process.run(executable, output: io).exit_code.should eq(4)
      io.to_s.should eq("first\n")
      log.to_s.scan("building tooly-run").size.should eq(1)
      STDERR.puts "tool target: reusing the tool"
      tools.executable("tooly", "tooly-run")
      log.to_s.scan("building tooly-run").size.should eq(1)
      STDERR.puts "tool target: editing the tool"
      File.write(File.join(root, "tooly/src/main.cr"), %(exit 5\n))
      STDERR.puts "tool target: rebuilding the tool"
      rebuilt = tools.executable("tooly", "tooly-run")
      STDERR.puts "tool target: running the rebuilt tool"
      Process.run(rebuilt).exit_code.should eq(5)
      STDERR.puts "tool target: checking the build count"
      log.to_s.scan("building tooly-run").size.should eq(2)
    end
  end

  it "reports unknown shards and targets" do
    tool_workspace("") do |_root, tools, _log|
      expect_raises(Garnet::CLI::Error, /No shard named missing/) { tools.executable("missing", "x") }
      expect_raises(Garnet::CLI::Error, /tooly declares no target other \(targets: tooly-run\)/) { tools.executable("tooly", "other") }
    end
  end

  it "reports compile failures" do
    tool_workspace("this is not crystal\n") do |_root, tools, _log|
      expect_raises(Garnet::CLI::Error, /Building tooly-run failed/) { tools.executable("tooly", "tooly-run") }
    end
  end

  it "signs manifests, sources and native inputs" do
    with_tree({"a/shard.yml" => "name: a\n", "a/src/a.cr" => "1"}) do |root|
      shard = Garnet::CLI::ShardManifest.load(File.join(root, "a"))
      before = Garnet::CLI::ToolBuilder.signature([shard])
      Garnet::CLI::ToolBuilder.signature([shard]).should eq(before)
      File.write(File.join(root, "a/src/a.cr"), "22")
      Garnet::CLI::ToolBuilder.signature([shard]).should_not eq(before)
    end
  end
end
