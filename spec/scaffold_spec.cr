require "yaml"
require "./spec_helper"

describe Garnet::CLI::Scaffold do
  it "derives module and file names" do
    names = Garnet::CLI::Scaffold.names("star-pilot 2")
    names.module_name.should eq "StarPilot2"
    names.file.should eq "star_pilot_2"
    Garnet::CLI::Scaffold.names("3d").module_name.should eq "Game3d"
    expect_raises(Garnet::CLI::Error) { Garnet::CLI::Scaffold.names("--") }
  end

  it "writes a valid zero-code project with starter scene, @[Action] handler, and DefaultPlugins spec" do
    with_tree({} of String => String) do |root|
      dir = Garnet::CLI::Scaffold.create("Star Pilot", File.join(root, "star"), garnet: "../garnet")
      project = Garnet::CLI::Project.load(dir)
      project.name.should eq "Star Pilot"
      project.app_id.should eq "org.example.starpilot"
      project.garnet.should eq "../garnet"
      project.dependencies.should eq ["garnet-engine", "garnet-physics3d-scene"]
      project.custom_entry?.should be_nil
      project.handlers.should eq ["src/star_pilot.cr"]
      project.scene_paths.should eq ["scenes/main.scene.json"]
      project.start_scene.should eq "star_pilot.main"

      handler = File.read(File.join(dir, "src/star_pilot.cr"))
      handler.should contain "module StarPilot"
      handler.should contain "star_pilot.greet"
      File.read(File.join(dir, "scenes/main.scene.json")).should contain "garnet.character_controller3d"
      File.exists?(File.join(dir, "scenes/main.scene.json.garnet.json")).should be_true
      File.read(File.join(dir, "spec/star_pilot_spec.cr")).should contain "Garnet::DefaultPlugins.headless"
      File.read(File.join(dir, ".gitignore")).should contain "/.garnet/"
      shard = YAML.parse(File.read(File.join(dir, "shard.yml")))
      shard["crystalline"]["main"].should eq "src/star_pilot.cr"
      project.root(project.target).dependencies.map(&.name).should contain("garnet-engine")
      expect_raises(Garnet::CLI::Error, /not empty/) { Garnet::CLI::Scaffold.create("Again", dir) }
    end
  end
end
