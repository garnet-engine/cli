require "spec"
require "file_utils"
require "../src/garnet-cli"

describe "garnet l10n extract" do
  it "extracts localization keys from .ui.json and .scene.json into JSON and .po" do
    root = File.join(Dir.tempdir, "garnet-cli-l10n-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(File.join(root, "assets", "ui"))
    Dir.mkdir_p(File.join(root, "assets", "scenes"))
    File.write(File.join(root, "garnet.project.json"), <<-JSON)
      {
        "schema": 1,
        "name": "L10nDemo",
        "app_id": "org.example.l10n",
        "executable": "L10nDemo",
        "entry": "game.cr",
        "assets": {"roots": ["assets"]},
        "scenes": {"paths": [], "start": "level"},
        "targets": {"desktop": {"platform": "desktop", "backend": "gl"}}
      }
      JSON
    File.write(File.join(root, "game.cr"), %q(puts "ok"))
    File.write(File.join(root, "assets", "ui", "hud.ui.json"), <<-JSON)
      {
        "schema": "garnet-ui-v1",
        "version": 1,
        "root": {
          "id": "root",
          "type": "column",
          "children": [
            {"id": "t", "type": "label", "locale_key": "hud.title", "text": "Garnet"},
            {"id": "p", "type": "button", "locale_key": "hud.play", "text": "Play"}
          ]
        }
      }
      JSON
    File.write(File.join(root, "assets", "scenes", "intro.scene.json"), <<-JSON)
      {
        "version": 1,
        "root": {
          "id": "intro",
          "components": {
            "dialogue": {"localization_key": "dialog.welcome", "label": "Welcome adventurer"}
          }
        }
      }
      JSON

    out_json = IO::Memory.new
    err = IO::Memory.new
    status = Garnet::CLI.run(["l10n", "extract", "--project", root], out_json, err)
    status.should eq(0)
    parsed = JSON.parse(out_json.to_s)
    parsed["dialog.welcome"].as_s.should eq("Welcome adventurer")
    parsed["hud.play"].as_s.should eq("Play")
    parsed["hud.title"].as_s.should eq("Garnet")

    out_po = IO::Memory.new
    status_po = Garnet::CLI.run(["l10n", "extract", "--project", root, "--format", "po"], out_po, err)
    status_po.should eq(0)
    po = out_po.to_s
    po.should contain(%(msgid "hud.play"))
    po.should contain(%(msgstr "Play"))
    po.should contain("#: assets/ui/hud.ui.json")
  ensure
    FileUtils.rm_rf(root) if root
  end
end
