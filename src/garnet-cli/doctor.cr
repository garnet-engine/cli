require "./android"

module Garnet::CLI
  # Checks the toolchain Garnet builds need and explains how to fix gaps.
  class Doctor
    # Minimum Crystal version the engine supports.
    MINIMUM_CRYSTAL = SemanticVersion.parse("1.19.1")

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
      results << tool("make", ["--version"], true, "Builds clipper, Yoga, Spine and stb_image natives")
      results << tool("cmake", ["--version"], true, "Builds audio, physics and Effekseer natives (brew install cmake)")
      results << tool("cargo", ["--version"], false, "Builds the physics3d native library (https://rustup.rs)")
      desktop_checks(results) if desktop?
      if wants?("vulkan")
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
      results << tool("perl", ["-e", "print qq(perl $^V)"], false, "Configures OpenSSL for Android builds")
      results << tool("java", ["-version"], false, "Runs keytool and apksigner for Android builds (brew install openjdk@21, or set JAVA_HOME)")
      results << tool("adb", ["version"], false, "Installs APKs on devices and emulators; part of the SDK platform-tools")
    end

    # The Android SDK and NDK pieces `garnet build` uses for `android`
    # targets, found from *env* (see `Android.sdk` and `Android.ndk`).
    def self.android_checks(env = ENV, api : Int32 = 35) : Array(Check)
      results = [] of Check
      sdk = Android.sdk(env)
      results << Check.new("Android SDK", !sdk.nil?, sdk || "not found", false,
        "Install the Android command-line tools and export ANDROID_HOME (brew install --cask android-commandlinetools)")
      ndk = Android.ndk(env)
      clang = ndk.try { |dir| Android.clang(dir) }
      results << Check.new("Android NDK", !clang.nil? && File.exists?(clang), ndk.try { |dir| ndk_version(dir) } || "not found", false,
        "Install the NDK (sdkmanager \"ndk;27.2.12479018\" or brew install --cask android-ndk) and export ANDROID_NDK_HOME")
      tools = sdk.try { |dir| Android.build_tools(dir) }
      missing = tools ? {"aapt2", "zipalign", "apksigner"}.reject { |name| File.exists?(File.join(tools, name)) } : [] of String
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
      results << tool("emcc", ["--version"], false, "Builds web targets: brew install emscripten (or the emsdk)")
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
