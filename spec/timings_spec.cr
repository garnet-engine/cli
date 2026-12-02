require "spec"
require "file_utils"
require "../src/garnet-cli/cli"

private SAMPLE = <<-TEXT
  Parse:                            Parse:                             00:00:00.000032250 (   1.17MB)
  Semantic (top level):             Semantic (top level):              00:00:00.592440708 ( 132.20MB)
  Codegen (crystal):                Codegen (crystal):                 00:00:01.424104541 ( 180.25MB)
  Codegen (linking):                Codegen (linking):                 00:01:00.500000000 ( 180.25MB)

  Codegen (bc+obj):
   - 3/4 .o files were reused
  TEXT

describe Garnet::CLI::Timings do
  it "reads compiler phases and object reuse from --stats output" do
    phases = Garnet::CLI::Timings.parse(SAMPLE)
    phases.map(&.name).should eq(["Parse", "Semantic (top level)", "Codegen (crystal)", "Codegen (linking)"])
    phases[2].seconds.should be_close(1.4241, 1e-4)
    phases[3].seconds.should be_close(60.5, 1e-6)
    phases[1].memory_mb.should eq(132.2)
    Garnet::CLI::Timings.reuse(SAMPLE).should eq({3, 4})
    Garnet::CLI::Timings.reuse("no previous .o files were reused").should eq({0, 0})
    Garnet::CLI::Timings.reuse("nothing").should be_nil

    document = Garnet::CLI::Timings.document(SAMPLE, project: "Tiny", target: "desktop", release: false, seconds: 63.0)
    document["compiler_seconds"].as_f.should be_close(62.517, 1e-3)
    document["peak_memory_mb"].as_f.should be_close(180.25, 0.06)
    document["object_files"]["reused"].should eq(3)
  end

  it "writes timings.json when garnet build --timings runs" do
    root = File.tempname("garnet-timings")
    Dir.mkdir_p(root)
    begin
      File.write(File.join(root, "garnet.project.json"), {schema: 1, name: "Tiny", app_id: "org.example.tiny", entry: "game.cr",
                                                          targets: {desktop: {backend: "gl"}}}.to_json)
      File.write(File.join(root, "game.cr"), %(puts "tiny"))
      errors = IO::Memory.new
      Garnet::CLI.run(["build", "--project", root, "--timings"], IO::Memory.new, errors).should eq(0)
      path = File.join(root, ".garnet", "build", "desktop-debug", "timings.json")
      File.exists?(path).should be_true
      timings = JSON.parse(File.read(path))
      timings["project"].should eq("Tiny")
      timings["phases"].as_a.map(&.["name"].as_s).should contain("Codegen (crystal)")
      timings["compiler_seconds"].as_f.should be > 0
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
