require "./spec_helper"

describe "Preview worker output" do
  it "keeps both host and interpreted output off the worker's JSON pipe" do
    fixture = File.join(__DIR__, "fixtures", "worker_output.cr")
    protocol = IO::Memory.new
    diagnostics = IO::Memory.new
    status = Process.run("crystal", ["run", fixture], output: protocol, error: diagnostics)
    status.success?.should be_true
    protocol.to_s.lines.should eq([%({"event":"ready"}), %({"event":"pong"})])
    diagnostics.to_s.lines.should contain("host message")
    diagnostics.to_s.lines.should contain("project message")
  end
end
