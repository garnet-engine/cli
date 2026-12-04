require "json"
require "./build_profile"
require "./doctor"
require "./android"

module Garnet::CLI
  # What a build profile needs before it can build on this machine: the
  # host OS, toolchains, SDKs, libraries, signing identities, provisioning
  # profiles, entitlements and a writable output folder. Each `Check` has a
  # stable code, whether it passed, and a hint that says how to fix it.
  #
  # `garnet release check ID` prints them, `garnet build --profile ID`
  # stops before building when an error-level check fails, and the
  # editor's Release mode shows them beside each profile.
  #
  # | Code | Meaning |
  # | --- | --- |
  # | `unsupported_host` | This OS can't build for the profile's platform |
  # | `missing_toolchain` | A compiler or build tool isn't installed |
  # | `missing_sdk` | A platform SDK (Xcode SDK, Android SDK/NDK, web package) is missing |
  # | `missing_library` | A native library the build links isn't installed |
  # | `missing_signing_identity` | The named signing identity or keystore isn't there |
  # | `missing_provisioning_profile` | An iOS device build signs without a provisioning profile |
  # | `missing_entitlements` | The entitlements file to sign with doesn't exist |
  # | `missing_permission` | The output folder can't be written |
  # | `unknown_scene` | The startup scene isn't one of the project's scenes |
  # | `unsigned` | (warning) The build will be ad hoc, debug-key or not signed |
  class Prerequisites
    record Check, code : String, name : String, ok : Bool, severity : String, message : String, hint : String? = nil do
      include JSON::Serializable

      # Whether this check failed and blocks the build.
      def blocking? : Bool
        !ok && severity == "error"
      end
    end

    # Runs a command and returns what it printed, or nil when it can't run
    # or fails.
    alias Probe = Proc(String, Array(String), String?)

    def self.default_probe : Probe
      ->(command : String, arguments : Array(String)) do
        io = IO::Memory.new
        status = Process.run(command, arguments, output: io, error: io)
        status.success? ? io.to_s : nil
    rescue File::NotFoundError | IO::Error
      nil
      end
    end

    # Whether none of *checks* blocks the build.
    def self.ready?(checks : Array(Check)) : Bool
      checks.none?(&.blocking?)
    end

    # *env*, *host*, *probe* and *workspace_root* stand in for the real
    # environment, host OS, commands and Garnet checkout in specs.
    def initialize(@project : Project, @profile : BuildProfile, *, @env : Hash(String, String) = ENV.to_h,
                   @host : String = Host.os, @probe : Probe = Prerequisites.default_probe, @workspace_root : String? = nil)
      @checks = [] of Check
    end

    # Runs every check for the profile.
    def checks : Array(Check)
      @checks = [] of Check
      target = @profile.resolve(@project)
      crystal = @probe.call("crystal", ["--version"])
      add("missing_toolchain", "Crystal", !crystal.nil? && Doctor.crystal_ok?(crystal),
        crystal.try(&.lines.first?.try(&.strip)) || "crystal not found",
        "Install Crystal #{Doctor::MINIMUM_CRYSTAL} or later: https://crystal-lang.org/install/")
      output_permission
      startup_scene
      case target.platform
      when "desktop" then desktop(target)
      when "ios"     then ios
      when "android" then android
      when "web"     then web
      end
      @checks
    end

    private def output_permission : Nil
      directory = @profile.output_directory(@project)
      existing = directory
      until Dir.exists?(existing)
        parent = File.dirname(existing)
        break if parent == existing
        existing = parent
      end
      writable = File::Info.writable?(existing)
      add("missing_permission", "Output folder", writable, writable ? directory : "#{existing} is not writable",
        "Choose an output.directory inside the project, or make #{existing} writable")
    end

    private def startup_scene : Nil
      scene = @profile.scene || return
      found = scene_references.includes?(scene)
      add("unknown_scene", "Startup scene", found, found ? scene : "#{scene} is not a scene asset of #{@project.name}",
        "Pick one of the project's scenes (an asset ID, GUID or path)")
    end

    # The IDs, GUIDs and paths of the project's scene assets, from their
    # `.garnet.json` sidecars, plus `scenes.paths`.
    private def scene_references : Set(String)
      found = @project.scene_paths.to_set
      @project.asset_roots.each do |root|
        base = @project.path(root)
        next unless Dir.exists?(base)
        Prerequisites.sidecars(base).each do |sidecar|
          meta = JSON.parse(File.read(sidecar)) rescue next
          next unless meta["kind"]?.try(&.as_s?) == "scene"
          path = Path[sidecar.rchop(".garnet.json")].relative_to(base).to_posix.to_s
          found << path
          meta["id"]?.try(&.as_s?).try { |id| found << id }
          meta["guid"]?.try(&.as_s?).try { |guid| found << guid }
        end
      end
      found
    end

    # Every `.garnet.json` sidecar under *dir*, not following symlinks.
    def self.sidecars(dir : String, found = [] of String) : Array(String)
      Dir.each_child(dir) do |name|
        next if name.starts_with?('.')
        path = File.join(dir, name)
        next if File.symlink?(path)
        if Dir.exists?(path)
          sidecars(path, found)
        elsif name.ends_with?(".garnet.json")
          found << path
        end
      end
      found
    end

    private def desktop(target : ProjectTarget) : Nil
      os = @profile.desktop_os
      unless os == @host
        add("unsupported_host", "Host OS", false, "#{os} builds compile on #{os}; this machine runs #{@host}",
          "Build this profile on #{os} (`garnet build --profile #{@profile.id}`), such as a #{os} CI runner" +
          (os == "windows" ? " or the Windows VM" : ""))
        return
      end
      case os
      when "macos"
        macos_signing if @profile.package?
        pkg_config_glfw(target) unless target.backend == "metal"
      when "linux"
        pkg_config_glfw(target)
        add("missing_toolchain", "zip", tool?("zip", ["-v"]), "zip", "Install zip to archive builds") if @profile.archive == "zip"
      when "windows"
        windows(target)
      end
      vulkan_sdk if target.backend == "vulkan" && os != "windows"
    end

    private def windows(target : ProjectTarget) : Nil
      glfw = uses_glfw?(target)
      Doctor.windows_checks(@env, Host.visual_studio, windows_library_dirs, vulkan: target.backend == "vulkan").each do |check|
        next if !glfw && check.name.downcase.includes?("glfw")
        library = {".lib", ".dll", "GLFW"}.any? { |part| check.name.includes?(part) }
        add(library ? "missing_library" : "missing_toolchain", check.name, check.ok, check.detail, check.hint, check.required ? "error" : "warning")
      end
    end

    # Whether the game links GLFW (its dependency graph reaches
    # garnet-platform-glfw); unknown without a checkout, so assumed.
    private def uses_glfw?(target : ProjectTarget) : Bool
      root = @workspace_root || return true
      graph = DependencyGraph.new(Workspace.open(root), [@project.root(target)], development: false)
      graph.includes?(GLFW_SHARD) || !graph.missing.empty?
    rescue Error
      true
    end

    # The shard whose games need the GLFW library on desktop.
    GLFW_SHARD = "garnet-platform-glfw"

    private def windows_library_dirs : Array(String)
      Host.split_path(@probe.call("crystal", ["env", "CRYSTAL_LIBRARY_PATH"]).try(&.strip) || "") + Host.split_path(@env["PATH"]? || "")
    end

    private def pkg_config_glfw(target : ProjectTarget) : Nil
      return unless uses_glfw?(target)
      found = @probe.call("pkg-config", ["--modversion", "glfw3"])
      add("missing_library", "GLFW", !found.nil?, found.try { |version| "glfw3 #{version.strip}" } || "glfw3 not found by pkg-config",
        @host == "macos" ? "brew install glfw pkg-config" : "Install GLFW 3 and pkg-config (apt install libglfw3-dev pkg-config)")
    end

    private def vulkan_sdk : Nil
      sdk = @env["VULKAN_SDK"]?.presence
      loader = sdk || {"/usr/local/lib/libvulkan.dylib", "/opt/homebrew/lib/libvulkan.dylib", "/usr/lib/x86_64-linux-gnu/libvulkan.so.1",
                       "/usr/lib/aarch64-linux-gnu/libvulkan.so.1", "/usr/lib/libvulkan.so.1"}.find { |path| File.exists?(path) }
      add("missing_sdk", "Vulkan", !loader.nil?, loader || "no Vulkan SDK or loader",
        "Install the LunarG Vulkan SDK and export VULKAN_SDK (brew install vulkan-loader molten-vk on macOS)")
    end

    private def macos_signing : Nil
      add("missing_toolchain", "codesign", tool?("codesign", ["--help"], accept_failure: true), "codesign",
        "Install the Xcode command-line tools: xcode-select --install")
      identity = @env["GARNET_MACOS_SIGN_IDENTITY"]?.presence
      if identity.nil? || identity == "-"
        add("unsigned", "macOS signature", false, "ad hoc signature: runs on this Mac, but Gatekeeper blocks it elsewhere",
          "Set GARNET_MACOS_SIGN_IDENTITY to a \"Developer ID Application\" identity in your keychain", "warning")
      else
        signing_identity("GARNET_MACOS_SIGN_IDENTITY", identity)
      end
      entitlements("GARNET_MACOS_ENTITLEMENTS")
    end

    private def ios : Nil
      unless @host == "macos"
        add("unsupported_host", "Host OS", false, "iOS builds need macOS and Xcode; this machine runs #{@host}",
          "Build this profile on a Mac (`garnet build --profile #{@profile.id}`), such as a macos CI runner")
        return
      end
      simulator = @profile.device == "simulator"
      xcode = @probe.call("xcode-select", ["-p"])
      add("missing_toolchain", "Xcode", !xcode.nil? && xcode.includes?("Xcode.app"), xcode.try(&.strip) || "not found",
        "Install Xcode and run `sudo xcode-select -s /Applications/Xcode.app`")
      sdk = Builder.ios_sdk(simulator)
      version = @probe.call("xcrun", ["--sdk", sdk, "--show-sdk-version"])
      add("missing_sdk", "#{sdk} SDK", !version.nil?, version.try { |text| "#{sdk} #{text.strip}" } || "#{sdk} SDK not found",
        "Install the iOS #{simulator ? "Simulator runtime" : "platform"} in Xcode › Settings › Components")
      add("missing_toolchain", "CMake", tool?("cmake", ["--version"]), "cmake (builds Boehm GC)", "brew install cmake")
      if gc = @env["GARNET_IOS_GC_SOURCE"]?.presence
        add("missing_sdk", "Boehm GC source", Dir.exists?(gc), gc, "Point GARNET_IOS_GC_SOURCE at a bdwgc checkout, or unset it to fetch one")
      else
        add("missing_toolchain", "git", tool?("git", ["--version"]), "git (fetches Boehm GC #{Android::GC_VERSION})", "Install git")
      end
      return if simulator
      identity = @env["GARNET_IOS_SIGN_IDENTITY"]?.presence
      unless identity
        add("unsigned", "iOS signature", false, "the device app is unsigned and installs only after signing",
          "Set GARNET_IOS_SIGN_IDENTITY, GARNET_IOS_PROVISION and GARNET_IOS_ENTITLEMENTS to sign during the build", "warning")
        return
      end
      signing_identity("GARNET_IOS_SIGN_IDENTITY", identity)
      provision = @env["GARNET_IOS_PROVISION"]?.presence
      found = !provision.nil? && File.file?(provision)
      add("missing_provisioning_profile", "Provisioning profile", found, provision || "GARNET_IOS_PROVISION is unset",
        "Download a provisioning profile for #{@project.app_id} and set GARNET_IOS_PROVISION to its .mobileprovision file")
      entitlements("GARNET_IOS_ENTITLEMENTS")
    end

    private def android : Nil
      api = @project.target(@profile.target).target_sdk
      Doctor.android_checks(@env, api).each do |check|
        add("missing_sdk", check.name, check.ok, check.detail, check.hint)
      end
      java = @probe.call(Android.jdk_tool("java", @env), ["-version"])
      add("missing_toolchain", "Java", !java.nil?, java.try(&.lines.first?.try(&.strip)) || "java not found",
        "#{Doctor::HOST_HINTS[:java]}, or set JAVA_HOME")
      add("missing_toolchain", "CMake", tool?("cmake", ["--version"]), "cmake (builds Boehm GC and PCRE2)", "brew install cmake")
      add("missing_toolchain", "git", tool?("git", ["--version"]), "git (fetches Boehm GC, PCRE2 and OpenSSL)", "Install git")
      store = begin
        Android.release_keystore(@env)
      rescue error : Error
        add("missing_signing_identity", "Android keystore", false, error.message || "incomplete keystore settings",
          "Set GARNET_ANDROID_KEYSTORE, GARNET_ANDROID_KEYSTORE_PASSWORD and GARNET_ANDROID_KEY_ALIAS together")
        return
      end
      if store
        add("missing_signing_identity", "Android keystore", File.file?(store.path), store.path,
          "Point GARNET_ANDROID_KEYSTORE at your release keystore (.jks or .keystore)")
      elsif @profile.release?
        add("unsigned", "Android signature", false, "signed with the project's debug key: fine for testing, not for Google Play",
          "Set GARNET_ANDROID_KEYSTORE, GARNET_ANDROID_KEYSTORE_PASSWORD and GARNET_ANDROID_KEY_ALIAS", "warning")
      end
    end

    private def web : Nil
      emcc = @probe.call("emcc", ["--version"])
      add("missing_toolchain", "Emscripten", !emcc.nil?, emcc.try(&.lines.first?.try(&.strip)) || "emcc not found",
        "#{Doctor::HOST_HINTS[:emscripten]}")
      script = @workspace_root.try { |root| File.join(root, "web", "build-game") }
      found = !script.nil? && File::Info.executable?(script)
      add("missing_sdk", "Web package", found, script || "no Garnet checkout",
        "Web builds need the web package (garnet-engine/web) in the Garnet checkout; run `git submodule update --init web`")
      add("missing_toolchain", "curl", tool?("curl", ["--version"]), "curl (fetches the web build's sources)", "Install curl")
      return unless @project.dependencies.includes?("garnet-physics3d") || @project.dependencies.includes?("garnet-physics3d-scene")
      targets = @probe.call("rustup", ["target", "list", "--installed"])
      add("missing_toolchain", "Rust wasm32-unknown-emscripten", !targets.nil? && targets.includes?("wasm32-unknown-emscripten"),
        targets ? "rust targets: #{targets.lines.map(&.strip).join(", ")}" : "rustup not found", "rustup target add wasm32-unknown-emscripten")
    end

    private def signing_identity(variable : String, identity : String) : Nil
      identities = @probe.call("security", ["find-identity", "-v", "-p", "codesigning"]) || ""
      found = identities.includes?(identity)
      add("missing_signing_identity", "Signing identity", found, found ? identity : "#{variable}=#{identity} is not in the keychain",
        "Import the certificate and its private key into the login keychain (security find-identity -v -p codesigning lists them)")
    end

    private def entitlements(variable : String) : Nil
      file = @env[variable]?.presence || return
      add("missing_entitlements", "Entitlements", File.file?(file), file, "Point #{variable} at an entitlements .plist")
    end

    private def tool?(command : String, arguments : Array(String), accept_failure = false) : Bool
      return true if @probe.call(command, arguments)
      accept_failure && !Process.find_executable(command).nil?
    end

    private def add(code : String, name : String, ok : Bool, message : String, hint : String?, severity = "error") : Nil
      @checks << Check.new(code, name, ok, severity, message, ok ? nil : hint)
    end
  end
end
