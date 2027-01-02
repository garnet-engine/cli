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

  it "keeps the compiler's cache within the Windows path length limit" do
    inside = "C:\\projects\\" + "g" * 60 + "\\.garnet\\cache\\desktop"
    local = "C:\\Users\\me\\AppData\\Local"
    # The longest path is the cache, `\\`, the entry (one shorter as a folder name), `\\` and 61 characters.
    entry = "C:\\" + "a" * (259 - 61 - 1 - inside.size - 3)
    cache = ->(path : String, source : String) { Garnet::CLI::Host.compiler_cache(path, source, override: nil, windows: true, local_data: local) }
    cache.call(inside, entry).should eq inside
    cache.call(inside, entry + "a").should eq "#{local}\\garnet\\cache\\desktop"
    Garnet::CLI::Host.compiler_cache(inside, entry + "a", single_module: true, override: nil, windows: true, local_data: local).should eq inside
    Garnet::CLI::Host.compiler_cache(inside, entry + "a", override: nil, windows: false, local_data: local).should eq inside
    expect_raises(Garnet::CLI::Error, /too long for the Crystal compiler on Windows.*shorter path\z/) { cache.call(inside, entry + "a" * 100) }
  end

  it "uses CRYSTAL_CACHE_DIR when it is set and short enough" do
    Garnet::CLI::Host.compiler_cache("C:\\game\\cache", "C:\\game\\main.cr", override: "D:\\c", windows: true).should eq "D:\\c"
    Garnet::CLI::Host.compiler_cache("/game/cache", "/game/main.cr", override: "/c", windows: false).should eq "/c"
    expect_raises(Garnet::CLI::Error, /shorten CRYSTAL_CACHE_DIR/) do
      Garnet::CLI::Host.compiler_cache("C:\\game\\cache", "C:\\game\\main.cr", override: "D:\\" + "c" * 200, windows: true)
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
