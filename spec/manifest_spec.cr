require "./spec_helper"

describe Garnet::CLI::ShardManifest do
  it "reads identity, dependencies and the postinstall build" do
    manifest = Garnet::CLI::ShardManifest.parse(<<-YAML, "/work/stb")
      name: garnet-graphics-stb
      version: 0.1.0
      crystal: ">= 1.19.1"
      license: MIT
      scripts:
        postinstall: make -C native
      dependencies:
        garnet-graphics:
          path: ../graphics
        lib_stb_image:
          github: garnet-engine/LibSTBImage
          commit: abc123
      development_dependencies:
        garnet-renderer-gl:
          path: ../renderer-gl
      YAML
    manifest.name.should eq "garnet-graphics-stb"
    manifest.crystal.should eq ">= 1.19.1"
    manifest.postinstall.should eq "make -C native"
    manifest.dependencies.map(&.name).should eq ["garnet-graphics", "lib_stb_image"]
    manifest.dependencies[0].path.should eq "../graphics"
    remote = manifest.dependencies[1]
    remote.remote_url.should eq "https://github.com/garnet-engine/LibSTBImage.git"
    remote.revision.should eq "abc123"
    manifest.development_dependencies.map(&.name).should eq ["garnet-renderer-gl"]
  end

  it "fetches name-only Garnet shards from their garnet-engine repository" do
    Garnet::CLI::Requirement.new("garnet-graphics-stb").remote_url.should eq "https://github.com/garnet-engine/graphics-stb.git"
    Garnet::CLI::Requirement.new("harfbuzz").remote_url.should eq "https://github.com/garnet-engine/harfbuzz.cr.git"
    Garnet::CLI::Requirement.new("lib_stb_image").remote_url.should eq "https://github.com/garnet-engine/LibSTBImage.git"
    Garnet::CLI::Requirement.new("kemal").remote_url.should be_nil
    Garnet::CLI::Requirement.new("garnet-").remote_url.should be_nil
    Garnet::CLI::Requirement.new("garnet-ui", path: "../ui").remote_url.should be_nil
    Garnet::CLI::Requirement.new("garnet-ui", git: "https://example.com/ui.git").remote_url.should eq "https://example.com/ui.git"
  end

  it "fetches tree-sitter from its own repository" do
    Garnet::CLI::Requirement.new("tree-sitter").remote_url.should eq "https://github.com/Qard/tree-sitter.cr.git"
    Garnet::CLI::Requirement.new("tree-sitter", path: "../tree-sitter.cr").remote_url.should be_nil
  end

  it "resolves Kino codecs independently and honors explicit sources" do
    %w[kino kino-aac kino-aiff kino-alac kino-flac kino-h264 kino-hw kino-mp3 kino-mp4 kino-ogg kino-opus kino-pcm kino-vorbis kino-wav].each do |name|
      Garnet::CLI::Requirement.new(name).remote_url.should eq "https://github.com/kino-cr/#{name}.git"
    end
    Garnet::CLI::Requirement.new("kino", path: "../kino").remote_url.should be_nil
    Garnet::CLI::Requirement.new("kino", github: "fork/kino").remote_url.should eq "https://github.com/fork/kino.git"
    Garnet::CLI::Requirement.new("kino-unknown").remote_url.should be_nil
  end

  it "keeps a numeric crystal version as text" do
    Garnet::CLI::ShardManifest.parse("name: old\ncrystal: 0.30\n", "/x").crystal.should eq "0.3"
  end

  it "rejects a manifest without a name" do
    expect_raises(Garnet::CLI::Error, /missing name/) { Garnet::CLI::ShardManifest.parse("version: 1\n", "/x") }
  end

  it "reads executable targets" do
    manifest = Garnet::CLI::ShardManifest.parse("name: tool\ntargets:\n  tool-cli:\n    main: src/main.cr\n", "/x")
    manifest.targets.should eq({"tool-cli" => "src/main.cr"})
    Garnet::CLI::ShardManifest.parse("name: plain\n", "/x").targets.should be_empty
  end

  it "rejects a target without a main file" do
    expect_raises(Garnet::CLI::Error, /target tool-cli needs a main file/) do
      Garnet::CLI::ShardManifest.parse("name: tool\ntargets:\n  tool-cli:\n    flags: -x\n", "/x")
    end
  end
end

it "roots CLI errors in Garnet::Error" do
  Garnet::CLI::Error.new.should be_a(Garnet::Error)
end
