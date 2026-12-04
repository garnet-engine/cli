require "./spec_helper"

private PROJECT = <<-JSON
  {
    "$schema": "https://garnet-engine.org/schema/project.json",
    "schema": 1,
    "name": "Star & Pilot",
    "app_id": "org.example.9-lives",
    "version": "1.2.3",
    "build": "42.1",
    "entry": "src/main.cr",
    "handlers": ["src/handlers.cr"],
    "dependencies": ["garnet-engine"],
    "assets": {"roots": ["content/assets"], "manifest": "assets.source.json"},
    "resources": [{"from": "README.md"}, {"from": "fonts/a.ttf", "to": "Fonts/a.ttf"}],
    "scenes": {"paths": ["assets/intro.json"], "start": "assets/intro.json"},
    "editor": {"plugins": ["editor/tool.cr"]},
    "specs": ["spec"],
    "targets": {
      "desktop": {"backend": "gl"},
      "phone": {"platform": "android", "entry": "android.cr", "flags": ["-Dstar"], "link": ["libs/libfoo.a", "-lfoo"],
                "link_flags": ["-Wl,--gc-sections"], "deployment_target": "30", "orientation": "landscape"}
    },
    "default_target": "desktop"
  }
  JSON

private def project : Garnet::CLI::Project
  Garnet::CLI::Project.parse(PROJECT, "/game", check_files: false)
end

private def target : Garnet::CLI::ProjectTarget
  project.target("phone")
end

describe Garnet::CLI::Android do
  it "finds the SDK and NDK from the environment" do
    with_tree({"sdk/ndk/26.1.10909125/source.properties" => "", "sdk/ndk/27.2.12479018/source.properties" => "", "ndk/x" => ""}) do |root|
      sdk = File.join(root, "sdk")
      Garnet::CLI::Android.sdk({"ANDROID_SDK_ROOT" => sdk}).should eq sdk
      Garnet::CLI::Android.sdk({"ANDROID_HOME" => File.join(root, "missing"), "ANDROID_SDK_ROOT" => sdk}).should eq sdk
      Garnet::CLI::Android.sdk({} of String => String).should be_nil
      Garnet::CLI::Android.ndk({"ANDROID_HOME" => sdk}).should eq File.join(sdk, "ndk", "27.2.12479018")
      Garnet::CLI::Android.ndk({"ANDROID_HOME" => sdk, "ANDROID_NDK_LATEST_HOME" => File.join(root, "ndk")}).should eq File.join(root, "ndk")
      Garnet::CLI::Android.ndk({"ANDROID_NDK_HOME" => File.join(root, "ndk")}).should eq File.join(root, "ndk")
    end
  end

  it "picks the newest build tools and the best platform jar" do
    with_tree({"build-tools/34.0.0/aapt2" => "", "build-tools/35.0.0/aapt2" => "", "build-tools/9.0.0/aapt2" => "",
               "platforms/android-33/android.jar" => "", "platforms/android-34/android.jar" => "", "platforms/android-36/README" => ""}) do |sdk|
      Garnet::CLI::Android.build_tools(sdk).should eq File.join(sdk, "build-tools", "35.0.0")
      Garnet::CLI::Android.platform_jar(sdk, 33).should eq File.join(sdk, "platforms", "android-33", "android.jar")
      Garnet::CLI::Android.platform_jar(sdk, 35).should eq File.join(sdk, "platforms", "android-34", "android.jar")
    end
    Garnet::CLI::Android.platform_jar("/nonexistent", 35).should be_nil
  end

  it "builds the Crystal cross-compile arguments" do
    Garnet::CLI::Android.crystal_arguments("/game/android.cr", "/w/Star", target, release: true).should eq [
      "build", "/game/android.cr", "--cross-compile", "--target", "aarch64-linux-android30", "-Dgarnet_backend_gl",
      "-o", "/w/Star", "--release", "-Dstar",
    ]
    Garnet::CLI::Android.crystal_arguments("/game/android.cr", "/w/Star", target, release: false).should_not contain "--release"
    Garnet::CLI::Android.crystal_arguments("/game/android.cr", "/w/Star", target, true, ["-Dstar", "-Dgarnet_profile"]).last(2).should eq [
      "-Dstar", "-Dgarnet_profile",
    ]
  end

  it "configures Boehm and PCRE2 for the NDK" do
    gc = Garnet::CLI::Android.gc_arguments("/src/bdwgc", "/b/gc", "/ndk", 30)
    gc.first(4).should eq ["-S", "/src/bdwgc", "-B", "/b/gc"]
    gc.should contain "-DCMAKE_TOOLCHAIN_FILE=#{File.join("/ndk", "build", "cmake", "android.toolchain.cmake")}"
    gc.should contain "-DANDROID_ABI=arm64-v8a"
    gc.should contain "-DANDROID_PLATFORM=android-30"
    gc.should contain "-DCMAKE_POSITION_INDEPENDENT_CODE=ON"
    pcre2 = Garnet::CLI::Android.pcre2_arguments("/src/pcre2", "/b/pcre2", "/ndk", 30)
    pcre2.should contain "-DPCRE2_SUPPORT_JIT=ON"
    pcre2.should contain "-DANDROID_PLATFORM=android-30"
    Garnet::CLI::Android.openssl_arguments("/src/openssl", 30).first(3).should eq [File.join("/src/openssl", "Configure"), "android-arm64", "-D__ANDROID_API__=30"]
    environment = Garnet::CLI::Android.openssl_environment("/ndk", "/usr/bin")
    environment["ANDROID_NDK_ROOT"].should eq "/ndk"
    environment["PATH"].should eq "#{File.join(Garnet::CLI::Android.llvm("/ndk"), "bin")}#{Garnet::CLI::Host::PATH_SEPARATOR}/usr/bin"
  end

  it "links libmain.so from the object, host, glue, Boehm and the target's inputs" do
    arguments = Garnet::CLI::Android.link_arguments("/w/Star.o", "/engine/native/android/host.c", "/ndk", "/b/gc/libgc.a",
      "/w/lib/arm64-v8a/libmain.so", target, ["/game/libs/libfoo.a", "-lfoo"])
    arguments.first(2).should eq ["--target=aarch64-linux-android30", "-shared"]
    arguments.should contain "-Wl,-soname,libmain.so"
    glue = File.join("/ndk", "sources", "android", "native_app_glue")
    objects = ["/w/Star.o", "/engine/native/android/host.c", File.join(glue, "android_native_app_glue.c"), "/b/gc/libgc.a",
               "/game/libs/libfoo.a", "-lfoo", "-Wl,--gc-sections"]
    start = arguments.index("/w/Star.o").should_not be_nil
    arguments[start, objects.size].should eq objects
    arguments.last(9).should eq ["-lEGL", "-lGLESv3", "-landroid", "-llog", "-lz", "-lm", "-ldl", "-o", "/w/lib/arm64-v8a/libmain.so"]
    arguments.each_cons(2).any? { |pair| pair == ["-u", "ANativeActivity_onCreate"] }.should be_true
  end

  it "names the NDK and build tools as each host ships them" do
    bin = File.join(Garnet::CLI::Android.llvm("/ndk"), "bin")
    Garnet::CLI::Android.clang("/ndk", windows: false).should eq File.join(bin, "clang")
    Garnet::CLI::Android.clang("/ndk", windows: true).should eq File.join(bin, "clang.exe")
    Garnet::CLI::Android.nm("/ndk", windows: false).should eq File.join(bin, "llvm-nm")
    Garnet::CLI::Android.nm("/ndk", windows: true).should eq File.join(bin, "llvm-nm.exe")
    Garnet::CLI::Android.build_tool_files("/bt", windows: false).should eq({
      "aapt2" => File.join("/bt", "aapt2"), "zipalign" => File.join("/bt", "zipalign"), "apksigner" => File.join("/bt", "apksigner"),
    })
    Garnet::CLI::Android.build_tool_files("/bt", windows: true).should eq({
      "aapt2" => File.join("/bt", "aapt2.exe"), "zipalign" => File.join("/bt", "zipalign.exe"), "apksigner" => File.join("/bt", "lib", "apksigner.jar"),
    })
  end

  it "runs apksigner's jar on Java where its launcher is a batch file" do
    env = {} of String => String
    Garnet::CLI::Android.build_tool_command("/bt", "apksigner", env, windows: false).should eq({File.join("/bt", "apksigner"), [] of String})
    Garnet::CLI::Android.build_tool_command("/bt", "aapt2", env, windows: true).should eq({File.join("/bt", "aapt2.exe"), [] of String})
    Garnet::CLI::Android.build_tool_command("/bt", "apksigner", env, windows: true).should eq(
      {"java", ["-Xmx1024M", "-Xss1m", "-jar", File.join("/bt", "lib", "apksigner.jar")]})
    with_tree({"jdk/bin/java" => "", "jdk/bin/keytool.exe" => ""}) do |root|
      home = {"JAVA_HOME" => File.join(root, "jdk")}
      Garnet::CLI::Android.jdk_tool("java", home, windows: false).should eq File.join(root, "jdk", "bin", "java")
      Garnet::CLI::Android.jdk_tool("keytool", home, windows: true).should eq File.join(root, "jdk", "bin", "keytool.exe")
      Garnet::CLI::Android.jdk_tool("keytool", home, windows: false).should eq "keytool"
    end
  end

  it "selects Ninja for NDK CMake builds on Windows hosts" do
    Garnet::CLI::Android.cmake_generator(nil, windows: false).should be_empty
    Garnet::CLI::Android.cmake_generator("C:\\sdk\\ninja.exe", windows: true).should eq ["-G", "Ninja", "-DCMAKE_MAKE_PROGRAM=C:\\sdk\\ninja.exe"]
    expect_raises(Garnet::CLI::Error, /Ninja/) { Garnet::CLI::Android.cmake_generator(nil, windows: true) }
    Garnet::CLI::Android.gc_arguments("/src/bdwgc", "/b/gc", "/ndk", 30, ["-G", "Ninja"]).first(4).should eq ["-G", "Ninja", "-S", "/src/bdwgc"]
    Garnet::CLI::Android.pcre2_arguments("/src/pcre2", "/b/pcre2", "/ndk", 30, ["-G", "Ninja"]).first(2).should eq ["-G", "Ninja"]
  end

  it "finds Ninja in the SDK's cmake packages" do
    name = {{ flag?(:win32) ? "ninja.exe" : "ninja" }}
    with_tree({"sdk/cmake/3.22.1/bin/#{name}" => "", "sdk/cmake/3.31.6/bin/#{name}" => ""}) do |root|
      found = Garnet::CLI::Android.ninja(File.join(root, "sdk"))
      (found == Process.find_executable("ninja") || found == File.join(root, "sdk", "cmake", "3.31.6", "bin", name)).should be_true
    end
  end

  it "answers the standard library's pkg-config queries with the built libraries' versions" do
    Garnet::CLI::Android.pkg_config_versions.should eq({"bdw-gc" => "8.2.12", "libpcre2-8" => "10.44", "libcrypto" => "3.0.15", "libssl" => "3.0.15"})
    with_tree({"pkg-config.cr" => Garnet::CLI::Android.pkg_config_source}) do |root|
      source = File.join(root, "pkg-config.cr")
      answer = ->(arguments : Array(String)) do
        io = IO::Memory.new
        status = Process.run("crystal", ["run", source, "--"] + arguments, output: io, error: Process::Redirect::Inherit)
        status.success?.should be_true
        io.to_s
      end
      answer.call([%("bdw-gc"), "--silence-errors", "--modversion", "||", "printf", %("0.0.0")]).should eq "8.2.12\n"
      answer.call(["--silence-errors", "--variable=includedir", "libssl"]).should eq ""
    end
  end

  it "sets up cross-compiles on Windows hosts" do
    Garnet::CLI::Android::WINDOWS_COMPILE_FLAGS.should eq ["-Duse_pcre2"]
    Garnet::CLI::Android.compile_path("C:\\shim", "C:\\msys64", "C:\\Windows").should eq "C:\\shim;#{File.join("C:\\msys64", "usr", "bin")};C:\\Windows"
    Garnet::CLI::Android.compile_path("C:\\shim", nil, nil).should eq "C:\\shim"
  end

  it "builds OpenSSL in MSYS2's bash on Windows hosts" do
    Garnet::CLI::Android.msys_path("C:\\Android\\ndk\\27.2").should eq "/c/Android/ndk/27.2"
    Garnet::CLI::Android.msys_path("D:/a/b").should eq "/d/a/b"
    Garnet::CLI::Android.msys_path("/already/posix").should eq "/already/posix"
    script = Garnet::CLI::Android.openssl_msys2_script("D:\\state\\openssl", "D:\\build\\shims", 30, 4)
    script.should eq %(export PATH="/d/build/shims:$PATH" && perl '/d/state/openssl/Configure' 'android-arm64' '-D__ANDROID_API__=30' ) +
                     %('no-shared' 'no-tests' 'no-ui-console' 'no-engine' && make -j4 build_libs)
    Garnet::CLI::Android.openssl_compiler_shim(30).should eq(
      {"aarch64-linux-android30-clang", %(#!/bin/sh\nexec clang --target=aarch64-linux-android30 "$@"\n)})
    environment = Garnet::CLI::Android.openssl_msys2_environment("C:\\msys64", "C:\\ndk", "C:\\Windows")
    environment["ANDROID_NDK_ROOT"].should eq "/c/ndk"
    environment["PATH"].should eq "#{File.join("C:\\msys64", "usr", "bin")};#{File.join(Garnet::CLI::Android.llvm("C:\\ndk"), "bin")};C:\\Windows"
    environment["MSYSTEM"].should eq "MSYS"
    with_tree({"msys/usr/bin/bash.exe" => ""}) do |root|
      Garnet::CLI::Android.msys2({"GARNET_MSYS2" => File.join(root, "msys")}).should eq File.join(root, "msys")
      Garnet::CLI::Android.msys2({"GARNET_MSYS2" => root}).should be_nil
    end
  end

  it "chooses static libraries from the object's undefined symbols" do
    Garnet::CLI::Android.libraries(["GC_malloc", "eglSwapBuffers"]).should be_empty
    Garnet::CLI::Android.libraries(["pcre2_compile_8", "EVP_DigestInit_ex"]).should eq ["pcre2", "crypto"]
    Garnet::CLI::Android.libraries(["SSL_new"]).should eq ["ssl", "crypto"]
    Garnet::CLI::Android.libraries(["ERR_get_error"]).should eq ["crypto"]
  end

  it "declares RECORD_AUDIO when the project opts into the microphone" do
    source = %({"schema": 1, "name": "Voice", "app_id": "org.example.voice", "entry": "main.cr", ) +
             %("permissions": {"microphone": "Voice chat"}, "targets": {"phone": {"platform": "android"}}})
    voice = Garnet::CLI::Project.parse(source, "/game", check_files: false)
    Garnet::CLI::Android.permission_names(voice).should eq ["android.permission.RECORD_AUDIO"]
    manifest = Garnet::CLI::Android.manifest(voice, voice.target("phone"))
    manifest.should contain %(\n  <uses-permission android:name="android.permission.RECORD_AUDIO" />\n  <application)
    Garnet::CLI::Android.permission_names(project).should be_empty
  end

  it "generates a code-less NativeActivity manifest" do
    manifest = Garnet::CLI::Android.manifest(project, target)
    manifest.should contain %(package="org.example._9_lives")
    manifest.should contain %(android:versionCode="42")
    manifest.should contain %(android:versionName="1.2.3")
    manifest.should contain %(<uses-sdk android:minSdkVersion="30" android:targetSdkVersion="35" />)
    manifest.should contain %(android:hasCode="false")
    manifest.should contain %(android:label="Star &amp; Pilot")
    manifest.should contain %(<activity android:name="android.app.NativeActivity")
    manifest.should contain %(android:screenOrientation="landscape")
    manifest.should contain %(<meta-data android:name="android.app.lib_name" android:value="main" />)
    manifest.should contain %(android:glEsVersion="0x00030000")
    manifest.should start_with %(<?xml version="1.0" encoding="utf-8"?>\n)
    manifest.should_not contain "uses-permission"
    manifest.should_not contain "debuggable"
    # Profiling builds are debuggable, so `adb run-as` can read their sessions.
    Garnet::CLI::Android.manifest(project, target, debuggable: true).should contain %(android:extractNativeLibs="true" android:debuggable="true")
  end

  it "derives package names and version codes" do
    Garnet::CLI::Android.package("com.my-studio.2d").should eq "com.my_studio._2d"
    Garnet::CLI::Android.version_code("7").should eq 7
    Garnet::CLI::Android.version_code("12.4.1").should eq 12
    Garnet::CLI::Android.version_code("0").should eq 1
  end

  it "builds the aapt2, apksigner and keytool arguments" do
    Garnet::CLI::Android.aapt2_arguments("/w/AndroidManifest.xml", "/sdk/android.jar", "/w/assets", "/w/base.apk").should eq [
      "link", "--manifest", "/w/AndroidManifest.xml", "-I", "/sdk/android.jar", "-A", "/w/assets", "-o", "/w/base.apk",
    ]
    store = Garnet::CLI::Android.debug_keystore("/s/debug.keystore")
    Garnet::CLI::Android.apksigner_arguments(store, "/w/aligned.apk", "/w/Star.apk").should eq [
      "sign", "--ks", "/s/debug.keystore", "--ks-key-alias", "androiddebugkey", "--ks-pass", "pass:android",
      "--key-pass", "pass:android", "--v4-signing-enabled", "false", "--out", "/w/Star.apk", "/w/aligned.apk",
    ]
    keytool = Garnet::CLI::Android.keytool_arguments("/s/debug.keystore")
    keytool.first(3).should eq ["-genkeypair", "-keystore", "/s/debug.keystore"]
    keytool.should contain "androiddebugkey"
  end

  it "reads a release keystore from the environment" do
    Garnet::CLI::Android.release_keystore({} of String => String).should be_nil
    store = Garnet::CLI::Android.release_keystore({"GARNET_ANDROID_KEYSTORE" => "/k/release.jks",
                                                   "GARNET_ANDROID_KEYSTORE_PASSWORD" => "secret", "GARNET_ANDROID_KEY_ALIAS" => "upload"}).should_not be_nil
    {store.path, store.password, store.key_alias, store.key_password}.should eq({"/k/release.jks", "secret", "upload", "secret"})
    expect_raises(Garnet::CLI::Error, /GARNET_ANDROID_KEY_ALIAS/) do
      Garnet::CLI::Android.release_keystore({"GARNET_ANDROID_KEYSTORE" => "/k/release.jks", "GARNET_ANDROID_KEYSTORE_PASSWORD" => "secret"})
    end
  end

  it "indexes staged files for the host to extract" do
    with_tree({"assets/a.png" => "a", "assets/scenes/intro.json" => "{}", "garnet.project.json" => "{}"}) do |root|
      files = Garnet::CLI::Android.files(root)
      files.sort.should eq ["assets/a.png", "assets/scenes/intro.json", "garnet.project.json"]
      Garnet::CLI::Android.asset_index(files, "abc123").should eq "# garnet abc123\nassets/a.png\nassets/scenes/intro.json\ngarnet.project.json\n"
    end
  end

  it "writes a runtime project file without build-only fields" do
    runtime = JSON.parse(Garnet::CLI::Android.runtime_project(PROJECT, "phone"))
    %w[$schema entry handlers editor specs dependencies].each { |key| runtime[key]?.should be_nil }
    runtime["targets"].should eq JSON.parse(%({"phone": {"platform": "android"}}))
    runtime["default_target"].should eq "phone"
    runtime["assets"].should eq JSON.parse(%({"roots": ["assets"]}))
    runtime["resources"].should eq JSON.parse(%([{"from": "README.md", "to": "README.md"}, {"from": "Fonts/a.ttf", "to": "Fonts/a.ttf"}]))
    parsed = Garnet::CLI::Project.parse(runtime.to_json, "/device", check_files: false)
    parsed.target.name.should eq "phone"
    parsed.custom_entry?.should be_nil
  end

  it "adds libmain.so to an APK, keeping the other entries" do
    with_tree({"libmain.so" => "ELF" * 100}) do |root|
      base = File.join(root, "base.apk")
      File.open(base, "w") do |file|
        Compress::Zip::Writer.open(file) do |zip|
          zip.add("AndroidManifest.xml", "<manifest/>")
          zip.add("assets/garnet-assets.txt", "# garnet x\n")
        end
      end
      output = File.join(root, "unaligned.apk")
      Garnet::CLI::Android.add_library(base, File.join(root, "libmain.so"), output)
      Compress::Zip::File.open(output) do |apk|
        apk.entries.map(&.filename).should eq ["AndroidManifest.xml", "assets/garnet-assets.txt", "lib/arm64-v8a/libmain.so"]
        apk["lib/arm64-v8a/libmain.so"].open(&.gets_to_end).should eq "ELF" * 100
        apk["AndroidManifest.xml"].open(&.gets_to_end).should eq "<manifest/>"
      end
    end
  end
end

describe "Garnet::CLI::Doctor.android_checks" do
  it "passes with a complete SDK and NDK" do
    clang = Path[Garnet::CLI::Android.clang("ndk")].relative_to("ndk").to_posix.to_s
    tree = {"sdk/platforms/android-35/android.jar" => "", "ndk/#{clang}" => "", "ndk/source.properties" => "Pkg.Revision = 27.2.12479018\n"}
    Garnet::CLI::Android.build_tool_files("tools").each_value do |path|
      tree["sdk/build-tools/35.0.0/#{Path[path].relative_to("tools").to_posix}"] = ""
    end
    with_tree(tree) do |root|
      checks = Garnet::CLI::Doctor.android_checks({"ANDROID_HOME" => File.join(root, "sdk"), "ANDROID_NDK_HOME" => File.join(root, "ndk")})
      checks.map(&.name).should eq ["Android SDK", "Android NDK", "Android build-tools", "Android platform"]
      checks.all?(&.ok).should be_true
      checks[1].detail.should eq "27.2.12479018 at #{File.join(root, "ndk")}"
    end
  end

  it "reports what is missing" do
    aapt2 = Path[Garnet::CLI::Android.build_tool_files("tools")["aapt2"]].relative_to("tools").to_posix
    with_tree({"sdk/build-tools/35.0.0/#{aapt2}" => ""}) do |root|
      checks = Garnet::CLI::Doctor.android_checks({"ANDROID_HOME" => File.join(root, "sdk")})
      checks.map(&.ok).should eq [true, false, false, false]
      checks[2].detail.should end_with "lacks zipalign, apksigner"
      checks.none?(&.required).should be_true
    end
  end
end

describe "Garnet::CLI::Doctor.android_windows_checks" do
  it "checks MSYS2 for perl and make" do
    with_tree({"msys/usr/bin/bash.exe" => "", "msys/usr/bin/perl.exe" => ""}) do |root|
      msys2 = Garnet::CLI::Doctor.android_windows_checks({"GARNET_MSYS2" => File.join(root, "msys")}).find!(&.name.starts_with?("MSYS2"))
      msys2.ok.should be_false
      msys2.detail.should eq "#{File.join(root, "msys")} lacks make, perl's core modules"
      File.write(File.join(root, "msys", "usr", "bin", "make.exe"), "")
      Dir.mkdir_p(File.join(root, "msys", "usr", "share", "perl5", "core_perl", "Locale", "Maketext"))
      File.write(File.join(root, "msys", "usr", "share", "perl5", "core_perl", "Locale", "Maketext", "Simple.pm"), "")
      Garnet::CLI::Doctor.android_windows_checks({"GARNET_MSYS2" => File.join(root, "msys")}).find!(&.name.starts_with?("MSYS2")).ok.should be_true
      Garnet::CLI::Doctor.android_windows_checks({"GARNET_MSYS2" => File.join(root, "none")}).find!(&.name.starts_with?("MSYS2")).detail.should eq "not found"
    end
  end
end
