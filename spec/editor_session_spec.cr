require "./spec_helper"

# A scripted editor build and process runner. Each build either succeeds,
# writing *contents* to the executable, or fails with a transcript; each
# launch returns the next scripted exit.
private class FakeBackend < Garnet::CLI::EditorSession::Backend
  record Launched, executable : String, arguments : Array(String), environment : Hash(String, String?)

  getter launches = [] of Launched
  getter builds = 0
  property executable = ""

  def initialize(@build_results : Array(String | Garnet::CLI::EditorBuildFailed),
                 @exits : Array({Garnet::CLI::EditorExit, Bool}))
  end

  def build : Nil
    @builds += 1
    result = @build_results.shift
    raise result if result.is_a?(Garnet::CLI::EditorBuildFailed)
    File.write(executable, result)
  end

  # Each scripted exit says whether the process reached the stable point.
  def launch(executable : String, arguments : Array(String), environment : Hash(String, String?),
             stable_after : Time::Span, on_stable : ->) : Garnet::CLI::EditorExit
    @launches << Launched.new(executable, arguments, environment)
    result, stable = @exits.shift
    on_stable.call if stable
    result
  end
end

private def exited(code : Int32, seconds : Float64 = 30.0) : Garnet::CLI::EditorExit
  Garnet::CLI::EditorExit.new(code, nil, seconds.seconds)
end

private def killed(signal : Int32, seconds : Float64) : Garnet::CLI::EditorExit
  Garnet::CLI::EditorExit.new(nil, signal, seconds.seconds)
end

private def failure(transcript : String) : Garnet::CLI::EditorBuildFailed
  Garnet::CLI::EditorBuildFailed.new("crystal build failed (exit 1)", transcript)
end

private def with_session(builds, exits, profile : Garnet::CLI::EditorProfile? = nil, &)
  with_tree({} of String => String) do |root|
    backend = FakeBackend.new(builds.map(&.as(String | Garnet::CLI::EditorBuildFailed)), exits)
    executable = File.join(root, "build", "Game-editor")
    Dir.mkdir_p(File.dirname(executable))
    backend.executable = executable
    output = IO::Memory.new
    session = Garnet::CLI::EditorSession.new(backend, executable, File.join(root, "state"), ["main.scene.json"],
      profile, output)
    yield session, backend, output
  end
end

describe Garnet::CLI::EditorExit do
  it "classifies restarts, failures and exit statuses" do
    exited(75).restart?.should be_true
    exited(75).failed?.should be_false
    exited(0).failed?.should be_false
    exited(2).failed?.should be_true
    killed(11, 1.0).failed?.should be_true
    killed(11, 1.0).status.should eq 1
    exited(3).status.should eq 3
    killed(6, 1.26).describe.should eq "was killed by signal 6 after 1.3s"
    exited(1, 2.0).describe.should eq "exited with code 1 after 2.0s"
  end
end

describe Garnet::CLI::EditorSession do
  it "decides when a fresh build crashed at startup" do
    window = 5.seconds
    Garnet::CLI::EditorSession.crashed_at_startup?(killed(11, 0.5), window).should be_true
    Garnet::CLI::EditorSession.crashed_at_startup?(exited(1, 4.9), window).should be_true
    Garnet::CLI::EditorSession.crashed_at_startup?(exited(1, 5.0), window).should be_false
    Garnet::CLI::EditorSession.crashed_at_startup?(exited(0, 0.5), window).should be_false
    Garnet::CLI::EditorSession.crashed_at_startup?(exited(75, 0.5), window).should be_false
    Garnet::CLI::EditorSession.fall_back?(killed(11, 0.5), window, last_good_differs: true).should be_true
    Garnet::CLI::EditorSession.fall_back?(killed(11, 0.5), window, last_good_differs: false).should be_false
    Garnet::CLI::EditorSession.fall_back?(killed(11, 9.0), window, last_good_differs: true).should be_false
  end

  it "launches a fresh build with the profile and keeps it as the last good editor" do
    profile = Garnet::CLI::EditorProfile.new("level", "Level design", ["scenes"], [] of String)
    with_session(["v1"], [{exited(0), true}], profile) do |session, backend, _|
      session.run.should eq 0
      backend.launches.size.should eq 1
      launch = backend.launches.first
      launch.executable.should eq session.executable
      launch.arguments.should eq ["main.scene.json"]
      launch.environment[Garnet::CLI::EDITOR_PROFILE_ENV].should eq "level"
      launch.environment[Garnet::CLI::EDITOR_BUILD_ERRORS_ENV].should be_nil
      File.read(session.last_good_path).should eq "v1"
    end
  end

  it "unsets the profile variable when no profile applies" do
    with_session(["v1"], [{exited(0), false}]) do |session, backend, _|
      session.run.should eq 0
      env = backend.launches.first.environment
      env.has_key?(Garnet::CLI::EDITOR_PROFILE_ENV).should be_true
      env[Garnet::CLI::EDITOR_PROFILE_ENV].should be_nil
    end
  end

  it "returns the editor's exit status" do
    with_session(["v1"], [{exited(3), true}]) do |session, _, _|
      session.run.should eq 3
    end
  end

  it "rebuilds and relaunches when the editor exits with the restart code" do
    with_session(["v1", "v2"], [{exited(75), true}, {exited(0), true}]) do |session, backend, output|
      session.run.should eq 0
      backend.builds.should eq 2
      backend.launches.size.should eq 2
      backend.launches.map(&.arguments).uniq!.should eq [["main.scene.json"]]
      File.read(session.last_good_path).should eq "v2"
      output.to_s.should contain("asked to restart")
    end
  end

  it "opens the last good editor with the build errors when a rebuild fails" do
    with_session(["v1", failure("error: undefined method 'boom'")], [{exited(75), true}, {exited(0), false}]) do |session, backend, output|
      session.run.should eq 0
      last = backend.launches.last
      last.executable.should eq session.last_good_path
      last.environment[Garnet::CLI::EDITOR_BUILD_ERRORS_ENV].should eq session.build_errors_path
      File.read(session.build_errors_path).should eq "error: undefined method 'boom'"
      output.to_s.should contain("opening the last good editor")
    end
  end

  it "removes a stale build errors log after a successful build" do
    with_session(["v1"], [{exited(0), true}]) do |session, _, _|
      Dir.mkdir_p(session.state_dir)
      File.write(session.build_errors_path, "old errors")
      session.run
      File.exists?(session.build_errors_path).should be_false
    end
  end

  it "raises the build error when there is no last good editor" do
    with_session([failure("error: nope")], [] of {Garnet::CLI::EditorExit, Bool}) do |session, backend, _|
      error = expect_raises(Garnet::CLI::EditorBuildFailed) { session.run }
      error.transcript.should eq "error: nope"
      backend.launches.should be_empty
    end
  end

  it "falls back to a different last good editor once when a fresh build crashes at startup" do
    with_session(["v1", "v2"], [{exited(75), true}, {killed(11, 0.4), false}, {exited(0), false}]) do |session, backend, output|
      session.run.should eq 0
      backend.launches.size.should eq 3
      fallback = backend.launches.last
      fallback.executable.should eq session.last_good_path
      fallback.environment[Garnet::CLI::EDITOR_BUILD_ERRORS_ENV].should eq session.crash_log_path
      File.read(session.crash_log_path).should contain("was killed by signal 11")
      # The crashing build is not promoted.
      File.read(session.last_good_path).should eq "v1"
      output.to_s.should contain("opening the last good editor")
    end
  end

  it "does not fall back when the last good editor is the build that crashed" do
    with_session(["v1"], [{exited(1, 0.5), false}]) do |session, backend, _|
      File.write(session.last_good_path, "v1")
      session.run.should eq 1
      backend.launches.size.should eq 1
    end
  end

  it "does not fall back when the editor fails after starting" do
    with_session(["v1", "v2"], [{exited(75), true}, {exited(1, 60.0), true}]) do |session, backend, _|
      session.run.should eq 1
      backend.launches.size.should eq 2
      File.read(session.last_good_path).should eq "v2"
    end
  end

  it "rebuilds when the last good editor asks to restart" do
    with_session(["v1", failure("broken"), "v3"], [{exited(75), true}, {exited(75), false}, {exited(0), true}]) do |session, backend, _|
      session.run.should eq 0
      backend.builds.should eq 3
      backend.launches.map(&.executable).should eq [session.executable, session.last_good_path, session.executable]
      backend.launches.last.environment[Garnet::CLI::EDITOR_BUILD_ERRORS_ENV].should be_nil
      File.read(session.last_good_path).should eq "v3"
    end
  end
end

describe Garnet::CLI::Builder do
  it "installs a staged editor build and its symbols over the output" do
    with_tree({
      "out/staging/Game-editor"                                           => "new",
      "out/staging/Game-editor.dSYM/Contents/Resources/DWARF/Game-editor" => "new symbols",
      "out/Game-editor"                                                   => "old",
      "out/Game-editor.dSYM/Contents/Resources/DWARF/Game-editor"         => "old symbols",
    }) do |root|
      output = File.join(root, "out", "Game-editor")
      Garnet::CLI::Builder.install(File.join(root, "out", "staging", "Game-editor"), output)
      File.read(output).should eq "new"
      File.read(File.join(output + ".dSYM", "Contents", "Resources", "DWARF", "Game-editor")).should eq "new symbols"
      File.exists?(File.join(root, "out", "staging", "Game-editor")).should be_false
    end
  end
end
