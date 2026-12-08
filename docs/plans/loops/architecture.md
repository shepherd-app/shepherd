# Loops: architecture

Base: `origin/nightly` at `58df10474`. Paths are repo-relative. This follows ARCHITECTURE.md's
ownership rules:

| Layer | What goes there |
| --- | --- |
| `ShepherdCore` | Models |
| `ShepherdProtocol` | Wire, plus every consumer and its round trips |
| `ShepherdSessions` | Persisted mutations, processes, the scheduler |
| `ShepherdRemote` | Shared presentation rules |
| `ShepherdUI` | Components |
| `ShepherdApp` / `App/iOS` | Screens |

## 1. Principles

- **Extend, don't rename.** `Automation` stays the record, the wire name, and the persisted key.
  A Loop is an `Automation` with an optional `loop: LoopSpec`. Without it, the record is a Run loop
  and takes the exact code path it takes today. That keeps migration at zero and keeps old hosts and
  clients compatible.
- **Every step is an ordinary thread.**
  - Steps start through `SessionServer.startTriggeredRun`'s new-thread path, refactored into a
    shared `startLoopThread`.
  - Each step is marked with `AutomationOrigin` (plus a new `loopStep`), so the run log, sidebar
    grouping, unread dots and PR links keep working unchanged.
- **The host owns the cycle.** Cycle state lives in `<support>/loops/<id>/` and is driven by a
  `LoopCycles` component on the server queue. Clients only read it and send fenced controls.
- **Model work happens only inside step threads.** The following are deterministic host code:
  - metric readings
  - triggers
  - digests
  - the done check (except `agent`)
  - guardrails

## 2. Model (`ShepherdCore`)

New file `Sources/ShepherdCore/Loop.swift`. Every type decodes missing fields with defaults (rules.md:
"New persisted fields decode with defaults").

```swift
public struct LoopSpec: Codable, Hashable, Sendable {          // Automation.loop
    public var goal: String                                    // ≤ 2 KB
    public var metric: LoopMetricSpec?
    public var signals: [LoopSignalSource]                     // default [.github(defaults)]
    public var steps: LoopStepNotes                            // optional per-step instructions
    public var doneCheck: LoopDoneCheck                        // .agent | .command(String) | .metric
    public var afterDone: LoopAfterDone                        // .stop | .keepWatching
    public var pick: LoopPickMode                              // .ask (default) | .recommended
    public var explore: LoopExplore                            // .top (default) | .all
    public var budget: LoopBudget                              // cyclesPerDay 6, openPRs 2, tokensPerCycle 4_000_000, stepSeconds 7200
    public var placement: LoopPlacement                        // .thisMac | .mac(hostID) | .auto
    public var mcpServers: [String]                            // names the step threads may load
    public var onSlip: Bool                                    // metric trigger (needs metric); default true with a metric
    public var continues: Bool                                 // start the next cycle when one ends; default false
}
public struct LoopMetricSpec: Codable, Hashable, Sendable {
    public enum Source: Codable, Hashable, Sendable { case command(String), ci(workflow: String, measure: CIMeasure, runs: Int), githubCount(query: String), agent(description: String) }
    public var source: Source; public var unit: String; public var better: Direction /* lower|higher */
    public var target: Double; public var intervalSeconds: Int /* ≥ 300, default 3600 */; public var slipPercent: Double /* default 5 */
}
public enum LoopStep: String, Codable, CaseIterable, Sendable { case suggest, solutions, pick, build, reflect, run }
public struct LoopCycle: Codable, Hashable, Sendable, Identifiable {   // loops/<id>/cycles.json
    public var id: UUID; public var number: Int; public var revision: UInt64
    public var trigger: String?; public var startedAt: Double; public var endedAt: Double?
    public var phase: Phase   // suggesting, solving, picking, building, reviewing, reflecting, done, nothingToDo, stopped, failed, interrupted
    public var steps: [LoopStepRecord]          // agentID, step, suggestionID?, state, startedAt, endedAt, tokens, failure
    public var suggestions: [LoopSuggestion]    // id, title, evidence[], impact, confidence, state(open|exploring|solved|dismissed), dismissReason
    public var options: [LoopOption]            // id, suggestionID, letter, title, summary, pros[], cons[], scope, risk, expect, designRef?, recommended
    public var pick: LoopPick?                  // optionID?, text?, by(person|auto), at
    public var pullRequestURL: String?; public var prState: PRState?   // open|merged|closed
    public var reflection: LoopReflection?      // outcome(helped|noChange|hurt|rejected), lesson, goalMet, before, after
    public var tokens: Int
}
public struct LoopJournalEntry: Codable, Hashable, Sendable, Identifiable { id, at, kind, cycle?, text, detail?, pinned }
public struct LoopReading: Codable, Hashable, Sendable { at: Double; value: Double?; failure: String? }
public enum LoopGoalState: String, Codable { case working, met, slipped }
```

Changes to existing types:

- **`Automation`** (`Models.swift:457`): add `loop: LoopSpec?`. It is encoded only when non-nil, so a
  Run loop's JSON is byte-identical to today's.
- **`AutomationOrigin`** (`AutomationTrigger.swift:456`): add
  `loopStep: LoopStepRef?` (cycleID, step, suggestionID?).
- **`AutomationTrigger` gets no new case.**
  - Its decoder throws on an unknown `type`. An old client would then fail to decode the whole
    workspace, so a new trigger kind would break old iPhones.
  - Goal loops keep `trigger` as manual, schedule or GitHub, which every client reads. The two new
    triggers are flags in the spec: `LoopSpec.onSlip` (the metric trigger) and
    `LoopSpec.continues`.
  - `Automation.isTriggered` becomes `!trigger.isManual || loop != nil`, so a Goal loop is never
    treated as a launch-started watcher.
  - An old client sees a metric-only Goal loop as a manual automation with Run now. That is
    harmless: it starts a cycle.
- **`AutomationSettings`**: add `loop: LoopSpec?`. Nil keeps the saved value, the same rule as
  today's fields.
- **`LoopTemplate.builtIns`**: Security, CI health, Performance and Bug backlog as data, pure and
  testable.

Validation lives in `LoopSpec.validationError` beside `Automation.triggerValidationError`. The rules
are in spec §2.

## 3. Storage and migration

| Data | Where | Bound | Damage rule |
| --- | --- | --- | --- |
| Definition | `state.json` → `automations[].loop` | 1 per loop | As today |
| Cycles | `<support>/loops/<id>/cycles.json` | Newest 50 | Same as `automation-runs.json`: an unreadable file is never rewritten; the loop holds with a reason until fixed |
| Journal | `<support>/loops/<id>/journal.jsonl` | 500 + every lesson | Append-only. A bad line is skipped and reported, never rewritten |
| Readings | `<support>/loops/<id>/readings.jsonl` | Hourly for 30 days, then daily | Same as the journal |
| Inbox | `<support>/loops/<id>/inbox/` | 10 newest, 64 KB read, 14-day expiry | Files are data |
| Digests | `<support>/loops/digests.json` | 14 days | Rebuilt from the journal if damaged |
| Trigger cursors | `automation-triggers.json` (existing `Record`) | Gains `nextReadingAt`, `readingFailures`, `goalState` | Existing |
| Step runs | `automation-runs.json` (existing) | `AutomationRun` gains `cycleID`, `step` | Existing |

- **Migration is a no-op.** There is no migration code, and none is needed. The test that guards it:
  decode a `state.json` fixture captured from `nightly`, re-encode it, and expect byte-identical
  `automations`.
- **Deleting a loop** also removes `loops/<id>/`.
- **Writing:** a new `LoopStore` (`Sources/ShepherdSessions/LoopStore.swift`) owns the files. It
  follows `AutomationRunLog`'s pattern: confined to the server queue, with writes off it, in order.

## 4. Wire and protocol (`ShepherdProtocol`)

### Capabilities

`Capability.swift` gets:

- `loops = Capability("loops.v1")`: the host serves cycles, journal, readings and picks, and accepts
  `LoopSpec`.
- `loopsExperiment = Capability("experiments.loops.v1")`: the Settings ▸ Experiments ▸ Loops switch
  (`HostSettings.loopsEnabled`, `HostSettingChange.loopsEnabled`). It is the same pattern as
  `goalsEnabled` and `projectsEnabled`.
- `fleetDispatchLoop = Capability("fleet.dispatch.loop.v1")` (T6): the receiving Mac returns a step
  report in its dispatch result.

### `RemoteAutomationRequest` (`RemoteAutomations.swift`)

New cases, sent only when the host lists `loops.v1`. `MessageSpec.table` keeps one row for
`automation`, and the host checks the capability per case.

| Case | Answer |
| --- | --- |
| `cycles(limit:)` | `.cycles([LoopCycle])` |
| `cycle(id:)` | `.cycle(LoopCycle)` |
| `pick(cycleID:, revision:, optionID:, text:)` | `.ok` or `stale_revision` / `not_picking` |
| `explore(cycleID:, revision:, suggestionID:)`, `dismiss(…, reason:)` | `.ok` |
| `retryStep(cycleID:, revision:, step:)`, `stopCycle(cycleID:, revision:)` | `.ok` |
| `journal(before:, limit:, kind:)` | `.journal(LoopJournalPage)` |
| `addNote(text:)`, `pinEntry(id:, pinned:)`, `deleteEntry(id:)` | `.ok` |
| `readings(since:)`, `readNow` | `.readings([LoopReading])` |
| `digest(day:)` | `.digest(LoopDigest)` |
| `addSignal(name:, text:)` | `.ok` |

Other wire changes:

- **`RemoteAutomationDraft`:** add `loop: LoopSpec?`. Nil keeps the host's value, so an old client's
  edit never strips a Goal loop.
- **`RemoteAutomationResult`:** add `.cycles`, `.cycle`, `.journal`, `.readings` and `.digest`.
- **Events:**
  - `automationsChanged` carries an optional `automationID` and `cycleID`, so a client can refetch
    one loop.
  - `automationNotify` gains kinds: `pick`, `goalMet`, `goalSlipped`, `prOpened`, `guardrail` and
    `digest`.
- **Every control carries the cycle `revision` fence** (rules.md: "Every control carries a fence").

### Extension messages (`ExtensionMessage.swift`, `+Speaker.swift`, `SessionServer.handleLine`)

| Message | Who may send | Answer |
| --- | --- | --- |
| `loopList`, `loopRead(id)` | Any thread | `ExtensionReply.loops`, `.loop(context)` |
| `loopSignal(id, text)` | Any thread | `.ok` |
| `createLoop(...)`, `updateLoop(...)`, `loopPick(...)` | Not automation or loop-step threads | `.ok` |
| `loopSuggest`, `loopOptions`, `loopReflect`, `loopMetric`, `loopNote` | Only the step thread whose `automationOrigin.loopStep` matches the step (`speaksFor` = the agent) | `.ok` or a validation error the model can fix |

The `automation_*` tools stay in `Extensions/shepherd-panes.ts`, sending the same `createAutomation`
and related messages. Their descriptions say "Alias of loop_…". The new `loop_*` tools are deferred
(`later(DEFER, LOOPS)`), as automations are today, to keep the context budget
(docs/context-budget.md).

### Round trips

Every new case gets a row in the protocol round-trip tables and in `RemoteMessageTests`, as rules.md
requires.

## 5. Runtime: how cycles create threads

```mermaid
sequenceDiagram
  participant T as AutomationTriggers (actor)
  participant S as SessionServer (queue)
  participant L as LoopCycles
  participant A as Step thread (pi)
  T->>S: host.start(automation, events)
  S->>L: loop? startCycle : startTriggeredRun (unchanged)
  L->>S: startLoopThread(step: .suggest, prompt: LoopPrompt.suggest(...))
  S->>A: new thread, worktree, automationOrigin{loopStep}
  A->>S: loop_suggest(...)  (ExtensionMessage)
  S->>L: record suggestions → start Solutions for the top one
  A-->>S: turn settles (state commit)
  S->>L: observe(old,new): step settled; missing report → step failed, cycle needs you
  L->>L: options in → phase picking → automationNotify(pick)
  Note over L: pick (client request or auto) → Build thread with goal = done check
  S->>L: PullRequestLinks: PR opened / merged / closed for the build agent
  L->>T: next reading after merge + settle
  L->>S: startLoopThread(step: .reflect) → loop_reflect → journal, goal state
```

### Components

| Piece | File | What it does |
| --- | --- | --- |
| `LoopCycles` | `Sources/ShepherdSessions/LoopCycles.swift` (new) | The cycle state machine, pure where it can be. `func next(cycle, event) -> (cycle, [LoopEffect])`. Effects: `startStep`, `notify`, `journal`, `readMetric`, `endCycle`. Unit-testable without processes |
| Server glue | `Sources/ShepherdSessions/SessionServer+Loops.swift` (new) | Runs effects on the server queue. `startLoopThread` is factored out of `startTriggeredRun`, so worktree, model pin, space and `automationOrigin` handling are shared. `observe(old,new)` runs beside `runLog.record` at the three commit sites (`SessionServer.swift:7879`, `:8179`, `:11346`) |
| Prompts | `Sources/ShepherdSessions/LoopPrompt.swift` (new) | Per-step prompt: the spec, goal, digest of the journal (≤ 6 KB), readings, and fenced `<loop-signal>` / `<github-event>` data (reusing `AutomationRunText.fenceSafe`), plus the step's contract (which tool to call, what not to do). Bounded with `AutomationRunText.bounded` |
| Dispatch | `AutomationTriggers.dispatch` (`AutomationTriggers.swift:531`) | Unchanged for Run loops. For Goal loops, the batch is one event → one cycle, gated by `cyclesPerDay` (reusing `maxPerDay` counting), the at-most-one-open-cycle-before-pick rule, and `heldReason` when open PRs are at the cap |

### Step rules

- **Build** starts its thread with a pi goal: after start, send `NativeGoalAction.set(text:)` with
  the done check and option. It reuses `GoalExtension`, so the thread keeps working until
  `goal_finish`. Requires the host's `goalsEnabled`. Without it, Build runs as a plain turn.
- **Merge refusal:** Shepherd's forge merge (`SessionServer.forge` merge, `RemoteForgeRequest` merge)
  refuses a PR whose head branch belongs to a loop build thread while the request comes from that
  thread (`loop_scope`). A person's merge is allowed.
- **Budgets:** step time and per-cycle tokens are checked on each status commit from agent usage (the
  same source as `ProjectUsage`). Over budget, the thread is stopped (`stopAgent`), the step ends
  `failed("budget")`, and the cycle goes to Needs you.
- **Restarts:** `LoopCycles.recoverAfterRestart()` marks live steps `interrupted` and the cycle
  `interrupted` (rules.md: unattended work never resumes). Triggers keep firing. A pending pick
  survives, because waiting on a person is not work.
- **Scope:** step threads are automation agents (`SHEPHERD_AUTOMATION=1`). They get no
  `automation_*` / `loop_create` tools, no Fleet dispatch (`fleet_scope`), and no `agent_spawn`
  without the existing setting. A new env var `SHEPHERD_LOOP_STEP=<id>:<cycle>:<step>` turns on
  that step's tool only (`StatusExtension.swift:215`).
- **Mockups:** a Solutions step thread gets a `DesignGrant` to create designs (`design_create`,
  #1082) when the option touches UI. `LoopOption.designRef` links it. Clients render thumbnails
  through the existing design renderer.

### Metric collection and digests (`AutomationTriggers`)

- **`LoopMetrics`** (`Sources/ShepherdSessions/LoopMetrics.swift`, new) holds the readers and is
  mostly pure:
  - **command:** runs through the login shell, like `gh`. 120 s timeout, 64 KB of output. The last
    number or `{"value"}` is the reading.
  - **ci:** `gh run list --workflow … --json conclusion,durationMs`
  - **githubCount:** `gh api search/issues -f q=… --jq .total_count`
  - **agent:** no reader; the value comes from `loop_metric` in Reflect.

  The `Source` struct gains `readMetric`, so tests inject readers the way they inject GitHub
  fetches today.
- **Tick:** the existing tick schedules readings per loop (`nextReadingAt`), then evaluates in order:
  1. the slip trigger (`onSlip`): a reading misses the target by more than `slipPercent`, or worsens
     against the post-Reflect baseline
  2. the goal state: met or slipped
  3. the `continues` trigger
- **Failures:** three consecutive failures call `pauseForError`, as GitHub errors do.
- **Digest:** `LoopDigest.build(journal, readings, cycles, day)` is pure. At 09:00 the tick builds the
  digest, saves it, and posts it through `outbox` and `PushNotifications`, only if something changed.

### CLI (T6)

- `Sources/shepherd-cli/LoopCLI.swift`: `loop list | context <loop> [--json] | signal <loop> <file|->`.
- It delegates to the app executable over `host.sock` (local only), like
  `FleetWhereCommand` (`Sources/ShepherdSessions/Fleet/FleetWhereCommand.swift`).

## 6. Fit with Projects and Fleet

- **Projects:**
  - A Project-owned loop keeps today's path (`runProjectAutomation`, revision-checked
    `ProjectAutomationAction`).
  - In v1, `LoopSpec` on a Project automation is refused with `project_scope` until Q3 is decided.
  - The later path is already clear: each step becomes a Project task, Pick becomes a
    `ProjectDecision` card (same shape: question, 2–5 options with tradeoffs, a recommended option),
    and the coordinator sees cycle events as worker events.
  - Project threads still start no loops (`project_scope`).
- **Fleet, the whole fleet as one unit:**
  - `LoopPlacement.auto` places each **step thread** with `FleetPlacement` (pure, existing).
  - Off this Mac, the step goes as a Fleet dispatch (`FleetDispatchCreate`) of a new kind,
    `loopStep`, idempotent on `cycleID+step`.
  - The receiving Mac starts the thread with `SHEPHERD_LOOP_STEP` and validates the step report
    locally (the same tool schema).
  - The report returns in `fleetDispatchResult` as a new optional `loopReport` field, behind
    `fleet.dispatch.loop.v1`. Status flows through `fleetDispatchChanged`, so the cycle shows
    "Solutions on mini".
  - Metric readings and the cycle stay on the owning host, the one whose `state.json` holds the
    loop. They don't move.
  - The fleet's `fleetThreadsCanSend` gate doesn't apply: this is the host placing its own work,
    like New thread's Auto. The per-Mac running cap (8) still applies.
  - A target without the capability is skipped by placement (`FleetPlacementReason.tooOld`).
- **Host drain and pause:** loop steps are automation runs, so the update drain and Pause all triggers
  treat them as they treat runs today.

## 7. UI surfaces and files

Boards: `docs/design/boards/Loop*.png` (canvas page "Loops · Mac, iPhone, iPad" in the Shepherd chat
UI design).

| Surface | Files |
| --- | --- |
| Shared components | `Packages/ShepherdUI/Sources/ShepherdUI/Components/Loops/` (new): `LoopMetricChart` (sparkline and full chart with target and PR marks), `LoopCycleSteps` (5-step strip), `LoopSuggestionRow`, `LoopOptionCard` / `LoopOptionRow`, `LoopJournalRow`, `LoopDigestStrip`. Previews in `Previews/LoopsPreviews.swift` |
| Presentation | `Sources/ShepherdRemote/LoopPresentation.swift` (new): step words ("Done, 4m", "Asks you", "After the PR merges"), metric formatting, the last-column wording, beside `AutomationPresentation.swift` |
| Mac page | `Sources/ShepherdApp/Pages/AutomationsPage.swift` (list: the Goals and Runs sections, Now column, digest strip), `AutomationsPageModel.swift`, new `Sources/ShepherdApp/Pages/LoopPage.swift` (Cycle, Journal and Runs tabs), `LoopPickSheet.swift`, `AutomationEditorSheet.swift` (the Goal sections), `ShepherdViewModel+Automations.swift` / `+RemoteAutomations.swift` (new requests), `PageDestinations.swift` |
| Sidebar | `Sources/ShepherdSidebar/SidebarActivity.swift` (the group title becomes "Loops"; a step thread nests under its loop; Pick in Needs you) |
| iPhone / iPad / Duo | `App/iOS/Automations/*`: `AutomationsScreen` → the Loops list, `AutomationDetailScreen` → the Loop detail, new `LoopPickScreen.swift` and `LoopJournalScreen.swift`, `AutomationEditorScreen` sections, `AutomationsStore` requests, `MobileLayout+Automations.swift` metrics, the tab label and glyph |
| Agent tools | `Extensions/shepherd-panes.ts` (`loop_*`, aliases), `Sources/ShepherdRemote/NativeToolWords.swift` (tool words for `loop_*`) |

Naming: user-visible strings move to "Loop(s)" behind `loopsEnabled`, and `SHGlyph` gains `loops`
(`arrow.triangle.2.circlepath`). Swift type names keep `Automation*`.
