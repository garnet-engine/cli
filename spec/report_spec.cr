require "spec"
require "file_utils"
require "../src/garnet-cli/cli"

private def with_project(manifest : String, &)
  root = File.tempname("garnet-report")
  Dir.mkdir_p(root)
  File.write(File.join(root, "garnet.project.json"), manifest)
  yield root
ensure
  FileUtils.rm_rf(root) if root
end

describe Garnet::CLI::Report do
  it "turns compiler JSON errors into problems with file, line and column" do
    log = <<-'LOG'
      garnet: building Star Pilot (desktop, debug)
      [{"file":"/game/src/main.cr","line":3,"column":9,"size":0,"message":"undefined method 'fly'\n\nmore detail"}]
      not json [at all]
      LOG
    problems = Garnet::CLI::Report.compiler_errors(log)
    problems.size.should eq(1)
    problem = problems.first
    {problem.code, problem.file, problem.line, problem.column, problem.message}.should eq(
      {"compile_error", "/game/src/main.cr", 3, 9, "undefined method 'fly'"})
    Garnet::CLI::Report.compiler_errors("no errors here").should be_empty
    Garnet::CLI::Report.tail("x" * 5000).bytesize.should eq(4096)
  end

  it "reports manifest problems by path" do
    with_project(%({"schema": 1, "name": "Bad", "app_id": "nodots", "targets": {}})) do |root|
      output = IO::Memory.new
      Garnet::CLI.run(["validate", "--project", root, "--json"], output, IO::Memory.new).should eq(1)
      result = JSON.parse(output.to_s)
      result["valid"].as_bool.should be_false
      problems = result["problems"].as_a
      problems.map(&.["path"].as_s).should eq(["app_id", "entry", "targets"])
      problems.first["code"].should eq("invalid_manifest")
      problems.first["message"].as_s.should contain("reverse-DNS")
    end
  end

  it "reports a valid project's targets" do
    manifest = {"schema" => 1, "name" => "Good", "app_id" => "org.example.good", "entry" => "game.cr",
                "targets" => {"desktop" => {"backend" => "gl"}}}.to_json
    with_project(manifest) do |root|
      File.write(File.join(root, "game.cr"), "")
      output = IO::Memory.new
      Garnet::CLI.run(["validate", "--project", root, "--json"], output, IO::Memory.new).should eq(0)
      result = JSON.parse(output.to_s)
      result["valid"].as_bool.should be_true
      result["targets"].as_h.keys.should eq(["desktop"])
    end
  end
end

describe Garnet::CLI::ProjectSchema do
  it "describes the manifest with the parser's keys and formats" do
    schema = Garnet::CLI::ProjectSchema.build
    schema["$schema"].should eq("https://json-schema.org/draft/2020-12/schema")
    schema["required"].as_a.map(&.as_s).should eq(%w[schema name app_id targets])
    schema["properties"].as_h.keys.sort!.should eq(Garnet::CLI::Project::KEYS.to_a.sort)
    schema["properties"]["editor"]["properties"].as_h.keys.sort!.should eq(Garnet::CLI::Project::EDITOR_KEYS.to_a.sort)
    target = schema["properties"]["targets"]["additionalProperties"]
    target["properties"].as_h.keys.sort!.should eq(Garnet::CLI::Project::TARGET_KEYS.to_a.sort)
    target["properties"]["backend"]["enum"].as_a.map(&.as_s).should eq(%w[gl vulkan metal d3d12])
    schema["properties"]["app_id"]["pattern"].should eq(Garnet::CLI::Project::APP_ID)
    permissions = schema["properties"]["permissions"]
    permissions["additionalProperties"].as_bool.should be_false
    permissions["properties"].as_h.keys.should eq(Garnet::CLI::Project::PERMISSIONS.to_a)
    permissions["properties"]["microphone"]["minLength"].should eq(1)
  end

  it "describes editor profiles" do
    editor = Garnet::CLI::ProjectSchema.build["properties"]["editor"]["properties"]
    profiles = editor["profiles"]
    profiles["type"].should eq("object")
    profiles["propertyNames"]["pattern"].should eq(Garnet::CLI::Project::PROFILE)
    profile = profiles["additionalProperties"]
    profile["additionalProperties"].as_bool.should be_false
    profile["properties"].as_h.keys.sort!.should eq(Garnet::CLI::Project::PROFILE_KEYS.to_a.sort)
    profile["properties"]["modes"]["items"]["type"].should eq("string")
    profile["properties"]["plugins"]["uniqueItems"].as_bool.should be_true
    editor["profile"]["pattern"].should eq(Garnet::CLI::Project::PROFILE)
  end

  it "uses patterns the parser enforces strictly" do
    Garnet::CLI::Project.full_match?("org.example.game", Garnet::CLI::Project::APP_ID).should be_true
    Garnet::CLI::Project.full_match?("org.example.game\n", Garnet::CLI::Project::APP_ID).should be_false
    Garnet::CLI::Project.full_match?("1.2.3", Garnet::CLI::Project::VERSION).should be_true
    Garnet::CLI::Project.full_match?("desk top", Garnet::CLI::Project::TARGET).should be_false
  end

  it "is printed by garnet schema project" do
    output = IO::Memory.new
    Garnet::CLI.run(["schema", "project"], output, IO::Memory.new).should eq(0)
    JSON.parse(output.to_s)["title"].should eq("Garnet project")
    errors = IO::Memory.new
    Garnet::CLI.run(["schema", "scene"], IO::Memory.new, errors).should eq(2)
    errors.to_s.should contain("garnet scene schema")
  end
end
