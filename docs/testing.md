# Testing

> Read when you write or change a test, pick a test tier, or touch CI.

Swift Testing only (`import Testing`, `@Suite`, `@Test`, `#expect`, `#require`), never XCTest.
Tests come in three CI tiers (see [CI](#ci)) and, within Swift, in kinds. Use `--filter` to select the
affected suite or test, or a target for broader coverage.

| Tier | What runs | Where |
| --- | --- | --- |
| **fast** | Every `*UnitTests` target, `Tests/Release` (Python), the Node tests that do not launch pi (`Tests/Extensions/*.test.mjs`), the deterministic iOS checks (`Tests/ShepherdIOSChecks/run.sh --fast`) | inside the full tier; locally with `ci_plan.py --tier fast`; minutes |
| **slow** | The integration targets and previews, the Node tests that launch a real pi (`*.pi.test.mjs`), the context-budget report | pull requests into `master`, pushes to `master`, manual runs, a `full-ci` label |
| **pin canary** | pi's own upstream behaviour at the pinned version (`*.canary.test.mjs`) | only when `scripts/pi-engine-pin.json` or `Extensions/shepherd-pi/` changes, or by manual dispatch |

| Kind | Targets | What belongs there |
| --- | --- | --- |
| Unit | `*UnitTests` | Pure logic: models, parsers, projections, presentation, keybindings. No `Process`, sockets, `SessionServer.start()`, `NSWindow`, git, timers, `Task.sleep` or polling. Well under 50 ms each. |
| Integration | `ShepherdSessionsIntegrationTests`, `ShepherdAppIntegrationTests`, `DesignSurfaceKitIntegrationTests` | A real `SessionServer`, the stub pi, git, off-screen windows, web views. |
| Previews | `ShepherdPreviewTests` | Off-screen renders of every surface, light and dark, as PNGs. Skipped unless `SHEPHERD_PREVIEW_DIR` is set. The larger-text pass (text scale 1.3) renders only with `SHEPHERD_PREVIEW_LARGER_TEXT=1` (`check.py --larger-text`, and a manual CI run with `larger_text`). |
| Extensions | `Tests/Extensions/*.test.mjs` | The bundled pi extensions. The tier is in the file name: `*.test.mjs` is fast (loads the extensions in the test's own process against stand-ins, needs the pi package in `PI_PACKAGE_DIR`), `*.pi.test.mjs` is slow (launches a real pi, or the real engine, against a fake provider), `*.canary.test.mjs` is the pin canary. |
| Release | `Tests/Release` (Python `unittest`) | `scripts/release.py`, `pi_engine.py`, `ci_plan.py`, `ci_flaky.py`, packaging checks and the doc-link guard. |

Reuse coverage that protects the affected behavior. Add or extend tests for new behavior or
an unprotected regression; behavior-preserving refactors need no new tests just because code moved.
Pure logic belongs in unit tests; server mutations, process lifecycles, sockets, remote protocols
and git flows belong in integration tests. New `SessionServer` mutations need integration tests;
protocol changes keep consumer and round-trip coverage. Visible changes get affected previews in
both appearances. Name a test as a sentence of the behavior (`deletingASpaceKeepsNestedSpaces`).
A test that finds a real bug stays, with the failing part in `withKnownIssue`.

## Feature acceptance

For changed user-facing behavior, the builder first exercises the affected flow. Then give a fresh agent the agreed brief, design, candidate revision, resettable fixture and safe launch instructions. Do not fork the builder's context or provide a walkthrough.

- Before launch, establish that the app, host, preferences and data are isolated from the user's session. See [isolation limits](plans/validation-tools.md) and [build instructions](build-and-run.md). There is no general disposable Mac app launch recipe in this repo today. The Dev bundle ID and a fresh `SHEPHERD_SUPPORT_DIR` alone do not isolate preferences or credentials. Without a proven isolated environment, use off-screen tests for what they cover, record Mac app operation as `not run`, and hold landing. Do not take focus or post input to the user's desktop.
- From a user's starting point, find the control, perform the action and check the visible result on each scoped platform. Try relevant recovery paths. Compare affected states with the design in light and dark and at relevant window sizes or device poses. Record where the journey stalls; for speed claims, compare action-to-visible-result measurements on representative data against the agreed target or a like-for-like baseline.
- After discovery, record the clean candidate SHA, fixture identifier, reset and launch commands, actions taken, platform, configuration, expected and observed result, and `pass`, `fail` or `not run` per criterion. Attach safe evidence (fixture screenshots, measurements or a short reproduction). Builds and previews cannot establish an interaction nobody exercised. Fix failures and independently retry affected flows on the final candidate. Hold landing if a required outcome fails or can't be exercised safely.

## Verify a change

`scripts/verify.py` turns the diff against `origin/nightly` (uncommitted work included) into the checks it needs, and runs them one at a time:

| Changed | Checks |
| --- | --- |
| docs | the link guard |
| `Sources/<Module>` | that module's unit tests, and up to six integration and six preview suites that mention the types it declares |
| `App/iOS/<Area>` | the iOS logic checks, one build, the area's fixture screens in light and dark on iPhone, iPad and Duo (closed and open), and the area's motion flow if it has one |
| `Packages/ShepherdUI`, `Sources/ShepherdSidebar` | the unit and preview suites, and the core screens on every platform |
| `Extensions`, `scripts` | the Node or Python tests |

It prints what it left out. `--full` adds every Duo pose, iPad landscape and the default motion flows in both appearances; `--platforms`,
`--screens` and `--flows` choose by hand; `--no-simulator` stays on the Mac. Logs, screenshots and recordings are in `.build/verify/`.
A pass means the screen rendered and its fixture checks held, so open the screenshots. It does not replace [feature acceptance](#feature-acceptance).

**Sharing the machine.** `scripts/machine_queue.py` allows one heavy build and one simulator at a time across every checkout, gives a build half the
cores at low priority, and waits up to five minutes when something else has overloaded the Mac. `check.py`, `verify.py` and the simulator scripts take
their turn by themselves; wrap anything else: `scripts/machine_queue.py run build -- xcodebuild …`. A run can wait a while for its turn,
so give it a terminal or a long timeout. If it is cut off, start it again: checks that passed on the same files are kept.

## Local validation

Run the smallest selection that protects the affected behavior. These are independent examples,
not a checklist; replace the suite, test or file with the one relevant to the change:

```bash
scripts/check.py ShepherdCoreUnitTests PaneNodeTests
scripts/check.py --tier fast        # every *UnitTests target; --tier slow for the integration targets and previews
SHEPHERD_PREVIEW_DIR=/tmp/shepherd-previews SHEPHERD_PREVIEW_ONLY=threadActivityIdle scripts/check.py ShepherdPreviewTests ThreadPreviewTests
SHEPHERD_PREVIEW_DIR=/tmp/shepherd-previews scripts/check.py ShepherdPreviewTests LogicalProjectPreviewTests --larger-text   # also text scale 1.3
python3 scripts/pi_engine.py stage   # for Node; check.py stages it itself before an integration or preview target
PI_PACKAGE_DIR="$PWD/.build/pi-engine/Resources/pi-engine" NODE="$PWD/.build/pi-engine/Helpers/node" python3 scripts/node_tests.py fast   # or pi, canary, all
PI_PACKAGE_DIR="$PWD/.build/pi-engine/Resources/pi-engine" .build/pi-engine/Helpers/node --test Tests/Extensions/instructions.test.mjs
python3 -m unittest discover -s Tests/Release -p 'test_doc_links.py'
```

Use the staged Node locally: older Node versions may lack the TypeScript transform mode some extension tests need. `scripts/node_tests.py <fast|pi|canary|all>` runs a tier of `Tests/Extensions`.
CI uses `pi_engine.py stage-sdk` for the stock package. Test Shepherd RPC through the
[adapter](pi-engine.md#launch-and-ownership); upstream CLI canaries don't exercise it.

`scripts/check.py <TestTarget> [filter]` builds only that test target (its folder under `Tests/`)
and its dependencies, then runs it with the filter. `swift test --filter` builds every test target
first: about twice the CPU of the app unit target alone, cold. The script holds a per-user lock,
so builds from several worktrees queue instead of competing for every core; a whole integration or
preview suite (no filter) queues the same way while it runs. When no file has changed since the
target last built, it skips the build and the queue (`--rebuild` builds anyway). It runs at most 4
integration or preview tests at once, or one unit test per core; Swift Testing's default is no limit.
It prints errors,
failing tests and the run summary (`--verbose` prints everything). Validate once edits settle, not
after each one. Check that the summary counts the tests you meant to run.
Use [Xcode](build-and-run.md) when the change needs app-level validation, not as a test prerequisite.
Docs-only changes need the applicable docs guards, not Swift builds or tests.

The five rebuild checks each run one filtered suite and save evidence under `.build/validation/`. Each exits
non-zero on failure. `c-launch` is an optional diagnostic, not a required gate.

To re-baseline `c-wire` (codec section) or `c-state` after a deliberate change, run
`scripts/regenerate_golden.py c-wire` or `scripts/regenerate_golden.py c-state`. It runs the golden's
unit test with `SHEPHERD_REGENERATE_GOLDEN=1`, which writes the fixture instead of comparing. Review the
fixture diff: every changed row must come from a commit you can name.

| Case | What it holds |
| --- | --- |
| `c-state` | the `state.json` shapes earlier builds wrote still load and rewrite as recorded |
| `c-auth` | the host sockets' refusal corpus |
| `c-settings` | every settings write path |
| `c-wire` | the codec and the request sequences of a scratch host |
| `c-launch` | a scratch host starts under launchd's 256-descriptor soft limit with 150 synced checkouts (30 with a worktree). From host start it answers `host.sock` within 20 s and answers again after Fleet's first scan within 30 s. It checks TCP isolation and descriptor samples, then repeats startup from the oldest `state.json` shape, rebased into scratch. |

`c-launch` was red on `nightly` until the Fleet watcher fix (#884) and the index watcher fix (#880)
merged. Fleet's file watcher opened a descriptor per watched file for every file it added, so a host with 150 synced checkouts
ran out of descriptors and indexed none of them. #879 (start Fleet after `host.sock`
binds) is not merged: once it is, `HostLaunchTests` must pass `startFleet: true` to `SessionHost.run`, as `ShepherdHost.main` will;
without it the test fails on "the index never reached every checkout".

`c-launch` requires a baseline and fresh samples at index readiness and after the first scan. Both counts must stay below 256,
with growth of at most two descriptors per synced space. It fails on a sampled peak within 32 of the limit, a sampled
`open()` probe reporting `EMFILE` or `ENFILE`, or evidence of a TCP listener. Samples can miss spikes between ticks. The host
keeps Bonjour and iCloud lookup off. Run `python3 scripts/validate.py --case c-launch` to opt in.

The child stops when the test process exits, its own deadline expires, or the test writes its `stop` file. Bounded controls
check that both the workspace and child isolation root are gone after each early stop. The test never signals the host by PID.

An unfiltered `swift test -j 4` now finishes in about an hour. It currently reports roughly 900 to
1,000 failures; most of those tests pass when run alone. For PR work, use filtered runs and the
applicable `scripts/validate.py --case` gates. Expand to a whole tier (`--filter UnitTests` or
`--filter IntegrationTests`) when needed. The [CI planner](#ci) picks the tier.
Opt-in suites such as previews stay gated.

## Harness tests

`HarnessSwitchTests` covers thread handoff and failed starts; `HarnessPeerTests` covers messaging
between harnesses. For conversation transfer and mid-run switches with real Pi, use the opt-in suite:

```bash
SHEPHERD_ENGINE_SMOKE=.build/pi-engine scripts/check.py ShepherdSessionsIntegrationTests HarnessSwitchEngineTests
```

`HarnessCatalogTests` and `HarnessInstallerTests` cover catalog validation and runtime installation
without a managed app. `ManagedKestrelTests` compiles only with `SHEPHERD_MANAGED_ENGINES=1`.
For [private managed Dev](build-and-run.md) rollback tests, `python3 scripts/private_catalog.py
--kestrel /path/to/ShepherdKestrelRuntime` packages staged Pi and a standalone Kestrel helper.
It serves a signed loopback catalog. In an isolated test session, `SHEPHERD_TEST_CATALOG` takes
the printed URL and `SHEPHERD_TEST_CATALOG_KEY` the base64-encoded contents of the printed
public key file. Both versions reuse each harness's binary: this tests version selection, not
compatibility between upstream releases. To run the archive smoke test without opening the app,
keep the server running and pass its URL and the **path** of the public key (not the base64 value):

```bash
SHEPHERD_MANAGED_ENGINES=1 SHEPHERD_TEST_CATALOG="$url" SHEPHERD_TEST_PUBLIC_KEY="$key_path" \
  python3 scripts/check.py ShepherdSessionsIntegrationTests ManagedCatalogSmokeTests --verbose
```

Verify `eachRuntimeCanRunAloneAcrossAnUpdate` ran rather than skipped. The test starts each
installed runtime with a scratch home; it does not sign in or contact a model provider.

## Simulator renders

`bash Tests/ShepherdIOSChecks/run-simulator.sh --platform <iphone|ipad|duo> -o <dir> <screen>...`
renders fixture screens headless and saves light and dark PNGs (`--list` prints the screens).
It reuses one `Shepherd Verify` device per platform, as the motion flows and `verify.py` do, because a new simulator's first
boot is its most expensive. Add `--set <dir>` (or `SHEPHERD_SIMULATOR_SET`) only when a run needs a clean device: it is created there
and deleted afterwards. `-d <udid>` uses another device that exists. Each platform renders on the newest
installed runtime that has its device, and Duo poses (`-f`) need Xcode 27.1 or newer (`DEVELOPER_DIR=…`,
SwiftUI 8.0.85+). A platform whose device cannot be created prints `not run` and is skipped.

## UI flows (motion)

`bash Tests/ShepherdIOSChecks/run-ui-flows.sh [-c duo-open,duo-book,duo-closed,ipad-landscape,ipad-portrait] [-s light|dark] [-f SidePaneToggle,…]`
drives the fixture app with real XCUITest taps (`Tests/ShepherdIOSChecks/UIFlows`, Xcode 27.1) while `simctl io recordVideo` records the screen;
`FlowAnalysis/analyze-flow.swift` (AVFoundation) then finds layout shift, blinks, blank frames and stalls frame by frame, and exits 1 on any.
The still renders above cannot see motion. All configs take about 1 hour; one config and scheme about 5 minutes.
`-f NavigationFlows/PoseThread,…` runs the navigation flows (sidebar, destinations, push and pop, widths, rotation, the Duo's pose changing under the open
app: a flow asks the script's loop to sweep the hinge). The simulator records one display at a time: a pose flow is run once per Duo display (`-D 1`
outer, `-D 3` inner) and each step is analyzed on the display its window ends on.

## Helpers

Unit targets may use `Tests/ShepherdTestKit` (no Shepherd dependency): `ScratchDefaults`,
`makeScratchDirectory()`, `Locked`, `CommandFailure`, `TestProcess`.
Integration and preview targets use `Tests/ShepherdTestSupport`, which re-exports it:

- `ScratchServer`: a real `SessionServer` on scratch paths that records every broadcast state. It
  lets a raw `ExtensionClient` speak as any agent (`extensionPeerCheck`); a test of the identity
  rule itself calls `useRealPeerCheck()` and runs stub pis. Tests asserting an exact Projects
  listing pass a per-test `PiSetup`, since the shared home collects other suites' session headers.
- `StubPi.command`: `Resources/stub-pi.py`, a scripted `pi --mode rpc` driven by prompt keywords
  (`ask`, `select`, `hang`, `die`, `big`, `slow`, `tools:N`, …). `STUB_PI_*` variables seed a long
  history, delay or fail its boot, or make it speak on the extension socket as an agent.
  `StubPi.installAsEngine()` installs it as `SHEPHERD_PI_ENGINE` for code that launches pi the
  way the app does; launches are recorded in `TestProcess.piLaunches`.
- `makeScratchRepo()` and `git(_:in:)`: a repository with one commit; a failing call throws
  `CommandFailure` with git's stderr.
- `makeScratchDirectory()`: a short `mkdtemp` path, because `sun_path` caps socket paths at 104 bytes.
- `LoopbackServer`, `DevServerFixture`: a loopback stand-in for a host's dev server in tunnel and
  browser tests. Never the network.
- `eventually("what", …)` and `eventuallyOnMain`: named 10 ms polls that throw `WaitTimeout` saying
  what never happened. Never sleep a fixed amount.
- `AppHarness`: the Mac app's stores and views as the client of a scratch server served as `Shepherd --host` serves (`ShepherdHost.Services`) over a real `host.sock`, with a per-harness pi home.
- `OffscreenWindow`, `ControlPress`: an off-screen window and a press through the accessibility
  tree (below).
- `ScrollTrace`: a thread's scroll view recorded as it changes, for scroll-rule tests.
- `SHRenderProbe.tick("sidebar.row")` at the top of a row's `body` counts row bodies; the
  `ListPerformanceTests` budgets read it. Counts hold on a busy runner; timings don't, so budgets
  are counts.

Previews: each domain has a suite in `Tests/ShepherdPreviewTests` (`ThreadPreviewTests`,
`NavigationPreviewTests`, `AgentsPreviewTests`, `ReviewPreviewTests`, `SettingsPreviewTests`,
`DesignPreviewTests`, `PreviewTests` for the rest). A suite's render-only surfaces are one parameterized
`everySurfaceRenders` test; `SHEPHERD_PREVIEW_ONLY=<words>` renders only the surfaces whose test name has one of
them. `Preview.render` draws light and dark;
`Preview.renderMatrix` adds text scale 1.3 in the larger-text pass only (`Preview.largerText`; loop over
`Preview.textScales` when a test sets the scale itself). `PreviewWorkspace` serves its workspace as a host and
draws the view model as its client; the `localHost*` previews assert what the host holds (threads, notices,
Projects) is what the app shows. Drive a preview from the real producer (a store, an
extension's output, a formatter), not strings copied from a design.

## Rules

**Process-wide state is set once, never by a test.** No `setenv`, `unsetenv`, `signal`, `chdir`
or `umask`. `Tests/ShepherdTestIsolation` (linked through `ShepherdTestKit`) points the support
directory, Shepherd's pi home, a decoy standalone pi home (`SHEPHERD_YOUR_PI`, which Shepherd
never reads), `HOME`, the hooks home (`SHEPHERD_HOOKS_HOME`), `ZDOTDIR` and git's global config at a
scratch root before any test runs, so no pi, Kestrel, node or hook a test starts reads the user's
`~/.claude`, `~/.codex` or `~/.pi` (`Tests/Extensions/hermetic-env.mjs` does the same for the Node tests), puts stand-ins for `gh` and `pi` that refuse to run first on `PATH`, and sets
`SHEPHERD_PI_ENGINE` to a stub that refuses until a test installs over it. A target depends on
`ShepherdTestKit` whenever the code it tests can reach the support directory, pi's directory,
`UserDefaults`, the drop directory or a shell. Otherwise pass state in (`PiSetup`,
`ShepherdPaths.supportDirectory(environment:)`). A store that takes `UserDefaults` gets
`ScratchDefaults()`, never a named suite (cfprefsd writes it back under `~/Library/Preferences`).
A test that needs process-wide state anyway runs as an exit test
(`await #expect(processExitsWith: .success) { … }`) wrapped in `recordingErrors`.

**Tests never take the user's focus or drive their mouse or keyboard.** Windows sit off-screen
(`x: -30_000`), borderless, `orderBack`; never `makeKey`, `orderFront` or a posted event. Nothing
touches the user's support directory, preferences, pi configuration, `~/.agents` or a running Shepherd.

**Time limits.** Integration and preview suites carry `.integrationTimeLimit` (two minutes per
test). Swift Testing records an issue and requests cancellation from the cooperative pool. It
cannot interrupt a blocking call or report on time if that pool is starved. Use async waits;
use `blocking` when testing an API that must block, and `testHop` to access queue-owned
state from an async test. `@MainActor` suites carry `.mainActorExclusive` instead and never
a `.timeLimit` beside it: that clock also runs while the test waits for the main thread.
`.serialized` orders tests within a suite and isolates nothing; every suite of a target shares
one process.

**Timing-sensitive tests** (`.timingSensitive`: motion frame sampling, wall-clock budgets) run
everywhere, CI included; `SHEPHERD_TIMING_TESTS=0` turns them off on a machine too slow for them. CI
retries a failed test once by itself and reports a pass on the retry as FLAKY (see [CI](#ci)). Never
mark a test timing-sensitive to hide a short wait; give it a condition to wait on.

**Opt-in runs.** `SHEPHERD_LIVE_MODEL` runs the use-case suite against a real model.
`SHEPHERD_ENGINE_SMOKE` runs `EngineSmokeTests` and `EngineThreadTests` against the shipped engine
(run both and the extension tests on every pin bump). `SHEPHERD_PERF_REPORT=1 … --filter
ListPerformanceReport` prints list timings; `SHEPHERD_BENCHMARK=1` the data-path benchmarks.
`python3 scripts/test-browser-persistence.py` runs the Browser's disk-persistence checks
(macOS 27+).

## Pressing a control

`ControlPress` finds a control in the window's accessibility tree by label and runs its press
action, as VoiceOver does; nothing is posted. SwiftUI only builds that tree while an assistive
client is attached, and attaching is process-wide, so each scenario is an exit test:

```swift
@Test func pauseSendsPause() async {
    await #expect(processExitsWith: .success) { await recordingErrors { try await Self.pausing() } }
}
@MainActor static func pausing() async throws {
    AccessibilityNode.enable()
    let window = OffscreenWindow(size: size, dark: true, MyView(model: model))
    defer { window.close() }
    try window.press("Pause")        // by accessibility label; role defaults to AXButton
    try await eventuallyOnMain("the host to be asked to pause") { model.requests == [.pause] }
}
```

`press("Fast", in: "Speed")` scopes to a group, `press("Edit", nth: 1)` picks among equals,
`press(_, role:)` chooses a role. A missing, disabled or hidden control throws a
`ControlPressError` listing every control the window offers. `window.controls()` lists them with
frames; `ControlPress.undersized(_, minimum: .desktop)` (24pt) or `.touch` (44pt) names those too
small. A combined row's hover buttons are its accessibility actions:
`ControlPress.perform("Reply", onLabelContaining: "reviewer", under: host)`. Run the body with
`completingScenario` and check `expectScenarioCompleted` in the parent, since a child that exits
early with status 0 also passes. `ModelSettingsPopoverTests` is the worked example.

## CI

Pull requests into `master`, pushes to `master` and manual dispatch run CI; nothing runs on a
schedule. `master` is the default and release branch. Pull requests into `nightly` run no CI: nightly is meant to
change fast, so run the affected checks locally before merging. CI's Swift lanes run on the owner's Mac mini (below); every other CI job
runs on GitHub's `ubuntu-24.04`. Release's Mac build, appcast publishing and TestFlight jobs run on the same runner
(label `shepherd-release`, see [releases](releases.md)). `Tests/Release/test_ci_runner.py` checks the labels.

### Where CI runs

The Swift lanes (`swift tests (<lane>)`) run on the release runner on the owner's Mac mini (label
`shepherd-release`), the same runner that builds releases. GitHub's hosted Macs can't run Vision OCR, so those tests
skip there. They start with Reduce Motion on, run slower, and are sometimes slow to arrive. On the mini the OCR probe
passes, so the OCR tests run.

- **Only Shepherd's own runs.** The repository is public, and a runner on the owner's Mac must never run a fork's
  code. `ci.yml` sends a lane to `shepherd-release` only for a push, a manual run, or a pull request whose
  head branch is in `shepherd-app/shepherd`. Pushing such a branch takes write access. A fork's pull request runs
  its lanes on GitHub's `xcode-27`. A fork can edit `ci.yml`, so that fence only routes honest runs. The guard is the
  runner's job-started hook, which lives in the Nix store on the mini, out of the repository's reach. Before any step
  runs, it refuses every job except Release (`release.yml` for a push or manual run of `nightly` or a `v*` tag) and
  `ci.yml` of `shepherd-app/shepherd` for those events. It reads a pull request's head repository from the event file
  GitHub sent, not from its text.
- **Away from the signing keys.** CI's workflow never runs `security` or signs anything (pi's helper is signed ad
  hoc), and its jobs get none of Release's signing secrets. Release imports its keys into a keychain it creates for
  the job and deletes afterwards, and the runner runs one job at a time, so a CI job never runs beside that keychain.
- **One machine, lanes in turn.** The runner takes one job at a time, so a full run's four lanes queue and run one
  after another. Each keeps its own check name, per-module runs, retry, flaky record and artifacts. They share the
  workspace's `.build`, so only the first lane of a run compiles much. The mini uses no Actions build cache. The
  90-minute limit is per lane and doesn't count time spent waiting for the runner.
- **Releases wait behind CI.** A release queued behind CI starts when the current lane ends, or after the whole run
  if the remaining lanes are queued first. To let a release go first, cancel the CI run
  (`gh run cancel <run-id>`) and re-run it after the release. To keep CI off the mini for a while, use the fallback
  below.
- **Shares Release's workspace.** Both workflows check out into the same folder on the Storage volume, and Release
  keeps its build there between runs. A CI job removes every other file an earlier job left, but keeps CI's `.build`
  and Release's `build/`, `build-ios/`, and the package and appcasts its next job reads (`.build/release-packages`,
  `.build/appcast-archives`). The job runs with `TMPDIR` inside the runner's temp folder, which the runner empties
  after each job, and the runner stops any process the job started. Under 20 GB free on that volume, the job
  discards CI's `.build`, and fails if that is not enough. Crash reports are moved into the job's artifact. The iOS
  checks' `/tmp` build is removed. Reduce Motion is turned off for the tests and put back as it was at the end. The
  tests open windows on the mini's screen.
- **Fallback.** The repository variable `SHEPHERD_CI_RUNNER=hosted` sends every lane back to GitHub's `xcode-27`
  (`gh variable set SHEPHERD_CI_RUNNER --body hosted`). Delete it to return
  (`gh variable delete SHEPHERD_CI_RUNNER`). A lane already queued for `shepherd-release` keeps waiting (up to 24
  hours), so cancel and re-run the run after changing the variable. Use it when the mini is offline.
- **Toolchain.** The mini builds with `/Applications/Xcode-27.1.0.app` (Swift 6.4), GitHub's image with Xcode 27.2;
  the runner's own default is the Xcode that builds Release. Swift 6.3 overflows a test thread's stack. The runner's
  `PATH` puts Nix's Python first, because macOS's `/usr/bin/python3` is 3.9.

`scripts/ci_plan.py` picks the tier from the event and the changed paths:

- **fast**, which no CI event picks any more (`--tier fast` still plans it): one macOS lane runs the unit targets and the
  deterministic iOS checks (`run.sh --fast`: every check but the pairing handshake, against loopback
  hosts; not rendered UI), and Ubuntu runs the Python tests and portable fast Node tests. The Mac also runs the Node tests that require Shepherd's native MCP helper, building that helper even on plans without Swift tests. A change that no Swift build
  reads (docs, templates, the Xcode project) runs no Swift.
- **full** for pull requests into `master`, pushes to `master`, manual runs and the `full-ci` label: the fast tier plus every
  Swift integration suite and preview on four lanes, and the Node tests that
  launch a real pi. The pixel-scanning suites in `ci_plan.DEEP` run here, and alone on the manual UI
  diagnostics dispatch. Previews render light and dark at text scale 1.
- **larger-text** for a manual run with `larger_text` (`gh workflow run ci.yml --ref <branch> -f larger_text=true`): the full
  tier, with the previews' larger-text pass (text scale 1.3) as well.
- **pin canary** when `scripts/pi-engine-pin.json` or `Extensions/shepherd-pi/` changes, or when a manual
  dispatch asks for it: the `*.canary.test.mjs` files against the pinned pi.

The context-budget check (`scripts/context_budget.py --check`) runs in the slow Node job as a step that
reports and never fails the run.

**Flaky tests.** A failed Swift test is retried once by itself (`scripts/ci_flaky.py`, reading
`swift test --xunit-output`). One that fails again is a failure. One that passes is listed as `FLAKY (passed on
retry)` in the job summary and in a `flaky-<lane>` artifact. A test that flaked in this run and in an earlier
run of the same lane (two of the last five) fails the run; `master` pushes keep that
record in the Actions cache. Fix a flaky test or delete it; do not tolerate it. A lane runs `swift test` once per test module,
because SwiftPM writes no results at all when one module's process crashes. A module that crashes is retried
whole and reported as `<Module> (crashed)`; its crash report is in the lane's log artifact.

**Tests that read the screen.** Vision text recognition (OCR) does not work on GitHub's hosted macOS VMs. A test that
reads the screen with Vision carries `.needsTextRecognition` (`Tests/ShepherdTestSupport/TextRecognition.swift`),
or calls `TextRecognition.require()` just before its last checks that read it. Where a once-per-process probe can't
read a known string, those tests are skipped with the reason, and the job summary lists them with their count. Any
Mac that can read runs them; `SHEPHERD_REQUIRE_OCR=1` fails them instead of skipping where the probe fails.

The `other` lane and the fast tier also run `Tests/ShepherdIOSChecks/run.sh --fast`, with exact completion
sentinels. Failed compiler outputs and the client-check log are retained in the CI artifact; failed Swift runs keep the log and the
completion captures as a seven-day artifact.

Builds restore timestamps only for tracked files whose bytes match the cached input
manifest, so a fresh checkout does not re-emit unchanged modules or recopy resources. Changed
files keep their checkout timestamps; missing metadata uses normal invalidation. Swift file
hashing and dependency checks stay enabled. Only one lane saves the shared build cache.
