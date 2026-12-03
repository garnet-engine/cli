require "./spec_helper"

describe Garnet::CLI::Host do
  it "splits PATH-style values on the host separator" do
    sep = Garnet::CLI::Host::PATH_SEPARATOR
    Garnet::CLI::Host.split_path("a#{sep}#{sep}b#{sep}").should eq ["a", "b"]
    {% if flag?(:win32) %}
      Garnet::CLI::Host.split_path("lib;C:\\crystal\\src").should eq ["lib", "C:\\crystal\\src"]
    {% else %}
      Garnet::CLI::Host.split_path("lib:/crystal/src").should eq ["lib", "/crystal/src"]
    {% end %}
  end

  it "names executables as the host's compiler writes them" do
    {% if flag?(:win32) %}
      Garnet::CLI::Host.executable("build\\Hello").should eq "build\\Hello.exe"
      Garnet::CLI::Host.executable("build\\Hello.EXE").should eq "build\\Hello.EXE"
    {% else %}
      Garnet::CLI::Host.executable("build/Hello").should eq "build/Hello"
    {% end %}
  end

  it "globs native paths" do
    with_tree({"a/b/one.cr" => "", "a/two.cr" => "", "a/c.txt" => ""}) do |root|
      Garnet::CLI::Host.glob(File.join(root, "a", "**", "*.cr")).sort.should eq [File.join(root, "a", "b", "one.cr"), File.join(root, "a", "two.cr")]
    end
  end

  it "tells whether a path lies inside a directory" do
    with_tree({"a/b/c" => ""}) do |root|
      Garnet::CLI::Host.inside?(File.join(root, "a", "b"), File.join(root, "a")).should be_true
      Garnet::CLI::Host.inside?(File.join(root, "a"), File.join(root, "a")).should be_true
      Garnet::CLI::Host.inside?(File.join(root, "ab"), File.join(root, "a")).should be_false
    end
  end

  it "runs commands through the host shell" do
    with_tree({"dir/x" => ""}) do |root|
      output = IO::Memory.new
      status = Garnet::CLI::Host.shell("echo hi>out.txt && exit 3", chdir: File.join(root, "dir"), output: output, error: output)
      status.exit_code.should eq 3
      File.read(File.join(root, "dir", "out.txt")).strip.should eq "hi"
    end
  end

  it "passes quoted arguments to the host shell unchanged" do
    with_tree({"dir/x" => ""}) do |root|
      status = Garnet::CLI::Host.shell(%(mkdir "with space" && cd "with space" && mkdir inner), chdir: File.join(root, "dir"))
      status.success?.should be_true
      Dir.exists?(File.join(root, "dir", "with space", "inner")).should be_true
    end
  end
end
