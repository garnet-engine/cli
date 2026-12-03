require "compress/zip"
require "json"
require "digest/crc32"
require "./project"

module Garnet::CLI
  # Android toolchain discovery and APK packaging for `garnet build` on
  # `android` targets. Pure helpers live here so specs can test them; the
  # build itself is `AndroidBuild`.
  module Android
    # The only ABI Garnet builds: 64-bit ARM (`arm64-v8a`), which every
    # current device and the arm64 emulator images run.
    ABI = "arm64-v8a"
    # The Boehm GC release `garnet build` fetches when `GARNET_GC_SOURCE` is unset.
    GC_REPOSITORY = "https://github.com/ivmai/bdwgc.git"
    GC_VERSION    = "v8.2.12"
    # PCRE2, for the standard library's `Regex`.
    PCRE2_REPOSITORY = "https://github.com/PCRE2Project/pcre2.git"
    PCRE2_VERSION    = "pcre2-10.44"
    # OpenSSL, for the standard library's `Digest` and `OpenSSL` (Android's
    # own BoringSSL is private to the platform).
    OPENSSL_REPOSITORY = "https://github.com/openssl/openssl.git"
    OPENSSL_VERSION    = "openssl-3.0.15"
    # The debug keystore's fixed passwords and alias, as Android's tools use.
    DEBUG_PASSWORD = "android"
    DEBUG_ALIAS    = "androiddebugkey"
    # The file `engine/native/android/host.c` reads to find the packaged game files.
    ASSET_INDEX = "garnet-assets.txt"

    # The Android SDK: `ANDROID_HOME`, else `ANDROID_SDK_ROOT`.
    def self.sdk(env = ENV) : String?
      {"ANDROID_HOME", "ANDROID_SDK_ROOT"}.each do |key|
        value = env[key]?
        return value if value && !value.empty? && Dir.exists?(value)
      end
      nil
    end

    # The NDK: `ANDROID_NDK_HOME`, `ANDROID_NDK_ROOT`, `ANDROID_NDK_LATEST_HOME`
    # (GitHub's runners), else the newest under `<sdk>/ndk`.
    def self.ndk(env = ENV) : String?
      {"ANDROID_NDK_HOME", "ANDROID_NDK_ROOT", "ANDROID_NDK_LATEST_HOME"}.each do |key|
        value = env[key]?
        return value if value && !value.empty? && Dir.exists?(value)
      end
      sdk(env).try { |root| newest(File.join(root, "ndk")) }
    end

    # The newest versioned directory in *dir* (such as `build-tools/35.0.0`).
    def self.newest(dir : String) : String?
      return unless Dir.exists?(dir)
      versions = Dir.children(dir).select { |name| name[0]?.try(&.ascii_number?) && Dir.exists?(File.join(dir, name)) }
      versions.max_by? { |name| name.split(/[.\-]/).map { |part| part.to_i? || 0 } }.try { |name| File.join(dir, name) }
    end

    # The newest installed build tools (aapt2, zipalign, apksigner).
    def self.build_tools(sdk : String) : String?
      newest(File.join(sdk, "build-tools"))
    end

    # The `android.jar` to link resources against: the one for *api* when
    # installed, else the newest platform.
    def self.platform_jar(sdk : String, api : Int32) : String?
      exact = File.join(sdk, "platforms", "android-#{api}", "android.jar")
      return exact if File.file?(exact)
      dir = File.join(sdk, "platforms")
      return unless Dir.exists?(dir)
      levels = Dir.children(dir).compact_map { |name| name.lchop?("android-").try(&.to_i?) }
      levels.sort.reverse_each do |level|
        jar = File.join(dir, "android-#{level}", "android.jar")
        return jar if File.file?(jar)
      end
      nil
    end

    # The NDK's prebuilt LLVM directory for this host.
    def self.llvm(ndk : String) : String
      host = {% if flag?(:darwin) %}"darwin-x86_64"{% elsif flag?(:win32) %}"windows-x86_64"{% else %}"linux-x86_64"{% end %}
      File.join(ndk, "toolchains", "llvm", "prebuilt", host)
    end

    # The NDK's clang for *api*.
    def self.clang(ndk : String) : String
      File.join(llvm(ndk), "bin", "clang")
    end

    # The LLVM target triple for *api*, shared by Crystal and clang.
    def self.triple(api : Int32) : String
      "aarch64-linux-android#{api}"
    end

    # `crystal build` arguments that cross-compile *entry* to `<object>.o`.
    def self.crystal_arguments(entry : String, object : String, target : ProjectTarget, release : Bool) : Array(String)
      arguments = ["build", entry, "--cross-compile", "--target", triple(target.min_sdk), target.backend_flag, "-o", object]
      arguments << "--release" if release
      arguments.concat(target.flags)
    end

    # CMake arguments that configure Boehm GC from *source* into *build* as a
    # static, position-independent library for the NDK.
    def self.gc_arguments(source : String, build : String, ndk : String, api : Int32) : Array(String)
      ["-S", source, "-B", build, "-DCMAKE_TOOLCHAIN_FILE=#{File.join(ndk, "build", "cmake", "android.toolchain.cmake")}",
       "-DANDROID_ABI=#{ABI}", "-DANDROID_PLATFORM=android-#{api}", "-DCMAKE_BUILD_TYPE=Release",
       "-DCMAKE_POSITION_INDEPENDENT_CODE=ON", "-DBUILD_SHARED_LIBS=OFF", "-Denable_large_config=ON",
       "-Dbuild_cord=OFF", "-Dbuild_tests=OFF", "-Denable_docs=OFF"]
    end

    # Static libraries the Crystal object needs beyond Boehm, from its
    # undefined symbols (`llvm-nm -u`): `pcre2` for `Regex` and `crypto` and
    # `ssl` for OpenSSL. zlib, libm and libdl come with the NDK.
    def self.libraries(undefined : Enumerable(String)) : Array(String)
      needs = [] of String
      needs << "pcre2" if undefined.any?(&.starts_with?("pcre2_"))
      needs << "ssl" if undefined.any?(&.starts_with?("SSL_"))
      needs << "crypto" if needs.includes?("ssl") || undefined.any? { |name| name.starts_with?("EVP_") || name.starts_with?("ERR_") || name.starts_with?("OPENSSL_") }
      needs
    end

    # CMake arguments that configure PCRE2 (8-bit, with JIT) from *source*
    # into *build* as a static library for the NDK.
    def self.pcre2_arguments(source : String, build : String, ndk : String, api : Int32) : Array(String)
      ["-S", source, "-B", build, "-DCMAKE_TOOLCHAIN_FILE=#{File.join(ndk, "build", "cmake", "android.toolchain.cmake")}",
       "-DANDROID_ABI=#{ABI}", "-DANDROID_PLATFORM=android-#{api}", "-DCMAKE_BUILD_TYPE=Release",
       "-DCMAKE_POSITION_INDEPENDENT_CODE=ON", "-DBUILD_SHARED_LIBS=OFF", "-DPCRE2_BUILD_PCRE2_8=ON",
       "-DPCRE2_SUPPORT_JIT=ON", "-DPCRE2_BUILD_PCRE2GREP=OFF", "-DPCRE2_BUILD_TESTS=OFF", "-DPCRE2_SUPPORT_UNICODE=ON"]
    end

    # OpenSSL `Configure` arguments for static arm64 Android libraries.
    def self.openssl_arguments(source : String, api : Int32) : Array(String)
      [File.join(source, "Configure"), "android-arm64", "-D__ANDROID_API__=#{api}", "no-shared", "no-tests",
       "no-ui-console", "no-engine"]
    end

    # The environment OpenSSL's Android configuration expects: the NDK and
    # its clang first on `PATH`.
    def self.openssl_environment(ndk : String, path : String? = ENV["PATH"]?) : Hash(String, String)
      bin = File.join(llvm(ndk), "bin")
      {"ANDROID_NDK_ROOT" => ndk, "PATH" => path ? "#{bin}#{Host::PATH_SEPARATOR}#{path}" : bin}
    end

    # clang arguments that link `libmain.so`: the Crystal object, the
    # NativeActivity host and glue, Boehm, and the target's extra inputs
    # (*link*, already resolved) and linker flags.
    def self.link_arguments(object : String, host : String, ndk : String, gc_library : String, output : String,
                            target : ProjectTarget, link : Array(String)) : Array(String)
      glue = File.join(ndk, "sources", "android", "native_app_glue")
      arguments = ["--target=#{triple(target.min_sdk)}", "-shared", "-fPIC", "-O2", "-I", glue,
                   "-Wl,-soname,libmain.so", "-Wl,--no-undefined", "-u", "ANativeActivity_onCreate",
                   object, host, File.join(glue, "android_native_app_glue.c"), gc_library]
      arguments.concat(link)
      arguments.concat(target.link_flags)
      arguments.concat(["-lEGL", "-lGLESv3", "-landroid", "-llog", "-lz", "-lm", "-ldl", "-o", output])
    end

    # The generated AndroidManifest.xml: a code-less NativeActivity that
    # loads `libmain.so`, keeps itself across configuration changes (the
    # Crystal runtime lives once per process) and fills the screen.
    def self.manifest(project : Project, target : ProjectTarget) : String
      label = escape(target.title || project.name)
      <<-XML
        <?xml version="1.0" encoding="utf-8"?>
        <manifest xmlns:android="http://schemas.android.com/apk/res/android"
            package="#{escape(package(project.app_id))}"
            android:versionCode="#{version_code(project.build)}"
            android:versionName="#{escape(project.version)}">
          <uses-sdk android:minSdkVersion="#{target.min_sdk}" android:targetSdkVersion="#{target.target_sdk}" />
          <uses-feature android:glEsVersion="0x00030000" android:required="true" />
          <application android:label="#{label}" android:hasCode="false" android:extractNativeLibs="true"
              android:theme="@android:style/Theme.NoTitleBar.Fullscreen">
            <activity android:name="android.app.NativeActivity"
                android:label="#{label}"
                android:exported="true"
                android:launchMode="singleTask"
                android:screenOrientation="#{target.orientation}"
                android:configChanges="orientation|screenSize|screenLayout|smallestScreenSize|keyboard|keyboardHidden|navigation|uiMode|density">
              <meta-data android:name="android.app.lib_name" android:value="main" />
              <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
              </intent-filter>
            </activity>
          </application>
        </manifest>

        XML
    end

    # A Java package name from a reverse-DNS app id: dashes become
    # underscores and segments starting with a digit get a leading underscore.
    def self.package(app_id : String) : String
      app_id.split('.').map do |segment|
        name = segment.gsub('-', '_')
        name[0]?.try(&.ascii_number?) ? "_#{name}" : name
      end.join('.')
    end

    # `versionCode` from a dotted build number: the first component, which
    # must grow with every release on a store.
    def self.version_code(build : String) : Int32
      (build.split('.').first.to_i? || 1).clamp(1, 2_100_000_000)
    end

    # The `aapt2 link` arguments that compile *manifest* and package
    # *assets* into *output*.
    def self.aapt2_arguments(manifest : String, platform_jar : String, assets : String, output : String) : Array(String)
      ["link", "--manifest", manifest, "-I", platform_jar, "-A", assets, "-o", output]
    end

    # The `apksigner sign` arguments for *keystore*.
    def self.apksigner_arguments(keystore : Keystore, input : String, output : String) : Array(String)
      ["sign", "--ks", keystore.path, "--ks-key-alias", keystore.key_alias, "--ks-pass", "pass:#{keystore.password}",
       "--key-pass", "pass:#{keystore.key_password}", "--v4-signing-enabled", "false", "--out", output, input]
    end

    # The `keytool` arguments that create the debug keystore at *path*.
    def self.keytool_arguments(path : String) : Array(String)
      ["-genkeypair", "-keystore", path, "-storepass", DEBUG_PASSWORD, "-keypass", DEBUG_PASSWORD, "-alias", DEBUG_ALIAS,
       "-keyalg", "RSA", "-keysize", "2048", "-validity", "10000", "-dname", "CN=Android Debug,O=Android,C=US", "-noprompt"]
    end

    # A signing key: a keystore file, its password, and the key's alias and password.
    record Keystore, path : String, password : String, key_alias : String, key_password : String

    # The release keystore from `GARNET_ANDROID_KEYSTORE`,
    # `GARNET_ANDROID_KEYSTORE_PASSWORD`, `GARNET_ANDROID_KEY_ALIAS` and
    # `GARNET_ANDROID_KEY_PASSWORD` (the store password by default), or
    # `nil` when no keystore is set.
    def self.release_keystore(env = ENV) : Keystore?
      path = env["GARNET_ANDROID_KEYSTORE"]?.presence || return
      password = env["GARNET_ANDROID_KEYSTORE_PASSWORD"]?.presence ||
                 raise Error.new("GARNET_ANDROID_KEYSTORE is set; also set GARNET_ANDROID_KEYSTORE_PASSWORD")
      key_alias = env["GARNET_ANDROID_KEY_ALIAS"]?.presence ||
                  raise Error.new("GARNET_ANDROID_KEYSTORE is set; also set GARNET_ANDROID_KEY_ALIAS")
      Keystore.new(path, password, key_alias, env["GARNET_ANDROID_KEY_PASSWORD"]?.presence || password)
    end

    # The debug keystore at *path*.
    def self.debug_keystore(path : String) : Keystore
      Keystore.new(path, DEBUG_PASSWORD, DEBUG_ALIAS, DEBUG_PASSWORD)
    end

    # Project keys that only matter at build or edit time, left out of the
    # project file packaged into the APK.
    BUILD_ONLY_KEYS = {"$schema", "entry", "handlers", "editor", "garnet", "specs", "icon", "dependencies"}
    # Target keys kept in the packaged project file.
    RUNTIME_TARGET_KEYS = {"platform", "backend"}

    # The garnet.project.json packaged into the APK, from the project's
    # *source*: build-only keys go, only *target* remains (as the default,
    # with its platform and backend), and asset roots become the directory
    # names they are staged under, so the scene loader can open and check
    # it on device. Resources point at where they are staged.
    def self.runtime_project(source : String, target : String) : String
      document = JSON.parse(source).as_h.dup
      BUILD_ONLY_KEYS.each { |key| document.delete(key) }
      fields = document["targets"]?.try(&.as_h?).try(&.[target]?).try(&.as_h?) || {} of String => JSON::Any
      kept = fields.select { |key, _| RUNTIME_TARGET_KEYS.includes?(key) }
      document["targets"] = JSON::Any.new({target => JSON::Any.new(kept)})
      document["default_target"] = JSON::Any.new(target)
      if assets = document["assets"]?.try(&.as_h?)
        assets = assets.dup
        if roots = assets["roots"]?.try(&.as_a?)
          assets["roots"] = JSON::Any.new(roots.map { |root| JSON::Any.new(File.basename(root.as_s)) })
        end
        assets.delete("manifest")
        document["assets"] = JSON::Any.new(assets)
      end
      if resources = document["resources"]?.try(&.as_a?)
        document["resources"] = JSON::Any.new(resources.map do |item|
          staged = item["to"]?.try(&.as_s?) || File.basename(item["from"].as_s)
          JSON::Any.new({"from" => JSON::Any.new(staged), "to" => JSON::Any.new(staged)})
        end)
      end
      document.to_pretty_json + "\n"
    end

    # The asset index the host reads: a build id line, then each packaged
    # file's path relative to `assets/`, sorted. A new build id makes the
    # device extract the files again.
    def self.asset_index(files : Enumerable(String), build_id : String) : String
      String.build do |io|
        io << "# garnet " << build_id << '\n'
        files.to_a.sort.each { |file| io << file << '\n' }
      end
    end

    # Every regular file under *dir*, relative to it, with `/` separators.
    def self.files(dir : String, prefix : String = "") : Array(String)
      found = [] of String
      return found unless Dir.exists?(dir)
      Dir.each_child(dir) do |name|
        path = File.join(dir, name)
        relative = prefix.empty? ? name : "#{prefix}/#{name}"
        if Dir.exists?(path)
          found.concat(files(path, relative))
        elsif File.file?(path)
          found << relative
        end
      end
      found
    end

    # Copies the APK at *input* to *output*, adding *library* as
    # `lib/<ABI>/libmain.so`. Entries keep their compression (`aapt2` stores
    # `resources.arsc` uncompressed, as Android 11+ requires); the library
    # is compressed, since the manifest has the installer extract it.
    def self.add_library(input : String, library : String, output : String) : Nil
      File.open(output, "w") do |file|
        Compress::Zip::Writer.open(file) do |zip|
          Compress::Zip::File.open(input) do |apk|
            apk.entries.each do |entry|
              next if entry.dir? || entry.filename == "lib/#{ABI}/libmain.so"
              data = entry.open(&.getb_to_end)
              add(zip, entry.filename, data, entry.compression_method)
            end
          end
          add(zip, "lib/#{ABI}/libmain.so", File.read(library).to_slice, Compress::Zip::CompressionMethod::DEFLATED)
        end
      end
    end

    private def self.add(zip : Compress::Zip::Writer, name : String, data : Bytes, method : Compress::Zip::CompressionMethod) : Nil
      entry = Compress::Zip::Writer::Entry.new(name)
      if method.stored?
        entry.compression_method = Compress::Zip::CompressionMethod::STORED
        entry.crc32 = Digest::CRC32.checksum(data)
        entry.compressed_size = data.size.to_u32
        entry.uncompressed_size = data.size.to_u32
      end
      zip.add(entry, IO::Memory.new(data, writeable: false))
    end

    private def self.escape(text : String) : String
      text.gsub({'&' => "&amp;", '<' => "&lt;", '>' => "&gt;", '"' => "&quot;", '\'' => "&apos;"})
    end
  end
end
