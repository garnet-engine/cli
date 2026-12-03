require "./spec_helper"

alias Unwind = Garnet::CLI::Unwind

describe Garnet::CLI::Unwind do
  it "finds personality routines among nm symbols" do
    symbols = ["_main", "___gxx_personality_v0", "___objc_personality_v0", "_rust_eh_personality",
               "__ZN3std9panicking11personality17h0E", "_personality_count", "___gcc_personality_v0"]
    Unwind.personalities(symbols).should eq(Set{"___gxx_personality_v0", "___objc_personality_v0", "_rust_eh_personality", "___gcc_personality_v0"})
  end

  it "needs DWARF unwind only past three routines including Crystal's" do
    Unwind.exceeds_compact?(Set(String).new).should be_false
    Unwind.exceeds_compact?(Set{"___gxx_personality_v0", "_rust_eh_personality"}).should be_false
    Unwind.exceeds_compact?(Set{"___gxx_personality_v0", "_rust_eh_personality", "___crystal_personality"}).should be_false
    Unwind.exceeds_compact?(Set{"___gxx_personality_v0", "___objc_personality_v0", "_rust_eh_personality"}).should be_true
  end

  it "collects archives from native build inputs, skipping build bookkeeping" do
    with_tree({
      "rusty/shard.yml"                                    => shard_yml("rusty", postinstall: "cargo build --release --manifest-path native/Cargo.toml"),
      "rusty/native/target/release/librusty.a"             => "",
      "rusty/native/target/release/incremental/stale.a"    => "",
      "plain/shard.yml"                                    => shard_yml("plain"),
      "plain/lib/ignored.a"                                => "",
      "cpp/shard.yml"                                      => shard_yml("cpp", postinstall: "make -C native"),
      "cpp/native/libcpp.a"                                => "",
      "cpp/native/build/CMakeFiles/x.a"                    => "",
    }) do |root|
      shards = {"rusty", "plain", "cpp"}.map { |name| Garnet::CLI::ShardManifest.load(File.join(root, name)) }
      Unwind.archives(shards).map { |path| Path[path].relative_to(root).to_posix.to_s }.sort.should eq(
        ["cpp/native/libcpp.a", "rusty/native/target/release/librusty.a"])
    end
  end

  it "builds the IR compile, llc and link steps" do
    arguments = Unwind.compile_arguments("main.cr", "/w/Game", "aarch64-apple-darwin25.6.0", true, ["-Dgarnet_backend_metal"], ["-L/opt/homebrew/lib"])
    arguments.should eq(["build", "main.cr", "--cross-compile", "--target", "aarch64-apple-darwin25.6.0", "--emit", "llvm-ir",
                         "-o", "/w/Game", "--release", "-Dgarnet_backend_metal", "--link-flags=-L/opt/homebrew/lib",
                         "--link-flags=-Wl,-no_compact_unwind"])
    Unwind.llc_arguments("/w/Game", false).should eq(["-filetype=obj", "-O0", "--emit-dwarf-unwind=always", "/w/Game.ll", "-o", "/w/Game.dwarf.o"])

    printed = "warning: noise\ncc /w/Game.o -o /w/Game -L/opt/homebrew/lib -Wl,-no_compact_unwind -rdynamic -lgc\n"
    Unwind.link_command(printed, "/w/Game", "/out/My Game").should eq(
      "cc /w/Game.dwarf.o -o '/out/My Game' -L/opt/homebrew/lib -Wl,-no_compact_unwind -rdynamic -lgc")
    expect_raises(Garnet::CLI::Error) { Unwind.link_command("nothing", "/w/Game", "/out/Game") }
  end

  it "reads Crystal's LLVM version and default target" do
    text = "Crystal 1.19.1 (2026-01-20)\n\nLLVM: 22.1.8\nDefault target: aarch64-apple-darwin25.6.0\n"
    Unwind.crystal_toolchain(text).should eq({22, "aarch64-apple-darwin25.6.0"})
    expect_raises(Garnet::CLI::Error) { Unwind.crystal_toolchain("Crystal 1.0") }
    Unwind.llc_candidates(22, {"GARNET_LLC" => "/x/llc"}).first(2).should eq(["/x/llc", "/opt/homebrew/opt/llvm@22/bin/llc"])
  end

  {% if flag?(:darwin) %}
    it "reads personality routines from real archives" do
      with_tree({"objc.c" => "void __objc_personality_v0(void) {}\nvoid helper(void) {}\n", "rust.c" => "void rust_eh_personality(void) {}\n"}) do |root|
        {"objc", "rust"}.each do |name|
          Process.run("cc", ["-c", File.join(root, "#{name}.c"), "-o", File.join(root, "#{name}.o")]).success?.should be_true
          Process.run("ar", ["rcs", File.join(root, "lib#{name}.a"), File.join(root, "#{name}.o")]).success?.should be_true
        end
        found = Unwind.archive_personalities([File.join(root, "libobjc.a"), File.join(root, "librust.a"), File.join(root, "missing.a")])
        found.should eq(Set{"___objc_personality_v0", "_rust_eh_personality"})
      end
    end
  {% end %}
end
