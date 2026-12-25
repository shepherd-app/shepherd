# Testing

> Read when you write or change a test, pick a test tier, or touch CI.

Swift Testing only (`import Testing`, `@Suite`, `@Test`, `#expect`, `#require`), never XCTest.
Select the affected suite or test with a filter, or a target for broader coverage.

| Tier | What runs | Where |
| --- | --- | --- |
| **fast** | `*UnitTests` targets, `Tests/Release` (Python), `Tests/Extensions/*.test.mjs`, iOS checks (`Tests/ShepherdIOSChecks/run.sh --fast`) | part of the full tier; locally |
| **slow** | integration and preview targets, `*.pi.test.mjs`, the context-budget report | CI's full tier |
| **pin canary** | `*.canary.test.mjs`, pi's own behaviour at the pinned version | when `scripts/pi-engine-pin.json` or `Extensions/shepherd-pi/` changes, or by manual dispatch |

| Kind | Targets | What belongs there |
| --- | --- | --- |
| Unit | `*UnitTests` | Pure logic. No `Process`, sockets, `SessionServer.start()`, `NSWindow`, git, timers, `Task.sleep` or polling. Well under 50 ms each. |
| Integration | `ShepherdSessionsIntegrationTests`, `ShepherdAppIntegrationTests`, `DesignSurfaceKitIntegrationTests` | A real `SessionServer`, the stub pi, git, off-screen windows, web views. |
| Previews | `ShepherdPreviewTests` | Off-screen PNG renders, light and dark. Skipped unless `SHEPHERD_PREVIEW_DIR` is set. Text scale 1.3 renders only with `SHEPHERD_PREVIEW_LARGER_TEXT=1` (`check.py --larger-text`). |
| Extensions | `Tests/Extensions/*.test.mjs` | The bundled pi extensions. `*.test.mjs` loads them in-process against stand-ins (needs `PI_PACKAGE_DIR`); `*.pi.test.mjs` launches a real pi against a fake provider; `*.canary.test.mjs` is the pin canary. |
| Release | `Tests/Release` (Python `unittest`) | Release, engine and CI scripts, packaging checks, the doc-link guard. |

Add or extend tests where they pay off: tricky logic, a regression test for a bug fix, or wire/persistence
round-trips. Reuse existing coverage; don't add busywork tests or run simulators, previews, or whole
integration targets by default. Server mutations, process lifecycles, sockets, remote protocols and git flows
belong in integration tests when those areas change. Name a test as a sentence of the behavior
(`deletingASpaceKeepsNestedSpaces`). A test that finds a real bug stays, with the failing part in
`withKnownIssue`.

## Heavy and release checks

Simulators, XCUITest flows, preview PNG sweeps, and live app walkthroughs are **opt-in** — run them when
explicitly asked, when debugging a visual or simulator-only bug, or when cutting `master`/releases, not on
routine `nightly` iterations. For high-risk changes (file deletion, auth/permissions, persisted-state
migrations, release scripts), run targeted tests on scratch data. If you do launch a dev app to test
interactively, keep it isolated from the user's session ([isolation limits](plans/validation-tools.md#isolation-limits),
[build instructions](build-and-run.md)).

## When nightly moves

```bash
git fetch origin nightly
git merge-tree --write-tree --name-only HEAD origin/nightly    # exit 1 lists conflicts
areas() { git diff --name-only "$1" | sed -E 's#^(Sources|Tests|Packages)/##; s#^(App/iOS|ShepherdIOSChecks)/.*#iOS#; s#/.*##; s#(Unit|Integration|Preview)Tests$##' | sort -u; }
areas origin/nightly...HEAD    # yours: a module and its tests share a name
areas HEAD...origin/nightly    # nightly's
```

No conflict and no overlap: merge. Areas overlap when a name is in both lists, when `nightly` changed a module
yours uses, or, if you changed an API or behavior, a module that uses yours (a caller it added builds cleanly
apart and can still break). `Package.swift` says who uses what; `iOS` uses the shared modules. Rerun only what
covers the overlap or the conflicts you resolved.

## Verify a change

`scripts/verify.py` turns the diff against `origin/nightly` (uncommitted work included) into checks, and runs them.
**By default it stays fast**: unit tests, `ios/logic`, compile checks, Python/Node fast tests, and any test suite
whose file you directly edited — **no simulators, no auto-matched integration suites, and no preview PNG renders**.

| Changed | Default (fast) | Opt-in (`--integration`, `--previews`, `--simulators`, `--full`) |
| --- | --- | --- |
| docs | the link guard | — |
| `Sources/<Module>` | that module's unit tests | `--integration` / `--previews`: up to six matched integration or preview suites (`Type+Part.swift` prefers suites named for `Part`) |
| `App/iOS/<Area>` | `ios/logic` (`run.sh --fast`) and one iOS compile check | `--simulators` (or `--platforms`/`--screens`/`--flows`): fixture app, light/dark simulator renders, and area motion flow |
| `Packages/ShepherdUI`, `Sources/ShepherdSidebar`, `Sources/ShepherdViews` | unit tests (plus iOS compile for shared iOS modules) | `--previews` / `--simulators`: preview suites and core screens |
| `ShepherdCore`, `ShepherdProtocol`, `ShepherdRemote`, `ShepherdSpeech`, `DesignSurfaceKit`, `ComposerMentions.swift` | module unit tests + iOS compile (first three add `ios/logic`) | `--integration` / `--previews` |
| the launcher and other files directly in `App/`, `App/AppIconNightly.icon` | an unsigned build of the Mac app (`Shepherd (Dev)`) | — |
| `Shepherd.xcodeproj`, `App/AppIcon.icon` | the Mac and iOS app builds | — |
| `Extensions`, `scripts` | the Node or Python tests | — |
| `Tests/<Target>/<Suite>.swift` | runs the edited suite directly | — |

Screens whose checks read the sidebar render only where there is one (iPad, the open and book Duo), and the run names what it left out.

It prints what it left out; `--plan` only prints the plan and `--failed` reruns what did not pass. `--integration` adds matched integration suites, `--previews` adds matched Mac preview suites, and `--simulators` builds the fixture app and renders iOS screens/flows. `--full` enables integration, previews, every Duo pose, iPad landscape, and default motion flows in both appearances; `--platforms`, `--screens` and `--flows` imply `--simulators`; `--no-simulator` forces simulators off. Logs, screenshots and recordings are in `.build/verify/`.
A pass means the screen rendered and its fixture checks held, so open the screenshots when you opt into them.

**Kept passes.** A check that passed in this checkout is reported as `reused`, with when it passed, while everything it can read is unchanged.
That set is what is left after taking out what the check provably cannot read: Swift modules outside its dependency closure (`Package.swift`,
and for iOS the Xcode project), prose, workflows, release tests, and for `swift build` checks the app folders, unless its tests or scripts name
them. A file nobody placed counts for every check, as do `scripts`, `Vendor` and the package manifests; Python and Node tests can read anything,
so any change reruns them. The toolchain, macOS, the simulator runtimes and the `SHEPHERD_*`-style variables count too. A simulator or app
build is rebuilt whenever something that needs it runs. `--again` reruns everything. A test that lists the checkout by a bare folder name in a
variable is not seen: write such paths in place.

**Side by side.** The iOS checks run beside the Mac and host checks, one at a time on each side. A package build waits for the other side's,
because both use `.build`. A Mac with fewer than 12 cores or less than 32 GB, or one that is overloaded or short of memory, runs one check at a
time, as does `--serial`.

**Sharing the machine.** `scripts/machine_queue.py` allows two heavy builds (one on a Mac with fewer than 12 cores) and one run per simulator device
across every checkout, runs them at low priority on part of the cores, and waits up to two minutes when macOS is short of memory. `check.py`,
`verify.py` and the simulator scripts take their turn by themselves; wrap anything else: `scripts/machine_queue.py run build -- xcodebuild …`.
A run can wait a while for its turn, so give it a terminal or a long timeout. If it is cut off, start it again: [kept passes](#verify-a-change) are not rerun.

The iPhone, iPad and Duo each have their own lane, so runs on different devices go at once; `scripts/machine_queue.py status` lists them. Flows
on more than one platform take each of those lanes. A run that names no device, or a device of your own (`-d`), takes all three, and a Mac with less
than 32 GB always does. One `verify.py` still runs its own devices in turn. A checkout from before these lanes takes every device and never overlaps a
newer run; a newer run that arrives while one waits lets it go first. Wrap another simulator command in the lane of the device it uses:
`scripts/machine_queue.py run simulator:ipad -- …`. Flows measure dropped frames, so rerun a timing finding seen on a loaded machine.
Two runs from one checkout share its `.build`: run them one after the other, or from separate checkouts.

## Local validation

Examples, not a checklist:

```bash
scripts/check.py ShepherdCoreUnitTests PaneNodeTests
scripts/check.py --tier fast        # every *UnitTests target, --tier slow the rest: for a batch or shared foundations
SHEPHERD_PREVIEW_DIR=/tmp/shepherd-previews SHEPHERD_PREVIEW_ONLY=threadActivityIdle scripts/check.py ShepherdPreviewTests ThreadPreviewTests
SHEPHERD_PREVIEW_DIR=/tmp/shepherd-previews scripts/check.py ShepherdPreviewTests LogicalProjectPreviewTests --larger-text   # also text scale 1.3
python3 scripts/pi_engine.py stage   # for Node; check.py stages it itself before an integration or preview target
PI_PACKAGE_DIR="$PWD/.build/pi-engine/Resources/pi-engine" NODE="$PWD/.build/pi-engine/Helpers/node" python3 scripts/node_tests.py fast   # or pi, canary, all
PI_PACKAGE_DIR="$PWD/.build/pi-engine/Resources/pi-engine" .build/pi-engine/Helpers/node --test Tests/Extensions/instructions.test.mjs
python3 -m unittest discover -s Tests/Release -p 'test_doc_links.py'
```

Use the staged Node: older versions may lack the TypeScript transform mode some tests need. Test
Shepherd's RPC through the [adapter](pi-engine.md#launch-and-ownership); upstream CLI canaries don't
exercise it.

`scripts/check.py <TestTarget> [filter]` builds only that target (its folder under `Tests/`) and its
dependencies; `swift test --filter` builds every test target, about twice the CPU. It holds a per-user
lock, so builds from several worktrees queue; a whole integration or preview suite (no filter), and a
split preview run, also queue while they run. When no file has changed since the target last built, it skips the build and the
queue (`--rebuild` builds anyway). It runs at most 4 integration or preview tests at once, or one unit
test per core; Swift Testing's default is no limit. A preview run over 8 or more suites splits them
across up to 3 processes (one on a small or short-of-memory Mac), each with its own home,
preferences and preview folder, and moves the pictures into `SHEPHERD_PREVIEW_DIR`; helper arguments
keep it in one process. A test process that prints nothing for 10 minutes is sampled and stopped, and
the run fails naming the tests it was running. Test durations go to
`.build/check/<TestTarget>.durations.json`. With the display off AppKit animations never
advance and those suites hang, so while `ShepherdPreviewTests` or `ShepherdAppIntegrationTests` runs on a
Mac (not on CI) it keeps the display on with `caffeinate`; `swift test` and `validate.py` do not.
With under 40 GB free, a build first removes build
output from worktrees unused for 2 hours (`scripts/build_storage.py`, `--dry-run` to look): `.build/out`
and Xcode's derived data folders inside `.build`, never source or anything open. It prints errors, failures and the summary
(`--verbose` for everything). Check that the summary counts the tests you meant to run.

An unfiltered `swift test -j 4` takes about an hour and reports many failures that pass when run alone;
don't use it. `scripts/validate.py --case <name>` runs a named gate where one applies. Cases save evidence
under `.build/validation/` and exit non-zero on failure:

| Case | What it holds |
| --- | --- |
| `c-state` | the `state.json` shapes earlier builds wrote still load and rewrite as recorded |
| `c-auth` | the host sockets' refusal corpus |
| `c-settings` | every settings write path |
| `c-wire` | the codec and the request sequences of a scratch host |
| `c-launch` | optional diagnostic: a scratch host with 150 synced checkouts starts under launchd's 256-descriptor limit |
| `changes-review`, `seeded-thread-rename`, `scroll-owner` | the review commit sheet, a rename across a host restart, the scroll owner's walks |
| `scroll-stability` | the Dev app's off-screen scroll scenarios |

After a deliberate change, re-baseline with `scripts/regenerate_golden.py c-wire` (codec section only)
or `scripts/regenerate_golden.py c-state`. It runs the golden's test with
`SHEPHERD_REGENERATE_GOLDEN=1`. Every changed fixture row must come from a commit you can name.

A third golden, `evals/surface.json`, is what a Claude Code thread is given (instructions, tools, command shell). After a
deliberate change to one of those, run `scripts/regenerate_golden.py eval-surface`, and score it with the
[evals](../evals/README.md).

## Harness tests

`HarnessSwitchTests` covers thread handoff and failed starts; `HarnessPeerTests` covers messaging
between harnesses. Codex suites run against `ShepherdTestSupport`'s `stub-codex.py`, a scripted
`codex app-server` with no account or model; `CodexEndToEndTests` runs a whole thread through the
real adapter, built as `shepherd-codex-adapter`. `CodexReleaseServer` is OpenAI's npm package on loopback; no test
asks npm. No test runs a real turn. For conversation transfer and mid-run switches with real Pi:

```bash
SHEPHERD_ENGINE_SMOKE=.build/pi-engine scripts/check.py ShepherdSessionsIntegrationTests HarnessSwitchEngineTests
```

Antigravity tests never run the real `agy`: `StubAgy` (`Resources/stub-agy.py`, which lists its
scenarios) puts a scripted one in a scratch folder or a scratch install. It answers `--version`,
`login`, `login --status`, `usage --json` and `acp`. It is unsigned, so a test passes `AntigravityDiscovery` or the adapter a verifier that accepts
it. `AntigravityReleaseServer` is Google's release bucket on loopback; no test asks Google. The stub follows
Google's docs and the ACP schema; passing tests don't prove what a real `agy` sends.

`HarnessCatalogTests` and `HarnessInstallerTests` cover catalog validation and runtime installation
without a managed app. `ManagedKestrelTests` compiles only with `SHEPHERD_MANAGED_ENGINES=1`.

For [private managed Dev](build-and-run.md) rollback tests, `python3 scripts/private_catalog.py
--kestrel /path/to/ShepherdKestrelRuntime` packages staged Pi and a standalone Kestrel helper and
serves a signed loopback catalog. In an isolated session, set `SHEPHERD_TEST_CATALOG` to the printed
URL and `SHEPHERD_TEST_CATALOG_KEY` to the base64 contents of the printed public key file. Both fixture
versions reuse each harness's binary, so this tests version selection, not upstream compatibility. The
archive smoke test runs without the app while the server is up; it takes the public key's **path**, not
base64:

```bash
SHEPHERD_MANAGED_ENGINES=1 SHEPHERD_TEST_CATALOG="$url" SHEPHERD_TEST_PUBLIC_KEY="$key_path" \
  python3 scripts/check.py ShepherdSessionsIntegrationTests ManagedCatalogSmokeTests --verbose
```

Check that `eachRuntimeCanRunAloneAcrossAnUpdate` ran rather than skipped. It contacts no model
provider.

## Simulator renders

`bash Tests/ShepherdIOSChecks/run-simulator.sh --platform <iphone|ipad|duo> -o <dir> <screen>...`
saves light and dark PNGs of fixture screens headless (`--list` prints the screens). It reuses
this Mac's `Shepherd Verify` device for the platform, as the flows and `verify.py` do: a new simulator's first boot is
its most expensive. `--set <dir>` creates a clean one there and deletes it, only for a run that needs it; `-d <udid>` uses another. Each uses the newest installed runtime that has it. Duo poses (`-f`) need Xcode
27.1 or newer (`DEVELOPER_DIR=…`, SwiftUI 8.0.85+). A device that cannot be created prints `not run`.

## UI flows (motion)

`bash Tests/ShepherdIOSChecks/run-ui-flows.sh [-c duo-open,duo-book,duo-closed,ipad-landscape,ipad-portrait] [-s light|dark] [-f SidePaneToggle,…]`
drives the fixture app with XCUITest taps (Xcode 27.1) while recording, then fails on layout shift,
blinks, blank frames or stalls, which still renders cannot see. All configs take about an hour; one
config and scheme about 5 minutes. `-f NavigationFlows/PoseThread,…` runs navigation flows; a pose flow
runs once per Duo display (`-D 1` outer, `-D 3` inner).

## Helpers

Unit targets may use `Tests/ShepherdTestKit` (no Shepherd dependency). Integration and preview targets
use `Tests/ShepherdTestSupport`, which re-exports it.

- `ScratchServer`: a real `SessionServer` on scratch paths. It lets a raw `ExtensionClient` speak as
  any agent; a test of the identity rule calls `useRealPeerCheck()`. Tests asserting an exact Projects
  listing pass a per-test `PiSetup`, because the shared home collects other suites' sessions.
- `StubPi.command`: a scripted `pi --mode rpc` driven by prompt keywords (`Resources/stub-pi.py`
  lists them and its `STUB_PI_*` variables). `StubPi.installAsEngine()` installs it as
  `SHEPHERD_PI_ENGINE`.
- `makeScratchDirectory()`: a short path, because `sun_path` caps socket paths at 104 bytes. It is on
  `TMPDIR`'s disk, a second one on the CI Mac. A test about a folder's other spellings (`/private/var`,
  `/System/Volumes/Data`) passes `on: .system`, because only the system disk has them.
- `LoopbackServer`, `DevServerFixture`: stand-ins for a host's dev server. Never use the network.
- `eventually("what", …)` and `eventuallyOnMain`: named polls. Never sleep a fixed amount.
- `AppHarness`: the Mac app as the client of a scratch server over a real `host.sock`.
- `SHRenderProbe.tick("sidebar.row")` counts row bodies for the `ListPerformanceTests` budgets.
  Budgets are counts, since timings vary on busy runners.

Each preview domain has a suite (`ThreadPreviewTests` and so on) with a parameterized
`everySurfaceRenders`. `Preview.render` draws light and dark; `Preview.renderMatrix` adds text scale 1.3
in the larger-text pass (use `Preview.textScales` when a test sets the scale). Drive a preview from the
real producer (a store, an extension's output, a formatter), not strings copied from a design.

## Rules

**Process-wide state is set once, never by a test.** No `setenv`, `unsetenv`, `signal`, `chdir` or
`umask`. `Tests/ShepherdTestIsolation` (linked through `ShepherdTestKit`) points `HOME`, the support
directory, pi homes, hooks home, `ZDOTDIR` and git config at a scratch root, so no test process reads
the user's `~/.claude`, `~/.codex` or `~/.pi` (Node tests: `Tests/Extensions/hermetic-env.mjs`), and
installs refusing stand-ins for `gh`, `pi` and `SHEPHERD_PI_ENGINE`. A target depends on
`ShepherdTestKit` whenever its code can reach the support directory, pi's directory, `UserDefaults`,
the drop directory or a shell; otherwise pass state in. A store that takes `UserDefaults` gets
`ScratchDefaults()`, never a named suite (it would be written under `~/Library/Preferences`). A test
that needs process-wide state anyway runs as an exit test
(`await #expect(processExitsWith: .success) { … }`) wrapped in `recordingErrors`.

**Tests never take the user's focus or drive their mouse or keyboard.** Windows sit off-screen
(`x: -30_000`), borderless, `orderBack`; never `makeKey`, `orderFront` or a posted event. Nothing
touches the user's support directory, preferences, pi configuration, `~/.agents` or a running Shepherd.

**Time limits.** Integration and preview suites carry `.integrationTimeLimit` (two minutes per test).
It cannot interrupt a blocking call, so use async waits, `blocking` for an API that must block, and
`testHop` for queue-owned state. `@MainActor` suites carry `.mainActorExclusive` instead, never also
`.timeLimit`, which counts time waiting for the main thread. `.serialized` orders one suite and isolates
nothing; a target's suites share one process (a large preview run through `check.py` uses several, so
no suite may depend on another having run).

**Timing-sensitive tests** (`.timingSensitive`) run everywhere, CI included;
`SHEPHERD_TIMING_TESTS=0` turns them off on a slow machine. Never mark a test timing-sensitive to hide a
short wait; give it a condition to wait on.

**Opt-in runs.** `SHEPHERD_LIVE_MODEL` runs the use-case suite against a real model.
`SHEPHERD_ENGINE_SMOKE` runs `EngineSmokeTests` and `EngineThreadTests` against the shipped engine (run
both and the extension tests on every pin bump). `SHEPHERD_PERF_REPORT=1` enables timing reports such as
`InteractionCostReport`. `python3 scripts/test-browser-persistence.py` checks the Browser's disk persistence
(macOS 27+).

## Pressing a control

`ControlPress` finds a control by accessibility label and runs its press action; nothing is posted.
SwiftUI builds that tree only while an assistive client is attached, which is process-wide, so each
scenario is an exit test:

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
`press(_, role:)` chooses a role. `window.controls()` lists controls with frames;
`ControlPress.undersized(_, minimum: .desktop)` (24pt) or `.touch` (44pt) finds small ones. A combined
row's hover buttons are accessibility actions:
`ControlPress.perform("Reply", onLabelContaining: "reviewer", under: host)`. Run the body with
`completingScenario` and check `expectScenarioCompleted` in the parent, since a child that exits early
with status 0 also passes. See `ModelSettingsPopoverTests`.

## CI

Pull requests into `master`, pushes to `master` and manual dispatch run CI; nothing is scheduled.
`master` is the default and release branch. Pull requests into `nightly` run no CI. Swift lanes run on the
owner's Mac mini; other CI jobs run on `ubuntu-24.04`.

`scripts/ci_plan.py` picks the tier:

- **fast**: no CI event picks it (`--tier fast` plans it).
- **full**: every CI event. The fast tier plus integration suites and previews on four lanes, and the
  real-pi Node tests. Previews render at text scale 1.
- **larger-text**: `gh workflow run ci.yml --ref <branch> -f larger_text=true` adds the text scale 1.3
  previews.
- **pin canary**: when the pin or `Extensions/shepherd-pi/` changes, or a manual dispatch asks.
- **UI diagnostics**: a manual run with `diagnostics=ui` runs the slow UI suites alone and reports
  `UI diagnostics`, never `CI`.

A change no Swift build reads (docs, templates, the Xcode project) runs no Swift tests. Node tests that
need the native MCP helper run on a Mac lane. The `other` lane and the fast tier run `run.sh --fast`
(every iOS check except the pairing handshake; no rendered UI). The context-budget check reports and
never fails the run.

### Where CI runs

The Swift lanes (`swift tests (<lane>)`) run on the release runner (label `shepherd-release`,
[releases](releases.md#the-release-mac)). GitHub's hosted Macs can't run Vision OCR, start with Reduce
Motion on and run slower.

- **Only Shepherd's own runs** go there: a push, a manual run, or a PR whose head branch is in
  `shepherd-app/shepherd`. A fork's PR uses `xcode-27`. A fork can edit `ci.yml`, so the real guard is
  the runner's job-started hook on the mini.
- **Away from the signing keys:** CI never signs with release secrets, and the runner runs one job at a
  time, so no CI job runs beside Release's keychain.
- **Lanes queue** on the one machine and share its `.build`. The 90-minute limit is per lane and
  excludes waiting. A release waits behind a running lane; to let it go first, `gh run cancel <run-id>`
  and re-run CI later.
- **Shared workspace:** a CI job removes other leftover files but keeps `.build`, Release's `build/` and
  `build-ios/`, and `.build/release-packages` and `.build/appcast-archives`. Under 20 GB free it discards
  CI's `.build`. The tests open windows on the mini's screen.
- **Fallback** (mini offline): `gh variable set SHEPHERD_CI_RUNNER --body hosted`, and
  `gh variable delete SHEPHERD_CI_RUNNER` to return. A lane already queued keeps waiting, so cancel and
  re-run.
- **Toolchain:** the mini uses `/Applications/Xcode-27.1.0.app` (Swift 6.4), GitHub's image Xcode 27.2.
  Swift 6.3 overflows a test thread's stack.

### Failures and skips

**Flaky tests.** A failed Swift test is retried once (`scripts/ci_flaky.py`). A second failure is a
failure; a pass is listed as `FLAKY (passed on retry)` in the job summary and a `flaky-<lane>` artifact.
A test flaking in two of a lane's last five runs fails the run (`master` pushes keep the record). Fix or
delete it. Each test module runs separately, because a crashing process writes no results; a crashed
module is retried whole and reported as `<Module> (crashed)`, with its crash report in the log artifact.

**Tests that read the screen** carry `.needsTextRecognition` or call `TextRecognition.require()` before
their last OCR checks. Where Vision can't read text they are skipped and counted in the job summary;
`SHEPHERD_REQUIRE_OCR=1` fails them instead.

Builds restore timestamps only for tracked files whose bytes match the cached manifest, so a fresh
checkout does not rebuild unchanged modules. Only one lane saves the shared build cache.
