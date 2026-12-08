# Loops: build plan

Six build threads. Each one branches from the latest `origin/nightly`, opens a PR into `nightly`,
and leaves `nightly` shippable when it merges.

Everything user-visible stays behind **Settings ▸ Experiments ▸ Loops**
(`HostSettings.loopsEnabled`, default off) until T6 turns it on. The Mac and iOS therefore never
differ in a released default, and every intermediate merge is inert for people who haven't opted in.

Docs every thread reads: `spec.md` and `architecture.md` (this folder), the repo's `AGENTS.md`,
`docs/rules.md` (Contracts; Features that act on their own), and the boards in
`docs/design/boards/Loop*.png`.

## Order and parallelism

```mermaid
flowchart LR
  T1[T1 Model, storage, wire] --> T2[T2 Cycle runtime and step tools]
  T1 --> T3[T3 Metrics, watching, digests]
  T1 --> T4[T4 Mac UI and shared components]
  T4 --> T5[T5 iPhone, iPad, Duo UI]
  T2 --> T6[T6 Fleet placement, CLI, turn it on]
  T3 --> T6
  T5 --> T6
```

| Merge | Thread | Can run beside | Why it doesn't collide |
| --- | --- | --- | --- |
| 1 | T1 | none | Everything builds on it |
| 2 | T3 | T2, T4 | T3 owns `AutomationTriggers.swift`, `LoopMetrics.swift`, `LoopDigest.swift` and `PushNotifications.swift` |
| 3 | T2 | T3, T4 | T2 owns `SessionServer+Automations.swift`, `SessionServer+Loops.swift`, `LoopCycles.swift`, `LoopPrompt.swift`, `ExtensionMessage*.swift`, `SessionServer.swift` and `shepherd-panes.ts` |
| 4 | T4 | T2, T3 (built on fixtures). It merges after T2 and T3 so it can be verified end to end | T4 owns `ShepherdUI/Components/Loops/`, `ShepherdApp/Pages/*`, `ShepherdSidebar/*` and `ShepherdRemote/LoopPresentation.swift` |
| 5 | T5 | none. It starts when T4 merges, because it uses T4's components | T5 owns `App/iOS/**` |
| 6 | T6 | none | Fleet, CLI, the switch flip and docs |

- **Shared seams** are fixed in T1 so the parallel threads never edit the same file:
  - the `AutomationTriggers.Host.loopReading` closure and `Source.readMetric`
  - the `automationNotify` kinds
  - the `LoopStore` API
- **Test runs:** each thread runs its focused checks. The full suite runs once, on the integrated
  result before T6 merges. Integration suites never run in parallel on one Mac.
- **User-facing threads (T4, T5, T6)** need an independent verifier before merge (AGENTS.md "Have
  someone who didn't build it use it"). Give the verifier a fresh context and an isolated
  `Shepherd (Dev)` build or simulator.

---

## T1: Loop model, storage and wire (no behavior change)

**Title:** `feat: loop model, storage and loops.v1 wire behind the Loops experiment`

**Scope**

- **`Sources/ShepherdCore/Loop.swift`:**
  - `LoopSpec`, `LoopMetricSpec`, `LoopCycle`, `LoopSuggestion`, `LoopOption`, `LoopPick`,
    `LoopReflection`, `LoopJournalEntry`, `LoopReading`, `LoopGoalState`, `LoopBudget`,
    `LoopPlacement`, `LoopStepRef`
  - `LoopSpec.validationError`
  - `LoopTemplate.builtIns` (Security, CI health, Performance, Bug backlog)
- **Existing models:**
  - `Automation.loop` (encoded only when non-nil)
  - `Automation.isTriggered` becomes `!trigger.isManual || loop != nil`
  - `AutomationOrigin.loopStep`
  - `AutomationSettings.loop` (nil keeps the saved value)
  - `AutomationRun.cycleID` and `step`
- **Wire:**
  - `RemoteAutomationDraft.loop`
  - the new `RemoteAutomationRequest` and `RemoteAutomationResult` cases (architecture §4)
  - `automationsChanged` gains `automationID` and `cycleID`
  - `automationNotify` gains its new kinds
  - capabilities `loops.v1` and `experiments.loops.v1`
  - `HostSettings.loopsEnabled` and `HostSettingChange.loopsEnabled`
- **`Sources/ShepherdSessions/LoopStore.swift`:** the files under `<support>/loops/<id>/`, damage
  handling copied from `AutomationRunLog`, and removal on delete.
- **The host serves the read requests** (`cycles`, `cycle`, `journal`, `readings`, `digest`) and
  journal edits (`addNote`, `pinEntry`, `deleteEntry`, `addSignal`).
  - Cycle controls answer `not_picking` or `unsupported`.
  - Saving a `LoopSpec` is refused with `loops_off` unless `loopsEnabled`.
- **Seams for T2 and T3:**
  - `AutomationTriggers.Host.loopReading: (AutomationID, LoopReading) async -> Void`, a no-op by
    default
  - `AutomationTriggers.Source.readMetric`, which returns a failure by default

**Key files:**

- `Sources/ShepherdCore/{Loop.swift,Models.swift,AutomationTrigger.swift}`
- `Sources/ShepherdProtocol/{RemoteAutomations.swift,Capability.swift,HostSettings.swift,RemoteMessage.swift,MessageSpec.swift}`
- `Sources/ShepherdSessions/{LoopStore.swift,SessionServer.swift (automation request routing only),AutomationTriggers.swift (two seam fields only)}`

**Tests.** Each is proven to fail without the change: the new-behavior tests by running them on
`nightly`, and the guards by a mutation.

| Test | Asserts | Fails without the change because |
| --- | --- | --- |
| `ShepherdCoreUnitTests/LoopModelTests` | A `LoopSpec` round-trips. An automation JSON captured from `nightly` re-encodes byte-identical. A missing `loop` decodes nil | The types don't exist. For the guard, mutating the encoder to always write `loop` makes it fail |
| `ShepherdCoreUnitTests/LoopSpecValidationTests` | A Goal loop without a goal, `onSlip` without a metric, a 3-minute reading interval and `continues` with more than 24 cycles are each refused with the spec's words | No validation exists |
| `ShepherdProtocolUnitTests/RemoteMessageTests` | A row for each new request and result case, `draft.loop`, the event fields and the new setting | The cases don't exist |
| `ShepherdSessionsUnitTests/LoopStoreTests` | A damaged `cycles.json` is never rewritten and the loop reports the problem. Journal retention keeps every lesson | No store exists |
| `ShepherdSessionsIntegrationTests/RemoteAutomationTests` (one case added) | An update whose draft has `loop: nil` keeps the host's `LoopSpec`. Saving a spec with the experiment off fails `loops_off` | The field doesn't exist, so the spec is dropped |

**Checks:**

```sh
scripts/check.py ShepherdCoreUnitTests 'LoopModelTests'
scripts/check.py ShepherdCoreUnitTests 'LoopSpecValidationTests'
scripts/check.py ShepherdProtocolUnitTests 'RemoteMessageTests'
scripts/check.py ShepherdSessionsUnitTests 'LoopStoreTests'
scripts/check.py ShepherdSessionsIntegrationTests 'RemoteAutomationTests'
```

Also build the iOS target, because the protocol changed.

**Risk:**

- **Wire compatibility.** An unknown field breaks nothing. An unknown enum case only reaches a
  client that advertised the capability.
- **`isTriggered` widening.** Audit every caller (`autoStartAutomations`, `startAutomation`) so a
  Goal loop never starts at launch.

**Merge:** first.

---

## T2: Cycle runtime and step tools (host)

**Title:** `feat: loop cycles start a thread per step, with pick, build and reflect`

**Scope**

- **`Sources/ShepherdSessions/LoopCycles.swift`:** a pure state machine,
  `next(cycle, event) -> (cycle, [LoopEffect])`.
- **`Sources/ShepherdSessions/SessionServer+Loops.swift`:**
  - `startLoopThread`, factored out of `startTriggeredRun`
  - effects
  - `observe(old,new)` at the three `runLog.record` sites
  - the pick, explore, dismiss, retry-step and stop-cycle handlers, fenced by `revision`
  - restart recovery (steps `interrupted`; a pending pick kept)
  - step-time and per-cycle token budgets
- **`Sources/ShepherdSessions/LoopPrompt.swift`:** the per-step prompts, the journal digest
  (≤ 6 KB), and signals fenced as `<loop-signal>`.
- **Dispatch:** `startTriggeredRun` routes `loop != nil` to `startCycle`. Run loops are untouched.
- **Build** sets a pi goal (`NativeGoalAction.set`) with the done check. The forge merge refuses a loop
  build thread's own merge request (`loop_scope`).
- **PR events:** `PullRequestLinks` open, merged and closed events for a build agent feed
  `LoopCycles`. Merged-and-settled starts Reflect, driven by `Host.loopReading` from T3, or by a
  24 h timeout when there is no metric.
- **Extension:**
  - **messages:** `loopList`, `loopRead`, `loopSignal`, `createLoop`, `updateLoop`, `loopPick`,
    `loopSuggest`, `loopOptions`, `loopReflect`, `loopMetric` and `loopNote`, with their `Kind`,
    `CodingKeys`, `speaksFor` and `replyID` entries
  - **`Extensions/shepherd-panes.ts`:**
    - the `loop_*` tools, deferred
    - the step tools, registered only with `SHEPHERD_LOOP_STEP`
    - each `automation_*` description saying "Alias of loop_…", with its behavior unchanged
  - `StatusExtension.swift` sets the env var
  - `NativeToolWords.swift` gets words for the new tools
- **Solutions** threads get a `DesignGrant` for `design_create` when an option touches UI.

**Key files:**

- `Sources/ShepherdSessions/{LoopCycles.swift,SessionServer+Loops.swift,LoopPrompt.swift,SessionServer+Automations.swift,SessionServer.swift,StatusExtension.swift,PullRequestLinks.swift}`
- `Sources/ShepherdProtocol/{ExtensionMessage.swift,ExtensionMessage+Speaker.swift}`
- `Extensions/shepherd-panes.ts`
- `Sources/ShepherdRemote/NativeToolWords.swift`

**Tests:**

| Test | Asserts | Fails without the change because |
| --- | --- | --- |
| `ShepherdSessionsUnitTests/LoopCyclesTests` | Suggest → Solutions starts for the top suggestion only. Pick `.ask` waits and `.recommended` builds. A stale-revision pick is refused. A PR closed unmerged reflects as `rejected`. Nothing to do ends the cycle. A budget overrun fails the step and asks. Restart makes live steps `interrupted` and keeps the pick | No state machine exists |
| `ShepherdSessionsUnitTests/LoopPromptTests` | Signals and event text can't close their fence. The digest stays at or under 6 KB and keeps pinned lessons | New code |
| `ShepherdSessionsIntegrationTests/LoopCycleServerTests` (`ShepherdTestSupport`, `eventually`) | Run now on a Goal loop starts a Suggest thread carrying `automationOrigin.loopStep`. `loop_suggest` from it advances the cycle; from another thread it is refused. A step that settles without its report fails the step. The pick request starts a Build thread in a new worktree | No runtime exists. These are server mutations, so rules.md requires the integration test |
| `ShepherdSessionsIntegrationTests/AutomationHostingTests` (existing) | Run loops keep today's behavior | Guard. Proven by mutation: routing every automation to `startCycle` makes it fail |
| `Tests/Extensions/loop-tools.test.mjs` | Step tools exist only with `SHEPHERD_LOOP_STEP` and only for that step. `automation_*` and `loop_*` both register. An automation agent gets neither | New code |
| `ShepherdProtocolUnitTests` (round-trip table rows) | The new extension messages round-trip | New cases |

**Risk:**

- **Runaway cost.** Mitigated by host-enforced budgets, cycles a day, and one open cycle before pick.
- **A step that never reports.** The settle check covers it.
- **Interaction with the host update drain.** Steps are automation runs, so the drain treats them the
  same way.

**Merge:** after T1, in either order with T3.

---

## T3: Metrics, watching and digests (host)

**Title:** `feat: loop metrics, slip triggers, goal state and the daily digest`

**Scope**

- **`Sources/ShepherdSessions/LoopMetrics.swift`:** the command, CI and GitHub count readers.
  - Readers run through the login shell or `gh`, with a 120 s timeout and 64 KB of output.
  - Parsing (last number, or `{"value": n}`) is pure.
- **`AutomationTriggers`:**
  - per-loop `nextReadingAt`, readings saved through `LoopStore`
  - the `onSlip` and `continues` triggers
  - goal state (working, met, slipped)
  - three failures pause the loop with a reason
  - a reading right before Suggest and before Reflect
  - `Host.loopReading` called for each reading
- **`Sources/ShepherdSessions/LoopDigest.swift`:** a pure builder. At 09:00 the tick saves the digest
  and posts it through `outbox`, `automationNotify(.digest)` and `PushNotifications`, only when
  something changed.
- **Notifications** for goal met, goal slipped and guardrail events.

**Key files:**

- `Sources/ShepherdSessions/{LoopMetrics.swift,LoopDigest.swift,AutomationTriggers.swift,PushNotifications.swift}`

**Tests:**

| Test | Asserts | Fails without the change because |
| --- | --- | --- |
| `ShepherdSessionsUnitTests/LoopMetricsTests` | Parses `412\n`, `{"value": 0.97}` and noisy output. Garbage and a timeout are failures. CI pass rate over N runs is computed correctly | New code |
| `ShepherdSessionsUnitTests/AutomationTriggersTests` (cases added, injected `readMetric` and clock) | A slip past 5% fires one event, and doesn't fire again while it stays slipped. Meeting the target sets `met` and notifies once. Three failures pause the loop. The interval is respected. `continues` fires when a cycle ends and stops at the cap | Readings don't exist |
| `ShepherdSessionsUnitTests/LoopDigestTests` | A quiet day builds no digest. A day with a pick, a merge and a slip builds lines in the board's words | New code |

**Risk:**

- **Shell commands on the host.** They run only commands the person saved, in the loop's folder,
  with a timeout. Output is data and never enters a prompt unfenced.
- **Clock drift and overdue readings after a restart.** Read once and catch up no further, as
  schedules do today.

**Merge:** after T1, in either order with T2.

---

## T4: Mac UI and shared components

**Title:** `feat: Loops on the Mac: list, cycle, pick, journal and editor`

**Design:**

- **Boards:**
  - `docs/design/boards/LoopsList.png`
  - `LoopCycle.png`
  - `LoopPick.png`
  - `LoopJournal.png`
  - `LoopEditor.png`
  - plus `-dark` variants
- **Canvas:** the "Loops · Mac, iPhone, iPad" page in the Shepherd chat UI design.

**Scope**

- **`Packages/ShepherdUI/Sources/ShepherdUI/Components/Loops/`:**
  - `LoopMetricChart` (sparkline and full chart, a target line, PR marks)
  - `LoopCycleSteps`
  - `LoopSuggestionRow`
  - `LoopOptionCard` and `LoopOptionRow`
  - `LoopJournalRow`
  - `LoopDigestStrip`
  - previews in `Previews/LoopsPreviews.swift`
  - a new `SHGlyph.loops` (`arrow.triangle.2.circlepath`)
- **`Sources/ShepherdRemote/LoopPresentation.swift`:** step words, metric formatting, last-column
  words.
- **Mac screens:**
  - **Loops page:** the digest strip, the Goals and Runs sections, the Now column, and the selected
    loop's card
  - **`LoopPage`:** Cycle, Journal and Runs tabs
  - **`LoopPickSheet`:** fenced pick; your own words; Not now
  - **editor sheet:** Start from a built-in; Run or Goal; the goal, metric, triggers, pick, limits
    and placement sections; Read now
- **Sidebar:**
  - "Loops" in the nav and as a group
  - step threads nest under their loop
  - a waiting pick appears in Needs you
- **Settings ▸ Experiments ▸ Loops** toggle on the Mac.
- **While the switch is off,** every screen is exactly today's Automations.

**Key files:**

- the `ShepherdUI` Loops components
- `Sources/ShepherdApp/Pages/{AutomationsPage.swift,AutomationsPageModel.swift,AutomationEditorSheet.swift,LoopPage.swift,LoopPickSheet.swift,PageDestinations.swift}`
- `Sources/ShepherdApp/ShepherdViewModel+{Automations,RemoteAutomations}.swift`
- `Sources/ShepherdSidebar/SidebarActivity.swift`
- the Mac Experiments settings view

**Tests:**

| Test | Asserts | Fails without the change because |
| --- | --- | --- |
| `ShepherdRemoteUnitTests/LoopPresentationTests` | "Done, 4m", "Waits on you", "After the PR merges", "412 ms", "Goal met, watching" | New code |
| `ShepherdUIUnitTests/LoopComponentTests` | The chart maps readings and the target into bounds. The steps strip marks exactly one current step | New code |
| `ShepherdPreviewTests` | New baselines for the list, cycle, pick, journal and editor in light and dark, from fixture data (`SHEPHERD_PREVIEW_DIR`) | New views |
| `ShepherdAppIntegrationTests/AutomationsPageTests` (cases added) | With the switch on: Goals and Runs sections, and Pick sends `pick` with the cycle's revision. With it off: unchanged | Guard and new behavior |
| `ShepherdAppUnitTests/SidebarAutomationsTests` (cases added) | A step thread nests under its loop. A waiting pick is in Needs you | New grouping |

**Verification:**

- an independent verifier on an isolated `Shepherd (Dev)` build
- the Mac flows: create from Performance, Run now, pick, PR opened, journal
- light and dark
- Departures listed against the boards

**Risk:**

- page performance with many cycles (`AutomationsPagePerformanceTests` exists, so extend it)
- view identity when switching loops (rules.md: switching preserves mounted views)

**Merge:** after T2 and T3, so the flows are real.

---

## T5: iPhone, iPad and Duo

**Title:** `feat: Loops on iPhone, iPad and iPhone Duo`

**Design:**

- **Boards:**
  - `LoopsPhone.png`
  - `LoopPhone.png`
  - `LoopPickPhone.png`
  - `LoopEditorPhone.png`
  - `LoopsPad.png`
  - plus `-dark` variants
- **Duo:** follows the existing Duo Automations boards (`DuoOpenAutomations`, `DuoBookAutomations`)
  with these screens. Drawing Duo boards first is open as a question if you want them.

**Scope**

- **`App/iOS/Automations/*`:**
  - the Loops list: Needs you pick, digest row, Goals and Runs
  - the Loop detail: metric, cycle rows, journal, and Edit · Run now · Pick
  - `LoopPickScreen` (a sheet; Build X; answer in my own words)
  - `LoopJournalScreen`
  - the editor sections
  - the iPad: list beside the detail, with an inline pick
  - Duo layouts
- **`AutomationsStore`** sends the new requests behind `loops.v1`, and refetches one loop on
  `automationsChanged(automationID)`.
- **Navigation:** the tab label and glyph change behind the switch, and the iOS Experiments toggle
  is added.
- **Against a host without `loops.v1`:** Run loops only; no Goal option and no built-ins.

**Key files:**

- `App/iOS/Automations/{AutomationsScreen,AutomationDetailScreen,AutomationEditorScreen,AutomationsStore,AutomationParts,MobileLayout+Automations}.swift`
- new `LoopPickScreen.swift` and `LoopJournalScreen.swift`
- the iOS Settings Experiments view
- `Tests/ShepherdIOSChecks/*`

**Tests:**

| Test | Asserts | Fails without the change because |
| --- | --- | --- |
| `Tests/ShepherdIOSChecks/AutomationsStoreCheck` (cases added) | `pick` carries the revision. A stale answer refetches. An old host hides Goal and built-ins | New requests |
| `Tests/ShepherdIOSChecks/Fixtures/LoopFixtures.swift` with screen renders | The list, detail, pick, editor and iPad, in light and dark | New screens |

**Verification:**

- an independent verifier on isolated simulators: iPhone, iPad (both orientations), iPhone Duo
  (closed, half open, open)
- pick from the phone, then confirm on the Mac
- Departures listed

**Risk:**

- Duo poses
- reachability of Build in the sheet on small phones
- the push notification deep link to Pick

**Merge:** after T4.

---

## T6: Fleet placement, CLI, and turning it on

**Title:** `feat: loop steps run across the Fleet; shepherd-cli loop; Loops on by default`

**Scope**

- **Fleet placement:**
  - `LoopPlacement.auto` and `.mac` place each step with `FleetPlacement`
  - off this Mac, a step goes as a `FleetDispatchCreate` of kind `loopStep`, idempotent on
    `cycleID+step`
  - the receiving Mac starts the thread with `SHEPHERD_LOOP_STEP` and validates the step report
    locally
  - the report returns in `FleetDispatchResult.loopReport` (`fleet.dispatch.loop.v1`)
  - placement skips Macs without the capability
- **`Sources/shepherd-cli/LoopCLI.swift`:** `loop list | context | signal`, through the app
  executable, like `FleetWhereCommand`.
- **Turn it on:**
  - `loopsEnabled` defaults to on and the switch is removed
  - "Loops" becomes unconditional in UI strings
  - the Experiments row is removed on Mac and iOS
- **Docs:**
  - `ARCHITECTURE.md` (feature row)
  - `docs/remote-protocol.md` (`loops.v1`, `fleet.dispatch.loop.v1`)
  - `Extensions/shepherd-skill/shepherd.md` and the `shepherd-automation` skill wording, so agents
    say Loops

**Key files:**

- `Sources/ShepherdCore/FleetDispatch.swift`
- `Sources/ShepherdProtocol/FleetDispatchWire.swift`
- `Sources/ShepherdSessions/Fleet/*`
- `Sources/ShepherdSessions/SessionServer+Loops.swift`
- `Sources/shepherd-cli/*`
- `Sources/ShepherdProtocol/HostSettings.swift`
- the docs above

**Tests:**

| Test | Asserts | Fails without the change because |
| --- | --- | --- |
| `ShepherdCoreUnitTests/FleetPlacementTests` (cases added) | A loop step skips a Mac without `fleet.dispatch.loop.v1` | New reason |
| `ShepherdProtocolUnitTests/FleetDispatchWireTests` | `loopStep` and `loopReport` round-trip | New fields |
| `ShepherdSessionsIntegrationTests/LoopFleetTests` (two in-process hosts, `ShepherdTestSupport`) | A Solutions step on the peer returns options to the owner's cycle. A repeated create starts one thread | New mutation |
| `ShepherdSessionsUnitTests/LoopCLITests` | `context --json` matches `loop_read` | New code |
| Docs: `python3 -m unittest discover -s Tests/Release -p 'test_agent_docs.py'` | Docs are consistent | Guard |

**Verification:**

- the full suite once on the integrated result
- an independent verifier across two Macs (an isolated Dev build plus a second Mac or VM) for Auto
  placement
- every platform rechecked with the switch removed

**Risk:**

- cross-Mac result delivery while the owner restarts (`heldRestart` rules apply)
- the default flip being visible to everyone: hold for owner sign-off if any T4 or T5 verifier
  finding is open

**Merge:** last.

---

## Ready-to-paste assignments

Each block is a whole kickoff. The first line follows b-mode.

### T1

```
Read /Users/bailycase/Library/Application Support/Shepherd Nightly/pi/skills/b-mode/worker.md before anything else.
Goal: Shepherd Automations become Loops (spec /tmp/shepherd-loops/spec.md, architecture /tmp/shepherd-loops/architecture.md). You build T1 of /tmp/shepherd-loops/plan.md: the loop model, storage and loops.v1 wire, with no behavior change and everything behind HostSettings.loopsEnabled (default off).
Work in your own worktree from origin/nightly, branch feat/loops-model. Follow the T1 scope, key files and tests in plan.md exactly. Each new test must fail on nightly; prove guards by mutation. Don't touch the files T2–T5 own.
Done when: the T1 focused checks pass and the iOS target builds. Open a ready PR into nightly with the checks you ran. Don't merge.
```

### T2

```
Read /Users/bailycase/Library/Application Support/Shepherd Nightly/pi/skills/b-mode/worker.md before anything else.
Goal: Shepherd Loops (spec /tmp/shepherd-loops/spec.md, architecture /tmp/shepherd-loops/architecture.md). You build T2 of /tmp/shepherd-loops/plan.md: the cycle runtime. Each step (Suggest, Solutions, Build, Reflect) is a new thread from the loop's spec; Pick is fenced; there are step tools, loop_* tools and automation_* aliases. T1 is merged.
Work in your own worktree from origin/nightly, branch feat/loop-cycles. Own only the T2 files in plan.md; T3 and T4 run beside you. Use the AutomationTriggers.Host.loopReading seam; don't edit AutomationTriggers.swift. Run loops must behave exactly as today (AutomationHostingTests stay green).
Done when: the T2 tests pass, including LoopCycleServerTests with ShepherdTestSupport and eventually. Open a ready PR into nightly. Don't merge.
```

### T3

```
Read /Users/bailycase/Library/Application Support/Shepherd Nightly/pi/skills/b-mode/worker.md before anything else.
Goal: Shepherd Loops (spec /tmp/shepherd-loops/spec.md, architecture /tmp/shepherd-loops/architecture.md). You build T3 of /tmp/shepherd-loops/plan.md: metric readers (command, CI, GitHub count), readings on the trigger clock, the onSlip and continues triggers, goal state, pause after three failures, and the daily digest with no model. T1 is merged.
Work in your own worktree from origin/nightly, branch feat/loop-metrics. Own only AutomationTriggers.swift, LoopMetrics.swift, LoopDigest.swift and PushNotifications.swift. Call Host.loopReading; T2 wires it.
Done when: the T3 unit tests pass with an injected clock and readMetric (no processes in unit tests). Open a ready PR into nightly. Don't merge.
```

### T4

```
Read /Users/bailycase/Library/Application Support/Shepherd Nightly/pi/skills/b-mode/worker.md before anything else.
Goal: Shepherd Loops on the Mac (spec /tmp/shepherd-loops/spec.md, architecture /tmp/shepherd-loops/architecture.md). You build T4 of /tmp/shepherd-loops/plan.md: shared ShepherdUI Loops components, ShepherdRemote/LoopPresentation, the Loops page, cycle, pick, journal and editor, the sidebar, and the Mac Experiments toggle. The boards are the spec: docs/design/boards/Loop{sList,Cycle,Pick,Journal,Editor}{,-dark}.png (canvas page "Loops · Mac, iPhone, iPad" in the Shepherd chat UI design). With the switch off, the app is exactly today's Automations.
Work in your own worktree from origin/nightly, branch feat/loops-mac. Build on fixtures until T2 and T3 merge, then rebase and exercise the real flows. Follow DESIGN.md. Render light and dark from real data and list Departures.
Done when: the T4 tests pass, the preview baselines are updated, and an independent verifier with fresh context has run the Mac flows on an isolated Shepherd (Dev) build. Open a ready PR into nightly. Don't merge.
```

### T5

```
Read /Users/bailycase/Library/Application Support/Shepherd Nightly/pi/skills/b-mode/worker.md before anything else.
Goal: Shepherd Loops on iPhone, iPad and iPhone Duo (spec /tmp/shepherd-loops/spec.md, architecture /tmp/shepherd-loops/architecture.md). You build T5 of /tmp/shepherd-loops/plan.md. T1–T4 are merged; reuse T4's ShepherdUI Loops components. The boards are the spec: docs/design/boards/Loop{sPhone,Phone,PickPhone,EditorPhone,sPad}{,-dark}.png. Duo follows the existing DuoOpen/DuoBook Automations boards with these screens. Against a host without loops.v1, show Run loops only.
Work in your own worktree from origin/nightly, branch feat/loops-ios. Use isolated simulators only.
Done when: the T5 checks pass and an independent verifier has run the iPhone, iPad (both orientations) and Duo (three poses) flows, including a pick from the phone confirmed on the Mac. Open a ready PR into nightly with Departures. Don't merge.
```

### T6

```
Read /Users/bailycase/Library/Application Support/Shepherd Nightly/pi/skills/b-mode/worker.md before anything else.
Goal: finish Shepherd Loops (spec /tmp/shepherd-loops/spec.md, architecture /tmp/shepherd-loops/architecture.md). You build T6 of /tmp/shepherd-loops/plan.md: step placement across the Fleet (loopStep dispatch, loopReport result, fleet.dispatch.loop.v1), shepherd-cli loop list/context/signal, turning Loops on (remove the experiment and make the rename unconditional on Mac and iOS), and docs. T1–T5 are merged.
Work in your own worktree from origin/nightly, branch feat/loops-on. Run the full suite once on the result.
Done when: the T6 tests and the docs check pass, an independent verifier has rechecked every platform with the switch removed plus two-Mac Auto placement, and any open T4 or T5 verifier finding is resolved or signed off by the owner. Open a ready PR into nightly. Don't merge.
```
