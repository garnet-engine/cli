require "spec"
require "../src/garnet-cli/cli"

describe "garnet scene" do
  it "needs a scene command" do
    errors = IO::Memory.new
    Garnet::CLI.run(["scene"], IO::Memory.new, errors).should eq(1)
    errors.to_s.should contain("garnet scene needs a command")
    errors = IO::Memory.new
    Garnet::CLI.run(["scene", "--release"], IO::Memory.new, errors).should eq(1)
    errors.to_s.should contain("garnet scene needs a command")
  end

  it "passes the command's own options through to the editor build" do
    errors = IO::Memory.new
    # The project lookup fails before any build, after the options parse.
    dir = File.tempname("garnet-scene-cli")
    Dir.mkdir_p(dir)
    status = Garnet::CLI.run(["scene", "--project", dir, "--target", "desktop", "apply", "edits.json", "--dry-run", "--scene", "hall"],
      IO::Memory.new, errors)
    status.should eq(1)
    errors.to_s.should contain("garnet.project.json")
    errors.to_s.should_not contain("--dry-run")
  ensure
    Dir.delete(dir) if dir && Dir.exists?(dir)
  end

  it "is listed in the usage" do
    Garnet::CLI::USAGE.should contain("scene [--target T] [--release] COMMAND")
  end
end

describe "garnet asset" do
  it "needs an asset command" do
    errors = IO::Memory.new
    Garnet::CLI.run(["asset"], IO::Memory.new, errors).should eq(1)
    errors.to_s.should contain("garnet asset needs a command")
    errors.to_s.should contain("problems [QUERY] or migrate")
  end

  it "lists the asset library commands in the usage" do
    {"find QUERY", "operations FILE [--dry-run] [--revision N]", "problems [QUERY]", "migrate;"}.each do |text|
      Garnet::CLI::USAGE.should contain(text)
    end
  end

  it "passes the asset command's options through to the editor build" do
    errors = IO::Memory.new
    dir = File.tempname("garnet-asset-cli")
    Dir.mkdir_p(dir)
    status = Garnet::CLI.run(["asset", "--project", dir, "import", "art/hero.png", "--kind", "texture"], IO::Memory.new, errors)
    status.should eq(1)
    errors.to_s.should contain("garnet.project.json")
    errors.to_s.should_not contain("--kind")
  ensure
    Dir.delete(dir) if dir && Dir.exists?(dir)
  end

  it "is listed in the usage" do
    Garnet::CLI::USAGE.should contain("asset [--target T] [--release] COMMAND")
    Garnet::CLI::USAGE.should contain("apply --batch FILE [--dry-run]")
    Garnet::CLI::USAGE.should contain("schema KIND [--operations | --errors]")
  end
end
