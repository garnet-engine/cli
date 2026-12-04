require "./spec_helper"

describe Garnet::CLI::NativeBuilder do
  it "points cargo at MSVC's link.exe when an MSVC environment is loaded" do
    tools = File.join("C:", "VC", "Tools", "MSVC", "14.52")
    x64 = File.join(tools, "bin", "Hostx64", "x64", "link.exe")
    arm64 = File.join(tools, "bin", "Hostx64", "arm64", "link.exe")
    exists = ->(path : String) { path == x64 || path == arm64 }
    linkers = Garnet::CLI::NativeBuilder.msvc_linkers({"VCToolsInstallDir" => tools}, exists)
    linkers.should eq({
      "CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER"  => x64,
      "CARGO_TARGET_AARCH64_PC_WINDOWS_MSVC_LINKER" => arm64,
    })
  end

  it "leaves cargo's linker alone without MSVC or when one is already set" do
    exists = ->(_path : String) { true }
    Garnet::CLI::NativeBuilder.msvc_linkers({} of String => String, exists).should be_empty
    set = {"VCToolsInstallDir" => "C:/VC", "CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER" => "mine.exe"}
    Garnet::CLI::NativeBuilder.msvc_linkers(set, exists).keys.should eq(["CARGO_TARGET_AARCH64_PC_WINDOWS_MSVC_LINKER"])
  end

  it "finds the input directory of common postinstall commands" do
    input = ->(command : String) { Garnet::CLI::NativeBuilder.input_dir(command, "/s") }
    expected = ->(relative : String) { File.expand_path(relative, "/s") }
    input.call("make -C native").should eq expected.call("native")
    input.call("cmake -S native -B native/build -DCMAKE_BUILD_TYPE=Release && cmake --build native/build").should eq expected.call("native")
    input.call("cd src/lib_stb_image/ext && make").should eq expected.call("src/lib_stb_image/ext")
    input.call("cargo build --locked --release --manifest-path native/Cargo.toml").should eq expected.call("native")
    input.call("cargo build --manifest-path=rust/Cargo.toml").should eq expected.call("rust")
    input.call("./configure && make").should eq expected.call(".")
    input.call("cmake -P native/build.cmake").should eq expected.call("native")
    input.call("cmake -P build.cmake").should eq expected.call(".")
    input.call("cmake -DGARNET_RELEASE=ON -P native/scripts/build.cmake").should eq expected.call("native/scripts")
  end

  it "plans a step for each shard with a postinstall, in graph order" do
    with_tree({
      "cli/shard.yml" => shard_yml("garnet-cli"),
      "a/shard.yml"   => shard_yml("a", postinstall: "make -C native"),
      "b/shard.yml"   => shard_yml("b", {"a" => "path: ../a"}),
      "c/shard.yml"   => shard_yml("c", {"b" => "path: ../b"}, postinstall: "make -C shaders"),
    }) do |root|
      workspace = Garnet::CLI::Workspace.new(root)
      graph = Garnet::CLI::DependencyGraph.new(workspace, [workspace.shards["c"]])
      steps = Garnet::CLI::NativeBuilder.plan(graph.shards)
      steps.map(&.shard).should eq ["a", "c"]
      steps.map(&.input).should eq [File.join(root, "a", "native"), File.join(root, "c", "shaders")]
    end
  end

  it "fingerprints paths, sizes and times, ignoring .git" do
    with_tree({"native/a.c" => "int a;", "native/.git/HEAD" => "x"}) do |root|
      dir = File.join(root, "native")
      first = Garnet::CLI::NativeBuilder.fingerprint(dir)
      File.write(File.join(dir, ".git", "HEAD"), "changed")
      Garnet::CLI::NativeBuilder.fingerprint(dir).should eq first
      File.write(File.join(dir, "a.c"), "int ab;")
      Garnet::CLI::NativeBuilder.fingerprint(dir).should_not eq first
      Garnet::CLI::NativeBuilder.fingerprint(File.join(root, "missing")).should eq Garnet::CLI::NativeBuilder.fingerprint(File.join(root, "missing2"))
    end
  end

  it "runs stale steps once and again when inputs change" do
    with_tree({"lib/native/input.txt" => "1"}) do |root|
      shard = File.join(root, "lib")
      step = Garnet::CLI::NativeStep.new("demo", shard, "echo built >> native/log.txt", File.join(shard, "native"))
      log = IO::Memory.new
      builder = Garnet::CLI::NativeBuilder.new(File.join(root, "stamps"), log)
      builder.build([step]).size.should eq 1
      builder.stale?(step).should be_false
      builder.build([step]).should be_empty
      File.write(File.join(shard, "native/input.txt"), "22")
      builder.stale?(step).should be_true
      builder.build([step]).size.should eq 1
      File.read(File.join(shard, "native/log.txt")).lines.size.should eq 2
      Garnet::CLI::NativeBuilder.new(File.join(root, "stamps"), log, force: true).stale?(step).should be_true
    end
  end

  it "only warns when a step fails for a shard the build does not require" do
    with_tree({"s/native/x" => ""}) do |root|
      step = Garnet::CLI::NativeStep.new("editor-only", File.join(root, "s"), "exit 3", File.join(root, "s/native"))
      log = IO::Memory.new
      builder = Garnet::CLI::NativeBuilder.new(File.join(root, "stamps"), log)
      builder.build([step], required: Set{"game"}).should be_empty
      log.to_s.should contain("warning: Native build for editor-only failed")
      builder.stale?(step).should be_true
      expect_raises(Garnet::CLI::Error, /Native build for editor-only failed/) { builder.build([step], required: Set{"editor-only"}) }
    end
  end

  it "reports a failing step and records no stamp" do
    with_tree({"s/native/x" => ""}) do |root|
      step = Garnet::CLI::NativeStep.new("bad", File.join(root, "s"), "exit 3", File.join(root, "s/native"))
      builder = Garnet::CLI::NativeBuilder.new(File.join(root, "stamps"), IO::Memory.new)
      expect_raises(Garnet::CLI::Error, /Native build for bad failed/) { builder.build([step]) }
      builder.stale?(step).should be_true
    end
  end
end
