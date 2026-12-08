# Loops: product spec

Status: proposal for the owner. Base: `origin/nightly` at `58df10474`.

Automations become **Loops**. A loop is a saved definition of what to work on, how each pass runs and
when it runs. Every new event (a schedule tick, a GitHub event, a metric slipping, Run now) starts a
**cycle**, and every step of that cycle is an ordinary Shepherd thread started from the loop's
definition. The full version goes after a measurable goal the way Google Stitch's Loop does: it
suggests, offers solutions, waits for your pick, builds a PR, and then watches the metric and learns
from the result.

Sources for Stitch: Google's announcement (blog.google, Nov 18 2026) and TestingCatalog's early look,
summarized in the research task `8D719409`.

## 1. What you see

- **Loops** replaces Automations everywhere a person sees it: the sidebar group, the Mac page,
  the iPhone tab, the iPad and Duo column, Project settings, notifications and the agent tools.
- Every automation you have today is a loop on day one, and it behaves exactly as before.
  These are **Run loops**: each event starts one thread that follows your prompt.
- A new loop can also be a **Goal loop**. It has a goal, usually a metric, and the full cycle:
  1. Suggest
  2. Solutions
  3. Pick
  4. Build
  5. Reflect
- Four built-in loops get a repository started in two clicks:
  - Security
  - CI health
  - Performance
  - Bug backlog

### Example (illustrative)

> **Checkout latency** · goal: p95 of `scripts/bench-checkout.sh` under 300 ms · now 412 ms.
> Cycle 7 found three suggestions. The top one, "Cache tax rates per region", has three options. The
> loop recommends B ("in-memory LRU, 10 min TTL"). You pick B on your phone. A build thread opens
> PR #318 with before/after timings. You merge it. A day later Reflect reads 288 ms, marks the goal met,
> writes "Caching per-region lookups paid off; DB round-trips dominate p95" to the journal, and the loop
> keeps watching.

## 2. The loop definition

A loop is the existing `Automation` record plus an optional `loop` section. A record without the
section is a Run loop, so every saved automation already is one.

| Field | What it holds | Default |
| --- | --- | --- |
| Name | Sidebar and list title | Required |
| Shape | `run`: each event starts one thread. `goal`: the full cycle | `run` (and every migrated loop) |
| Goal | One or two sentences: the outcome, in words | Required for `goal` |
| Metric | Optional measured value: source, unit, direction (lower/higher is better), target, how often to read it | None |
| Signals | What the Suggest step reads besides the metric: GitHub (issues, PRs, CI failures, Dependabot alerts), MCP servers the step thread may use, files dropped in the loop's inbox (CLI or agents), a command's output | GitHub of the loop's repo |
| Triggers | Run now; schedule (RRULE); GitHub events; **metric** (a reading misses the target or worsens by X%); **continue** (start the next cycle when one ends, until done or the daily cap) | Run loops keep theirs. Goal loops: weekdays at 09:00 plus the metric trigger |
| Spec | The prompt every step thread gets (today's "prompt"), plus optional notes per step | Required |
| Done check | `agent`: Reflect judges with evidence. `command`: exits 0. `metric`: the reading meets the target | `metric` when there is a metric, else `agent` |
| After done | `stop`, or `keep watching`: metric readings continue and a slip starts a cycle | `keep watching` with a metric, else `stop` |
| Checkpoints | Pick: always ask, or build the recommended option without asking. PR review: always (loops never merge). Explore: solve the top suggestion only, or every suggestion | Ask; top suggestion only |
| Guardrails | Threads at once, cycles a day, open loop PRs, tokens per cycle, time per step | 2 at once · 6 cycles a day · 2 open PRs · 4M tokens a cycle · 2 h a step |
| Placement | Where step threads run: This Mac, a named Mac, or Auto (the Fleet as one unit). Workspace: a fresh worktree or the folder. Destination: new thread per step, or (Run only) one existing thread | Fleet Auto when New thread's Auto is on, else This Mac. Worktree. New thread |
| Model | Pinned model, thinking and speed for its threads | Default model |
| Project | The Project that owns it, if any | None |

Validation, enforced by the host:

- A Goal loop needs a goal and at least one trigger. The metric trigger needs a metric.
- "Continue" needs a cycles-a-day cap of at most 24.
- A metric target must parse as a number in the metric's unit.
- An existing-thread destination is only for Run loops, as today.
- Today's checks still hold: the schedule gap is at least 5 minutes, there are 1 to 5 GitHub
  triggers, 1 to 10 threads at once, and 0 to 200 runs a day.

## 3. The cycle

Each trigger firing on a Goal loop starts one cycle, numbered per loop (`Cycle 7`). The cycle
is the unit the guardrails count. Each agent step is a **new thread** started from the loop's spec,
in the loop's placement and workspace, titled `<Loop> · <Step> · Cycle N` and grouped under the loop
in the sidebar.

```mermaid
flowchart LR
  E[Event: schedule · GitHub · metric slip · Run now · continue] --> S[Suggest thread]
  S -->|loop_suggest: 1-3 suggestions with evidence| O[Solutions thread per explored suggestion]
  O -->|loop_options: 2-3 options, tradeoffs, mockups| P{Pick: you, or auto}
  P -->|chosen option| B[Build thread with a goal]
  B -->|PR opened, never merged| W[Waiting for review]
  W -->|PR merged or closed| R[Reflect thread]
  R -->|loop_reflect: outcome + lesson| J[(Journal)]
  R -->|goal met + keep watching| M[Watching: metric readings]
  M -->|slip| E
  R -->|not met + continue| E
```

| Step | Thread? | Starts when | Gets | Ends with | Person |
| --- | --- | --- | --- | --- | --- |
| Suggest | Yes | The event | The spec, goal, current metric and trend, journal digest, signals (fenced as data), open loop PRs | `loop_suggest`: 1 to 3 suggestions, each with a title, evidence (links or quotes), expected impact and confidence | May dismiss a suggestion, or ask for more |
| Solutions | Yes, one per explored suggestion | Suggest ends. The top suggestion is explored automatically; you can tap Explore on another | The suggestion, the spec, the journal | `loop_options`: 2 or 3 options, each with a summary, tradeoffs, scope (files and size), risk, and a mockup design for UI work. One option is recommended | None |
| Pick | No thread | All options are in | | A choice, or your own words | **You pick** (default), or the recommended option is built without asking |
| Build | Yes | The pick | The spec, the chosen option and its mockup, the done check as a pi goal (`goal_finish`) | A PR with what changed, before/after evidence, and screenshots or a short video for UI changes. The thread stops at the open PR | You review and merge in GitHub or Issues & PRs |
| Reflect | Yes | The PR merges (after the metric's next reading) or closes unmerged | The option, the PR, metric before and after, the journal | `loop_reflect`: outcome (helped, no change, hurt, rejected), a one-paragraph lesson, and goal met / not met | None |

Rules that apply to every cycle:

- **A step is a thread you can open.** It is a normal thread: you can read it, steer it, answer its
  questions or stop it. A step thread that asks a question puts the cycle in **Needs you**.
- **Nothing merges without you.** Build threads are told to stop at an open PR. Shepherd's own merge
  controls refuse a loop thread's merge request. A PR that merges outside Shepherd still counts:
  that was your review.
- **Run loops have one step.** Their single step is today's run: the same prompt, branch name,
  worktree, event fencing, and thread or existing-thread destination. There is no pick and no reflect.
- **Interrupted steps aren't resumed.** A restart or update marks a running step `interrupted`, the
  same rule as automation runs today. The cycle shows **Retry step**. Triggers keep firing.
- **A Suggest that finds nothing** ends the cycle as "Nothing to do". It still counts toward the cap
  but costs no further steps.
- **Overlap.** At most one cycle per loop is before Pick at a time. A new event while one is open
  waits in the loop's inbox, using the existing pending-events queue and its 7-day expiry. A loop with
  an unreviewed PR still suggests, but it doesn't start a Build while it already has its maximum of
  open PRs.

## 4. Memory across cycles: the journal

Each loop keeps an append-only **journal**. Every step thread gets a bounded digest of it, so the
loop learns instead of starting fresh.

- **Entries:**
  - cycle started (and what triggered it)
  - suggestions
  - dismissals, with your reason if you gave one
  - the pick, and who made it
  - PR opened, merged or closed
  - metric readings
  - reflections and their lessons
  - goal met or slipped
  - notes you add by hand
- **Digest in each step's prompt** (at most 6 KB):
  - the goal
  - the metric's last 10 readings
  - the last 5 lessons
  - suggestions dismissed or rejected in the last 30 days, so the loop doesn't repeat them
  - open loop PRs
- **Tools for step threads:** `loop_read` returns more of the journal on demand. `loop_note` adds a
  note. Reflect's `loop_reflect` writes the lesson.
- **Retention:** the newest 500 entries plus every lesson. Readings are downsampled after 30 days to
  one per day.
- **You can:**
  - add a note ("Don't touch the payment SDK until Q1")
  - pin a lesson so it is always in the digest
  - delete an entry

## 5. Metric sources

A reading is a number with a time. Reading a metric never involves a model, except for the agent
source.

| Source | How it's read | Example |
| --- | --- | --- |
| Command | A shell command in the loop's folder, at most 120 s. It prints a number, or JSON `{"value": n}` as its last line | `scripts/bench-checkout.sh --p95` |
| CI | GitHub Actions via `gh`: the pass rate or median duration of a workflow on the default branch over its last N runs | `ci.yml` pass rate over 20 runs |
| GitHub count | A GitHub search's result count | `is:issue is:open label:bug` |
| Agent | The Reflect thread reads it with its MCP servers or the web, and reports it with `loop_metric`. Only for values with no command or API | Conversion from an analytics MCP |

- **Readings** run on the metric's own interval: hourly by default, at least every 5 minutes. They
  also run right before Suggest and before Reflect. They go through the existing trigger clock, not
  through a thread.
- **Failures:** a failed reading is recorded as a gap. Three failures in a row pause the metric
  trigger with the reason, as GitHub trigger errors do today.
- **Trust:** command output is data. It is parsed for a number and never reaches a prompt
  unfenced.

## 6. Signals

Signals are what Suggest reads to find opportunities. Each one goes into the step's prompt fenced as
untrusted data (`<loop-signal>`), the way GitHub event text is today.

- **GitHub:** open issues and PRs matching the loop's filters, failing CI runs and their log tails,
  and Dependabot or code-scanning alerts. The Security and CI health loops use these.
- **MCP servers:** the loop names which of your configured MCP servers its step threads may load
  (Sentry, an analytics server, a database). Suggest and Reflect query them as agents do today.
  Shepherd itself never calls them.
- **Inbox files:** `<support>/loops/<id>/inbox/`. Anything can drop a file there:
  - `shepherd-cli loop signal <loop> <file>`
  - an agent's `loop_signal`
  - a person, through **Add signal** on the loop page

  Suggest reads the newest 10 files, up to 64 KB in total. Files older than 14 days are removed.
- **Command:** a command whose output (64 KB at most) is attached, such as `npm audit --json` or a
  log query.

## 7. Digests and notifications

- **Daily digest**, one per host, at 09:00 local by default. It is built by the host from the journal
  with no model call. Per loop:
  - the metric now and its change since yesterday
  - cycles run
  - PRs opened and merged
  - picks waiting on you
  - lessons learned

  It shows as a card at the top of the Loops page. It is also sent as one notification to the Mac and
  to iPhone (push) when something changed. A quiet day sends nothing.
- **Notifications:**
  - A pick is waiting (an orange Needs you item, like a question).
  - A step failed or hit a guardrail.
  - The goal was met.
  - The goal slipped.
  - A PR opened.

  They reuse the existing automation notification and push paths, with the same mute controls.
- Slack is out of scope.

## 8. Built-in loops

These are templates in the New loop sheet. Each fills the definition. You review it and save. Each
starts with the Pick checkpoint on.

| Loop | Goal | Metric | Signals | Trigger |
| --- | --- | --- | --- | --- |
| Security | No open high or critical advisories | GitHub count of open Dependabot and code-scanning alerts at high or above (`gh api`) | Alerts, `npm audit` / `swift package` / `osv-scanner` if present | New alert, weekly |
| CI health | The default branch stays green; flaky tests under 2% | CI pass rate over the last 20 runs | Failing runs and log tails | A failed run on the default branch, daily |
| Performance | A command's number under a target (asks for the command and target) | Command | That command's output, recent PRs touching the measured path | Metric slip, weekly |
| Bug backlog | Open bugs labeled `bug` below a target | GitHub count | Those issues, newest and most reacted first | Daily |

## 9. Loop context for other agents

- **Inside Shepherd:**
  - `loop_list` lists the loops.
  - `loop_read(loop)` returns the goal, the metric and its trend, the current cycle, open
    suggestions and options, open PRs, and the journal digest.
  - `loop_signal(loop, text)` drops a signal in a loop's inbox.

  Any thread can call them; they are deferred tools like `automation_*` are today. Step threads also
  get the step tools (`loop_suggest`, `loop_options`, `loop_reflect`, `loop_metric`, `loop_note`)
  and nothing that starts other loops.
- **Outside Shepherd** (Claude Code, Codex, scripts):
  - `shepherd-cli loop list`
  - `shepherd-cli loop context <loop>`: the same as `loop_read`, as Markdown or `--json`
  - `shepherd-cli loop signal <loop> <file|->`

  These are local-only, through the app's executable, like `fleet-where` is today.
- **Management tools:** `loop_create`, `loop_update`, `loop_delete`, `loop_start`, `loop_stop`,
  `loop_pause`, `loop_resume`, `loop_pick`.
- **`automation_*` stay as aliases.** Same parameters, same behavior, same result text. Each one's
  description says it is an alias of its `loop_*` tool. They create and edit Run loops only.

## 10. Migration

- **No conversion step.** An `Automation` without the new `loop` section is a Run loop, read from the
  same `state.json`, `automation-triggers.json` and `automation-runs.json`. Nothing is rewritten on
  upgrade. A downgrade reads the same files and ignores the new section, files and run fields.
- **Behavior is identical**, item by item:
  - manual watcher automations still start at launch
  - schedules and GitHub triggers fire the same way
  - existing-thread destinations still receive messages
  - limits, the pending queue, Pause all triggers, the run history and unread dots are unchanged
  - Project automations still run as Project tasks
  - branch names keep the `automation/` prefix, so existing branch filters and close-on-merge rules
    still match
- **Words:** the UI says Loop and Loops. Code types and wire names stay `Automation*`; new concepts are
  `Loop*`.
- **Tools:** `automation_*` keep working, as above.
- **Old clients:**
  - An iPhone or Mac without `loops.v1` sees Goal loops as automations, with their step threads as
    runs, and can switch, run, stop or delete them.
  - Editing a Goal loop on an old client keeps its `loop` section: a draft field left out keeps the
    host's value, as with `settings` today.
- **New clients on an old host:** a host without `loops.v1` gets the Loops UI with Run loops only.
  New loop shows no Goal option, and the built-in loops are hidden.

## 11. Decisions I made (reversible)

- Loop is the user word. `Automation` stays the code and wire name, which avoids a 15k-line rename
  that would break compatibility.
- One thread per step, as you asked, but only the **top suggestion** is solved automatically. The
  other suggestions wait behind Explore, so a cycle costs about 3 threads, not 5 or more.
- Pick is a checkpoint by default. Auto-build of the recommended option is per loop and off by
  default.
- Digests are deterministic, with no model. The only scheduled model work is in step threads.
- Goal loops ship behind Settings ▸ Experiments ▸ Loops until every platform has them. The
  rename to Loops ships with the flag, then the flag is removed.
- Mockups use the design tools (`design_create`, #1082) only in Solutions and only for options that
  change UI. The design is linked from the option.
- Project loops keep the Run shape in v1. Goal loops inside Projects are open question Q3.

## 12. Open questions for the owner

| # | Question | Recommended default |
| --- | --- | --- |
| Q1 | May a loop build the recommended option without asking at all (Pick off)? | Allowed per loop, off by default, and only for loops whose PRs you still review |
| Q2 | Should agents outside Shepherd get an MCP server for loop context, or is `shepherd-cli loop context` enough for v1? | CLI only in v1; an MCP server later if external agents need it |
| Q3 | Goal loops inside Projects: should the coordinator own the cycle (picks become Project decision cards), or keep Project loops as Run loops for now? | Run only in v1. Project Goal loops are a follow-up that reuses `ProjectDecision` for Pick |
| Q4 | Default token budget per cycle | 4M tokens per cycle and no daily cap. Change it if your plan makes tokens tighter |
