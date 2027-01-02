module Garnet::CLI
  # Conventions of the host operating system the CLI runs on.
  module Host
    # Separates the entries of `CRYSTAL_PATH`, `GARNET_SHARD_PATH` and
    # `PATH`: `;` on Windows, where `:` follows drive letters, `:` elsewhere.
    PATH_SEPARATOR = Process::PATH_DELIMITER

    # Whether the CLI runs on Windows; the default for helpers that take a
    # `windows` argument so specs can check both hosts' behaviour.
    WINDOWS = {{ flag?(:win32) }}

    # The host's desktop OS as build profiles name it: `macos`, `windows` or `linux`.
    def self.os : String
      {% if flag?(:win32) %}
        "windows"
      {% elsif flag?(:darwin) %}
        "macos"
      {% else %}
        "linux"
      {% end %}
    end

    # The file name of an executable: *path* with `.exe` on Windows, where
    # `crystal build -o name` writes `name.exe`, else *path* unchanged.
    def self.executable(path : String) : String
      {% if flag?(:win32) %}
        path.downcase.ends_with?(".exe") ? path : "#{path}.exe"
      {% else %}
        path
      {% end %}
    end

    # The entries of a `PATH`-style *value*, without empty ones.
    def self.split_path(value : String) : Array(String)
      value.split(PATH_SEPARATOR).reject(&.empty?)
    end

    # `Dir.glob` for a native *pattern*. Windows paths use `\`, which
    # `Dir.glob` reads as an escape, so the pattern is globbed in its `/`
    # form and the matches are returned in native form.
    def self.glob(pattern : String) : Array(String)
      {% if flag?(:win32) %}
        Dir.glob(Path[pattern].to_posix.to_s).map { |match| Path[match].normalize.to_s }
      {% else %}
        Dir.glob(pattern)
      {% end %}
    end

    # Whether *path* is *dir* or lies inside it. Both are expanded first,
    # and compared by component (ignoring case on Windows).
    def self.inside?(path : String, dir : String) : Bool
      path_parts = components(path)
      dir_parts = components(dir)
      path_parts.size >= dir_parts.size && path_parts[0, dir_parts.size] == dir_parts
    end

    private def self.components(path : String) : Array(String)
      parts = Path[File.expand_path(path)].normalize.parts
      {% if flag?(:win32) %}
        parts.map(&.downcase)
      {% else %}
        parts
      {% end %}
    end

    # The longest path most Win32 file functions accept: `MAX_PATH` without
    # its terminating null.
    WINDOWS_PATH_LIMIT = 259

    # The longest file name the compiler writes to its cache: 50 characters
    # of module name, then `.o0.obj.tmp`.
    CACHE_FILE_SIZE = 61

    # The same when it compiles the program as a single module:
    # `_main.o3.obj.tmp`.
    SINGLE_MODULE_CACHE_FILE_SIZE = 16

    # The `CRYSTAL_CACHE_DIR` for compiling *entry*: *override* when set,
    # else *cache*.
    #
    # The compiler keeps its files in a folder of the cache named after the
    # whole path of *entry*, so a cache inside the project counts that path
    # twice. On Windows, when a file goes over the path length limit, the
    # compiler's code generation threads die and it waits for them forever.
    # A *cache* too long for *entry* is therefore replaced by a short one in
    # the user's *local_data*; raises `Error` when that doesn't fit either.
    # Release builds, cross-compiles and type checks are a *single_module*.
    def self.compiler_cache(cache : String, entry : String, *, single_module : Bool = false,
                            override : String? = ENV["CRYSTAL_CACHE_DIR"]?, windows : Bool = WINDOWS, local_data : String? = ENV["LOCALAPPDATA"]?) : String
      return override || cache unless windows
      candidates = override ? [override] : [cache]
      candidates << "#{local_data}\\garnet\\cache\\#{Path.windows(cache).basename}" if local_data && !override
      file_size = single_module ? SINGLE_MODULE_CACHE_FILE_SIZE : CACHE_FILE_SIZE
      candidates.find { |candidate| cache_path_size(candidate, entry, file_size) <= WINDOWS_PATH_LIMIT } ||
        raise Error.new("The path of #{entry} is too long for the Crystal compiler on Windows: its cache files would have " \
                        "#{cache_path_size(candidates.last, entry, file_size)} characters, over the limit of #{WINDOWS_PATH_LIMIT}. " \
                        "Move the project to a shorter path#{override ? " or shorten CRYSTAL_CACHE_DIR" : ""}")
    end

    # The length of the longest path the compiler writes under *cache* when
    # compiling *entry*, whose `C:\` becomes `C-` in the folder name.
    private def self.cache_path_size(cache : String, entry : String, file_size : Int32) : Int32
      cache.to_utf16.size + 1 + (entry.to_utf16.size - 1) + 1 + file_size
    end

    # The installation folder of the newest Visual Studio with the x64 C++
    # tools, from `vswhere.exe`, or `nil` (always `nil` off Windows).
    def self.visual_studio : String?
      {% if flag?(:win32) %}
        installer = File.join(ENV["ProgramFiles(x86)"]? || "C:\\Program Files (x86)", "Microsoft Visual Studio", "Installer", "vswhere.exe")
        return nil unless File.file?(installer)
        io = IO::Memory.new
        status = Process.run(installer, ["-latest", "-products", "*", "-requires", "Microsoft.VisualStudio.Component.VC.Tools.x86.x64",
                                         "-property", "installationPath"], output: io, error: Process::Redirect::Close)
        status.success? ? io.to_s.strip.presence : nil
      {% else %}
        nil
      {% end %}
    rescue IO::Error | File::Error
      nil
    end

    # Runs *command* through the host shell: `cmd.exe` on Windows, `/bin/sh`
    # elsewhere.
    #
    # On Windows `shards` runs postinstall scripts without a shell: the
    # command line goes to `CreateProcess` as-is, so a portable postinstall
    # is a single program with arguments (`make -C native`,
    # `cmake -P native/build.cmake`). `cmd.exe` runs those the same way, and
    # also runs the `cd dir && make` chains common in Unix-first shards. The
    # line is handed over verbatim (`/s` strips the outer quotes), so quotes
    # in it reach cmd.exe unescaped.
    def self.shell(command : String, chdir : String, env : Hash(String, String)? = nil,
                   output : IO | Process::Redirect = Process::Redirect::Inherit,
                   error : IO | Process::Redirect = Process::Redirect::Inherit) : Process::Status
      {% if flag?(:win32) %}
        Process.run(%(cmd.exe /d /s /c "#{command}"), shell: true, chdir: chdir, env: env, output: output, error: error)
      {% else %}
        Process.run("/bin/sh", ["-c", command], chdir: chdir, env: env, output: output, error: error)
      {% end %}
    end
  end
end
