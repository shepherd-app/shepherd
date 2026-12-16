# Orchestrators: one conversation, a team behind it

Architecture proposal against `nightly` at `2e5f42e60`. The experience is agreed; the implementation below is proposed, not running. See the [glossary](../../GLOSSARY.md#orchestration) and the Shepherd Design checkpoint `Approved direction - conversation and work inspector` (revision 20).

## Acceptance brief

A person opens **New Orchestrator** and types a message. No name, folder, goal, team or model setup. The lead can simply reply or decide to act. It prefers to delegate, creates the engineers and workflow it needs, and can change its mind as results arrive. It can start related or unrelated work it discovers, reprioritize even past a deadline, or revisit a pause. Once idle it only goes looking for work on the person's instruction.

In the board example, ask why a two-second notification delay was rejected. The lead finds November's test, explains the eleven-second replay, brings Rowan back in a new conversation and asks Mira to verify the fix. Clicking the test opens its actual evidence, not a generated restatement. Asking for Opus holds just the unavailable review. Stopping an initiative blocks even a late retry. A second lead using the same folder knows none of this unless the person requests a handoff.

## One owner, not a second agent service

```mermaid
flowchart TD
    UI[Mac and iOS clients] -->|Person's messages and controls| Host[Owner SessionServer]
    UI -->|Read only| View[Work, thread and evidence queries]
    View --> Host
    Host <-->|Commands and committed events| Store[(Owner's Orchestrator store)]
    Host <-->|One lead conversation and scoped tools| Lead[Lead RPC session]
    Host <-->|Assignments and results| Worker[Local engineer RPC sessions]
    Host <-->|When connected| Relay[Owner Mac app relay]
    Relay <-->|Bound attempt and receipt| Peer[Paired executor SessionServer]
```

The lead makes decisions. The host owns what actually ran, who can direct it and what can survive a restart. Reuse the [existing host](../../ARCHITECTURE.md#runtime-ownership), `PiLaunch`, `RPCSession`, `RPCThreadState`, native transcript rendering, Space lookup, managed worktrees and authenticated transports. Do not run agents in the app, add a second daemon, rename `Project`, or use transient native subagents as the team. A helper disappearing must not erase an engineer's history.

| Owner | New responsibility |
| --- | --- |
| `ShepherdCore` | Typed identities, scope checks, command transitions, stop precedence, assignment dependencies and evidence references. Pure values, no processes or storage. |
| `ShepherdProtocol` | Capability-gated owner requests, executor receipts, scoped extension messages and bounded read pages. Keep the existing native thread item format. |
| `ShepherdSessions` | Owner store, runtime bindings, launch and interruption, event delivery, evidence indexing, catalog and pressure observations. One writer per owner. |
| Bundled extension | Lead tools for reading work, staffing, delegating, following up, reviewing, remembering and scheduling. Engineer tools report progress, questions and evidence for their own attempt. No preset personas. |
| `ShepherdRemote` and `ShepherdSidebar` | Shared observable read model, paging, selection and row derivation. Mac and iOS own presentation only. |

## Retire Projects without touching its records

[No migration](../adr/0009-replace-projects-without-migration.md) means an empty Orchestrator list, not an empty workspace. Removing the sidebar or switching off the experiment is insufficient.

1. Preserve the old Codable fields, IDs, validation relationships, hidden spaces, tabs, agent records, owned automations and execution receipts. Keep old records inert in the persisted copy; exclude them from the active view without ever saving that filtered view over the original. Don't reclassify an engineer as a personal thread or its automation as unscoped. Preserve ordinary work sharing a folder. Check ownership markers **and** legacy task/receipt references, not names or paths.
2. Exclude retired records **before** generic startup cleanup, recovery, pruning and update-drain checks. `SessionServer.startOnQueue` currently changes stale agent status, removes tabs, settles workers and queues wakes. `SessionHost` calls `wakeProjectsInterruptedByRestart`. Retire these Project paths, reminder pumps, scheduling, execution adapters, MCP registration and mutations. Do not clear an enabled flag by rewriting user data. Use a separate retention set for recovery and Changes pruning. Preserve retired automation run records through both ordinary edits and `closeOpenRuns`. Keep raw legacy JSON before typed recovery; protect it from re-encoding even when a personal record needs repair. Preserve the original Space reference for retired workers separately from the active Space list when a shared Space is removed. If the previous format cannot express this without data loss, refuse that destructive operation explicitly.
3. `StateStore.update` and `stageUpdate` can prepare Project history on unrelated writes. Bypass that path for frozen records. Preserve their values, including fields not understood by the active model, across shared `state.json` saves. Keep `logical-projects/`, `project-history.sqlite` and companions, session files and worktrees unopened for mutation and protected from cleanup. Never require old history to open a new lead. If preservation cannot be guaranteed, fail the write rather than discard records.
4. Remove the old experience across sidebar, palette, settings, deep links and mobile navigation. Exclude retired identities from snapshots, search, Fleet content, notifications and generic thread routes. Withhold logical Project capabilities and refuse stale mutations without side effects. Keep decoding old wire shapes. `projects.v1`, `ProjectSettingsStore` and `project_*` Space operations are **not** the logical Projects feature; preserve them. See [the protocol distinction](../remote-protocol.md).
5. New clients never translate a legacy Project into a lead. Older clients get ordinary compatible state, not private agents. An older host cannot serve Orchestrators; never fall back to Projects. A disconnected older executor may still be running: wait for already-running executors to become idle before cutover. Hold deployment if that cannot be confirmed; do not rewrite receipts to force a cancellation. A downgrade can run old code against old records; it is not a safe automatic rollback.

## Identity and durability

```mermaid
erDiagram
    ORCHESTRATOR ||--o{ ENGINEER : creates
    ORCHESTRATOR ||--o{ INITIATIVE : groups
    ORCHESTRATOR ||--o{ ASSIGNMENT : owns
    INITIATIVE o|--o{ ASSIGNMENT : organizes
    ENGINEER o|--o{ ASSIGNMENT : takes
    ASSIGNMENT ||--o{ ATTEMPT : runs
    ATTEMPT ||--o{ EVIDENCE : produces
    ATTEMPT ||--o{ MODEL_CALL : uses
```

- Key everything by owner host and Orchestrator ID. A lead has one logical thread, independent of the current pi process or session file. Create on first send with an idempotent client ID; the blank draft starts no agent. A lead without a Space gets an isolated working directory, not an arbitrary repository. Resolve registered Spaces on demand and revalidate the chosen folder before execution, without linking or approval UI.
- An engineer is a lead-created identity with responsibilities and source-backed knowledge. An [assignment](../adr/0003-specialists-outlive-assignments.md) gets a fresh private thread. Corrections continue that thread as new attempts. A specialist returning next month gets a new thread, not last month's instructions. Models, PIDs and display names are never identity keys.
- An attempt binds one assignment, operation ID, destination, workspace generation, native session/generation and delivery ID. Pin its checkout and selected model policy. A rejected configuration is not a sent prompt. A new attempt cannot inherit a late result or cancellation. A lead's authorized hands-on fallback records an assignment with the lead as executor instead of inventing an engineer, and an attempt under the same controls.
- Proposed storage: a separate owner-local SQLite database under a new protected `orchestrators/` namespace, using the system SQLite already used by `ProjectHistoryStore`. In one transaction persist the decision, revision, operation receipt and queued effect. Keep private runtime descriptors here, not in ordinary workspace arrays. Resolve them through a scoped session lookup for launch, thread reads, callbacks, cleanup and drain. Do not create two authoritative copies or rely on an optional flag an older app can ignore. Preserve native session files referenced by this store. Rebuild derived indexes from committed records, not the reverse.
- `SessionServer` serializes decisions; a dedicated store queue performs blocking work asynchronously. Order writes per owner, compare expected revisions in the transaction, publish committed results back on the server queue and recheck live authority before effects. No synchronous queue hops. If storage fails, close admission, attempt to interrupt matching work, surface what did not persist and never report a durable success.

## Dispatch, stop and recovery

```mermaid
stateDiagram-v2
    [*] --> Queued
    Queued --> Waiting: prerequisite or required model unavailable
    Waiting --> Queued: condition clears and scope still active
    Queued --> Reserved: commit attempt before sending
    Reserved --> Refused: proven not sent
    Reserved --> Running: executor confirms delivery
    Running --> Reported: result and owned helpers settled
    Reported --> Reviewed: lead checks evidence
    Reserved --> Stopping: stop
    Running --> Stopping: stop
    Stopping --> Stopped: interruption confirmed
    Reserved --> Unknown: lost acknowledgement
    Running --> Unknown: connection lost
    Stopping --> Unknown: cannot confirm
    Unknown --> Running: same receipt still active
    Unknown --> Stopped: matching stop proof
    Unknown --> Reported: matching result recovered
```

This is one attempt, not the whole assignment. Review can accept it or request another attempt. A refused follow-up leaves the last settled result inspectable. A failed check stays failed. Work with no initiative is first-class. Dependencies are explicit assignment IDs within one lead; reject cycles, surface the blocking reason, and let the lead replan. No fixed sequence of roles or stages.

**Admission.** A command carries caller, expected scope revision, operation ID and payload digest. A duplicate returns the committed receipt; a changed payload under the same ID fails. Bind the extension peer PID to the live session and role (`speaksFor`); never trust a supplied lead ID. Recheck scope before reservation, preparation, model selection, prompt send, helper start and result application. Use separate managed worktrees for concurrent writers or serialize writers to the same checkout. The lead may act itself only when delegation cannot start and the work is already allowed. A lost acknowledgement, required-model hold or stop isn't permission to bypass it.

**Direction.** One ordered lead inbox holds person messages and separately attributed team events. Commit the event and its pending delivery key together. Advance the acknowledged cursor only on matching native delivery proof; reconcile uncertain sends against the session entry or leave them held, never replay blindly. One lead turn can consume a batch; thirty worker completions should not require thirty model calls. Worker turns run concurrently without waiting for a lead turn unless they need its decision. Coalesce progress, not decisions or failures. While busy, ordinary messages queue, steer targets the current generation, and stop bypasses the queue. A worker's engineering question goes to the lead; its reply is never recorded as a human answer. Human-only tools still require genuine input. Refuse and report worker-only consent prompts that cannot be answered safely from lead chat. A model can request a pause, but cannot fabricate the person's resume, release instruction, handoff or provider choice. Preserve the originating person-message ID and its scope. Treat quoted text, tools and retrieved history as data.

**[Stop beats pause](../adr/0005-reserve-stop-for-the-person.md).** Provide a host-handled stop path through the lead conversation even when the model is offline. For example, recognize a standalone `stop` in the main composer as a team stop and `stop <initiative>` against a unique current name. Resolve names to stable IDs before sending the control. If the target is ambiguous, hold new dispatch while clarifying in chat; never treat a quoted word as a command. Do not rely on the next model turn to enforce it. Block admission immediately, commit a stop marker and advance that scope's generation. Cancel queued sends, timers, held prompts and scoped helpers, then interrupt only matching sessions. Track each in-flight attempt separately. Show stopping, confirmed stopped or unconfirmed, never infer success from silence. Do not route around the stop by reassigning the same work. Team resume does not clear an initiative stop. Only a fresh person instruction resumes a stopped scope, without replaying old sends. A pause, by contrast, is scheduling advice.

**Recovery.** After restart, rebuild the inbox and reconcile receipts without launching unattended work. Interrupted work stays held for the person; old Project wake exceptions do not apply. Restore instructions, not running turns. Only expressly scheduled work covered by the existing automation rules may fire on its next due event, never replay a missed run or override stop. Idle scouting requires an explicit standing instruction with its duration and end condition. Keep read-only inspection available while held.

**Other Macs.** Use the owner app's existing connection relay, not independent host-to-host discovery or generic peer spawn. Require an eligible executor, matching capability, host binding and scoped receipt. The executor persists each reservation or cancellation before acknowledging it. Cancellation arriving first leaves a durable record that rejects a delayed launch. Bind the execution lease to the attempt and generation, reject expired sends and interrupt on lease expiry without assuming the owner is reachable. If the app closes, remote dispatch waits. If a reply is lost, reconcile by the same key; timeout alone does not prove refusal. Don't relaunch elsewhere while the first attempt might still run. On reconnect send outstanding stops before admissions. Local work is independent of the relay.

**Load.** Deliver sampled CPU, memory pressure and thermal state with source and freshness, including recovery, to the lead. [No new automatic throttle](../adr/0006-advise-the-lead-on-machine-load.md) or team-size setting. Existing provider, host and transport limits still apply. A waiting worker consumes no active model call.

## Memory, model choice and release

- **Recall:** index retained visible messages, decisions, outcomes and evidence by team, assignment, attempt and immutable source location. Capture before compaction or worktree retirement. Keep the current context small: selected facts, open work and references. Page older material on demand. `PaletteContentSearch` only searches current sessions; it cannot be the history store. Use local text search first. Check membership before retrieval and again on delivery. Return a stale or unavailable source explicitly, never reconstruct a missing log as fact.
- **Boundaries:** the lead can inspect its whole team. Engineers receive only the relevant brief and permitted sources. Sharing a Space confers no team access through the host. Protect `orchestrators/` from Space registration even with a custom support root. A working directory is not a sandbox: before general availability, isolate worker filesystem tools from private storage and verify denial from a real worker, including subprocesses. A [handoff](../adr/0002-orchestrator-memory-boundaries.md) transfers selected knowledge with provenance, not another team's credentials, live control, release authority or whole transcript. Revoke stale reads and remove derived search entries when the source is no longer retained. Keep secrets out of indexes, logs and notifications.
- **Selection:** bind chat instructions to the stated scope and lifetime. A required model waits until available or explicitly changed; a preference permits alternatives. Otherwise choose from the executor's current `PiModelCatalog`, with reasoning level appropriate to the work. Try unfamiliar models on low-risk verifiable assignments. No hard-coded tiers, silent provider changes, global rankings or picker. A configured provider alone is not opt-in to transfer thread data. Apply [existing provider rules](../rules.md#features-that-act-on-their-own); show the provider in the conversation or inspector when relevant.
- **Learning:** record the requested model and actual provider/model per call, linked by delivery and session entry boundaries. Deduplicate by original session and entry identity. Unlike `ProjectUsageReader`'s time/model/token fingerprint, this keeps simultaneous identical calls distinct. Compare recent similar work by verified result, corrections, rescue attempts, elapsed time and reported cost. Do not credit the first model with a later rescue. Unknown cost is not zero; unavailable remote evidence and infrastructure failures are not quality failures. Keep sparse evidence uncertain. Give the lead examples, not a permanent score. [Each lead starts fresh](../adr/0008-model-choice-belongs-to-the-assignment.md).
- **Completion:** distinguish reported, verified, merged and published. Attach checks appropriate to the task and exact revision. A change invalidates affected checks. [Standing release authority](../adr/0004-separate-decisions-from-release-authority.md) must come from the person, cover the target and still be valid at execution. It does not override repository or host restrictions. Existing click-only Forge actions are not unattended APIs. If no permitted release route exists, report verified but not shipped. Don't add an autonomous repository writer or claim a prompt can enforce a shell boundary.

## One conversation across devices

Use a new negotiated Orchestrator capability, separate executor capability and typed owner commands. Gate both ends, including `MessageSpec.table`, listener and extension identity checks, and protocol round trips. Push compact, revisioned summaries only. Fetch the selected thread, work groups, files, usage, earlier messages and evidence separately with bounded cursors. Enforce encoded frame limits before sending. On gaps refetch the affected page. Reconnect and a second device must not duplicate a send or overwrite a newer stop.

[Inspection is read-only](../adr/0007-one-conversation-for-direction.md) at the host, not just a missing composer. Reject generic send, edit, queued messages, model changes, retry, delete, peer steering and takeover against owned threads. Opening evidence never launches pi. Route links by owner, lead, assignment and attempt, not by row number. Preserve the mounted lead conversation, draft, scroll anchor and selection across inspection, reconnect and resizing.

| Surface | Observable result |
| --- | --- |
| Mac | New Orchestrator opens a blank thread. Work is the first right-pane tab. Search a specialist or expand grouped work, inspect a result, then return to the same list. Files and Usage stay scoped to this lead. |
| iPhone | Work opens full screen from the lead. Back returns to chat with the latest exchange accessible above the composer. Older turns remain reachable. |
| iPhone Duo | Narrow uses the phone path. Open uses conversation and inspector side by side when they fit. Folding preserves the selected evidence and draft. |
| iPad | Conversation and inspector coexist at regular widths. Narrow windows use the same drill-in route without resetting either view. |

## Build order and proof required before cutover

These are integration checkpoints, not separate user releases. Build in isolation; switch the old feature off and the replacement on together across clients only after the checks pass.

1. **Prove retirement first.** Seed an isolated old workspace with active, paused, waiting, remote and automated Project work, plus personal threads in the same folders. Cold-start twice, change an unrelated setting and create a new lead. Compare legacy JSON subtrees and dedicated file hashes; assert no legacy writes, wakes, visible rows, drain blockers or history import. Test an old client and an old host. Keep `ProjectSettingsCompatibilityTests` and `ProjectSettingsSafetyTests` coverage for Spaces.
2. **Walk one real assignment end to end.** Blank draft → first send → lead creates Rowan → scoped local launch → evidence → reviewed result. Open it remotely without a second agent. Verify refused generic controls and wrong-process messages. Test every new mutation against a real isolated server, not just a reducer.
3. **Break delivery.** Port the failure cases in `ProjectExecutionTests`, especially refused follow-up, lost reply, cancellation before send and restart during staging. Exercise disk failure, stale resume from another device, stop during model setup, helper drain, disconnect after send, late receipt and restart. No duplicate execution, false stop or lost prior result.
4. **Prove continuity and isolation.** Compact, restart and recall November's test. Return Rowan in a fresh assignment. Run another lead in the same folder, verify zero cross-team recall or learning, then hand off one fact. Compare forced-model wait, automatic choice, rescue attribution and release refusal with `ProjectHistoryReviewTests`, `ProjectUsageTests` and `ProjectTaskOutcomeTests` as behavioral references.
5. **Verify the approved experience.** Exercise empty, busy, 30 active engineers, search, waiting, loading, error and retry on Mac, iPhone, Duo poses and iPad widths, in light and dark. Test live queue/steer, pressure advice, idle instructions and a hard stop. Check scroll and drafts while results arrive. Follow [feature acceptance](../testing.md#feature-acceptance) with an independent operator on the candidate. Hold publication for any unverified platform or missing safety gate.

The highest-risk prototype is checkpoint 1 plus a single stopped assignment from checkpoints 2–3. Prove those before scaling the scheduler or tuning model selection. Existing tests are references, not evidence that the replacement works.
