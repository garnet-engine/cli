require "./spec_helper"

private def shader_context(root : String) : Garnet::CLI::Context
  Garnet::CLI::Context.new(Garnet::CLI::Workspace.open(root), IO::Memory.new)
end

describe "garnet shaders" do
  it "passes the shaders directories of a project's and a shard's dependencies as includes" do
    with_tree({
      "cli/shard.yml"                     => shard_yml("garnet-cli"),
      "gfx/shard.yml"                     => shard_yml("gfx"),
      "gfx/shaders/garnet/lighting.slang" => "module lighting;\n",
      "plain/shard.yml"                   => shard_yml("plain"),
      "effects/shard.yml"                 => shard_yml("effects", {"gfx" => "path: ../gfx"}, {"plain" => "path: ../plain"}),
      "effects/shaders/shaders.json"      => "{}",
      "game/garnet.project.json"          => {"schema" => 1, "name" => "Game", "app_id" => "org.example.game",
                                     "entry" => "main.cr", "dependencies" => ["effects"],
                                     "targets" => {"desktop" => {"backend" => "gl"}}}.to_json,
      "game/main.cr"              => "",
      "game/shaders/shaders.json" => "{}",
    }) do |root|
      context = shader_context(root)
      gfx = File.join(root, "gfx", "shaders")
      effects = File.join(root, "effects", "shaders")
      # A project's shaders see every dependency's shaders, transitively.
      Garnet::CLI.shader_includes(["build", File.join(root, "game", "shaders")], context).sort.should eq([effects, gfx].sort)
      # A shard's own shaders directory is not an include of itself.
      Garnet::CLI.shader_includes(["build", effects, "--check"], context).should eq([gfx])
      # The values of --include options are not shader directories.
      Garnet::CLI.shader_includes(["build", effects, "--include", "/elsewhere"], context).should eq([gfx])
      Garnet::CLI.shader_includes(["build", File.join(root, "gfx", "shaders")], context).should be_empty
    end
  end

  it "defaults to ./shaders" do
    with_tree({"cli/shard.yml" => shard_yml("garnet-cli"), "gfx/shard.yml" => shard_yml("gfx"), "gfx/shaders/a.slang" => ""}) do |root|
      Dir.cd(File.join(root, "gfx")) do
        Garnet::CLI.shader_includes(["build"], shader_context(root)).should be_empty
      end
    end
  end
end
