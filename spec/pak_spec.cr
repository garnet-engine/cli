require "./spec_helper"

describe Garnet::CLI::Pak do
  it "packs, lists, verifies, and unpacks .pak archives through the CLI" do
    with_tree({
      "assets/data/level.json"             => %({"tiles":[#{(["\"grass\""] * 80).join(",")}]}) + "\n",
      "assets/data/level.json.garnet.json" => %({"guid":"abc","kind":"json"}),
      "assets/textures/hero.png"           => "PNG-BINARY-CONTENT-1234567890",
      "assets/.hidden/ignored.txt"         => "hidden",
      "manifest.json"                      => %({"version":1,"assets":[]}),
    }) do |root|
      src = File.join(root, "assets")
      pak_file = File.join(root, "dist", "assets.pak")
      manifest = File.join(root, "manifest.json")
      unpacked = File.join(root, "out")

      output = IO::Memory.new
      errors = IO::Memory.new
      Garnet::CLI.run(["pak", "pack", src, pak_file, "--manifest", manifest, "--json"], output, errors).should eq 0
      packed = JSON.parse(output.to_s)
      paths = packed["entries"].as_a.map(&.["path"].as_s)
      paths.should eq ["data/level.json", "manifest.json", "textures/hero.png"]

      level_entry = packed["entries"].as_a.find { |entry| entry["path"].as_s == "data/level.json" }
      level_entry.try(&.["compression"].as_s).should eq "lz4"
      png_entry = packed["entries"].as_a.find { |entry| entry["path"].as_s == "textures/hero.png" }
      png_entry.try(&.["compression"].as_s).should eq "none"

      # List
      output.clear
      Garnet::CLI.run(["pak", "list", pak_file, "--json"], output, errors).should eq 0
      JSON.parse(output.to_s)["entries"].as_a.size.should eq 3

      # Verify
      output.clear
      Garnet::CLI.run(["pak", "verify", pak_file, "--json"], output, errors).should eq 0
      JSON.parse(output.to_s)["verified"].as_bool.should be_true

      # Unpack and confirm contents
      output.clear
      Garnet::CLI.run(["pak", "unpack", pak_file, unpacked, "--json"], output, errors).should eq 0
      File.read(File.join(unpacked, "data", "level.json")).should eq File.read(File.join(src, "data", "level.json"))
      File.read(File.join(unpacked, "textures", "hero.png")).should eq "PNG-BINARY-CONTENT-1234567890"
      File.read(File.join(unpacked, "manifest.json")).should eq %({"version":1,"assets":[]})

      # Detect corrupted payload
      raw = File.open(pak_file, "rb", &.getb_to_end)
      first_offset = packed["entries"].as_a.first["offset"].as_i64.to_i32
      raw[first_offset] ^= 0xFF_u8
      bad_pak = File.join(root, "bad.pak")
      File.write(bad_pak, raw)
      output.clear
      errors.clear
      Garnet::CLI.run(["pak", "verify", bad_pak], output, errors).should eq 1
      errors.to_s.should_not be_empty
    end
  end

  it "supports --compression none and --include-sidecars" do
    with_tree({
      "assets/a.txt"             => "repeat " * 100,
      "assets/a.txt.garnet.json" => %({"guid":"g","kind":"text"}),
    }) do |root|
      pak_file = File.join(root, "raw.pak")
      output = IO::Memory.new
      errors = IO::Memory.new
      Garnet::CLI.run(["pak", "pack", File.join(root, "assets"), pak_file, "--compression", "none", "--include-sidecars", "--json"], output, errors).should eq 0
      entries = JSON.parse(output.to_s)["entries"].as_a
      entries.map(&.["path"].as_s).should eq ["a.txt", "a.txt.garnet.json"]
      entries.all? { |entry| entry["compression"].as_s == "none" }.should be_true
    end
  end

  it "packs staged assets into Resources/assets.pak via Bundler.pack_staged and parses assets.pak in Project" do
    with_tree({
      "staged/assets/scene.json" => %({"entities":[]}),
      "empty_staged/dot/.ignore" => "skip",
    }) do |root|
      resources = File.join(root, "Resources")
      Dir.mkdir_p(resources)
      entries = Garnet::CLI::Bundler.pack_staged(File.join(root, "staged"), resources)
      entries.map(&.path).should eq ["assets/scene.json"]
      pak_path = File.join(resources, "assets.pak")
      File.file?(pak_path).should be_true
      Garnet::CLI::Pak.verify(pak_path).size.should eq 1

      empty_res = File.join(root, "EmptyResources")
      Dir.mkdir_p(empty_res)
      Garnet::CLI::Bundler.pack_staged(File.join(root, "empty_staged"), empty_res).should be_empty
      File.exists?(File.join(empty_res, "assets.pak")).should be_false
    end

    project = Garnet::CLI::Project.parse(
      %({"schema": 1, "name": "Packed", "app_id": "org.example.packed", "entry": "main.cr",
        "assets": {"pak": true}, "targets": {"desktop": {}}}),
      "/game", check_files: false
    )
    project.assets_pak.should be_true

    expect_raises(Garnet::CLI::ProjectError, /assets\.pak/) do
      Garnet::CLI::Project.parse(
        %({"schema": 1, "name": "Bad", "app_id": "org.example.bad", "entry": "main.cr",
          "assets": {"pak": "yes"}, "targets": {"desktop": {}}}),
        "/game", check_files: false
      )
    end

    schema = Garnet::CLI::ProjectSchema.build
    schema["properties"]["assets"]["properties"]["pak"]["type"].as_s.should eq "boolean"
  end
end
