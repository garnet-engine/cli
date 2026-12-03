# garnet-cli

The `garnet` command-line tool. It handles project files, the shard
dependency graph, CRYSTAL_PATH, cached native builds, macOS bundles and
toolchain checks for Garnet games.

Run it with `scripts/garnet`, which compiles this shard into `.garnet/bin` on
first use. See `docs/getting-started.md` for the workflow and
`docs/project.md` for the `garnet.project.json` schema.

| File | Responsibility |
| --- | --- |
| `src/garnet-cli/manifest.cr` | shard.yml parsing |
| `src/garnet-cli/workspace.cr` | shard discovery and requirement resolution |
| `src/garnet-cli/graph.cr` | transitive dependency graph |
| `src/garnet-cli/crystal_path.cr` | CRYSTAL_PATH from a graph |
| `src/garnet-cli/natives.cr` | postinstall native builds with fingerprint stamps |
| `src/garnet-cli/project.cr` | garnet.project.json parsing and validation |
| `src/garnet-cli/requires.cr` | require scanning for `deps check` |
| `src/garnet-cli/unwind.cr` | DWARF-unwind linking for macOS builds that mix more than three exception runtimes (see `docs/project.md`) |
| `src/garnet-cli/build.cr`, `bundle.cr`, `doctor.cr`, `scaffold.cr` | commands, including the generated game and editor runners `garnet scene` and `garnet asset` (headless scene and asset commands run in the editor build) |
| `src/garnet-cli/editor_profile.cr`, `editor_session.cr` | editor role profiles and the `garnet edit` session: last good editor, crash fallback and restart loop |
| `src/garnet-cli/timings.cr` | compile timings from `crystal build --stats` |
| `templates/new/` | files written by `garnet new` |

`garnet build --timings` records how long each compiler phase took, the
compiler's memory after it, and how many object files were reused, in
`.garnet/build/<target>-<debug|release>/timings.json`. With `--json` the
result includes the same timings. The editor passes `--timings` on every
build and shows the last build's phases in its Diagnostics panel.

`garnet new` also writes a `shard.yml` whose `crystalline.main` names the
handler file. crystalline (the editor Code mode's language server) needs it
to know what to type-check. The game's dependencies stay in
`garnet.project.json`; a project `shard.yml` only adds the shards it lists.

## Bundles

`garnet bundle` packages a desktop target as a macOS `.app`. Asset roots are
copied without dot folders (`.garnet`, `.git`). Assets tracked by
`.garnet.json` sidecars ship as their imported artifacts for the target's
platform, through a small staging tool built against the project's
importer shards. For example, textures ship as BC7 or ASTC KTX2 under their
original names, and the game's first import passes them through unchanged.
Untracked files ship as they are.

## Web builds

A target with `"platform": "web"` builds the game for browsers
(WebAssembly and WebGL2) with the checkout's `web` package and Emscripten:

```json
"web": {"platform": "web", "entry": "web.cr", "title": "Jeepney Jam",
        "preload": ["assets/characters@/assets/characters", "web/fonts@/fonts"]}
```

- `garnet build --target web [--release]` writes `index.html`, the
  `.wasm` and the bundled files into `.garnet/build/<target>-<mode>/` (or
  `-o DIR`). Serve the folder over HTTP to play.
- `preload` entries (`SOURCE@DESTINATION`) go into the page's file system,
  `title` names the page and `shell` replaces its HTML. The backend is
  always `gl`.
- `garnet doctor web` checks Emscripten, curl and Rust's
  `wasm32-unknown-emscripten` target.
- `garnet run` and `garnet edit` only take desktop targets.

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

`crystal spec` in this directory runs the specs. They need no other shards.
