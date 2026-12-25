# Build and run

> Read when building or running the Mac/iOS apps, picking an Xcode scheme, or staging the bundled engine.

No Makefile/Taskfile: `Shepherd.xcodeproj` builds the apps; SwiftPM handles package tests ([testing.md](testing.md#local-validation)). Build the app only for launcher, resource, Xcode config, or app-only checks.

## Mac schemes

`App/ShepherdLauncher.swift` runs the GUI app or, with `--host`, the headless session host (no `swift run` GUI path). Stable and dev builds cannot share a support dir (`SessionServer` refuses to bind over a live socket).

| Scheme | Config | Bundle ID | Support directory |
| --- | --- | --- | --- |
| `Shepherd (Dev)` | Debug | `com.bailycase.shepherd.dev` | `~/Library/Application Support/Shepherd-dev` (via `SHEPHERD_SUPPORT_DIR`; persists across runs, not disposable; no updater) |
| `Shepherd (Prod)` | Release | `com.bailycase.shepherd` | `~/Library/Application Support/Shepherd` |
| `Shepherd (Nightly)` | Nightly | `com.bailycase.shepherd.nightly` | `~/Library/Application Support/Shepherd Nightly` (port 7434, own icon/feed via `ShepherdEdition`) |

- **Background service:** only signed shipped builds register `Shepherd --host` under launchd (`BackgroundService.mayRegister`). Local ad-hoc Xcode builds spawn a supervised child (`Shepherd --host --supervised`). To debug the child: run the scheme, find its PID via `log show --predicate 'subsystem == "com.shepherd.app"'` ("host child started"), and Attach to Process. Host logs write to `<support>/host.log` (1 rotated `host.log.1`, 256 KiB cap each).

## Command-line builds

All three Mac schemes require a current `.build/pi-engine` ([pi-engine.md](pi-engine.md)) — stage before first build and whenever `scripts/pi-engine-pin.json` changes.

```bash
# Stage Pi engine
python3 scripts/pi_engine.py stage

# Build Mac (Dev)
scripts/machine_queue.py run build -- xcodebuild -project Shepherd.xcodeproj -scheme 'Shepherd (Dev)' \
  -destination 'platform=macOS' -derivedDataPath .build/mac-dd -clonedSourcePackagesDirPath .build \
  -onlyUsePackageVersionsFromResolvedFile build

# Build iOS Simulator (arm64)
scripts/machine_queue.py run build -- xcodebuild -project Shepherd.xcodeproj -scheme 'Shepherd iOS' \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath .build/ios-dd -clonedSourcePackagesDirPath .build \
  -onlyUsePackageVersionsFromResolvedFile ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build
```

- Always keep `-onlyUsePackageVersionsFromResolvedFile` (prevents accidental `Package.resolved` bumps), `-clonedSourcePackagesDirPath .build` (avoids duplicating 1.6 GB of packages; new worktrees clone via `scripts/shared_packages.py`), and `ARCHS=arm64` on iOS Simulator (avoids Intel rebuilds).
- Reuse one derived data folder inside `.build` per checkout. See [simulator renders](testing.md#simulator-renders) for iOS fixtures.

## Managed-engine dev builds

Use `python3 scripts/managed_dev.py` (needs staged Pi + populated `.build`) to build a scratch copy under `/tmp` without embedded/linked engines (`SHEPHERD_MANAGED_ENGINES=1` alone does not change Xcode resource phases; does not isolate an app session). See [harness tests](testing.md#harness-tests) for the local catalog.
