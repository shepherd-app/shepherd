# Fresh-eyes review inside Projects

**Status: proposal: recommendation B, open questions Q1–Q5 not yet decided by the owner.** Merging this doc is not approval to build it. Nothing here is built. Retire this file and its `KEPT_PLANS` entry when the work lands or is dropped.

b-mode ends every plan and every diff with b-check: three reviewers who never saw the conversation read the change and report
what's wrong. In a Shepherd Project, workers can't start those reviewers, so each Project worker so far skipped b-check and
reviewed its own diff. That is the weakest kind of review: the author checks their own assumptions. This doc lists what b-check
needs, where and why Projects refuse it, four ways to allow it, and a recommendation.

Line references are to `origin/nightly` at `e1857cc93`.

## 1. What b-check needs

Sources: the user's `b-check/SKILL.md`, `b-check/focuses.md`, `b-mode/models.md` and `b-mode/playbooks/feature.md`
(installed skills, not in this repo).

| Need | Detail |
| --- | --- |
| When | Twice per feature: on the plan when there is a real design choice (feature step 3), and on the diff before shipping (step 7). The orchestrate playbook runs it once per worker PR. |
| How many | Exactly three helpers, started at once. One focus each: *Explain it back*, *Facts*, *Needed?* |
| Context | Fresh. Each gets only the target (plan file, PR or `git diff <base>...HEAD`), the repo path, the user's original request, the brief if any, and its focus. Nothing from the author's thread. That is the point of the step. |
| Tools | Read and search only: "You can read and search files but not run commands." Shepherd's built-in `reviewer` profile is exactly that: `read, grep, find, ls` (`Extensions/shepherd-children-config.ts:9`). |
| Model | The models the user named in the thread, else the `reviewers` line in `models.md` (today a different provider from the workers). |
| Output | Under 300 words each, findings tagged Blocker / Major / Nit with `file:line`. |
| Merging results | The author, not the reviewers: a failed helper counts as "not run", never a pass. The author checks every Blocker and Major in the code and drops a finding only by citing the line that disproves it. Verdict: ready / fix first (plan) or merge / fix first / don't merge (diff). |
| Who acts on it | The author, in the same turn. b-mode calls b-check and then fixes what holds up before shipping. |
| Duration | Not measured for this doc. Three parallel read-only helpers on a PR-sized diff usually take a few minutes; the author's verification pass adds a few more. |

So the requirement is narrow: **three parallel, fresh-context, read-only processes whose results come back to the author in the
same turn.** Nothing in b-check writes files, starts peers or talks to the person.

## 2. Where Projects refuse it, and why

A Project worker is refused at three layers, all added with Projects in `b564329d9`:

1. **The extension never registers child tools.** `Extensions/shepherd-children.ts:649` returns early for any Project process.
   Queued "Run in subagent" starts refuse too (`:1332`), and a coordinator is refused separately (`:731`).
2. **The Project extension blocks the tool names and tells the model not to try.** `Extensions/shepherd-project-context.ts:233-237`
   blocks `shepherd_child_*`, `shepherd_workflow*`, `subagent`, `agent_spawn/send/steer/interrupt` and `shepherd_schedule`.
   `:271` adds the prompt line "Do not spawn or continue subagents or workflows. Extra work belongs in visible Project threads and
   counts toward Threads at once."
3. **The host refuses admission regardless of the client.** `SessionServer.swift:6085-6096` refuses `childScope`, `spawnAgent`,
   automations and Fleet from any connection that speaks for a Project worker. The `childScope` handler (`:6214-6227`) always
   answers with no scope: "Never turn retained activation identity … into helper admission." The person's subagent row controls
   other than Cancel are refused too (`:2958-2961`, `:3194`, `:3222`).

Meanwhile the machinery for scoped helpers exists and is tested. `ProjectChildScope` ties helpers to one worker activation
(operation, session, generation, epoch). Settlement waits until that scope's helpers drain (`SessionServer+ProjectChildren.swift:90`,
called from `projectWorkerSettled` in `SessionServer+ProjectRuntime.swift`). Pause, cancel, an execution deadline and a manual
takeover all stop the scope's helpers through `commandProjectChildren(.stop)` (`SessionServer.swift:3240`). A follow-up rotates the
epoch, so old helpers can't act for the new turn. `Tests/ShepherdSessionsIntegrationTests/ProjectChildrenTests.swift` covers all of
this, seeding an admitted scope by hand with the note "Upgrade compatibility only: no production request may create this state
anymore" (`:11`). Helpers were designed in, then fenced off.

No commit message or doc records the reason. From the code and the prompt line, the reasons are:

| Reason | Evidence | Still holds after the cap removal? |
| --- | --- | --- |
| **Accounting.** Extra work must count toward Threads at once. | Prompt line `:271`. | No. The cap goes away (below), and the in-progress change already drops "counts toward Threads at once" from this line. |
| **Visibility.** The owner sees Project work as tasks on the Project page; a helper is a row inside a worker's thread. | "Extra work belongs in visible Project threads." | Partly. Helpers are visible in the worker's thread on Mac and iOS, but not on the Project page. |
| **Coordinator control.** Only the coordinator dispatches work, and pause or cancel must reach everything. | `projectTool` refuses dispatch from anyone but the coordinator (`SessionServer+ProjectRuntime.swift:422`). | Pause and cancel already reach scoped helpers. Dispatch authority is the real question: a helper is work the coordinator didn't assign. |
| **Safety of unattended work.** Project workers run without a person watching (`shepherd-hooks.ts:485`). A helper with `bash` and `edit` would be an unseen writer in a shared checkout (workers start at the Space root, `SessionServer+ProjectRuntime.swift:812`), and helpers or peers could fan out without limit. | `docs/rules.md` §Features that act on their own: limits enforced on the host (`:355`), subagents defined (`:356`). | Yes. Any option must keep host-enforced limits and avoid unseen writers. |

### The concurrency change

A separate thread is removing Threads at once (branch `feat/project-unlimited-threads`, uncommitted when this was written). Its
working tree:

- drops `LogicalProjectSettings.maxConcurrentWorkers` and its 1...6 validation, ignoring the old key on decode;
- admits every queued task with a valid placement, but **paces startup**: the next task waits until this Project's previous
  worker launch has finished, because a burst of launches starves workspace writes until they fail. A finished launch pumps the
  queue again;
- changes the prompt line to "Extra work belongs in visible Project threads."

For this proposal that means:

- "Counting" stops mattering for admission. Every reviewer task would start, just not all at the same moment.
- Any reviewer that is a Project **task** goes through the paced pump, so three reviewers launch one after another. That's a few
  extra seconds, not a design problem.
- A helper is **not** a Project task. It starts from the worker's own Pi process and doesn't go through the host's workspace launch
  path, so pacing neither applies nor needs to. CPU and memory still add up: with no worker cap, N workers each running three
  reviewers is 4N processes at peak. b-check runs at the end of a turn and paced starts stagger workers, so the peaks rarely line
  up, but nothing guarantees that.
- Both changes edit `shepherd-project-context.ts:271`. Whichever lands second rebases.

## 3. Options

### A. Workers request reviewer tasks; the runtime launches them

A new worker tool, `project_review(target, request, brief?)`, sends a new `ProjectRuntimeRequest.review`. Only the worker of that
task may send it, during its live activation. The host creates three `ProjectTask`s marked `reviewFor: <taskID>`, read-only, on
the reviewer model, launched through the normal pump. The tool waits until all three settle, then returns their final results, the
same way `project_question` waits on a dialog.

- **What the owner sees:** three review tasks nested under the worker's task on the Project page, each openable as a thread. The
  worker shows as running while it waits.
- **How results come back:** directly to the requesting worker's tool call. The coordinator gets the reviewers' settle events and
  has to ignore them, and review tasks need auto-resolution once delivered.
- **Failure and cancel:** a reviewer that fails or times out is "not run" in the tool result. Pausing or cancelling the worker must
  cascade to its review tasks, which is new runtime code. A manual takeover of the worker orphans the review tasks unless they're
  fenced to the activation, which is more new code.
- **Concurrency and pacing:** reviewers are tasks, so they're paced (sequential launches) and drawn like any task.
- **Size and risk:** large. New request case with codec arms, round-trip row and scope checks; new `ProjectTask` fields; read-only
  tool sets for ordinary threads (`PiLaunch` can't restrict tools today); a reviewer model rule for the host; nested task rows on
  Mac and iOS, which need a board first; coordinator prompt and event filtering. About 20 files. The risk is in the
  runtime/coordinator interaction, the most delicate code in Projects.

### B. Bounded, read-only helpers for Project workers

Turn on the scoped-helper path that already exists, for read-only helpers only. A Project worker may start up to three
`reviewer`-shaped helpers (tools within `read, grep, find, ls`) per activation. Workflows, editing helpers, peers, automations and
Fleet stay refused.

- **What the owner sees:** the worker's thread shows its three reviewer helpers as subagent rows, with model, state and result, on
  Mac (`ThreadView` via `projectWorkerStore`) and iOS (`Subagents/`). The Project page doesn't change. The person can cancel a
  helper; other row controls stay refused, as today.
- **How results come back:** natively, as in any thread: `shepherd_child_wait` / `result` in the worker's turn. b-check and b-mode
  run unchanged.
- **Failure and cancel:** already built and tested. Settlement waits for the scope to drain; pause, cancel, deadline and manual
  takeover stop the scope's helpers; a follow-up gets a new epoch. A failed helper is "not run". Admission refused by an older
  host is also "not run", and the worker falls back to self-review and says so.
- **Concurrency and pacing:** helpers aren't tasks, so the Project pump and pacing ignore them. Bounded per worker by the host
  admission count and by `SHEPHERD_CHILD_CONCURRENCY`; there is no Project-wide ceiling (see Q2).
- **Size and risk:** small to medium, about 8 files. Most of the work is deleting refusals and tightening one admission check. The
  risk is policy: it reverses a deliberate fence. Read-only tools and a host-enforced count keep the safety reasons in §2 intact;
  the coordinator-authority reason is a judgment call for the owner (Q1).

### C. The coordinator runs b-check after a worker settles

When a worker settles with a PR, the coordinator assigns three reviewer tasks (`project_assign`, reviewer model, focus prompt),
reads their results with `project_result`, and sends the kept findings back with `project_follow_up` on the original task.

- **What the owner sees:** three ordinary review tasks per PR on the Project page, in the open. The coordinator's reply says what
  it's waiting on.
- **How results come back:** through the coordinator, in a later turn. The worker must stop before merging (b-mode ships by
  default), wait to be followed up, then verify and fix. That changes b-mode's flow inside Projects: the author no longer runs
  b-check in its own turn.
- **Failure and cancel:** ordinary Project behavior. Each reviewer is a task the owner can pause or resolve. A failed reviewer
  must be reported as "not run" by the coordinator, and nothing enforces that.
- **Concurrency and pacing:** reviewers are tasks: paced, visible, uncapped.
- **Size and risk:** near zero code. It works today if the owner writes it into the Project instructions. It's weak, though:
  - reviewers are full workers at the Space root with `bash` and `edit`, so they could write to the shared checkout;
  - each review costs two extra coordinator turns and the coordinator's context;
  - whether review happens at all depends on the coordinator model following prose;
  - the plan-stage b-check (before any PR) doesn't fit, because the worker would have to settle mid-task.

  Making it robust (read-only tasks, an automatic trigger) brings back most of option A's cost.

### D. A Project setting that gates delegation

`LogicalProjectSettings.workersCanReview: Bool`, decoded with a default, shown on Mac (`LogicalProjectSettingsPage`) and iOS
(`ProjectSettingsScreen`), with a host check at admission. `canRequestSpaceLinks` is the sibling pattern.

- Not an approach by itself: it gates B or A.
- **What the owner sees:** one more toggle on both platforms. New settings UI needs a board and approval first.
- **Size and risk:** small code and low risk, but it adds settings UI the request didn't ask for, and a default to choose. With B's
  read-only bound, the toggle protects against little.

### Comparison

| | A. Reviewer tasks | B. Read-only helpers | C. Coordinator review | D. Setting |
| --- | --- | --- | --- | --- |
| b-check unchanged in Projects | Needs a Project-specific tool call | Yes | No: the worker stops and waits | n/a |
| Plan-stage b-check works | Yes | Yes | No | n/a |
| Visible on the Project page | Yes, nested | No, in the worker's thread | Yes | n/a |
| Read-only enforced | Needs new launch support | Host-checked at admission | No | n/a |
| Cancel and pause | New cascade code | Existing and tested | Existing | n/a |
| Interacts with pacing | Paced launches | Not paced, per-worker bound | Paced launches | n/a |
| Size | Large (about 20 files, UI board) | Small-medium (about 8 files, no UI) | None to small | Small, plus UI board |

## 4. Recommendation: B, read-only scoped helpers

B is the only option where b-check works inside a Project exactly as it does outside one: same skill, same turn, same fresh-eyes
reviewers, results back to the author. The lifecycle work that makes delegation safe in an unattended run (scoping, drain before
settle, stop on pause and cancel, takeover fencing, executor deadlines) already exists and is tested. What's left is admission
policy. The two lasting reasons for the fence, no unseen writers and host-enforced limits, become admission rules. Accounting stops
mattering once the cap is gone.

What would change the pick: if the owner wants every unit of work on the Project page as a task, choose A and accept its size.
C is a stopgap available today through Project instructions, with the weaknesses above.

```mermaid
sequenceDiagram
  participant W as Project worker (pi)
  participant X as children extension
  participant H as Shepherd host
  participant R as 3 reviewer helpers
  W->>X: shepherd_child_start(agent: reviewer, model, task) ×3
  X->>H: childScope(agentID, session, userTimestamp, tools)
  H-->>X: scope (read-only tools, under per-activation limit)
  X->>R: launch fresh read-only pi
  R-->>X: findings (≤300 words)
  X-->>W: shepherd_child_wait / result
  Note over W: verifies Blockers and Majors, fixes, ships
  Note over H: pause, cancel, deadline or takeover → commandProjectChildren(.stop)
  Note over H: settlement waits for the scope to drain
```

### Admission rules (host-enforced)

- **Who:** a Project worker during a live activation scope (`currentProjectChildScope[agentID]`), on its own children
  connection, with the matching session and user turn (today's checks at `:6214-6224`). The scope isn't closed, the Project isn't
  paused and the execution isn't cancelled. Coordinators are still refused.
- **What:** the requested tool set must be a non-empty subset of `read, grep, find, ls`. The check is on the tools, not the profile
  name, because a user profile can reuse the name `reviewer` with write tools.
- **How many:** at most 6 admissions per activation scope: three reviewers plus one retry each, as b-swarm allows. A follow-up
  gets a new scope and a new allowance. The extension's live concurrency for Project workers is set to 3.
- **Not allowed:** workflows, queued "Run in subagent", peer agents, automations, Fleet, and person-side row controls other than
  Cancel. All stay refused as today.

### Changes

| File | Change |
| --- | --- |
| `Sources/ShepherdProtocol/ExtensionMessage.swift` | `childScope` gains `tools: [String]?`, decoded with a nil default. Encode and decode arms. A missing value means "not read-only", so an old extension is refused. |
| `Tests/ShepherdProtocolUnitTests/ExtensionMessageTests.swift`, `Tests/Fixtures/c-wire.json` | Round-trip row with and without `tools`. |
| `Sources/ShepherdSessions/SessionServer.swift` | Remove `.childScope` from the Project-worker refusal list (`:6091`). In the `childScope` handler, answer the current scope when the rules above hold: insert into `projectChildAdmitted`, remove from `projectChildDrained`, count the admission. Otherwise refuse with `project_scope` and a message that says what's allowed. `sendChildCommand` and `startQueueChild` stay as they are. |
| `Sources/ShepherdSessions/SessionServer+ProjectChildren.swift` | Per-scope admission count, pruned with the other scope sets in `pruneProjectChildScopes`. |
| `Extensions/shepherd-children.ts` | Register for Project workers (drop the Project half of the early return at `:649`); keep refusing coordinators. Resolve the profile's tools before `authorizeScope` and send them with `childScope`. Don't register workflow tools for a Project worker. Keep the `childStart` refusal. |
| `Extensions/shepherd-project-context.ts` | The `tool_call` block lets `shepherd_child_*` through and still blocks `shepherd_workflow*`, `subagent`, `agent_*` and `shepherd_schedule`. The prompt line becomes: "Read-only review helpers (at most three, tools read/grep/find/ls) are available. Do not start workflows or editing helpers. Extra work belongs in visible Project threads." Its wording waits on the concurrency change. |
| `Sources/ShepherdSessions/StatusExtension.swift` | `SHEPHERD_CHILD_CONCURRENCY=3` in a Project worker's environment, next to `SHEPHERD_PROJECT_CONTEXT` (`:242`). The app's own value comes from `AppSettings.swift:424`; check which one wins when the environments merge. |
| `docs/context-budget.md` / `scripts/context-budget.json` | Child tools now ride in Project workers' requests. No Project scenario is measured today; say in the PR what the tokens buy. |

No UI change: helpers already draw in the worker's thread on Mac and iOS. Implementation must confirm that on both, from a real
Project worker, in light and dark, because platform parity requires it.

### Tests

- `ProjectChildrenTests`: replace `localWorkersCannotDelegate…` and `executorMembershipRefusesDelegation…` with real admission
  through `childScope`, and drop the seeded `authorize` helper. Cover:
  - read-only tools admitted;
  - a write tool, missing `tools`, the seventh admission, a paused Project and a closed scope all refused;
  - the coordinator still refused;
  - `spawnAgent`, automations and Fleet still refused.

  The existing drain, stop, takeover, epoch and deadline tests then run on production admission instead of seeded state.
- `Tests/Extensions/project-context.test.mjs`: the `tool_call` hook passes child tools and blocks workflow, peer and schedule
  tools; the prompt line.
- `Tests/Extensions/native-children.test.mjs`: in a Project worker, the extension registers, sends `tools` with `childScope`,
  refuses `agent: worker` with the host's message, and doesn't register workflow tools.
- An end-to-end check on the Dev app: a Project worker running b-mode on a small diff starts three reviewers, gets three results,
  and settles only after they finish. Pause mid-review stops them.

### Rollout

- One PR into `nightly`, after the concurrency change lands, behind the existing Projects experiment. No new setting (see Q3).
- Mixed versions fail closed:
  - an old extension never asks for a scope;
  - a new extension without `tools`, or talking to an older host or executor, gets `project_scope`, and b-check reports "not
    run".
- No persisted state changes. Admission counts are in memory and die with the activation, so a restart can't resume or continue
  helpers. That matches the restart rule for unattended features.

## 5. Open questions for the owner

- **Q1. Coordinator authority.** B lets a worker start read-only work the coordinator didn't assign. Is that acceptable for
  review, or must all model work go through the coordinator (which means option A)?
- **Q2. Project-wide ceiling.** With no worker cap, should the host also cap live review helpers across a Project (for example
  six), or is the per-worker bound plus paced starts enough?
- **Q3. A toggle.** Ship B on for every Project, or behind a per-Project setting (option D, which needs a settings board on Mac
  and iOS)?
- **Q4. Project page visibility.** Is "visible in the worker's thread" enough, or do you want a helper count on the task row
  (UI, board first)?
- **Q5. Reviewer model provider.** `models.md` puts reviewers on a different provider from workers. The rules require sending
  data to another provider to be opt-in and shown. Is the owner's `models.md` choice, shown on each helper row, enough opt-in
  inside a Project, as it is in ordinary threads?
