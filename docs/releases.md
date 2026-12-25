# Branches, commits and releases

> Read when you branch, commit, open a PR, cut a release, or touch the release workflow, signing or the appcasts.

## Git

Branches, commits and pull requests follow [CONTRIBUTING.md](../CONTRIBUTING.md#branches). `nightly` is
the integration branch and `master` the repository's default, so pass `--base nightly` for feature work
and merge with `gh pr merge --squash`.

Every push to `nightly` ships a Shepherd Nightly build without running the Swift, Node or release
tests. Only the engine smoke test, signing, notarization and artifact verification run.
[Testing](testing.md#ci) says which pull requests and pushes run CI.

## Releases

`.github/workflows/release.yml` ships two Mac apps and the iOS client's TestFlight builds. The rules
live in `scripts/release.py` (tested in `Tests/Release`); the YAML only runs them. A `plan` job
decides from the pushed ref what to build. To release Shepherd, tag `nightly`'s tested tip and push
the tag.

| App | Channel | Cut by | Feed (on `gh-pages`) | Contains | DMG |
| --- | --- | --- | --- | --- | --- |
| Shepherd | stable (default) | tag `vX.Y.Z` | `appcast.xml` | stable | `Shepherd.dmg` |
| Shepherd | beta | tag `vX.Y.Z-beta.N` | `appcast-beta.xml` | beta + stable | `Shepherd.dmg` |
| Shepherd Nightly | nightly | push to `nightly` | `appcast-shepherd-nightly.xml` | Shepherd Nightly builds | `Shepherd-Nightly.dmg` |
| Shepherd iOS | TestFlight internal | manual run (`gh workflow run release.yml --ref nightly -f testflight=true`) | none (App Store Connect) | Shepherd iOS builds | none |

### Versions and channels

- **Tags are immutable.** Never delete, move or reuse one; a botched release gets the next number.
  (The workflow prunes its own old `nightly-*` releases and tags, keeping four.)
- **Promotion tags the same source commit** (`v0.2.0-beta.1` → `v0.2.0`). The workflow builds it
  again with a new version and build number; no binary is promoted unchanged.
- **The beta feed is a superset.** Sparkle picks the newest build number (`CURRENT_PROJECT_VERSION`,
  the workflow run number, shared by both apps), so a later hotfix also reaches beta riders.
- **Release candidates are retired.** A `vX.Y.Z-rc.N` tag builds nothing.
- **Only `nightly` ships Shepherd Nightly.** A manual run plans like a push of its ref, so on any
  other branch it builds nothing.
- **One build number, one release.** A re-run keeps `github.run_number`, and `generate_appcast`
  refuses two archives of one build, which blocks every feed update. So a nightly re-run whose commit
  already has a published `nightly-*` release builds nothing (push again), and a tag's re-run stops at
  `gh release create`. A tag or draft left by a failed publish does not count: the re-run ships under
  a new stamp. Never publish the leftover draft by hand, since it has the same build number.
- **Nightly pushes batch.** A running release is never cancelled; pushes during it collapse into one
  pending run that ships the latest commit.
- **Default channel:** Shepherd defaults to the channel parsed from its marketing version
  (`-beta.`, `-rc.` and `-nightly.` mean Beta). An explicit choice in Settings ▸ General is never
  overwritten, and the picker offers only Stable and Beta. Shepherd Nightly always rides nightly.
- **Launch migration** (`UpdateChannelStore`, Shepherd only): a stored `rc` becomes Beta; a stored
  `nightly` becomes Beta and shows a one-time `NightlyMovedNotice`.
- **Channel plumbing** changes together: `scripts/release.py` (and `release.yml` if steps change),
  `UpdateChannel`/`UpdateChannelStore`/`ChannelDelegate`, the settings row, the Xcode configurations
  and their tests. Feed names and bundle ids are a contract between CI and the apps.

### Two apps, never each other's updates

Shepherd Nightly has its own bundle id, name (`Shepherd Nightly.app`), DMG and feed, and every feed
carries one app. Sparkle is no boundary: its installer matches the new app by the host's file name
before its bundle id, and both apps share one EdDSA key (`SPARKLE_PRIVATE_KEY`, `SUPublicEDKey`).
Keep all three guards:

- `release.py route` puts a `nightly-*` release in Shepherd Nightly's feed only through
  `Shepherd-Nightly.dmg`.
- `release.py verify-app` runs before signing and checks the bundle id, name, executable and
  `SUFeedURL` against the planned app, and the background host's LaunchAgent
  (`Contents/Library/LaunchAgents/<bundle id>.host.plist`, written by `scripts/host-launch-agent.sh`).
- `ChannelDelegate` computes the feed from the edition, not from `SUFeedURL`.

**Legacy feeds.** Older Shepherd builds read `appcast-rc.xml` or `appcast-nightly.xml`. Both are
published as the beta feed with items untagged, so those installs move to Shepherd beta or stable,
never to Shepherd Nightly. Keep writing them while such installs may exist. A tag runs the workflow
of its own commit, so tag only commits that contain the two-app split; an older one rebuilds the
legacy feeds the old way and can cut an rc. Before shipping a tag whose workflow lacks the
`appcast-publication` group, wait for other releases to finish.

### Apple silicon only

Both Mac apps and the pi engine ship arm64 only. The release build passes `ARCHS=arm64` because
SwiftPM package targets ignore the Xcode target's setting (local Xcode Release and Nightly builds can
still contain universal package products). `release.py thin-app` thins prebuilt universal binaries
and `verify-app` rejects any other slice.

`release.py publish` marks every feed item, old releases included, with
`<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>`, so Intel installs are offered
nothing. It refuses a feed with a missing, duplicate or different requirement. This needs Sparkle
2.9.0 or later (`Tests/Release` holds the pin). The feeds are unsigned (no `SURequireSignedFeed`), so
editing their XML invalidates no signature.

### Signing and notarization

- With a Developer ID, signing and notarization must succeed; missing notary credentials fail the
  release. Without one the build is ad-hoc and permanently excluded from appcasts. Without the Sparkle
  key, publication is skipped, and a later publisher can pick the release up.
- `scripts/sign-app.sh` signs inside-out, never with `--deep`, and signs the app with
  `App/Shepherd.entitlements`. Only nested apps and XPC services keep their own entitlements.
  `scripts/sign-engine.sh` signs the engine's node with `App/Engine.entitlements` as `node`. Never
  strip node.
- Developer ID items get the hardened runtime and a secure timestamp; ad-hoc builds skip the runtime
  because library validation rejects ad-hoc frameworks. The app is notarized and stapled. Beta and
  stable DMGs are too; a nightly DMG is only signed, to save a notarization wait.
- App binaries are stripped (`strip -S -x`). dSYMs are attached to each release
  (`Shepherd-dSYMs.zip`, `Shepherd-Nightly-dSYMs.zip`).
- Sentry is optional: `SHEPHERD_SENTRY_DSN` (repository variable) embeds reporting, and
  `SENTRY_ORG`, `SENTRY_PROJECT` and the `SENTRY_AUTH_TOKEN` secret enable symbol upload. The Mac app's
  symbols go up in release.yml's `symbols` job, from the published dSYMs, once the release is public. A
  missing setting or failed upload never fails a release, and a slow one can't hold the release it belongs to. A
  waiting nightly waits for the job too: at most 5 minutes once GitHub has started its runner.
- A failed dSYM zip never fails a release either.
- The Developer ID certificate goes into a temporary keychain that an `always()` step removes,
  restoring the keychain search list.

### Publishing

A Mac run is `plan` → `build` (`release-build.yml`) → `release` → `publish-appcasts` (with one retry
job), with the optional `symbols` job beside the publisher. `build` compiles repository code beside the signing keys and has only `contents: read`. Only
`release` and the publishers hold the repository write token; keep them separate.

- The build records a manifest (`release_runner.py manifest`) binding the DMG's SHA-256 to the run,
  attempt, source SHA, build number, tag and version. `release` runs `release_runner.py verify` before
  touching any tag or release. Publication never rebuilds.
- On the release Mac the package waits in `.build/release-packages/<run>-<attempt>/`; builds remove
  ones older than two days. If `release` fails, re-run the whole workflow (within the re-run limits
  under [Versions and channels](#versions-and-channels)). Re-running only the failed job raises the
  attempt number, so it finds no matching package.
- Releases upload as drafts and become public only once the DMG and its appcast record exist. A cancelled upload can
  leave a draft or a tag behind.
- Publication serializes on the `appcast-publication` concurrency group and rereads every completed
  eligible release, so a coalesced run catches up other channels. It ignores drafts and ad-hoc
  releases and fails closed on bad metadata.
- Only changed feeds are regenerated (tracked in `appcast-inputs.json` on gh-pages). It prunes old
  nightlies only after the feed push succeeds.
- The release Mac caches verified DMGs in `.build/appcast-archives/`. The private key is never cached.

### TestFlight

No push uploads the iOS client, because Apple caps uploads per day. Only the manual run on `nightly`
with `testflight=true` does, and it builds no Mac app. The plan refuses it on another ref, without
the `APP_STORE_CONNECT_*` secrets, or on a re-run (start a new run). The version is the project's
`MARKETING_VERSION` and the build number is the run number. Beta and stable tags upload nothing.

The job archives unsigned, applies the push entitlements with an ad-hoc signature, cloud-signs a
local IPA with the App Store Connect key (no `.p12`), verifies production APNs entitlements, then
uploads. It needs Xcode 27.1 or later with the iOS 27.1 SDK, not a beta. On the release Mac it uses a
temporary keychain without changing the default keychain, builds into `build-ios/`, and removes the
keychain, new provisioning profiles, key, archive and export even on failure.

`release.py retire-testflight` then waits up to 45 minutes for the new build to process and expires
all older ones; if processing fails it expires nothing. A local `--dry-run` needs the App Store
Connect key.

### The release Mac

The maintainer's self-hosted Mac (runner label `shepherd-release`, that label only) runs the whole Mac
release, TestFlight, and CI's Swift lanes ([testing](testing.md#where-ci-runs)). `retire-testflight`,
`symbols` and a tag's `plan` job (which runs the release tests) stay on GitHub's `ubuntu-24.04`.
`Tests/Release/test_ci_runner.py` holds these `runs-on` lines, and keeps `shepherd-release` out of any
Release job that could run for a pull request.

- **The guard lives on the machine, not here.** The repository is public, so a fork could name
  `shepherd-release` in an edited workflow. A job-started hook (`ACTIONS_RUNNER_HOOK_JOB_STARTED`),
  outside this repository, refuses every job except Release on a push or manual run of `nightly` or a
  `v*` tag, and `shepherd-app/shepherd`'s own `ci.yml` for a push, manual run or same-repository PR.
  Do not loosen it to fit a change here without the maintainer: it is the only thing between a fork
  and the signing keychain. A reusable workflow's `github.*` describes the caller, so
  `release-build.yml` reports `release.yml`.
- **The workspace persists** (on the Storage volume, never the startup disk, with 20 GB free).
  Checkouts there must not `git clean`; `build/`, `build-ios/`, `.build/` and pending packages survive
  between runs. The build discards products when the toolchain or shared library inputs change.
- **One job at a time.** A release waits behind a running CI lane or build.
- **If it is down**, a queued job waits up to 24 hours. Run
  `gh variable set SHEPHERD_RELEASE_RUNNER --body hosted`, cancel the waiting runs (including any
  queued publisher, which holds the `appcast-publication` slot) and start new ones
  (`gh workflow run release.yml --ref nightly`, or `--ref vX.Y.Z` for a tag with no release yet).
  Delete the variable afterwards (`gh variable delete SHEPHERD_RELEASE_RUNNER`). Hosted builds use
  `macos-26`, TestFlight `xcode-27`, `plan` and `release` `ubuntu-24.04`.
- The runner does not update itself. GitHub stops sending jobs to one that falls far behind.
- The optional `SELFHOSTED_HOSTNAME` secret only masks the machine name in public logs.

Review requests are manual (there is no `CODEOWNERS`). Require the `CI` check, not `UI diagnostics`.

## iCloud rendezvous (Fleet)

Macs on one Apple ID find each other through the user's CloudKit private database, container
`iCloud.com.bailycase.shepherd` (`FleetCloudKitStore`). macOS honors the entitlement only with an
embedded provisioning profile, so local Xcode configurations use `App/Shepherd.entitlements` and only
the release uses `App/Shepherd.icloud.entitlements`.

`release.py embed-profile` embeds the base64 profile from `DEVELOPER_ID_PROFILE_NIGHTLY` or
`DEVELOPER_ID_PROFILE_STABLE` after checking app id, container, CloudKit and expiry. A missing or
unfit profile, or an ad-hoc build, signs with the plain entitlements: a release never fails on iCloud.
`release.py verify-icloud` fails a signed app that asks for iCloud without a profile granting it,
because macOS would refuse to open it.

One-time setup per container: in the CloudKit Console's Development environment, import
`scripts/fleet-rendezvous.ckdb`, check the record types `FleetJoin` and `FleetPresence`, then Deploy
Schema Changes to Production (Developer ID builds use Production). Tests use a fake store, so verify
the real path by hand.

## Building and hardening notes

- Build Shepherd Nightly locally with the `Shepherd (Nightly)` scheme, or
  `xcodebuild -scheme 'Shepherd (Nightly)' -configuration Nightly …`.
- Nightly compiles with `-O` in per-file mode so compiler results can be reused; tagged releases use
  whole-module optimization without the compilation cache.
- **Enhanced Security** is set on the Mac target only (at project level it would push arm64e onto
  iOS). Pointer authentication stays off because libghostty and Sparkle have no arm64e slice. Its
  compile-time hardening does not reach SwiftPM package targets.
- `App/Shepherd.entitlements` must not add `platform-restrictions-string` (1 or 2): the OS then kills
  Sentry's crash handler (`EXC_GUARD` on `task_set_exception_ports`), crashing every launch with
  diagnostics on. `Tests/Release/test_app_entitlements.py` covers it. Re-add only once Sentry
  registers an identity-protected behavior.
