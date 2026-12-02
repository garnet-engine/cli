require "./editor_profile"
require "./manifest"

module Garnet::CLI
  # Raised when the editor build fails. Carries everything the compiler and
  # linker printed, for the editor to show from the last good binary.
  class EditorBuildFailed < Error
    getter transcript : String

    def initialize(message : String, @transcript : String)
      super(message)
    end
  end

  # How one editor process ended: its exit code, or the signal that killed
  # it, and how long it ran.
  record EditorExit, code : Int32?, signal : Int32?, elapsed : Time::Span do
    # Whether the editor asked to be rebuilt and started again.
    def restart? : Bool
      code == EDITOR_RESTART_EXIT
    end

    # Whether the editor failed: killed by a signal or a non-zero exit
    # other than the restart request.
    def failed? : Bool
      !signal.nil? || (code != 0 && !restart?)
    end

    # The status `garnet edit` exits with: the editor's exit code, or 1
    # when a signal killed it.
    def status : Int32
      code || 1
    end

    # A one-line description, such as "exited with code 1" or "was killed
    # by signal 11", with the running time.
    def describe : String
      how = (sig = signal) ? "was killed by signal #{sig}" : "exited with code #{code}"
      "#{how} after #{elapsed.total_seconds.round(1)}s"
    end
  end

  # Runs `garnet edit`: builds the project's editor, keeps a last good
  # binary, and launches the editor again when it asks for a restart.
  #
  # - A successful build replaces the editor executable. The build becomes
  #   the last good editor (`<executable>.last-good`) once it has run for
  #   `startup_window` or exited without failing.
  # - When the build fails and a last good editor exists, the compiler
  #   output goes to `<state>/editor-build-errors.log`, and the last good
  #   editor starts with `GARNET_EDITOR_BUILD_ERRORS` naming that log.
  #   Without a last good editor the build error is raised.
  # - When a freshly built editor fails within `startup_window` and a
  #   different last good editor exists, the last good editor starts once,
  #   with `GARNET_EDITOR_BUILD_ERRORS` naming a crash report.
  # - Exit code `EDITOR_RESTART_EXIT` rebuilds and relaunches; any other
  #   exit ends the session with that status.
  #
  # The build and the processes go through a `Backend`, so specs can fake
  # both.
  class EditorSession
    # How long a freshly built editor must run before it counts as good.
    STARTUP_WINDOW = 5.seconds
    # Compiler output of the last failed editor build, in the state directory.
    BUILD_ERRORS_LOG = "editor-build-errors.log"
    # Report of a freshly built editor that failed at startup.
    CRASH_LOG = "editor-crash.log"

    # Builds and launches editor processes for a session.
    abstract class Backend
      # Builds the editor executable in place, raising `EditorBuildFailed`
      # with the compiler output when the build fails.
      abstract def build : Nil

      # Runs *executable* with *arguments* and *environment* (`nil` values
      # unset a variable) until it exits. Calls *on_stable* once if the
      # process is still running after *stable_after*.
      abstract def launch(executable : String, arguments : Array(String), environment : Hash(String, String?),
                          stable_after : Time::Span, on_stable : ->) : EditorExit
    end

    # What one launch starts: the executable, the log to hand it, and
    # whether it is a fresh build that may still fall back.
    record Launch, executable : String, errors_log : String?, fresh : Bool

    getter executable : String
    getter state_dir : String
    getter arguments : Array(String)
    getter profile : EditorProfile?
    getter startup_window : Time::Span

    def initialize(@backend : Backend, @executable : String, @state_dir : String, @arguments : Array(String) = [] of String,
                   @profile : EditorProfile? = nil, @output : IO = STDERR, @startup_window : Time::Span = STARTUP_WINDOW)
    end

    # The copy of the last editor build that started successfully.
    def last_good_path : String
      "#{executable}.last-good"
    end

    # Where a failed build's compiler output goes.
    def build_errors_path : String
      File.join(state_dir, BUILD_ERRORS_LOG)
    end

    # Where the report of an editor that failed at startup goes.
    def crash_log_path : String
      File.join(state_dir, CRASH_LOG)
    end

    # Whether a freshly built editor that ended with *result* failed within
    # *window* of starting.
    def self.crashed_at_startup?(result : EditorExit, window : Time::Span) : Bool
      result.failed? && result.elapsed < window
    end

    # Whether to start the last good editor after a fresh build ended with
    # *result*: it failed at startup and *last_good_differs* (a last good
    # binary exists and is not the build that just failed).
    def self.fall_back?(result : EditorExit, window : Time::Span, last_good_differs : Bool) : Bool
      last_good_differs && crashed_at_startup?(result, window)
    end

    # Builds and runs the editor until it exits without asking for a
    # restart, returning the exit status.
    def run : Int32
      loop do
        result = run_once
        return result.status unless result.restart?
        @output.puts "garnet: the editor asked to restart; rebuilding"
      end
    end

    # One build and launch, with the crash fallback.
    def run_once : EditorExit
      launch = prepare
      result = start(launch)
      return result unless launch.fresh
      if EditorSession.fall_back?(result, startup_window, last_good_differs?)
        return start_last_good(result)
      end
      promote unless EditorSession.crashed_at_startup?(result, startup_window)
      result
    end

    # Builds the editor. On failure, falls back to the last good editor
    # with the compiler output, or raises when there is none.
    def prepare : Launch
      @backend.build
      File.delete?(build_errors_path)
      Launch.new(executable, nil, fresh: true)
    rescue error : EditorBuildFailed
      raise error unless File.file?(last_good_path)
      Dir.mkdir_p(state_dir)
      File.write(build_errors_path, error.transcript)
      @output.puts "garnet: #{error.message}; opening the last good editor (errors in #{build_errors_path})"
      Launch.new(last_good_path, build_errors_path, fresh: false)
    end

    # The environment for an editor launch: the profile, and the log to show.
    def environment(errors_log : String?) : Hash(String, String?)
      {
        EDITOR_PROFILE_ENV      => profile.try(&.name),
        EDITOR_BUILD_ERRORS_ENV => errors_log,
      } of String => String?
    end

    # Copies the editor executable to the last good path, atomically.
    def promote : Nil
      return unless File.file?(executable)
      staging = "#{last_good_path}.partial"
      File.copy(executable, staging)
      File.rename(staging, last_good_path)
    end

    private def start(launch : Launch) : EditorExit
      on_stable = launch.fresh ? -> { promote } : -> { }
      @backend.launch(launch.executable, arguments, environment(launch.errors_log), startup_window, on_stable)
    end

    private def last_good_differs? : Bool
      File.file?(last_good_path) && !(File.file?(executable) && File.same_content?(executable, last_good_path))
    end

    private def start_last_good(failure : EditorExit) : EditorExit
      Dir.mkdir_p(state_dir)
      File.write(crash_log_path, <<-TEXT)
        The editor built from the current sources #{failure.describe}, before it finished starting.
        A plugin or other editor code may crash at startup; fix it and use Rebuild Editor.
        This is the last good editor build.

        Executable: #{executable}
        TEXT
      @output.puts "garnet: the new editor build #{failure.describe}; opening the last good editor"
      start(Launch.new(last_good_path, crash_log_path, fresh: false))
    end
  end
end
