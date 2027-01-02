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
      executable = tools.executable("tooly", "tooly-run")
      executable.should eq(Garnet::CLI::Host.executable(File.join(root, ".garnet", "tools", "tooly", "tooly-run")))
      io = IO::Memory.new
      Process.run(executable, output: io).exit_code.should eq(4)
      io.to_s.should eq("first\n")
      log.to_s.scan("building tooly-run").size.should eq(1)
      tools.executable("tooly", "tooly-run")
      log.to_s.scan("building tooly-run").size.should eq(1)
      File.write(File.join(root, "tooly/src/main.cr"), %(exit 5\n))
      rebuilt = tools.executable("tooly", "tooly-run")
      rebuilt.should eq executable
      Process.run(rebuilt).exit_code.should eq(5)
      log.to_s.scan("building tooly-run").size.should eq(2)
    end
  end

  {% if flag?(:win32) %}
    # Without a shorter cache the compiler's object files would be over 259
    # characters here, and the compiler would never return.
    it "builds targets too deep for a compiler cache in the workspace" do
      deep = "workspace-in-a-deep-folder"
      with_tree({
        "#{deep}/cli/shard.yml"     => shard_yml("garnet-cli"),
        "#{deep}/tooly/shard.yml"   => "name: tooly\nversion: 0.1.0\ntargets:\n  tooly-run:\n    main: src/main.cr\n",
        "#{deep}/tooly/src/main.cr" => "exit 6\n",
      }) do |root|
        context = Garnet::CLI::Context.new(Garnet::CLI::Workspace.open(File.join(root, deep)), IO::Memory.new)
        executable = Garnet::CLI::ToolBuilder.new(context).executable("tooly", "tooly-run")
        Process.run(executable).exit_code.should eq(6)
      end
    end
  {% end %}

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
