require "./spec_helper"

describe "Preview worker output" do
  it "keeps both host and interpreted output off the worker's JSON pipe" do
    fixture = File.join(__DIR__, "fixtures", "worker_output.cr")
    with_tree({} of String => String) do |dir|
      # Windows compiler helpers can outlive the build and keep inherited
      # pipes open. Only the worker itself should inherit our two pipes.
      executable = Garnet::CLI::Host.executable(File.join(dir, "worker"))
      Process.run("crystal", ["build", fixture, "--no-debug", "-o", executable], error: Process::Redirect::Inherit).success?.should be_true

      protocol = IO::Memory.new
      diagnostics = IO::Memory.new
      status = Process.run(executable, output: protocol, error: diagnostics)
      fail "Worker exited with #{status}: #{diagnostics}" unless status.success?
      protocol.to_s.lines.should eq([%({"event":"ready"}), %({"event":"pong"})])
      diagnostics.to_s.lines.should contain("host message")
      diagnostics.to_s.lines.should contain("project message")
    end
  end
end
