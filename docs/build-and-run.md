# Build, run, test

> Read when you build or run the Mac app, change a scheme, or stage the bundled engine.

There is deliberately no Makefile or Taskfile: one Xcode project at the repo root runs the apps, and
plain SwiftPM does everything else. For package changes start with
[focused local validation](testing.md#local-validation) (`scripts/check.py <TestTarget> '<filter>'`;
`--build-only` only compiles). Build the app only to validate the launcher, bundled resources, Xcode
configuration or app-only behavior.

**The Mac app:** open `Shepherd.xcodeproj`, pick a scheme, choose My Mac, and Run. There is no
`swift run` path for the GUI. The target is a shim (`App/ShepherdLauncher.swift`) that runs the app or,
with `--host`, the headless session host.

A stable Shepherd and a development build cannot share state: the server refuses to bind over a live
socket in the support directory.

| Scheme | Config | App | Support directory |
| --- | --- | --- | --- |
| `Shepherd (Dev)` | Debug | Shepherd | `~/Library/Application Support/Shepherd-dev` (the scheme sets `SHEPHERD_SUPPORT_DIR`) |
| `Shepherd (Prod)` | Release | Shepherd | `~/Library/Application Support/Shepherd` |
| `Shepherd (Nightly)` | Nightly | Shepherd Nightly | `~/Library/Application Support/Shepherd Nightly` |

Dev's Run, Profile and Archive all use Debug, so archive shipping builds with Prod or Nightly. Its data
persists across runs, so it is not a disposable verification environment. Debug has its own bundle id,
`com.bailycase.shepherd.dev`, because preferences, notifications and Sparkle's installer are keyed by
bundle id: a shipped id would let Dev change the installed app's state. Debug builds have no updater.

**Shepherd Nightly** is the same code under bundle id `com.bailycase.shepherd.nightly`, with its own
icon and feed. `ShepherdEdition` derives the support directory, default port (7434, not 7433), window
name and update channel from the bundle id. Nothing is copied from Shepherd's data.

**The background service** (`Shepherd --host` under launchd, [ARCHITECTURE](../ARCHITECTURE.md))
registers only for a signed, stable Shepherd or Shepherd Nightly bundle
(`BackgroundService.mayRegister`). No local Xcode build registers it, because all three schemes sign ad
hoc; they run their agents in the app's child, `Shepherd --host --supervised`. A host you start by hand
on Dev's folder (`SHEPHERD_SUPPORT_DIR=… <built app>/Contents/MacOS/Shepherd --host`) owns the
workspace first, and the scheme follows it. To debug the child, run the scheme, then Debug ▸ Attach to
Process (the second `Shepherd`; `log show --predicate 'subsystem == "com.shepherd.app"'` prints its pid
at "host child started"). Its stderr shows in the app's console, and stopping the app stops it. The
background host also writes `host.log` in its support directory (one rotated `host.log.1`, 256 KiB cap
each).

**The engine.** Standard Mac builds link Kestrel (run as `--kestrel-rpc`) and bundle
[Pi and Node](pi-engine.md). All three Mac schemes require a current `.build/pi-engine`, even if you
only use Kestrel: stage before the first build and whenever `scripts/pi-engine-pin.json` changes.

```bash
python3 scripts/pi_engine.py stage           # downloads to .build/pi-engine-cache, checks the pin
scripts/machine_queue.py run build -- xcodebuild -project Shepherd.xcodeproj -scheme 'Shepherd (Dev)' -destination 'platform=macOS' \
  -derivedDataPath .build/mac-dd -clonedSourcePackagesDirPath .build -onlyUsePackageVersionsFromResolvedFile build
```

Keep `-onlyUsePackageVersionsFromResolvedFile`: without it, a build from a fresh DerivedData rewrites
`Shepherd.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` with newer versions. Never
commit a bumped `Package.resolved` by accident.

**iPhone and iPad:** the `Shepherd iOS` scheme builds from `App/iOS`. See
[simulator renders](testing.md#simulator-renders). For the simulator:

```bash
scripts/machine_queue.py run build -- xcodebuild -project Shepherd.xcodeproj -scheme 'Shepherd iOS' -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath .build/ios-dd -clonedSourcePackagesDirPath .build -onlyUsePackageVersionsFromResolvedFile \
  ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build
```

Keep `ARCHS=arm64`: a generic simulator destination otherwise compiles everything again for Intel. Keep one
derived data folder per checkout, inside `.build`, and reuse it. Keep `-clonedSourcePackagesDirPath .build`:
without it every derived data folder unpacks its own 1.6 GB of packages. A queued build in a new worktree
first clones them from another worktree, which takes almost no space (`scripts/shared_packages.py`).

**Private managed-engine tests** use `python3 scripts/managed_dev.py`, not an ordinary Dev build. It
needs staged Pi and a populated SwiftPM `.build`, builds a scratch copy under `/tmp` without embedded or
linked engines, and prints the app path without launching it. `SHEPHERD_MANAGED_ENGINES=1` alone changes
SwiftPM linkage, not Xcode's resource phases. The scratch build does not isolate an app session. See
[harness tests](testing.md#harness-tests) for the local catalog.
