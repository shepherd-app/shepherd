# Build, run, test

> Read when you build or run the Mac app, change a scheme, or stage the bundled engine.

There is deliberately no Makefile or Taskfile. One Xcode project at the repo root runs the apps,
and plain SwiftPM drives everything else. For package changes, start with
[focused local validation](testing.md#local-validation): `scripts/check.py <TestTarget> '<filter>'`
builds that one test target and runs it; `--build-only` is the compile-only check.
Build the app when validating launcher, bundled resources, Xcode configuration or app-only behavior;
a package check and an Xcode build are not both required for every change.

**The Mac app:** open `Shepherd.xcodeproj`, pick a scheme, choose My Mac, and Run. The Mac target
is a shim (`App/ShepherdLauncher.swift` calls `ShepherdMacApp.main()` from the `ShepherdApp`
library, or, given `--host`, the headless session host: Shepherd's or Shepherd Nightly's background service
under launchd, else the app's own supervised child). There is no `swift run` path for the GUI.

A stable Shepherd and a development build cannot share state. The socket and `state.json` live
in the support directory, and the server refuses to bind over a live socket. So there are three
Mac schemes:

| Scheme | Config | App | Support directory |
| --- | --- | --- | --- |
| `Shepherd (Dev)` | Debug | Shepherd | `~/Library/Application Support/Shepherd-dev` (the scheme sets `SHEPHERD_SUPPORT_DIR`) |
| `Shepherd (Prod)` | Release | Shepherd | `~/Library/Application Support/Shepherd` |
| `Shepherd (Nightly)` | Nightly | Shepherd Nightly | `~/Library/Application Support/Shepherd Nightly` |

Dev's Run, Profile, and Archive actions all use Debug and a separate app identity. Its default data persists across runs; this scheme is not a disposable verification environment. Use the Prod
or Nightly scheme to archive a shipping build. Dev profiling is unoptimized until a separately
isolated optimized configuration is introduced.

⌘R on Dev never disturbs the agents in your everyday copy. The Debug configuration also has its
own bundle id, `com.bailycase.shepherd.dev`, because preferences, delivered notifications and
Sparkle's installer are keyed by bundle id: on a shipped id, every Dev launch would prune the
installed app's collapsed spaces and clear its notifications, and a setting changed in Dev
would change it there. `ShepherdEdition` reads the Dev id as Shepherd, and Debug builds have no
updater. `Tests/Release` holds the Debug id apart from both shipped apps'. `Shepherd iOS` builds
the iPhone and iPad client from `App/iOS`. Simulator renders
(`Tests/ShepherdIOSChecks/run-simulator.sh`, also see [testing](testing.md)) install per
platform: iPhone 18 Pro, iPad Pro 13-inch and iPhone Duo, each on the newest installed
runtime that has it. Duo poses (`-f`) need Xcode 27.1 or newer (SwiftUI 8.0.85+ for the fold code), so
prefix the render with `DEVELOPER_DIR` set to an Xcode 27.1 or later toolchain; a pose
run under an older SwiftUI exits non-zero.

**Shepherd Nightly** is the same code built as a second app, so it installs and runs beside
Shepherd. The `Nightly` configuration is Release plus its identity: bundle id
`com.bailycase.shepherd.nightly` (so its own preferences domain), product name
`Shepherd Nightly`, `App/AppIconNightly.icon`, and the `appcast-shepherd-nightly.xml` feed.
Everything else keys off the bundle id through `ShepherdEdition` (`ShepherdProtocol`): the
support directory, the listener's default port (7434 instead of 7433), the window's name, and the
update channel. It starts with an empty support directory; nothing is copied from Shepherd's.
Info.plist takes the executable, the names, and the feed file (`SHEPHERD_APPCAST`) from build
settings, and each configuration compiles only its own icon.

**The background service** (`Shepherd --host` under launchd, [ARCHITECTURE](../ARCHITECTURE.md))
registers only for Shepherd or Shepherd Nightly run from a stable, signed bundle (`BackgroundService.mayRegister`).
Dev and Prod never register it (Dev runs from DerivedData and sets `SHEPHERD_SUPPORT_DIR`), so
they run their agents in the app's own child, `Shepherd --host --supervised` (`HostSupervisor`).
A host you start by hand on Dev's folder (`SHEPHERD_SUPPORT_DIR=… <built app>/Contents/MacOS/Shepherd --host`)
owns the workspace first, and the scheme follows it instead. To debug that process, run the scheme, then Debug ▸ Attach to
Process and pick the second `Shepherd` (or attach by its pid, which `log show --predicate
'subsystem == "com.shepherd.app"'` prints in "host child started"). Its stderr shows in the
app's console. Stopping the app in Xcode closes the child's stdin, so the child stops too.
The background host also keeps its timestamped diagnostics in `host.log` in its support directory,
with one rotated copy (`host.log.1`) and a 256 KiB cap per file.

**Standard Mac builds** include both harnesses. Kestrel is linked into Shepherd and runs in a
separate process (`--kestrel-rpc`). [Pi and Node](pi-engine.md) are bundled resources. Even if
you only use Kestrel, stage Pi before the first build and whenever `scripts/pi-engine-pin.json`
changes. All three schemes require a current `.build/pi-engine`.

```bash
python3 scripts/pi_engine.py stage           # downloads to .build/pi-engine-cache, checks the pin
scripts/machine_queue.py run build -- xcodebuild -project Shepherd.xcodeproj -scheme 'Shepherd (Dev)' -destination 'platform=macOS' \
  -onlyUsePackageVersionsFromResolvedFile build
```

Keep `-onlyUsePackageVersionsFromResolvedFile` so a fresh Xcode build does not update
`Package.resolved`. Test tiers, focused examples and broader checks live in [testing](testing.md).

**Private managed-engine tests** use `python3 scripts/managed_dev.py`, not an ordinary Dev build.
It needs staged Pi and a populated SwiftPM `.build` with the pinned dependencies. It builds a
scratch copy under `/tmp`, keeps the computer-use driver, checks that neither engine is embedded
or linked, and prints the app path without launching it. `SHEPHERD_MANAGED_ENGINES=1` alone
changes SwiftPM linkage, not Xcode's resource phases. See [harness tests](testing.md#harness-tests)
for the local catalog. The scratch build does not isolate an app session.
