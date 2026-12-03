require "./android"
require "./host"
require "./windows_runtime"

module Garnet::CLI
  # Checks the toolchain Garnet builds need and explains how to fix gaps.
  class Doctor
    # Minimum Crystal version the engine supports.
    MINIMUM_CRYSTAL = SemanticVersion.parse("1.19.1")

    # The vcpkg command that installs the libraries text, UI and the editor link on Windows.
    VCPKG_INSTALL = %(vcpkg install "harfbuzz[core]" fribidi libunibreak tree-sitter --triplet x64-windows)

    # The vcpkg libraries Windows builds link: label, import library, and the
    # name of the DLL it loads at run time (`nil` for static libraries).
    # vcpkg may suffix the DLL's name with an ABI number (`fribidi-0.dll`).
    VCPKG_LIBRARIES = [
      {"HarfBuzz", "harfbuzz.lib", "harfbuzz"},
      {"FriBidi", "fribidi.lib", "fribidi"},
      {"libunibreak", "unibreak.lib", nil},
      {"tree-sitter", "tree-sitter.lib", nil},
    ] of {String, String, String?}

    # Install hints that differ between Homebrew hosts and Windows.
    HOST_HINTS = {% if flag?(:win32) %}
                   {
                     java:        "install a JDK 17 or later, such as Microsoft's OpenJDK 21",
                     android_sdk: "https://developer.android.com/studio#command-tools",
                     android_ndk: %(sdkmanager "ndk;27.2.12479018"),
                     emscripten:  "install the emsdk (https://emscripten.org/docs/getting_started/downloads.html)",
                   }
                 {% else %}
                   {
                     java:        "brew install openjdk@21",
                     android_sdk: "brew install --cask android-commandlinetools",
                     android_ndk: %(sdkmanager "ndk;27.2.12479018" or brew install --cask android-ndk),
                     emscripten:  "brew install emscripten (or the emsdk)",
                   }
                 {% end %}

    # One check's outcome. *required* failures make `doctor` exit non-zero.
    record Check, name : String, ok : Bool, detail : String, required : Bool, hint : String? = nil

    # Compares a `crystal --version` first line against *minimum*.
    def self.crystal_ok?(version_output : String, minimum = MINIMUM_CRYSTAL) : Bool
      match = version_output.match(/Crystal (\d+\.\d+\.\d+)/) || return false
      SemanticVersion.parse(match[1]) >= minimum
    end

    # *scopes* narrows optional checks: `vulkan`, `ios`, `web`, `android`. Empty checks everything.
    def initialize(@scopes : Array(String) = [] of String)
    end

    # Runs the checks.
    def checks : Array(Check)
      results = [] of Check
      crystal = version("crystal", ["--version"])
      results << Check.new("crystal >= #{MINIMUM_CRYSTAL}", !crystal.nil? && Doctor.crystal_ok?(crystal), crystal.try(&.lines.first) || "not found", true,
        "Install Crystal #{MINIMUM_CRYSTAL} or later: https://crystal-lang.org/install/")
      results << tool("shards", ["--version"], true, "Installed with Crystal")
      results << tool("git", ["--version"], true, "Needed to fetch remote shard dependencies")
      {% if flag?(:win32) %}
        # MSVC compiles every native on Windows; GNU make drives the
        # make-based postinstalls and CMake the `cmake -P` ones.
        results << tool("make", ["--version"], true, "Builds stb_image, clipper, Spine and other make-based natives with MSVC: " \
                                                     "choco install make, or MSYS2's make (pacman -S make) on PATH")
        results << tool("cmake", ["--version"], true, "Builds audio, physics and Effekseer natives; ships with the Visual Studio C++ tools " \
                                                      "(\"C++ CMake tools for Windows\"): run from a Developer prompt, or add it to PATH")
        results << tool("cargo", ["--version"], false, "Builds the physics3d native library: install rustup (https://rustup.rs) with the " \
                                                       "x86_64-pc-windows-msvc toolchain, and run cargo from cmd or PowerShell, not Git Bash, " \
                                                       "whose /usr/bin/link.exe shadows MSVC's linker")
      {% else %}
        results << tool("make", ["--version"], true, "Builds clipper, Yoga, Spine and stb_image natives")
        results << tool("cmake", ["--version"], true, "Builds audio, physics and Effekseer natives (brew install cmake)")
        results << tool("cargo", ["--version"], false, "Builds the physics3d native library (https://rustup.rs)")
      {% end %}
      {% if flag?(:win32) %}
        results.concat(Doctor.windows_checks(ENV, msvc_installation, library_dirs, vulkan: wants?("vulkan"))) if desktop?
      {% else %}
        desktop_checks(results) if desktop?
      {% end %}
      if wants?("vulkan") && {{ !flag?(:win32) }}
        sdk = ENV["VULKAN_SDK"]?
        loader = sdk || {"/usr/local/lib/libvulkan.dylib", "/opt/homebrew/lib/libvulkan.dylib", "/usr/lib/x86_64-linux-gnu/libvulkan.so.1", "/usr/lib/libvulkan.so.1"}.find { |path| File.exists?(path) }
        results << Check.new("Vulkan SDK / loader", !loader.nil?, loader || "not found", false,
          "Install the LunarG Vulkan SDK and export VULKAN_SDK, for Vulkan targets")
        results << tool("glslangValidator", ["--version"], false, "Compiles renderer-vulkan shaders; part of the Vulkan SDK")
      end
      web_checks(results) if wants?("web")
      android_tools(results) if wants?("android")
      {% if flag?(:darwin) %}
        if wants?("ios")
          xcode = version("xcode-select", ["-p"])
          results << Check.new("Xcode", !xcode.nil? && xcode.includes?("Xcode.app"), xcode.try(&.strip) || "not found", false,
            "Install Xcode and run `sudo xcode-select -s /Applications/Xcode.app` for iOS and Metal builds")
          sdk = version("xcrun", ["--sdk", "iphoneos", "--show-sdk-version"])
          results << Check.new("iPhoneOS SDK", !sdk.nil?, sdk.try(&.strip) || "not found", false, "Install Xcode's iOS platform")
          gc = ENV["GARNET_IOS_GC_SOURCE"]?
          results << Check.new("GARNET_IOS_GC_SOURCE", !gc.nil? && Dir.exists?(gc), gc || "unset", false,
            "Point GARNET_IOS_GC_SOURCE at a bdwgc checkout for iOS builds")
        end
        results << tool("codesign", ["--help"], false, "Signs macOS bundles; part of the Xcode command-line tools", accept_failure: true)
      {% end %}
      results
    end

    # Whether the desktop libraries matter: not for `web` or `android`
    # alone, since those builds compile what they link and use the
    # browser's or the device's GL.
    private def desktop? : Bool
      @scopes.empty? || !@scopes.all? { |scope| scope == "web" || scope == "android" }
    end

    # The Android toolchain, plus the host tools Android builds run.
    private def android_tools(results : Array(Check)) : Nil
      results.concat(Doctor.android_checks)
      {% if flag?(:win32) %}
        results.concat(Doctor.android_windows_checks(ENV))
      {% else %}
        results << tool("perl", ["-e", "print qq(perl $^V)"], false, "Configures OpenSSL for Android builds")
      {% end %}
      results << tool("java", ["-version"], false, "Runs keytool and apksigner for Android builds (#{HOST_HINTS[:java]}, or set JAVA_HOME)")
      results << tool("adb", ["version"], false, "Installs APKs on devices and emulators; part of the SDK platform-tools")
    end

    # The host tools Android builds need on Windows: Ninja for the NDK CMake
    # builds (Boehm GC, PCRE2), and MSYS2 with perl and make for OpenSSL.
    def self.android_windows_checks(env) : Array(Check)
      results = [] of Check
      ninja = Android.ninja(Android.sdk(env), windows: true)
      results << Check.new("ninja", !ninja.nil?, ninja || "not found", false,
        "Generates the NDK builds of Boehm GC and PCRE2: put ninja.exe on PATH (it ships with the Visual Studio C++ CMake tools), " \
        "or sdkmanager \"cmake;3.31.6\"")
      msys2 = Android.msys2(env)
      missing = msys2 ? Android.msys2_missing(msys2) : [] of String
      detail = msys2.nil? ? "not found" : (missing.empty? ? msys2 : "#{msys2} lacks #{missing.join(", ")}")
      results << Check.new("MSYS2 (perl, make)", !msys2.nil? && missing.empty?, detail, false,
        "Builds OpenSSL for Android games that use it: install MSYS2 (https://www.msys2.org) and run `pacman -S make perl`; " \
        "set GARNET_MSYS2 if it is not in C:\\msys64")
      results
    end

    # The Android SDK and NDK pieces `garnet build` uses for `android`
    # targets, found from *env* (see `Android.sdk` and `Android.ndk`).
    def self.android_checks(env = ENV, api : Int32 = 35) : Array(Check)
      results = [] of Check
      sdk = Android.sdk(env)
      results << Check.new("Android SDK", !sdk.nil?, sdk || "not found", false,
        "Install the Android command-line tools and set ANDROID_HOME (#{HOST_HINTS[:android_sdk]})")
      ndk = Android.ndk(env)
      clang = ndk.try { |dir| Android.clang(dir) }
      results << Check.new("Android NDK", !clang.nil? && File.exists?(clang), ndk.try { |dir| ndk_version(dir) } || "not found", false,
        "Install the NDK (#{HOST_HINTS[:android_ndk]}) and set ANDROID_NDK_HOME")
      tools = sdk.try { |dir| Android.build_tools(dir) }
      missing = tools ? Android.build_tool_files(tools).reject { |_, path| File.exists?(path) }.keys : [] of String
      results << Check.new("Android build-tools", !tools.nil? && missing.empty?,
        tools ? (missing.empty? ? tools : "#{tools} lacks #{missing.join(", ")}") : "not found", false,
        "sdkmanager \"build-tools;35.0.0\"")
      jar = sdk.try { |dir| Android.platform_jar(dir, api) }
      results << Check.new("Android platform", !jar.nil?, jar || "not found", false, "sdkmanager \"platforms;android-#{api}\"")
      results
    end

    # The NDK's `Pkg.Revision`, or its directory when unreadable.
    private def self.ndk_version(ndk : String) : String
      properties = File.join(ndk, "source.properties")
      revision = File.file?(properties) ? File.read(properties).lines.find(&.starts_with?("Pkg.Revision")) : nil
      revision ? "#{revision.partition('=').last.strip} at #{ndk}" : ndk
    end

    # The Windows desktop toolchain, found from *env*, the Visual Studio
    # installation *msvc* (from vswhere) and the library directories
    # *libraries* (`CRYSTAL_LIBRARY_PATH`, then `PATH`): MSVC's `cl` and
    # `link`, the Windows SDK, GLFW, and optionally SDL3 and the Vulkan SDK.
    def self.windows_checks(env, msvc : String?, libraries : Array(String), vulkan : Bool = true) : Array(Check)
      results = [] of Check
      cl, link = msvc ? msvc_tools(msvc) : {nil, nil}
      results << Check.new("MSVC (vswhere)", !msvc.nil?, msvc || "not found", true,
        "Install Visual Studio 2022 Build Tools with \"Desktop development with C++\" (MSVC x64 tools and a Windows SDK)")
      results << Check.new("cl.exe", !cl.nil?, cl || "not found", true, "Add the \"MSVC x64/x86 build tools\" component")
      results << Check.new("link.exe", !link.nil?, link || "not found", true, "Add the \"MSVC x64/x86 build tools\" component")
      sdk = windows_sdk(env)
      results << Check.new("Windows SDK", !sdk.nil?, sdk || "not found", true, "Add a Windows 10 or 11 SDK component in the Visual Studio Installer")
      redist = WindowsRuntime.redist_dirs(env["VCToolsRedistDir"]?, msvc)
      results << Check.new("Visual C++ runtime (redistributable DLLs)", !redist.empty?, redist.first? || "not found", false,
        "Builds copy vcruntime140.dll and msvcp140.dll beside the .exe from here, so games start without the " \
        "Visual C++ Redistributable; add the \"C++ x64/x86 build tools\" component")
      results.concat(windows_library_checks(libraries))
      results.concat(windows_vulkan_checks(env)) if vulkan
      results
    end

    # GLFW's import library and DLL, and optionally SDL3's, in *libraries*.
    private def self.windows_library_checks(libraries : Array(String)) : Array(Check)
      results = [] of Check
      glfw = find_file({"glfw3dll.lib", "glfw3.lib"}, libraries)
      results << Check.new("GLFW (glfw3dll.lib)", !glfw.nil?, glfw || "not in CRYSTAL_LIBRARY_PATH", true,
        "Download glfw-3.4.bin.WIN64.zip from https://github.com/glfw/glfw/releases and add its lib-vc2022 folder to CRYSTAL_LIBRARY_PATH")
      dll = find_file({"glfw3.dll"}, libraries)
      results << Check.new("glfw3.dll", !dll.nil? || glfw.try(&.ends_with?("glfw3.lib")) == true, dll || "not in CRYSTAL_LIBRARY_PATH or PATH", true,
        "Keep glfw3.dll beside glfw3dll.lib (lib-vc2022), so builds copy it beside the .exe")
      VCPKG_LIBRARIES.each do |label, import_library, dll_name|
        found = find_file({import_library}, libraries)
        detail = found || "not in CRYSTAL_LIBRARY_PATH"
        ok = !found.nil?
        if found && dll_name
          shared = find_matching(/\A#{Regex.escape(dll_name)}(-\d+)?\.dll\z/i, libraries)
          ok = !shared.nil?
          detail = shared ? "#{found} (#{File.basename(shared)})" : "#{found}, but no #{dll_name}.dll on PATH"
        end
        results << Check.new("#{label} (#{import_library})", ok, detail, false,
          "Text, UI and the editor need it: #{VCPKG_INSTALL}, then add <vcpkg>\\installed\\x64-windows\\lib to CRYSTAL_LIBRARY_PATH " \
          "and <vcpkg>\\installed\\x64-windows\\bin to PATH")
      end
      sdl = find_file({"SDL3.lib"}, libraries)
      results << Check.new("SDL3 (SDL3.lib)", !sdl.nil?, sdl || "not in CRYSTAL_LIBRARY_PATH", false,
        "For garnet-platform-glfw/sdl_gamepads: add SDL3-devel-<version>-VC.zip's lib\\x64 folder to CRYSTAL_LIBRARY_PATH")
      results
    end

    # The Vulkan SDK's loader library and shader compiler under `VULKAN_SDK`.
    private def self.windows_vulkan_checks(env) : Array(Check)
      results = [] of Check
      vulkan_sdk = env["VULKAN_SDK"]?
      loader = vulkan_sdk.try { |dir| File.join(dir, "Lib", "vulkan-1.lib") }
      results << Check.new("Vulkan SDK", !loader.nil? && File.file?(loader), loader || "VULKAN_SDK unset", false,
        "Install the LunarG Vulkan SDK (it sets VULKAN_SDK), for Vulkan targets")
      validator = vulkan_sdk.try { |dir| File.join(dir, "Bin", "glslangValidator.exe") }
      results << Check.new("glslangValidator", !validator.nil? && File.file?(validator), validator || "VULKAN_SDK unset", false,
        "Compiles renderer-vulkan shaders; part of the Vulkan SDK")
      results
    end

    # `cl.exe` and `link.exe` of the default x64 toolset in the Visual Studio
    # installation *install*, each `nil` when missing.
    def self.msvc_tools(install : String) : {String?, String?}
      tools = File.join(install, "VC", "Tools", "MSVC")
      version_file = File.join(install, "VC", "Auxiliary", "Build", "Microsoft.VCToolsVersion.default.txt")
      version = File.file?(version_file) ? File.read(version_file).strip : Android.newest(tools).try { |dir| File.basename(dir) }
      return {nil, nil} unless version
      bin = File.join(tools, version, "bin", "Hostx64", "x64")
      {File.join(bin, "cl.exe"), File.join(bin, "link.exe")}.map { |path| File.file?(path) ? path : nil }
    end

    # The newest Windows 10/11 SDK with x64 libraries, as `<version> at <dir>`:
    # under `WindowsSdkDir`, else `%ProgramFiles(x86)%\Windows Kits\10`.
    def self.windows_sdk(env) : String?
      root = env["WindowsSdkDir"]? || File.join(env["ProgramFiles(x86)"]? || "C:\\Program Files (x86)", "Windows Kits", "10")
      libs = File.join(root, "Lib")
      return unless Dir.exists?(libs)
      versions = Dir.children(libs).select { |name| File.file?(File.join(libs, name, "um", "x64", "kernel32.lib")) }
      versions.max_by? { |name| name.split('.').map { |part| part.to_i? || 0 } }.try { |name| "#{name} at #{root}" }
    end

    # The first file in *dirs* whose name matches *pattern*.
    def self.find_matching(pattern : Regex, dirs : Array(String)) : String?
      dirs.each do |dir|
        next unless Dir.exists?(dir)
        Dir.each_child(dir) { |name| return File.join(dir, name) if pattern.matches?(name) }
      end
      nil
    end

    # The first of *names* in the first of *dirs* that holds one.
    def self.find_file(names : Enumerable(String), dirs : Array(String)) : String?
      dirs.each do |dir|
        names.each do |name|
          path = File.join(dir, name)
          return path if File.file?(path)
        end
      end
      nil
    end

    # The Visual Studio installation with the x64 C++ tools, from vswhere.
    private def msvc_installation : String?
      Host.visual_studio
    end

    # `CRYSTAL_LIBRARY_PATH` (as the compiler sees it), then `PATH`.
    private def library_dirs : Array(String)
      Host.split_path(version("crystal", ["env", "CRYSTAL_LIBRARY_PATH"]).try(&.strip) || "") + Host.split_path(ENV["PATH"]? || "")
    end

    # The system libraries desktop builds link.
    private def desktop_checks(results : Array(Check)) : Nil
      results << tool("pkg-config", ["--version"], true, "Locates HarfBuzz, FriBidi and libunibreak (brew install pkg-config)")
      {"glfw3", "harfbuzz", "fribidi", "libunibreak"}.each do |package|
        found = version("pkg-config", ["--modversion", package])
        results << Check.new("pkg-config #{package}", !found.nil?, found.try(&.strip) || "not found", package == "glfw3",
          "brew install #{package == "glfw3" ? "glfw" : package}")
      end
    end

    # The Emscripten toolchain `garnet build` uses for web targets.
    private def web_checks(results : Array(Check)) : Nil
      results << tool("emcc", ["--version"], false, "Builds web targets: #{HOST_HINTS[:emscripten]}")
      results << tool("cargo", ["--version"], false, "Builds the web physics3d library (https://rustup.rs)") unless results.any?(&.name.==("cargo"))
      results << tool("curl", ["--version"], false, "Fetches the web build's third-party sources")
      rustup = version("rustup", ["target", "list", "--installed"])
      results << Check.new("rust wasm32-unknown-emscripten", !rustup.nil? && rustup.includes?("wasm32-unknown-emscripten"), rustup ? "installed targets: #{rustup.lines.map(&.strip).join(", ")}" : "rustup not found", false,
        "rustup target add wasm32-unknown-emscripten")
    end

    # Prints the checks to *io*; returns whether every required check passed.
    def report(io : IO = STDOUT) : Bool
      ok = true
      checks.each do |check|
        mark = check.ok ? "ok  " : (check.required ? "FAIL" : "warn")
        io << '[' << mark << "] " << check.name << ": " << check.detail << '\n'
        io << "       " << check.hint << '\n' if !check.ok && check.hint
        ok = false if check.required && !check.ok
      end
      ok
    end

    private def wants?(scope : String) : Bool
      @scopes.empty? || @scopes.includes?(scope) || @scopes.includes?("all")
    end

    private def tool(command : String, arguments : Array(String), required : Bool, hint : String, accept_failure = false) : Check
      output = version(command, arguments, accept_failure)
      Check.new(command, !output.nil?, output.try(&.lines.first?.try(&.strip)) || "not found", required, hint)
    end

    private def version(command : String, arguments : Array(String), accept_failure = false) : String?
      io = IO::Memory.new
      status = Process.run(command, arguments, output: io, error: io)
      (status.success? || accept_failure) ? io.to_s : nil
    rescue File::NotFoundError | IO::Error
      nil
    end
  end
end
