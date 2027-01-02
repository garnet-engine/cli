# garnet-cli

The `garnet` command-line tool. It handles project files, the shard
dependency graph, CRYSTAL_PATH, cached native builds, macOS bundles and
toolchain checks for Garnet games.

Run it with `scripts/garnet`, which compiles this shard into `.garnet/bin` on
first use. See `docs/getting-started.md` for the workflow and
`docs/project.md` for the `garnet.project.json` schema.

| File | Responsibility |
| --- | --- |
| `src/component_loader.cr`, `preview_runner.cr`, `worker_output.cr` | Editor workers reserve stdout for JSON replies and direct project output to stderr on Unix and Windows. |
| `src/garnet-cli/manifest.cr` | shard.yml parsing |
| `src/garnet-cli/workspace.cr` | shard discovery and requirement resolution |
| `src/garnet-cli/graph.cr` | transitive dependency graph |
| `src/garnet-cli/crystal_path.cr` | CRYSTAL_PATH from a graph |
| `src/garnet-cli/natives.cr` | postinstall native builds with fingerprint stamps |
| `src/garnet-cli/project.cr` | garnet.project.json parsing and validation |
| `src/garnet-cli/requires.cr` | require scanning for `deps check` |
| `src/garnet-cli/unwind.cr` | DWARF-unwind linking for macOS builds that mix more than three exception runtimes (see `docs/project.md`) |
| `src/garnet-cli/build.cr`, `bundle.cr`, `pak.cr`, `doctor.cr`, `scaffold.cr` | commands, `.pak` archive packing/verification, and the generated game and editor runners `garnet scene` and `garnet asset` |
| `src/garnet-cli/editor_profile.cr`, `editor_session.cr` | editor role profiles and the `garnet edit` session: last good editor, crash fallback and restart loop |
| `src/garnet-cli/timings.cr` | compile timings from `crystal build --stats` |
| `src/garnet-cli/build_profile.cr` | saved build profiles (`release/profiles/<id>.profile.json`): parsing, validation, content rules, JSON Schema |
| `src/garnet-cli/prerequisites.cr` | per-profile prerequisite checks with domain codes and fix-it hints |
| `src/garnet-cli/build_record.cr` | the build history (`.garnet/release/builds/<id>/`): reports, logs and size reports |
| `src/garnet-cli/profile_build.cr` | `garnet build --profile`: checks, builds, packages, archives and records; `garnet run --build` |
| `templates/new/` | files written by `garnet new` |

`garnet build --timings` records how long each compiler phase took, the
compiler's memory after it, and how many object files were reused, in
`.garnet/build/<target>-<debug|release>/timings.json`. With `--json` the
result includes the same timings. The editor passes `--timings` on every
build and shows the last build's phases in its Diagnostics panel.

## Profiling builds

`garnet build --profiling` makes an optimised build with the profile
session recorder compiled in (`-Dgarnet_profile`, see the garnet-runtime
README), in `.garnet/build/<target>-profile/`. It works for every target
(desktop, iOS, Android and web). When the game exits it writes a `.gprof`
session file, named by `GARNET_PROFILE` (on iOS and Android, in the app's
data directory). Open it in the editor's Profiler (**Open Profile
Session…**). Release builds never include the recorder.

`garnet run --profiling [--session FILE]` builds and runs a profiling build
and records to `FILE`, by default
`.garnet/profiles/<target>-<time>.gprof`, then prints the path.
`garnet bundle --profiling` bundles a profiling build.

`garnet profile pull` copies the sessions a profiling build recorded on a
device into `.garnet/profiles`, where the Profiler lists them. It finds the
platform with a device (pass `--platform android|ios|ios-simulator` and
`--device ID` to choose) and uses the platform's own tools:

- **Android**: `adb run-as <package> cat files/game/<session>`. Android
  profiling builds are debuggable so `run-as` can read the app's files.
- **iOS device**: `xcrun devicectl device copy from` on the app's data
  container (`Documents`).
- **iOS simulator**: `xcrun simctl get_app_container booted <app id> data`.

`--latest` copies only the newest session and `--json` prints what was
copied. The editor's **Pull Profile Sessions from Device** command and the
`pull_profile_sessions` MCP tool run the same code
(`Garnet::CLI::ProfilePull`). Nothing here talks to a running game.

`garnet new` also writes a `shard.yml` whose `crystalline.main` names the
handler file. crystalline (the editor Code mode's language server) needs it
to know what to type-check. The game's dependencies stay in
`garnet.project.json`; a project `shard.yml` only adds the shards it lists.

## Build profiles

A build profile is a saved, named way to build a game for release:
`release/profiles/<id>.profile.json` at the project root (outside the asset
roots, so it never ships). The editor's Release mode edits the same files,
and CI builds them with the same command, so a profile builds identically
everywhere.

```json
{
  "schema": 1,
  "label": "macOS",
  "target": "desktop",
  "os": "macos",
  "backend": "metal",
  "scene": "title",
  "variant": "demo",
  "configuration": "release",
  "profiling": false,
  "defines": ["-Dsteam"],
  "content": {"include": ["**"], "exclude": ["dev/**", "**/*.psd"], "compression": "platform"},
  "output": {"package": true, "archive": "zip", "directory": "dist/macos"}
}
```

Only `target`, a `garnet.project.json` target, is required. `os` (desktop:
`macos`, `windows`, `linux`; default the host), `device` (iOS: `device` or
`simulator`) and `backend` override the target. `scene` is the startup
scene, compiled in as `GARNET_BUILD_SCENE`; `GARNET_SCENE` still overrides
it at run time. `variant` adds `-Dgarnet_variant_<name>`. `content` globs
are relative to each asset root; `compression: "none"` ships source assets
without importing them. `output.package` makes a macOS `.app` or, on
Windows and Linux, a folder with the executable, its DLLs, the content and
a `garnet.project.json` the engine finds beside the executable. Without it
the output is the bare executable. Output defaults to
`.garnet/release/output/<id>/`. `garnet release schema` prints the JSON
Schema.

```sh
garnet release new mac --target desktop --label macOS
garnet release list | show mac | check mac
garnet build --profile mac [--validate] [--json]
garnet release history [mac]
garnet release report BUILD
garnet run --build BUILD
garnet run --profile mac --profiling [--session FILE]
```

`garnet release check` runs the profile's prerequisite checks: host OS,
Crystal, the output folder, the startup scene, GLFW, the Vulkan SDK,
Visual Studio and the Windows SDK, Xcode, the iOS SDK, signing identities,
provisioning profiles and entitlements, the Android SDK, NDK, Java and
keystore, and emsdk. Each check has a domain code (`unsupported_host`,
`missing_toolchain`, `missing_sdk`, `missing_library`, `missing_signing_identity`, `missing_provisioning_profile`, `missing_entitlements`,
`missing_permission`, `unknown_scene`, `unsigned`) and a fix-it hint. A
failing error check blocks a build, which is recorded as `blocked`.

`garnet build --profile` records every build in
`.garnet/release/builds/<build>/`: `build.log` and `report.json` (status,
duration, source-linked compiler problems, warnings, the checks, a size
report by code and asset kind, compiler timings and the command that
reproduces it). `--validate` checks prerequisites and type-checks the game
for the profile's platform (`crystal build --no-codegen`, cross-targeting
iOS, Android and web) without writing anything. `--build-id` names the
record (the editor uses it to follow a build it started).

Desktop builds only compile for the host OS: build Windows and Linux
profiles on those machines or CI runners. iOS builds sign with
`GARNET_IOS_SIGN_IDENTITY`, `GARNET_IOS_PROVISION` and
`GARNET_IOS_ENTITLEMENTS` (simulator builds sign ad hoc), and fetch Boehm GC
into `.garnet/ios/` unless `GARNET_IOS_GC_SOURCE` names a checkout. macOS
packages sign with `GARNET_MACOS_SIGN_IDENTITY` (ad hoc without it).
`garnet run --build` runs desktop builds here, installs iOS builds on the
booted simulator (`simctl`) or a connected device (`devicectl`), Android
builds over `adb`, and serves web builds locally.

## Bundles

`garnet bundle` packages a desktop target as a macOS `.app`. Asset roots are
copied without dot folders (`.garnet`, `.git`). Assets tracked by
`.garnet.json` sidecars ship as their imported artifacts for the target's
platform, through a small staging tool built against the project's
importer shards. For example, textures ship as BC7 or ASTC KTX2 under their
original names, and the game's first import passes them through unchanged.
Untracked files ship as they are.

The player finds a runtime `garnet.project.json` in `Contents/Resources`.
Desktop and Android packages write this file after applying the content
rules, independently of the asset archive. It names the selected target,
startup scene and staged asset roots. You can leave Crystal source files,
specs and editor entry points out of the package.

## Permissions

Games that use a platform permission opt in under `permissions` in
`garnet.project.json`, with the usage description the system shows the
player when it asks:

```json
"permissions": {"microphone": "Talk to your crew over voice chat"}
```

`microphone` (for garnet-audio's microphone capture) adds:

- `NSMicrophoneUsageDescription` to the `Info.plist` of macOS bundles
  (`garnet bundle`) and of iOS apps, where it's added to the target's
  `info_plist` unless that file already defines it (it must be an XML
  plist);
- the `com.apple.security.device.audio-input` entitlement when
  `garnet bundle` signs with the hardened runtime
  (`GARNET_MACOS_SIGN_IDENTITY`). With `GARNET_MACOS_ENTITLEMENTS` that file
  is used instead, with a warning if it lacks the entitlement;
- `<uses-permission android:name="android.permission.RECORD_AUDIO" />` to
  generated Android manifests. A target's own `manifest` is used as it is,
  with a warning if it doesn't declare the permission.

Without the field nothing is declared. Android also asks for the
permission at run time; that is the game's (or host's) job. `garnet schema
project` documents the field.

## Web builds

A target with `"platform": "web"` builds the game for browsers
(WebAssembly and WebGL2) with the checkout's `web` package and Emscripten:

```json
"web": {"platform": "web", "entry": "web.cr", "title": "Jeepney Jam",
        "preload": ["assets/characters@/assets/characters", "web/fonts@/fonts"]}
```

- For games using audio, the CLI passes the resolved `kino-device` directory to Emscripten so the Web Audio bridge matches the Crystal bindings.
- `garnet build --target web [--release]` writes `index.html`, the
  `.wasm` and the bundled files into `.garnet/build/<target>-<mode>/` (or
  `-o DIR`). Serve the folder over HTTP to play.
- `preload` entries (`SOURCE@DESTINATION`) go into the page's file system,
  `title` names the page and `shell` replaces its HTML. The backend is
  always `gl`.
- `garnet doctor web` checks Emscripten, curl and Rust's
  `wasm32-unknown-emscripten` target.
- `garnet run` and `garnet edit` only take desktop targets. On macOS,
  `garnet edit` (and `garnet scene` / `garnet asset`) defaults to Metal and
  the native `appkit` window host unless `--target` or `--host` is passed.
  Desktop targets also accept `"window_host"` (`auto`, `appkit`, `win32`,
  `wayland`, `sdl3`, or `glfw`), and `garnet edit --host HOST` overrides it
  per invocation.

## Android builds

A target with `"platform": "android"` builds an arm64 APK with a
NativeActivity, an EGL window surface and the GL renderer's GLES 3 path.
No Gradle or Java code is involved:

```json
"android": {"platform": "android", "entry": "android.cr", "orientation": "landscape"}
```

- `garnet build --target android [--release]` writes
  `.garnet/build/<target>-<mode>/<executable>.apk` (or `-o FILE.apk`). Install
  it with `adb install -r` and start it with
  `adb shell am start -n <app_id>/android.app.NativeActivity`.
- The build cross-compiles the game with `crystal build --cross-compile
  --target aarch64-linux-android<api>`. It then links `libmain.so` from that
  object, the engine's `native/android/host.c` (or the target's `host`), the
  NDK's `android_native_app_glue`, and Boehm GC. It also links PCRE2 and
  OpenSSL when the object uses `Regex` or `Digest`/`OpenSSL`. Each library is
  cross-built once per workspace under `.garnet/android/`; bdwgc, PCRE2 and
  OpenSSL are cloned at pinned releases. Set `GARNET_GC_SOURCE` to use your
  own bdwgc checkout.
- Packaging: the build generates `AndroidManifest.xml` (`android:hasCode="false"`,
  one NativeActivity), runs `aapt2 link` against `android.jar`, adds
  `lib/arm64-v8a/libmain.so`, then runs `zipalign` and `apksigner`.
- Signing: the debug key lives in `.garnet/android/debug.keystore`, created by
  `keytool` on first use. To sign release builds with your own key, set
  `GARNET_ANDROID_KEYSTORE`, `GARNET_ANDROID_KEYSTORE_PASSWORD`,
  `GARNET_ANDROID_KEY_ALIAS` and, optionally, `GARNET_ANDROID_KEY_PASSWORD`.
- Game files: the APK's `assets/` holds the staged assets and `resources`,
  plus a runtime `garnet.project.json`. That file has no build-only fields
  and keeps only this target. The host copies these files to internal
  storage on first launch, and again whenever their content hash in
  `assets/garnet-assets.txt` changes. It exports the directory as
  `GARNET_PROJECT` and makes it the working directory, so file-based
  loaders work unchanged.
- Target fields: `deployment_target` is the minimum API level (default and
  minimum 29). The other fields are `target_sdk` (default 35),
  `orientation` (an `android:screenOrientation` value), `manifest` (your own
  `AndroidManifest.xml`), `host` (your own C host), `link`, `link_flags` and
  `flags`. The backend is always `gl`.
- Shard natives are not cross-built; list Android archives in `link`.
- `garnet doctor android` checks the SDK (`ANDROID_HOME`), the NDK
  (`ANDROID_NDK_HOME`, `ANDROID_NDK_ROOT`, `ANDROID_NDK_LATEST_HOME` or
  `$ANDROID_HOME/ndk/*`), build-tools, a platform `android.jar`, Java (for
  `keytool` and `apksigner`), Perl (to configure OpenSSL) and `adb`.
- Android builds also work from a Windows host. There the NDK and build tools
  are `.exe`s, and `apksigner` runs as `java -jar lib\apksigner.jar`, because
  Crystal won't run its `.bat` launcher directly. The Boehm GC and PCRE2 CMake builds use the
  Ninja generator, found on `PATH` (Visual Studio's CMake tools include it)
  or in the SDK's `cmake` packages. OpenSSL, which only games that use it
  need, builds in [MSYS2](https://www.msys2.org)'s bash with its `perl` and
  `make` (`pacman -S make perl`; `GARNET_MSYS2` overrides `C:\msys64`).
  `garnet doctor android` checks Ninja and MSYS2 on Windows instead of Perl.

## Windows builds

Windows has no separate platform value: a `"platform": "desktop"` target
builds for the host, so on Windows `garnet build` writes
`.garnet/build/<target>-<profile>/<executable>.exe` with the MSVC toolchain.
Building a Windows `.exe` from macOS or Linux is not supported, because it
needs MSVC's linker and the Windows SDK libraries.

Setup:

1. Install [Visual Studio 2022 Build Tools](https://visualstudio.microsoft.com/downloads/)
   with "Desktop development with C++" (the MSVC x64 tools and a Windows SDK),
   and [Crystal for Windows](https://crystal-lang.org/install/on_windows/).
2. Install GNU make (`choco install make`, or MSYS2's `make` on `PATH`). It
   drives the make-based natives (stb_image, clipper, Spine, …) with MSVC's
   `cl`. CMake comes with the Visual Studio C++ tools ("C++ CMake tools for
   Windows"); it builds the audio, physics and Effekseer natives
   (`cmake -P native/build.cmake`). For physics3d also install
   [rustup](https://rustup.rs) with the `x86_64-pc-windows-msvc` toolchain,
   and run `cargo` from cmd or PowerShell: in Git Bash, Git's
   `/usr/bin/link.exe` shadows MSVC's linker.
3. Download [GLFW 3.4](https://github.com/glfw/glfw/releases)
   (`glfw-3.4.bin.WIN64.zip`) and add its `lib-vc2022` folder to
   `CRYSTAL_LIBRARY_PATH`. Entries are `;`-separated, so start from the
   compiler's default, for example in Git Bash:
   `export CRYSTAL_LIBRARY_PATH="$(crystal env CRYSTAL_LIBRARY_PATH);C:\glfw-3.4.bin.WIN64\lib-vc2022"`.
4. Install the text and editor libraries with [vcpkg](https://vcpkg.io):
   `vcpkg install "harfbuzz[core]" fribidi libunibreak tree-sitter --triplet x64-windows`.
   Add `<vcpkg>\installed\x64-windows\lib` to `CRYSTAL_LIBRARY_PATH` and
   `<vcpkg>\installed\x64-windows\bin` to `PATH`.
5. Optionally add SDL3 (`SDL3-devel-<version>-VC.zip`, its `lib\x64`) for
   `garnet-platform-glfw/sdl_gamepads`, and the LunarG Vulkan SDK for Vulkan
   targets. Direct3D 12 targets (`"backend": "d3d12"`) use Windows' built-in
   D3D12, DXGI and D3DCompiler libraries with no extra SDK.
6. Run `garnet doctor`. On Windows it checks:
   - `make` and `cmake`;
   - MSVC's `cl.exe` and `link.exe` (found with `vswhere`);
   - the Windows SDK and the Visual C++ redistributable DLLs;
   - GLFW's `glfw3dll.lib` and `glfw3.dll`;
   - the vcpkg libraries (HarfBuzz, FriBidi, libunibreak and tree-sitter);
   - optionally SDL3 and the Vulkan SDK (`garnet doctor vulkan`).

After linking, the build copies the DLLs the executable imports beside it.
Crystal already copies those named by `@[Link(dll: ...)]` (Boehm GC, iconv,
`glfw3.dll`); `garnet build` then reads the `.exe`'s PE import tables and
copies any other DLL that Windows does not provide from
`CRYSTAL_LIBRARY_PATH`, the compiler's directory or `PATH`, and warns about
any it cannot find. It also copies the Visual C++ runtime DLLs
(`vcruntime140.dll`, `msvcp140.dll`, …) from Visual Studio's redistributable
folder (`VCToolsRedistDir`, or `VC\Redist\MSVC\<version>`). Microsoft
supports this app-local copy, so the folder can be zipped and run on another
Windows 10 or 11 machine without installing the Visual C++ Redistributable.

Crystal for Windows cannot write files whose path is longer than 259
characters. When a project's path is too long for the compiler cache in its
`.garnet` folder, the CLI keeps that cache in `%LOCALAPPDATA%\garnet\cache`
instead, and it stops with an error when the path is too long even for that.

A project's `dependencies` name shards without a source. Garnet's own shards
(`garnet-<name>`, and bindings such as `harfbuzz` or `lib_stb_image`) that
are not in the checkout or on `GARNET_SHARD_PATH` are fetched from their
`garnet-engine` repository on GitHub into `.garnet/deps`. The `kino` facade and
individual Kino codecs resolve from [kino-cr](https://github.com/kino-cr), and
`tree-sitter` from [Qard/tree-sitter.cr](https://github.com/Qard/tree-sitter.cr).
Set `GARNET_SHARD_PATH` to the local Kino workspace to use your checkouts.
Explicit Git URLs and local paths take precedence. Fetched shards
stay at the commit they were cloned at. Run `garnet deps update` to bring
those that track a branch up to date. Shards pinned to a commit or tag stay
where they are, and native libraries whose sources changed rebuild on the
next build.

`CRYSTAL_PATH`, `GARNET_SHARD_PATH` and the output of `garnet env --plain`
use `;` separators on Windows. `shards install` runs a shard's
`postinstall` without a shell there, so a portable postinstall is one
program with arguments, such as `make -C native` or
`cmake -P native/build.cmake`. `garnet build` runs postinstalls through
`cmd.exe`, which handles those and also `cd dir && make` chains.

## Editor profiles

`editor.profiles` in `garnet.project.json` names sets of editor modes and
plugins, such as a level-design profile and a code profile. `editor.profile`
is the default. An empty or missing `modes` or `plugins` list means all of
them.

```json
"editor": {
  "profiles": {
    "level": {"label": "Level design", "modes": ["scenes", "assets"], "plugins": ["waypoints"]},
    "code": {"label": "Code", "modes": ["code", "data"]}
  },
  "profile": "level"
}
```

`garnet edit --profile NAME` picks one; an unknown name fails and lists the
profiles. Without `--profile` the editor uses `editor.profile`, if set. The
editor process gets the profile's name in `GARNET_EDITOR_PROFILE`, and shows
only that profile's modes and plugins.

## Last good editor and restarts

If the checkout includes [editor-agent](https://github.com/garnet-engine/editor-agent),
`garnet edit` adds the **Agent** button to Workshop in all modes. This works
with both generated and custom editor entries. The optional shard is loaded
only into the editor. Set `GARNET_EDITOR_AGENT=0` to skip it. An installed
ACP adapter starts only when you send a message. Use trusted adapters and
projects, especially when enabling real host commands in Build or YOLO.

`garnet edit` compiles the editor into a `staging` directory and moves a
successful build over the editor executable. A build becomes the last good
editor (`<executable>.last-good`) once it has run for 5 seconds or exited
without failing.

- **A rebuild fails.** The compiler output goes to
  `.garnet/editor-build-errors.log`, and the last good editor starts with
  `GARNET_EDITOR_BUILD_ERRORS` naming that log. Without a last good editor,
  `garnet edit` fails as before. A successful build removes the old log.
- **A new build crashes at startup.** If the new editor is killed by a signal
  or exits non-zero within 5 seconds, and a different last good editor exists,
  the last good editor starts once. `GARNET_EDITOR_BUILD_ERRORS` then names
  `.garnet/editor-crash.log`, which describes the crash. A broken plugin
  therefore can't take the editor down.
- **The editor exits with code 75** (`Garnet::CLI::EDITOR_RESTART_EXIT`).
  `garnet edit` rebuilds the editor and starts it again with the same
  arguments and profile. This is how the editor's "Rebuild Editor" works.
  Any other exit code ends `garnet edit` with that code.

The variable names and the exit code are constants in
`src/garnet-cli/editor_profile.cr`. `garnet-cli/project` requires that file,
so the editor can use the constants.

## Headless Lightmap & Probe Baking

`garnet bake lightmap INPUT.json [-o FILE] [--probes FILE] [--width N] [--height N] [--samples N] [--bounces N] [--json]`
runs a deterministic CPU ray-traced direct + multi-bounce diffuse lightmap bake
(`garnet-lightmap-v1`) and optional L2 Spherical Harmonics probe volume bake
(`garnet-probe-volume-v1`, loadable by `Garnet::Graphics::ProbeVolume3D.from_json`).

`crystal spec` in this directory runs the specs. They need no other shards.
