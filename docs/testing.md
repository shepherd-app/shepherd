# Testing

> Read when writing tests, picking a test tier, running verification, or touching CI.

Use Swift Testing only (`import Testing`, `@Suite`, `@Test`, `#expect`, `#require`), never XCTest. Name tests as behavior sentences (`deletingASpaceKeepsNestedSpaces`). Keep tests that expose real bugs wrapped in `withKnownIssue`.

## Test tiers and targets

| Tier | What runs |
| --- | --- |
| **fast** | `*UnitTests`, `Tests/Release` (Python), `Tests/Extensions/*.test.mjs`, `Tests/ShepherdIOSChecks/run.sh --fast` |
| **slow** | `*IntegrationTests`, `ShepherdPreviewTests`, `*.pi.test.mjs`, context-budget report (CI full tier) |
| **pin canary** | `*.canary.test.mjs` (runs when `scripts/pi-engine-pin.json` or `Extensions/shepherd-pi/` changes, or manual dispatch) |

| Kind | Targets | Rules |
| --- | --- | --- |
| Unit | `*UnitTests` | Pure logic, < 50 ms each. No `Process`, sockets, `SessionServer.start()`, `NSWindow`, git, timers, `Task.sleep`, or polling. |
| Integration | `ShepherdSessionsIntegrationTests`, `ShepherdAppIntegrationTests`, `DesignSurfaceKitIntegrationTests` | Real `SessionServer`, stub pi, git, off-screen windows, web views. |
| Previews | `ShepherdPreviewTests` | Off-screen light/dark PNG renders. Skipped unless `SHEPHERD_PREVIEW_DIR` is set. Text scale 1.3 requires `SHEPHERD_PREVIEW_LARGER_TEXT=1` (`check.py --larger-text`). |
| Extensions | `Tests/Extensions/*.test.mjs` | `*.test.mjs` in-process (needs `PI_PACKAGE_DIR`), `*.pi.test.mjs` real pi + fake provider, `*.canary.test.mjs` pin canary. |
| Release | `Tests/Release` | Release, engine, CI scripts, packaging, and `test_doc_links.py`. |

## Heavy and release checks

Simulators, XCUITest flows, preview PNG sweeps, and live app walkthroughs are **opt-in** (when asked, debugging visual/simulator bugs, or preparing `master`/releases). Test high-risk paths (file deletion, auth/permissions, persisted-state migrations, release scripts) on scratch data. For interactive Dev runs, see [isolation limits](plans/validation-tools.md#isolation-limits) and [build-and-run.md](build-and-run.md).

## When nightly moves

```bash
git fetch origin nightly
git merge-tree --write-tree --name-only HEAD origin/nightly   # exit 1 lists conflicts
areas() { git diff --name-only "$1" | sed -E 's#^(Sources|Tests|Packages)/##; s#^(App/iOS|ShepherdIOSChecks)/.*#iOS#; s#/.*##; s#(Unit|Integration|Preview)Tests$##' | sort -u; }
areas origin/nightly...HEAD    # yours
areas HEAD...origin/nightly    # nightly's
```

- Clean merge + no area overlap (including callers/callees in `Package.swift`; `iOS` depends on shared modules): merge without retesting.
- Otherwise rerun only the checks covering the overlap or resolved conflicts.

## Verify a change

`scripts/verify.py` diffs against `origin/nightly` (including uncommitted edits) and runs fast checks by default: unit tests, `ios/logic`, compile checks, Python/Node fast tests, and directly edited test suites. **No simulators, no auto-matched integration suites, no preview PNGs unless opted in.**

| Changed | Default (fast) | Opt-in (`--integration`, `--previews`, `--simulators`, `--full`) |
| --- | --- | --- |
| Docs | `test_doc_links.py` | — |
| `Sources/<Module>` | Module unit tests | `--integration`/`--previews`: up to 6 matched suites (`Type+Part.swift` prefers `Part`) |
| `App/iOS/<Area>` | `ios/logic` (`run.sh --fast`) + iOS compile | `--simulators`/`--platforms`/`--screens`/`--flows`: fixture app, renders, motion flow |
| `Packages/ShepherdUI`, `ShepherdSidebar`, `ShepherdViews` | Unit tests (+ iOS compile for shared iOS modules) | `--previews`/`--simulators`: preview suites + core screens |
| `ShepherdCore`, `ShepherdProtocol`, `ShepherdRemote`, `ShepherdSpeech`, `DesignSurfaceKit`, `ComposerMentions.swift` | Unit tests + iOS compile (+ `ios/logic` for first three) | `--integration`/`--previews` |
| `App/` top-level files, `AppIconNightly.icon` | Unsigned `Shepherd (Dev)` build | — |
| `Shepherd.xcodeproj`, `AppIcon.icon` | Mac + iOS app builds | — |
| `Extensions`, `scripts` | Node or Python tests | — |
| `Tests/<Target>/<Suite>.swift` | Runs that suite directly | — |

- **Flags:** `--plan` (dry-run), `--failed` (rerun failures), `--again` (ignore cached passes), `--serial`, `--integration`, `--previews`, `--simulators` (implied by `--platforms`/`--screens`/`--flows`), `--no-simulator`, `--full` (integration + previews + all Duo poses + iPad landscape + light/dark flows). Artifacts go to `.build/verify/`.
- **Cached passes (`reused`):** skipped while inputs in the check's dependency closure (`Package.swift`, Xcode project, toolchain, macOS/simulator runtimes, `SHEPHERD_*` env) are unchanged. Python/Node tests always rerun on any change.
- **Machine sharing (`scripts/machine_queue.py`):** caps concurrent heavy builds (2, or 1 if < 12 cores) and serializes per simulator device (`iphone`, `ipad`, `duo`; all three combined if < 32 GB RAM). `check.py`, `verify.py`, the simulator scripts and the iOS checks (`run.sh`) queue automatically; wrap raw commands with `scripts/machine_queue.py run build -- …` or `run simulator:ipad -- …`. Check status with `scripts/machine_queue.py status`. Never run two builds concurrently in the same checkout's `.build`.
- **Fixture app:** kept in `.build/fixture-app` and compiled again only when its sources, the iOS build or the toolchain changed.
  An `xcodebuild` wrapped this way gets the queue's job cap unless it names its own `-jobs`; Xcode's default is one per core.

## Local validation

```bash
scripts/check.py ShepherdCoreUnitTests PaneNodeTests
scripts/check.py --tier fast                                  # all *UnitTests (--tier slow for the rest)
SHEPHERD_PREVIEW_DIR=/tmp/shepherd-previews SHEPHERD_PREVIEW_ONLY=threadActivityIdle \
  scripts/check.py ShepherdPreviewTests ThreadPreviewTests    # add --larger-text for scale 1.3
python3 scripts/pi_engine.py stage                            # needed for Node tests; check.py stages for integration/preview
PI_PACKAGE_DIR="$PWD/.build/pi-engine/Resources/pi-engine" NODE="$PWD/.build/pi-engine/Helpers/node" \
  python3 scripts/node_tests.py fast                          # fast | pi | canary | all
python3 scripts/release_tests.py                              # all Python release tests
python3 -m unittest discover -s Tests/Release -p 'test_doc_links.py'
```

- Always use the staged Node (older system Node may lack TypeScript transform mode). Test Shepherd RPC via the [adapter](pi-engine.md#launch-and-ownership), not upstream CLI canaries.
- **Why `scripts/check.py` over `swift test`:** builds only the target and its dependencies, skips rebuilds when unchanged (`--rebuild` forces), queues builds across worktrees, caps concurrency (4 for integration/preview, 1/core for unit), splits ≥ 8 preview suites across up to 3 isolated processes, samples+kills hung tests after 10 min silent, keeps display awake with `caffeinate` for AppKit suites, and prunes stale worktree `.build` dirs when < 40 GB free (`scripts/build_storage.py`). Never run unfiltered `swift test -j 4`.
- **Named validation gates (`scripts/validate.py --case <name>`):** save evidence to `.build/validation/`.
  - `c-state`: legacy `state.json` compatibility.
  - `c-auth`: host socket refusal corpus.
  - `c-settings`: every settings write path.
  - `c-wire`: codec + scratch host request sequences.
  - `c-launch`: 150 synced checkouts under launchd's 256-FD limit.
  - `changes-review`, `seeded-thread-rename`, `scroll-owner`, `scroll-stability`: targeted behavioral gates.
  - Re-baseline deliberate changes with `scripts/regenerate_golden.py c-wire|c-state` (sets `SHEPHERD_REGENERATE_GOLDEN=1`); every changed row must trace to a named commit.

A third golden, `evals/surface.json`, is what a Claude Code thread is given (instructions, tools, command shell). After a
deliberate change to one of those, run `scripts/regenerate_golden.py eval-surface`, and score it with the
[evals](../evals/README.md).

## Harness tests

- `HarnessSwitchTests` (handoff/failed starts), `HarnessPeerTests` (cross-harness messaging), `HarnessCatalogTests`, `HarnessInstallerTests`. `ManagedKestrelTests` compiles only with `SHEPHERD_MANAGED_ENGINES=1`.
- **Codex:** uses `stub-codex.py` and loopback `CodexReleaseServer`; `CodexEndToEndTests` runs the real `shepherd-codex-adapter`. No real turns or npm calls.
- **Antigravity:** uses `StubAgy` (`Resources/stub-agy.py`, unsigned — pass a permissive verifier) and loopback `AntigravityReleaseServer`. Passing stub tests does not prove live `agy` behavior.
- **Real Pi switch tests:** `SHEPHERD_ENGINE_SMOKE=.build/pi-engine scripts/check.py ShepherdSessionsIntegrationTests HarnessSwitchEngineTests`.
- **Managed Dev rollback:** serve a local signed catalog via `python3 scripts/private_catalog.py --kestrel /path/to/ShepherdKestrelRuntime`, then run:

```bash
SHEPHERD_MANAGED_ENGINES=1 SHEPHERD_TEST_CATALOG="$url" SHEPHERD_TEST_PUBLIC_KEY="$key_path" \
  python3 scripts/check.py ShepherdSessionsIntegrationTests ManagedCatalogSmokeTests --verbose
```

## Simulator renders

- `bash Tests/ShepherdIOSChecks/run-simulator.sh --platform <iphone|ipad|duo> -o <dir> <screen>...` (`--list` lists screens).
- Reuses the shared `Shepherd Verify` device (`--set <dir>` for a clean disposable set; `-d <udid>` for a specific device). Duo poses (`-f`) require Xcode 27.1+ (SwiftUI 8.0.85+).
- **UI motion flows:** `bash Tests/ShepherdIOSChecks/run-ui-flows.sh [-c duo-open,duo-book,duo-closed,ipad-landscape,ipad-portrait] [-s light|dark] [-f SidePaneToggle,…]` (Xcode 27.1). Detects layout shifts, blinks, blank frames, and stalls (~5 min per config/scheme; ~1 h all). Pose flows run per Duo display (`-D 1` outer, `-D 3` inner).

## Test helpers and rules

Unit targets may import `ShepherdTestKit`; integration/preview targets import `ShepherdTestSupport` (re-exports `ShepherdTestKit`).

- **Helpers:** `ScratchServer` (call `useRealPeerCheck()` to test PID checks; pass per-test `PiSetup` for exact Projects listings), `StubPi.command` / `StubPi.installAsEngine()` (`Resources/stub-pi.py`), `makeScratchDirectory()` (short path for 104-byte `sun_path`; pass `on: .system` for `/private/var` aliasing tests), `LoopbackServer`/`DevServerFixture`, `eventually`/`eventuallyOnMain` (never fixed sleeps), `AppHarness`, `SHRenderProbe.tick(...)` (count budgets in `ListPerformanceTests`), `Preview.render`/`Preview.renderMatrix` (drive from real producers).
- **Process-wide isolation:** never call `setenv`, `unsetenv`, `signal`, `chdir`, or `umask` in tests. `ShepherdTestIsolation` (Node: `Tests/Extensions/hermetic-env.mjs`) redirects `HOME`, support dir, pi/hooks homes, `ZDOTDIR`, git config, and stubs `gh`/`pi`/`SHEPHERD_PI_ENGINE`. Use `ScratchDefaults()`, never named `UserDefaults` suites. Tests needing process-wide state must use exit tests (`await #expect(processExitsWith: .success) { await recordingErrors { … } }`).
- **No focus / input stealing:** off-screen borderless windows (`x: -30_000`, `orderBack`); never `makeKey`, `orderFront`, or posted events. Never touch user state or a running Shepherd.
- **Time limits:** integration/preview suites use `.integrationTimeLimit` (2 min; use async waits, `blocking`, `testHop`). `@MainActor` suites use `.mainActorExclusive` (never combine with `.timeLimit`). Suites must be independent (previews split across processes). `.timingSensitive` can be disabled with `SHEPHERD_TIMING_TESTS=0`; never use it to hide a missing condition wait.
- **Opt-in suites:** `SHEPHERD_LIVE_MODEL` (real model), `SHEPHERD_ENGINE_SMOKE` (`EngineSmokeTests`/`EngineThreadTests` on pin bumps), `SHEPHERD_PERF_REPORT=1` (`InteractionCostReport`), `python3 scripts/test-browser-persistence.py` (macOS 27+).
- **Pressing controls (`ControlPress`):** accessibility trees are process-wide, so run in exit tests with `AccessibilityNode.enable()`, `OffscreenWindow`, `completingScenario` / `expectScenarioCompleted` (see `ModelSettingsPopoverTests`). Supports `window.press("Label", in: "Group", nth:, role:)`, `ControlPress.undersized(_, minimum: .desktop|.touch)`, and `ControlPress.perform("Action", onLabelContaining:, under:)`.

## CI

CI runs on PRs to `master`, pushes to `master`, and manual dispatch. **PRs to `nightly` run no CI.** `scripts/ci_plan.py` selects the tier:

- **full** (every CI event): fast tier + integration + previews across 4 lanes + real-pi Node tests (text scale 1).
  In CI the previews run through `check.py --results`, so they split across processes there too, with less room kept free than on a Mac someone is using (one process on a hosted runner, which has too few cores). Every other target runs in one `swift test` process.
- **larger-text** (`-f larger_text=true`): adds text scale 1.3 previews.
- **pin canary**: on `pi-engine-pin.json` or `Extensions/shepherd-pi/` changes, or manual dispatch.
- **UI diagnostics** (`diagnostics=ui`): slow UI suites only, reports `UI diagnostics` (not `CI`).
- Docs/template/xcodeproj-only changes skip Swift tests. Context-budget check reports without failing.

### Where CI runs

- Swift lanes run on the self-hosted Mac (`shepherd-release`, [releases.md](releases.md#the-release-mac)) for Vision OCR, Reduce Motion off, and speed; non-Swift jobs run on `ubuntu-24.04`.
- Only same-repo pushes, manual runs, and PRs run on `shepherd-release` (enforced by the runner's external job-started hook); fork PRs use hosted `xcode-27`.
- Lanes serialize on one machine (90 min limit/lane excluding queue wait), share `.build` (discarded < 20 GB free), and never hold signing keys. To prioritize a release, cancel queued CI lanes.
- **Fallback if mini is offline:** `gh variable set SHEPHERD_CI_RUNNER --body hosted`, cancel/rerun queued lanes, then `gh variable delete SHEPHERD_CI_RUNNER` when back.
- **Toolchain:** mini uses `/Applications/Xcode-27.1.0.app` (Swift 6.4); hosted uses Xcode 27.2. (Swift 6.3 overflows test stacks.)
- **Flakes & OCR skips:** failed Swift tests retry once (`scripts/ci_flaky.py`); flaking in 2 of the last 5 runs fails CI. Crashed modules retry whole. OCR tests (`.needsTextRecognition` / `TextRecognition.require()`) skip where Vision can't read text unless `SHEPHERD_REQUIRE_OCR=1`.
