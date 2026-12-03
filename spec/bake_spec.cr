require "./spec_helper"

describe "garnet bake lightmap" do
  it "bakes a deterministic lightmap with direct shadows and an SH9 probe volume" do
    dir = File.tempname("garnet-bake-spec")
    Dir.mkdir_p(dir)
    begin
      scene_path = File.join(dir, "room.bake.json")
      lm_path = File.join(dir, "out", "room.lightmap.json")
      probes_path = File.join(dir, "out", "room.probes.json")

      # Ground quad on y=0 (UV2 [0..1]^2) plus an occluder roof over the left half (x in [-1..0], y=2)
      scene_json = {
        "ambient" => [0.05, 0.05, 0.08],
        "lights"  => [
          {
            "kind"      => "directional",
            "direction" => [0.0, 1.0, 0.0],
            "color"     => [1.0, 1.0, 1.0],
            "intensity" => 2.0,
          },
        ],
        "triangles" => [
          {
            "v0"     => [-1.0, 0.0, -1.0],
            "v1"     => [1.0, 0.0, -1.0],
            "v2"     => [1.0, 0.0, 1.0],
            "uv0"    => [0.0, 0.0],
            "uv1"    => [1.0, 0.0],
            "uv2"    => [1.0, 1.0],
            "normal" => [0.0, 1.0, 0.0],
            "albedo" => [0.8, 0.8, 0.8],
          },
          {
            "v0"     => [-1.0, 0.0, -1.0],
            "v1"     => [1.0, 0.0, 1.0],
            "v2"     => [-1.0, 0.0, 1.0],
            "uv0"    => [0.0, 0.0],
            "uv1"    => [1.0, 1.0],
            "uv2"    => [0.0, 1.0],
            "normal" => [0.0, 1.0, 0.0],
            "albedo" => [0.8, 0.8, 0.8],
          },
          # Occluder roof covering x in [-1, 0], z in [-1, 1] at y=2 (outside UV2 [0..1] or tiny UV)
          {
            "v0"     => [-1.0, 2.0, -1.0],
            "v1"     => [0.0, 2.0, -1.0],
            "v2"     => [0.0, 2.0, 1.0],
            "uv0"    => [0.0, 0.0],
            "uv1"    => [0.0, 0.0],
            "uv2"    => [0.0, 0.0],
            "normal" => [0.0, -1.0, 0.0],
            "albedo" => [0.5, 0.5, 0.5],
          },
          {
            "v0"     => [-1.0, 2.0, -1.0],
            "v1"     => [0.0, 2.0, 1.0],
            "v2"     => [-1.0, 2.0, 1.0],
            "uv0"    => [0.0, 0.0],
            "uv1"    => [0.0, 0.0],
            "uv2"    => [0.0, 0.0],
            "normal" => [0.0, -1.0, 0.0],
            "albedo" => [0.5, 0.5, 0.5],
          },
        ],
        "probe_grid" => {
          "min"        => [-1.0, 0.2, -1.0],
          "max"        => [1.0, 1.5, 1.0],
          "resolution" => [2, 2, 2],
        },
      }.to_json
      File.write(scene_path, scene_json)

      stdout = IO::Memory.new
      stderr = IO::Memory.new
      status = Garnet::CLI.run(
        ["bake", "lightmap", scene_path, "-o", lm_path, "--probes", probes_path,
         "--width", "16", "--height", "16", "--samples", "8", "--bounces", "1", "--json"],
        output: stdout, errors: stderr
      )
      status.should eq(0)
      stderr.to_s.should be_empty

      summary = JSON.parse(stdout.to_s)
      summary["schema"].as_s.should eq("garnet-lightmap-v1")
      summary["width"].as_i.should eq(16)
      summary["height"].as_i.should eq(16)
      summary["lit_texels"].as_i.should eq(256)
      summary["probe_count"].as_i.should eq(8)

      lm = JSON.parse(File.read(lm_path))
      texels = lm["texels"].as_a
      texels.size.should eq(16 * 16 * 3)
      # Left half (col=3, row=8 -> x < 0) is shadowed under roof; right half (col=12, row=8 -> x > 0) is sunlit
      shadow_idx = (8 * 16 + 3) * 3
      sunlit_idx = (8 * 16 + 12) * 3
      texels[sunlit_idx].as_f.should be > texels[shadow_idx].as_f + 1.0

      probes = JSON.parse(File.read(probes_path))
      probes["schema"].as_s.should eq("garnet-probe-volume-v1")
      probes["probes"].as_a.size.should eq(8)
      probes["probes"].as_a[0].as_a.size.should eq(27)
      probes["sky_occlusion"].as_a.size.should eq(8)
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
