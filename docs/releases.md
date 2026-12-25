# Branches, commits, and releases

> Read when branching, opening a PR, cutting a release, or changing release workflows, signing, or appcasts.

## Git

- Follow [CONTRIBUTING.md](../CONTRIBUTING.md#branches). `nightly` is the integration branch (`--base nightly`, `gh pr merge --squash`); `master` is the default/release branch.
- Every push to `nightly` ships Shepherd Nightly **without** running Swift/Node/release tests (only engine smoke, signing, notarization, and verification run). See [testing.md](testing.md#ci) for CI triggers.

## Releases

`.github/workflows/release.yml` calls `scripts/release.py` (tested in `Tests/Release`). A `plan` job decides what to build from the pushed ref. To release Shepherd, tag `nightly`'s tested tip and push the tag.

| App | Channel | Trigger | Feed (`gh-pages`) | Contains | Artifact |
| --- | --- | --- | --- | --- | --- |
| Shepherd | stable | tag `vX.Y.Z` | `appcast.xml` | stable | `Shepherd.dmg` |
| Shepherd | beta | tag `vX.Y.Z-beta.N` | `appcast-beta.xml` | beta + stable | `Shepherd.dmg` |
| Shepherd Nightly | nightly | push to `nightly` | `appcast-shepherd-nightly.xml` | nightly | `Shepherd-Nightly.dmg` |
| Shepherd iOS | TestFlight internal | `gh workflow run release.yml --ref nightly -f testflight=true` | none (App Store Connect) | iOS builds | IPA upload |

### Versions and channels

- **Immutable tags:** never delete, move, or reuse a tag (the workflow auto-prunes its own `nightly-*` releases/tags, keeping 4).
- **Promotion:** tag the same commit (`v0.2.0-beta.1` → `v0.2.0`); workflow rebuilds with a new version and build number.
- **Beta superset:** `appcast-beta.xml` includes stable builds; Sparkle picks highest `CURRENT_PROJECT_VERSION` (`github.run_number`).
- **Retired RCs:** `vX.Y.Z-rc.N` tags build nothing. Manual runs on non-`nightly` branches build nothing.
- **One build number, one release:** re-runs reuse `github.run_number` and `generate_appcast` rejects duplicate build numbers. A nightly re-run on an already-published commit builds nothing (push again); a tag re-run stops at `gh release create`. Leftover failed drafts/tags don't count — never publish a leftover draft by hand.
- **Batching:** running nightly releases never cancel; queued pushes collapse into one pending run at the latest commit.
- **Default channel & migration:** Shepherd defaults from marketing version (`-beta.`/`-rc.`/`-nightly.` → Beta); explicit Settings ▸ General choice persists; `UpdateChannelStore` migrates stored `rc`/`nightly` → Beta (`nightly` shows one-time `NightlyMovedNotice`). Shepherd Nightly always rides nightly.
- **Channel plumbing:** update `scripts/release.py`, `release.yml`, `UpdateChannel`/`UpdateChannelStore`/`ChannelDelegate`, Settings UI, Xcode configs, and tests together.

### Two-app isolation and legacy feeds

Shepherd and Shepherd Nightly share one EdDSA key (`SPARKLE_PRIVATE_KEY` / `SUPublicEDKey`) and Sparkle matches by app filename before bundle ID, so keep all three guards:

1. `release.py route` routes `nightly-*` to `appcast-shepherd-nightly.xml` via `Shepherd-Nightly.dmg` only.
2. `release.py verify-app` (pre-signing) checks bundle ID, name, executable, `SUFeedURL`, and `Contents/Library/LaunchAgents/<bundle id>.host.plist` (`scripts/host-launch-agent.sh`).
3. `ChannelDelegate` derives the feed from `ShepherdEdition`, not `SUFeedURL`.

Legacy feeds (`appcast-rc.xml`, `appcast-nightly.xml`) publish untagged beta items so old installs migrate to Shepherd beta/stable, never Shepherd Nightly. Tag only commits containing the two-app split.

### Apple silicon only

- Mac apps and pi engine are `arm64`-only (`ARCHS=arm64`, `release.py thin-app`, enforced by `verify-app`).
- `release.py publish` stamps `<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>` on every feed item (requires Sparkle ≥ 2.9.0, pinned in `Tests/Release`) and fails closed on missing/mismatched tags. Feeds are unsigned (no `SURequireSignedFeed`).

### Signing, notarization, and symbols

- With Developer ID: signing + notarization must succeed (missing notary credentials fail). Without Developer ID: ad-hoc, permanently excluded from appcasts. Without Sparkle key: skip publication.
- `scripts/sign-app.sh` signs inside-out (never `--deep`) with `App/Shepherd.entitlements` (nested apps/XPC keep their own); `scripts/sign-engine.sh` signs `node` with `App/Engine.entitlements` as `node` (never strip `node`).
- Developer ID builds get hardened runtime + timestamp; app is notarized and stapled. Beta/stable DMGs are notarized; nightly DMGs are signed only.
- App binaries strip (`strip -S -x`); dSYMs upload as `Shepherd-dSYMs.zip` / `Shepherd-Nightly-dSYMs.zip` (dSYM zip failure never blocks release).
- Sentry (`SHEPHERD_SENTRY_DSN`, `SENTRY_ORG`, `SENTRY_PROJECT`, `SENTRY_AUTH_TOKEN`) is optional and non-blocking. The Mac app's symbols upload in release.yml's `symbols` job from the published dSYMs once the release is public, so a slow upload can't hold its release; a waiting nightly waits for it at most 5 minutes once its runner starts.
- Developer ID cert uses a temporary keychain cleaned up in an `always()` step.

### Publishing pipeline

`plan` → `build` (`release-build.yml`, `contents: read` only beside signing keys) → `release` → `publish-appcasts` (+ 1 retry), with the optional `symbols` job beside the publisher. Keep write tokens out of `build`.

- `build` writes a manifest (`release_runner.py manifest`) binding DMG SHA-256 to run/attempt/SHA/build/tag/version; `release` runs `release_runner.py verify` before creating tags/releases.
- Packages stage in `.build/release-packages/<run>-<attempt>/` on the release Mac (pruned after 2 days). On `release` failure, re-run the **whole** workflow (re-running only the failed job bumps attempt and misses the package).
- Releases create as drafts and publish only once the DMG and its appcast record exist.
- A release lookup, DMG download or delta upload that fails or stalls is killed and tried again (`release.py attempt`): `gh` has no limit of its own and ignores `SIGALRM`, so `perl -e 'alarm …'` does not stop it.
- `publish-appcasts` serializes on `appcast-publication`, rereads all eligible published non-ad-hoc releases, regenerates only changed feeds (`appcast-inputs.json` on `gh-pages`), caches DMGs in `.build/appcast-archives/` (never the private key), and prunes old nightlies only after feed push succeeds.

### TestFlight

- Manual only: `gh workflow run release.yml --ref nightly -f testflight=true` (builds no Mac app; refused on other refs, missing `APP_STORE_CONNECT_*` secrets, or re-runs). Version = `MARKETING_VERSION`, build = `github.run_number`.
- Archives unsigned, applies push entitlements ad-hoc, cloud-signs IPA via App Store Connect key (no `.p12`), verifies production APNs entitlements, uploads. Requires non-beta Xcode ≥ 27.1 / iOS 27.1 SDK. Uses temp keychain + `build-ios/`, cleaned even on failure.
- `release.py retire-testflight` waits up to 45 min for processing, then expires older builds (expires nothing if processing fails).

### The release Mac

Self-hosted runner (`shepherd-release`) runs Mac releases, TestFlight, and CI Swift lanes ([testing.md](testing.md#where-ci-runs)); `retire-testflight`, `symbols` and tag `plan` run on `ubuntu-24.04` (pinned by `Tests/Release/test_ci_runner.py`).

- **Security boundary:** external `ACTIONS_RUNNER_HOOK_JOB_STARTED` on the Mac refuses all jobs except Release on push/manual `nightly`/`v*` and `shepherd-app/shepherd`'s `ci.yml` on push/manual/same-repo PR. Never loosen without the maintainer.
- **Persistent workspace:** lives on Storage volume (≥ 20 GB free). Never `git clean`; `build/`, `build-ios/`, `.build/`, and pending packages persist. Runs one job at a time.
- **Fallback if offline:** `gh variable set SHEPHERD_RELEASE_RUNNER --body hosted`, cancel waiting runs (including queued publishers), start new runs, then `gh variable delete SHEPHERD_RELEASE_RUNNER`. Hosted uses `macos-26` / `xcode-27` / `ubuntu-24.04`.
- Require `CI` check (not `UI diagnostics`); no `CODEOWNERS`. Optional `SELFHOSTED_HOSTNAME` masks hostname in logs.

## iCloud rendezvous (Fleet)

- Container `iCloud.com.bailycase.shepherd` (`FleetCloudKitStore`). Local Xcode uses `App/Shepherd.entitlements`; releases use `App/Shepherd.icloud.entitlements` when `release.py embed-profile` validates `DEVELOPER_ID_PROFILE_NIGHTLY`/`DEVELOPER_ID_PROFILE_STABLE`.
- Missing/invalid profile or ad-hoc build falls back to plain entitlements (never fails release); `release.py verify-icloud` fails if a signed app requests iCloud without a matching profile.
- One-time container setup: import `scripts/fleet-rendezvous.ckdb` in CloudKit Console Development (`FleetJoin`, `FleetPresence`), then Deploy Schema Changes to Production.

## Hardening notes

- Nightly uses `-O` per-file for cache reuse; tagged releases use WMO without cache.
- **Enhanced Security** is Mac-target only (project-level would force `arm64e` on iOS). Pointer auth stays off (libghostty/Sparkle lack `arm64e`). Doesn't reach SwiftPM targets.
- Never add `platform-restrictions-string` (1 or 2) to `App/Shepherd.entitlements` — OS kills Sentry's crash handler (`EXC_GUARD` on `task_set_exception_ports`), tested by `Tests/Release/test_app_entitlements.py`.
