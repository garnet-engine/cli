require "./spec_helper"

private def agent_builder(*, custom = false, installed = true, &)
  project_data = {"schema" => 1, "name" => "Demo", "app_id" => "dev.demo.app", "scenes" => {"start" => "main"},
                  "targets" => {"desktop" => {"platform" => "desktop", "backend" => "gl"}}}
  project_data["editor"] = {"entry" => "editor/start.cr"} if custom
  files = {
    "game/garnet.project.json" => project_data.to_json,
    "game/editor/start.cr"     => "# project entry\n",
    "cli/shard.yml"            => shard_yml("garnet-cli"),
  }
  files["editor-agent/shard.yml"] = shard_yml("garnet-editor-agent") if installed
  with_tree(files) do |root|
    context = Garnet::CLI::Context.new(Garnet::CLI::Workspace.new(root), IO::Memory.new)
    project = Garnet::CLI::Project.load(File.join(root, "game"))
    yield Garnet::CLI::Builder.new(project, project.editor_target, context), root
  end
end

describe Garnet::CLI::Builder do
  it "adds an installed Workshop agent to the editor graph and generated editor only" do
    agent_builder do |builder, _|
      roots, entry = builder.editor_inputs(agent: true)
      roots.map(&.name).should contain("garnet-editor-agent")
      File.read(entry).should contain(%(require "garnet-editor-agent"))
      File.read(entry).should contain(%(require "./editor_runner.cr"))
      File.read(builder.entry).should_not contain("garnet-editor-agent")
      builder.project.root(builder.target).dependencies.map(&.name).should_not contain("garnet-editor-agent")
    end
  end

  it "also wraps custom editor entries without modifying project code" do
    agent_builder(custom: true) do |builder, root|
      _, entry = builder.editor_inputs(agent: true)
      File.read(entry).should contain(%(require "garnet-editor-agent"\nrequire "../../editor/start.cr"))
      custom = File.join(root, "game", "editor", "start.cr")
      File.read(custom).should eq("# project entry\n")
      roots, original = builder.editor_inputs(agent: false)
      original.should eq(custom)
      roots.size.should eq(1)
    end
  end

  it "preserves standalone editors when the optional shard is absent" do
    agent_builder(installed: false) do |builder, _|
      roots, entry = builder.editor_inputs(agent: true)
      roots.size.should eq(1)
      entry.should eq(builder.synthesize_editor_runner)
    end
  end
end
