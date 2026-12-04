require "digest/sha256"
require "./android"
require "./bundle"

module Garnet::CLI
  # Builds an `android` target into a signed APK, with no Gradle:
  #
  # 1. builds Boehm GC for the NDK with CMake (fetching bdwgc when
  #    `GARNET_GC_SOURCE` is unset);
  # 2. cross-compiles the game to an object with `crystal build --cross-compile`;
  # 3. links it, the engine's NativeActivity host and the NDK's
  #    android_native_app_glue into `libmain.so`;
  # 4. stages the game files into `assets/` with an index the host extracts
  #    to internal storage on first launch;
  # 5. links the manifest with `aapt2`, adds `lib/arm64-v8a/libmain.so`, runs
  #    `zipalign` and signs with `apksigner`.
  #
  # Shard natives are not cross-built; list Android archives in the target's `link`.
  class AndroidBuild
    getter builder : Builder

    def initialize(@builder : Builder)
    end

    private def project : Project
      builder.project
    end

    private def target : ProjectTarget
      builder.target
    end

    # Builds the APK and returns its path: *output*, or
    # `.garnet/build/<target>-<profile>/<executable>.apk`.
    def build(release : Bool, output : String?) : String
      sdk = Android.sdk || raise Error.new("Set ANDROID_HOME to the Android SDK; run `garnet doctor android`")
      ndk = Android.ndk || raise Error.new("Set ANDROID_NDK_HOME to the Android NDK; run `garnet doctor android`")
      tools = Android.build_tools(sdk) || raise Error.new("No build-tools in #{sdk}; run `sdkmanager \"build-tools;35.0.0\"`")
      jar = Android.platform_jar(sdk, target.target_sdk) ||
            raise Error.new("No platform in #{sdk}; run `sdkmanager \"platforms;android-#{target.target_sdk}\"`")
      work = File.join(builder.project_state, "build", "#{target.name}-#{builder.variant(release)}")
      Dir.mkdir_p(work)
      apk = File.expand_path(output || File.join(work, "#{project.executable}.apk"))
      builder.context.output.puts "garnet: building #{project.name} for Android (#{target.name}, #{builder.variant(release)})"
      object = compile(work, release)
      generator = Android.cmake_generator(Host::WINDOWS ? Android.ninja(sdk) : nil)
      library = link(work, ndk, gc(ndk, generator), object, libraries(ndk, object, generator))
      package(work, tools, jar, library, apk, release)
      apk
    end

    # Builds Boehm GC for the NDK and returns `libgc.a`.
    private def gc(ndk : String, generator : Array(String)) : String
      source = File.expand_path(ENV["GARNET_GC_SOURCE"]?.presence || fetch_gc)
      # One build per source tree, so switching GARNET_GC_SOURCE reconfigures.
      build = File.join(builder.context.state_dir, "android", "gc-#{Android::ABI}-#{target.min_sdk}-#{Digest::SHA256.hexdigest(source)[0, 8]}")
      unless File.file?(File.join(build, "CMakeCache.txt"))
        builder.run!("cmake", Android.gc_arguments(source, build, ndk, target.min_sdk, generator))
      end
      builder.run!("cmake", ["--build", build, "--target", "gc", "--parallel", ::System.cpu_count.to_s])
      File.join(build, "libgc.a")
    end

    private def fetch_gc : String
      fetch("bdwgc", Android::GC_REPOSITORY, Android::GC_VERSION, "CMakeLists.txt")
    end

    # Clones release *version* of *repository* into the workspace state
    # once, and returns its directory; *marker* is a file the checkout has.
    private def fetch(name : String, repository : String, version : String, marker : String) : String
      dir = File.join(builder.context.state_dir, "android", version.starts_with?(name) ? version : "#{name}-#{version}")
      return dir if File.file?(File.join(dir, marker))
      FileUtils.rm_rf(dir)
      Dir.mkdir_p(File.dirname(dir))
      builder.run!("git", ["clone", "--quiet", "--depth", "1", "--branch", version, repository, dir])
      dir
    end

    # Builds the static libraries the object needs besides Boehm (see
    # `Android.libraries`) and returns their archives, in link order.
    private def libraries(ndk : String, object : String, generator : Array(String)) : Array(String)
      io = IO::Memory.new
      status = Process.run(Android.nm(ndk), ["-u", "-j", object], output: io, error: Process::Redirect::Inherit)
      raise Error.new("llvm-nm failed on #{object}") unless status.success?
      needs = Android.libraries(io.to_s.lines.map(&.strip))
      archives = [] of String
      archives << pcre2(ndk, generator) if needs.includes?("pcre2")
      archives.concat(openssl(ndk, needs.includes?("ssl"))) if needs.includes?("crypto")
      archives
    end

    # Builds PCRE2 for the NDK and returns `libpcre2-8.a`.
    private def pcre2(ndk : String, generator : Array(String)) : String
      source = fetch("pcre2", Android::PCRE2_REPOSITORY, Android::PCRE2_VERSION, "CMakeLists.txt")
      build = File.join(builder.context.state_dir, "android", "#{Android::PCRE2_VERSION}-#{Android::ABI}-#{target.min_sdk}")
      unless File.file?(File.join(build, "CMakeCache.txt"))
        builder.run!("cmake", Android.pcre2_arguments(source, build, ndk, target.min_sdk, generator))
      end
      builder.run!("cmake", ["--build", build, "--target", "pcre2-8-static", "--parallel", ::System.cpu_count.to_s])
      File.join(build, "libpcre2-8.a")
    end

    # Builds OpenSSL for the NDK once and returns `libssl.a` (when *ssl*)
    # and `libcrypto.a`.
    private def openssl(ndk : String, ssl : Bool) : Array(String)
      source = fetch("openssl", Android::OPENSSL_REPOSITORY, Android::OPENSSL_VERSION, "Configure")
      build = File.join(builder.context.state_dir, "android", "#{Android::OPENSSL_VERSION}-#{Android::ABI}-#{target.min_sdk}")
      crypto, ssl_library = File.join(build, "libcrypto.a"), File.join(build, "libssl.a")
      unless File.file?(crypto) && File.file?(ssl_library)
        Dir.mkdir_p(build)
        builder.context.output.puts "garnet: building OpenSSL for Android (once per workspace)"
        Host::WINDOWS ? openssl_msys2(source, build, ndk) : openssl_posix(source, build, ndk)
      end
      ssl ? [ssl_library, crypto] : [crypto]
    end

    private def openssl_posix(source : String, build : String, ndk : String) : Nil
      environment = Android.openssl_environment(ndk)
      status = Process.run("perl", Android.openssl_arguments(source, target.min_sdk), env: environment, chdir: build,
        output: builder.context.output, error: builder.context.output)
      raise Error.new("OpenSSL Configure failed") unless status.success?
      status = Process.run("make", ["-j#{::System.cpu_count}", "build_libs"], env: environment, chdir: build,
        output: builder.context.output, error: builder.context.output)
      raise Error.new("Building OpenSSL failed") unless status.success?
    end

    # OpenSSL's Android build needs a POSIX shell, perl and make, so on
    # Windows hosts it runs in MSYS2's bash (see `Android.openssl_msys2_script`).
    private def openssl_msys2(source : String, build : String, ndk : String) : Nil
      msys2 = Android.msys2 || raise Error.new("Building OpenSSL for Android on Windows needs MSYS2 with perl and make " \
                                               "(https://www.msys2.org, then `pacman -S make perl`); set GARNET_MSYS2 if it is not in C:\\msys64")
      shims = File.join(build, "garnet-shims")
      Dir.mkdir_p(shims)
      name, script = Android.openssl_compiler_shim(target.min_sdk)
      File.write(File.join(shims, name), script)
      command = Android.openssl_msys2_script(source, shims, target.min_sdk, ::System.cpu_count.to_i)
      status = Process.run(File.join(msys2, "usr", "bin", "bash.exe"), ["-c", command], env: Android.openssl_msys2_environment(msys2, ndk),
        chdir: build, output: builder.context.output, error: builder.context.output)
      raise Error.new("Building OpenSSL failed") unless status.success?
    end

    # Cross-compiles the game and returns the object file.
    private def compile(work : String, release : Bool) : String
      environment = builder.context.environment(builder.graph, File.join(builder.project_state, "cache", target.name))
      object = File.join(work, project.executable)
      arguments = Android.crystal_arguments(builder.entry, object, target, release, builder.build_flags)
      if Host::WINDOWS
        environment["PATH"] = Android.compile_path(pkg_config_shim, Android.msys2, ENV["PATH"]?)
        arguments.concat(Android::WINDOWS_COMPILE_FLAGS)
      end
      builder.run!("crystal", arguments, environment)
      "#{object}.o"
    end

    # Builds the `pkg-config.exe` stand-in (see `Android.pkg_config_source`)
    # once per source, and returns its directory.
    private def pkg_config_shim : String
      source = Android.pkg_config_source
      dir = File.join(builder.context.state_dir, "android", "pkg-config-#{Digest::SHA256.hexdigest(source)[0, 8]}")
      executable = File.join(dir, "pkg-config.exe")
      return dir if File.file?(executable)
      Dir.mkdir_p(dir)
      File.write(File.join(dir, "pkg-config.cr"), source)
      builder.run!("crystal", ["build", File.join(dir, "pkg-config.cr"), "-o", executable])
      dir
    end

    # Links `libmain.so` and returns it.
    private def link(work : String, ndk : String, gc_library : String, object : String, archives : Array(String)) : String
      library = File.join(work, "lib", Android::ABI, "libmain.so")
      Dir.mkdir_p(File.dirname(library))
      extra = target.link.map { |item| item.starts_with?('-') ? item : project.path(item) } + archives
      builder.run!(Android.clang(ndk), Android.link_arguments(object, host, ndk, gc_library, library, target, extra))
      library
    end

    # The NativeActivity host: the target's `host`, else the engine's.
    private def host : String
      if custom = target.host
        return project.path(custom)
      end
      engine = builder.graph.shards.find(&.name.==("garnet-engine")) ||
               raise Error.new("Android targets need garnet-engine, or a \"host\" source with android_main")
      File.join(engine.dir, "native", "android", "host.c")
    end

    # Packages, aligns and signs the APK.
    private def package(work : String, tools : String, jar : String, library : String, apk : String, release : Bool) : Nil
      assets = stage_assets(work)
      manifest = target.manifest.try { |path| project.path(path) } || File.join(work, "AndroidManifest.xml")
      File.write(manifest, Android.manifest(project, target, debuggable: builder.profiling?)) unless target.manifest
      if target.manifest
        text = File.read(manifest)
        Android.permission_names(project).reject { |name| text.includes?(name) }.each do |name|
          builder.context.output.puts "garnet: warning: #{target.manifest} doesn't declare #{name}, which #{Project::FILENAME} permissions asks for"
        end
      end
      base = File.join(work, "base.apk")
      builder.run!(*tool(tools, "aapt2", Android.aapt2_arguments(manifest, jar, assets, base)))
      unaligned = File.join(work, "unaligned.apk")
      Android.add_library(base, library, unaligned)
      aligned = File.join(work, "aligned.apk")
      builder.run!(*tool(tools, "zipalign", ["-f", "-p", "4", unaligned, aligned]))
      Dir.mkdir_p(File.dirname(apk))
      builder.run!(*tool(tools, "apksigner", Android.apksigner_arguments(keystore(release), aligned, apk)))
      builder.context.output.puts "garnet: wrote #{apk}"
    end

    # The command and arguments that run build tool *name* with *arguments*.
    private def tool(tools : String, name : String, arguments : Array(String)) : {String, Array(String)}
      command, leading = Android.build_tool_command(tools, name)
      {command, leading + arguments}
    end

    # Copies the game's files into `assets/` with the index the host reads.
    private def stage_assets(work : String) : String
      assets = File.join(work, "assets")
      FileUtils.rm_rf(assets)
      Dir.mkdir_p(assets)
      Bundler.new(builder).stage_content(assets)
      source = project.path(Project::FILENAME)
      if File.file?(source)
        File.write(File.join(assets, Project::FILENAME), Android.runtime_project(File.read(source), target.name))
      end
      files = Android.files(assets)
      digest = Digest::SHA256.new
      files.sort.each do |file|
        digest << file << "\0"
        digest << File.read(File.join(assets, file))
      end
      File.write(File.join(assets, Android::ASSET_INDEX), Android.asset_index(files, digest.hexfinal[0, 16]))
      assets
    end

    # The release keystore from the environment, else the project's debug
    # keystore, created on first use.
    private def keystore(release : Bool) : Android::Keystore
      if store = Android.release_keystore
        return store
      end
      builder.context.output.puts "garnet: signing the release APK with the debug key (set GARNET_ANDROID_KEYSTORE)" if release
      path = File.join(builder.project_state, "android", "debug.keystore")
      unless File.file?(path)
        Dir.mkdir_p(File.dirname(path))
        builder.run!(Android.jdk_tool("keytool"), Android.keytool_arguments(path))
      end
      Android.debug_keystore(path)
    end
  end
end
