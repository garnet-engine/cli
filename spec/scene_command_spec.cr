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
