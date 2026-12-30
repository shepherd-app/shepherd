# Rules that are easy to break

> Read before changing contracts, extensions, server queues, terminals, the browser, layouts, repository mutations, or unattended features. [ARCHITECTURE.md](../ARCHITECTURE.md) maps owners.

## Contracts

`ShepherdCore` and `ShepherdProtocol` couple server, app, extensions, and remote clients. Update every consumer and round-trip test in the same change.

- **Extension messages (`ExtensionMessage`):** add enum case, `Kind`, `CodingKeys`, `init`/`encode`, protocol round-trip table row, `speaksFor` (`nil` only if naming no agent), and `replyID`. `ExtensionReply` needs all except `replyID`.
- **Remote messages (`RemoteRequest`):** same as above, plus `kind`, `MessageSpec.table` row (access scope + required capability), capability member (`Capability` + `RemoteProtocol.<name>Capability`), both clients, and listener tests ([remote-protocol.md](remote-protocol.md)).
- **Server mutations:** every new `SessionServer` mutation needs an integration test.
- **Persistence:** new fields must decode with defaults so older `state.json` files load cleanly.
- **Wire compatibility:**
  - Strip designs, design agents, and their layouts from remote state unless host serves `designs.v1` and client reads designs.
  - Always encode agent `runtime: "rpc"` (never attach a terminal bridge on older clients). Keep harness identity in `Agent.engine` (absent = Pi). Preserve `piSessionID` across harness switches; hand off only at a turn boundary with the queue fenced until settled.
  - Send `initialImages` only to hosts offering `agent.create.images.v1`, within one 1 MiB frame.
  - Keep decoding legacy goal `checking`, `checkedBy`, confirmation fields, and `goalCrossProviderEvaluation`; never emit them. Remote goal controls require `native.goal.v1`.

## Embedded extensions

`Extensions/` holds all shipped pi extensions, Node scripts, and skills (`Sources/ShepherdSessions/Extensions` is a symlink to it). SwiftPM flattens filenames in the resource bundle, so **basenames must be unique** (e.g., `shepherd.md` installs as `SKILL.md`). Each `*Extension.swift` installs and rewrites on content diff.

- Stay dependency-free and inert when required env vars are absent.
- Never throw into pi or keep the process alive (unref sockets and timers).
- Panes extension speaks `ExtensionMessage`/`ExtensionReply`: extend both enums, `SessionServer.handleLine`, and protocol tests together.
- **Slash commands (Pi):** add `Extensions/shepherd-prompts/prompt-<name>.md` (`description`, `argument-hint` frontmatter, `$@` for args) and register `<name>` in `ShippedPrompts.names`. Install expands `{{SHEPHERD_APP}}`, `{{SHEPHERD_VERSION}}`, `{{SHEPHERD_BUILD}}`. Pi home or project templates with the same name override shipped ones.

## UI, state, and keybindings

### Design tokens only

- Use [DESIGN.md](../DESIGN.md#shepherd-design) tokens/glyphs. Screen dimensions go in `AppLayout+<Domain>.swift`; component dimensions in ShepherdUI metrics enums.
- `DesignRulesTests` enforces this. `DesignRuleAllowlist` only shrinks; add entries only with a concrete reason where the rule does not apply (user data color, menu symbol).

### State is Observation

- Use `@MainActor @Observable` classes owned with `@State` and bound with `@Bindable`. Never use `ObservableObject`, `@Published`, `@StateObject`, or `@ObservedObject` (only exception: `TerminalSurfaceKit`'s `TerminalSurfaceModel`, matching Ghostty).
- Mark non-UI bookkeeping `@ObservationIgnored`; write properties only when values actually change.
- Views take plain `Equatable` values with no parsing, filtering, or highlighting in `body`; stores precompute rows; menus read `MenuState`.
- Long lists use lazy stacks, one view per element, and a `ListPerformanceTests` budget ([DESIGN.md](../DESIGN.md#performance)).

### Keybindings resolve through the store

- Menus, palette keycaps, Settings ▸ Keyboard, and Ghostty unbinds all read `KeybindingsStore`; hardcoded chords in views are bugs.
- Rebound chords require `⌘` and avoid `⌘1–9`, `⌘,`, and system chords (`KeybindingsStore.validate`).
- Every chrome chord must be in `appOwnedChords` (`TerminalSurfaceModel.swift`) or focused Ghostty eats it. Rebinding updates live surfaces in place, never remounting.

## Server concurrency

One serial queue owns all server state; every `PTYSession` and `RPCSession` queue targets it.

- **Never `.sync` between server/session queues** (deadlocks).
- **Main never blocks on the server queue or `host.sock`.** Read `SessionServer.state` (lock-published by `StateStore`) off-queue; read `store.state` on-queue. All `host.sock` requests are async.
- **Keep the queue fast:** decode records ≥ 256 KiB on a concurrent queue (preserving order).
- **Atomic attach:** snapshot, registration, and output watermark happen in one queue turn.
- **Main callbacks:** hop to main in FIFO order; never invoke from the server queue. `onThreadRevision` is frame-paced and stateless; Mac app receives `nativeThreadChanged` over `host.sock` (throttled 33 ms local, 250 ms remote).

## PTY children

- `PTYSession` resets all signal dispositions to `SIG_DFL` and clears the signal mask before `exec` using async-signal-safe calls only (otherwise children inherit ignored signals and escalate to `SIGKILL`).

## Commands get the person's terminal environment

- One script (`CommandEnvironment`) serves every harness: add a new harness's hook to it and to `CommandEnvironmentTests`, never another copy.
- Only a launch `MuseHarness.fullAccess` allows, with its harness's Ask before acting off, gets it; restricted threads keep their harness's own environment.
- Values go only into its `0600` file, never an argument, log or `SessionCommand`. It prints nothing (Claude Code's MCP servers start through it).
- It never changes what a harness process is signed in with. A new stored key or private folder is removed there.

## Module boundaries and designs

- Import rules live in [ARCHITECTURE.md](../ARCHITECTURE.md#modules). The app imports `TerminalSurfaceKit`, never `GhosttyTerminal`.
- **Designs are untrusted HTML/JS:** render in a non-persistent store, load only via `shepherd-design://<design>/`, never navigate. Never copy/fetch/imitate Claude Design. React is the sole vendored dependency (checksum-pinned in `DesignRuntimeTests`). Cap live board web views at 5; snapshot the rest.
- **Design invariants:**
  - Serve design socket messages only to the agent with matching `designID` (`not_your_design`); validate board paths before reads.
  - Never relay `comment_reply`, `markup_propose`, or `checkpoint_restore` from helpers; only the design's own agent may call them.
  - Viewer comments enter via `DesignCommentFence` as standalone messages, never mid-turn or as pi commands.
  - Never follow symlinks in `design-systems/` or design files. Only the owning design writes a system (`not_your_system`); built-ins are read-only (`read_only_system`).
  - Restore/undo require every board's hash to match `ifCurrent` (`stale_revision`).

## Status, startup, and in-place handoff

- Extension status reports apply unconditionally (`canTransition` allows `done → working`); table violations are logged.
- `SessionServer.start()` resets persisted statuses to `idle`, except:
  - Goals needing input (`Agent.goalWaitingOn` with goals on) start `blocked`. `Agent.lastFailure` and `Agent.goalState` survive (working goal reads as paused; goals off clears it).
  - Muse Code threads with an open `Agent.keptQuestion` start `blocked` and restore or clear via `questions_restored`.
- Startup reconciliation drops shell tabs, `inspectorFor` tabs, review leaves, and automation runs, and settles design agents into the designs space. Never keep a run agent across a server start.
- **Server start vs. app relaunch:** a server start is login, drain, Quit and Stop Agents, crash, or child-host launch. Relaunching the app while launchd's host runs keeps shells, terminals, and runs alive.
- **In-place updates (`HostHandoff`):** not a restart; skips startup reconciliation. Any new live-agent state added to `SessionServer`, `RPCThreadState`, `RPCSession`, `PTYSession`, `AppProcesses`, `HostChildren`, or `KestrelFeatures` must either be carried as optional fields in `HostHandoff` or guarded by a self-ending `handoffBlocker`. Bump `HostHandoff.version` + Info.plist key on breaking shape changes.
- **Agent naming:** `setAgentName` never overwrites a final name; `provisional` stays open for the namer's second pass; moving to a new conversation session clears `nameIsFinal`. Naming never blocks the harness.
- **Images:** dropped images resize to max 2000 px on ingest; never overwrite the user's source file.

## Terminals and harness exits

- Terminals are tabs under a thread (`terminal_*`, `⌘D`, `⌘J`, panel `+`), never splits. `SessionServer.handleTerminalRequest` enforces:
  - An agent only touches terminals in its own layout (`no_such_terminal` otherwise).
  - The thread itself is never a terminal (`not_closable`, `not_writable`).
  - Closing the last terminal closes the panel.
- Closing a terminal detaches views only. A self-exiting process closes its tab — **except an agent's own harness**: while the agent exists, any harness exit keeps the agent/thread, shows the reason, and waits for Retry. Only deleting an agent retires it.
- Deliberate stops (`stopKeepingAgent`, move, `killSession` of own harness) are marked so no error shows; any other exit after serving is an unexpected stop, and before serving is a start problem (`keepRefusedStart` on respawn throw, never stuck "starting").
- Stopped harnesses carry live `Agent.harnessStopped` (lists/search read as "stopped"). Threads waiting only on a missing harness auto-start once installed; don't swap engines if the replacement harness is missing. A thread whose opening message the host still holds (`NativeStartProblem.holdsMessage`) never auto-starts: only Retry, or a model picked from its card, starts it, and the message goes once.
- `Agent.startPhase` is live only: `starting` lists under Working as "starting" and isn't counted as working; `cantStart` lists under Needs you. New thread picks no harness or model for the person: a choice that can't run stays with its reason (`NewThreadReadiness`).
- Claude Code's adapter exits if the CLI dies mid-turn so the same recovery applies; sending a message also restarts it (`NativeStartProblem.resumesOnSend`). Helper adapters stay alive and log failures in their transcript.

## Process identity, peer tools, and browser isolation

- **Extension socket (`speaksFor`):** no auth token; `agentID` is untrusted. Server checks peer PID once per connection and only serves `speaksFor` messages when the target agent's live process owns that PID (else `wrong_process` or drop). `SessionServer.extensionPeerCheck` overrides this in tests only.
- **Kestrel host tools:** run in-host off server queues over a private `hostToolsConnection` socket pair bound to one agent + live session. Verify both on every `speaksFor` request (`hostToolsBindingLive`); never accept bindings from the extension listener or stale sessions.
- **Peer tools (`agentActionAllowed`):** checked on the server queue — sender must be the connection's own agent, target ≠ sender (only reads may target self). Wrap every peer message with `AgentMessageFraming` (`[from: <sender>, an agent, not the user…]`). Agent deletion claims server token first, needs no confirmation, and keeps worktrees/branches. Subagents are display-only (not persisted, no sidebar rows); their questions route to their parent.
- **Env hygiene:** strip `SHEPHERD_EXT_*` from terminals and subagents; restore the user's `NODE_EXTRA_CA_CERTS`.
- **Browser isolation:**
  - `helloBrowser` checks peer PID before binding; a refused `helloBrowser` never replaces/disconnects the real connection. `routeBrowserRequest` serves only that connection. Native subagents load no browser tools.
  - `browser_open` allows `http`, `https`, `about:blank` only. Main-frame navigations allow `http`, `https`, `about`, `blob` only (cancel `file:`, `javascript:`, `data:`, including history steps).
  - Page text is untrusted data. Agent clicks are DOM events; a user click takes over until their next message.
  - **Secret fields (`BrowserScripts.secretField`):** password, `cc-*`, `one-time-code`, `current-password`, `new-password`, `-webkit-text-security` — `browser_read` returns `value=[hidden]`, `browser_eval` refuses (`secret_field`) while populated, screenshots mask them, picked markup shows `value="[hidden]"`.
  - Passkey/security-key requests belong to the user (`BrowserReport.credentialHandOff`).

## Managed harnesses (Codex and Antigravity)

- **Codex (`<support>/harnesses/codex`):** installed/updated/rolled back/removed only on user click from npm `@openai/codex` (never use a user-installed copy, npm/node/package scripts, or GitHub releases). Keep folder layout intact. Always pass `check_for_update_on_startup=false` (`CodexConfiguration.arguments`). Require OpenAI signature (team `2DC432GLL2`) and minimum version.
- **Antigravity (`<support>/harnesses/antigravity`):** installed/updated/rolled back/removed only on user click from Google's release bucket (never use a user-installed copy). Require Google signature (team `EQHXZ8M8AV`) and minimum version. Always set `AGY_CLI_DISABLE_AUTO_UPDATE=true`.
  - `agy` owns sign-in (`agy login` on user click only; pass through only `accounts.google.com` URLs). Never send ACP `authenticate` or write `~/.gemini`, `~/.antigravity`, or repo `.agents`. Fleet syncs `agy`'s `gemini` Keychain entry across Macs via `/usr/bin/security` (`FleetSecurityKeychainSource`).
  - Never log `agy` stderr or show raw error text (may contain secrets).
  - Usage comes from `agy usage --json` (`AntigravityUsage`, ≤ 1/min, off main/server queues, cleared on sign-out/re-sign-in).
  - Full-access flag applies to ordinary threads only (`MuseHarness.fullAccess == false`, or Ask before acting is on, never gets it). Never answer permission prompts with always-allow.
  - Never expose Antigravity as a provider to other harnesses or for titles, commits, suggestions, or image descriptions (Google terms).

## Switching is a visibility flip, never a remount

### Layouts

- A layout mounts on first show and stays mounted (`WorkspaceSelection.mountedTabs`); switching flips visibility inside `AgentLayoutDeck` (keyed by tab).
- **Never:** merge layouts into one view graph, pass per-update inputs to the deck, reorder/rekey/remove-and-readd hidden hosts, read view-model/connection state inside a layout instead of `AgentLayoutModel`/`RemoteLayoutModel`, or read raw window width / allocate objects in shell updates.
- Unopened agents must work without a mounted layout (harness, terminals, browser, status, notifications, remote clients).
- Hidden layouts keep a frozen size during live resize (`liveResizing == false`) and catch up one run-loop turn apart (`DeckCatchUp`).
- Only deliberate unmounts: cold parking (`WorkspaceSelection.coldParkCandidates`) and Project threads (drawn by the Project page; coordinator never mounts in deck).

### Thread rows and mounted budget

- **Eager tail:** only end rows build eagerly (`NativeThreadStore.eagerTailRows`: up to `NativeMountedCost.eagerTailCap`, max `ThreadView.eagerRows`, at least 2 low-estimate viewports / streaming reply / last row); older rows sit in a lazy stack. Crossing the boundary rebuilds rows, so move a few at a time when scrolled up.
- **Resize / restore:** while resizing (until tail regrows), history above a following tail is omitted (`ThreadView.parksHistory`) — do not substitute a `GeometryReader` or spacer. `ThreadRestore` adds the lazy stack only after the tail draws, scroll is at tail, and end replies have blocks. Hidden following threads release their stack after a delay (not while typing or among the most recently left).
- **Mounted budget (`NativeThreadStores.mountedBudget`):** 1/8 RAM, max 2 GiB (separate for local and remote). Releases oldest rows of least-recently-shown threads first (unpinned → scrolled-up beyond 2 most recent; never active or previous thread). Never runs while typing/scrolling; waits up to 10 s for streaming unless far over budget. Released threads keep their last screen (`keptRows`) so re-showing has no blank frame, then restore via `ThreadRestore`.
- **Remote pages (`RemoteLayoutDeck`, keyed by `RemoteAgentRef`):** mount on first show, never hidden. While hidden: stop thread polling, stop subagent inspector following, detach terminals (so they don't affect smallest-viewer grid); reattach + replay on show.

## Only these paths mutate repositories

No code outside this list may modify a repository or GitHub remote.

- **Review & Changes:**
  - Confirmed per-file Revert in Changes pane.
  - Review commit (`ReviewCommit.swift`): ticked files only; refuses dirty HEAD; never force-pushes.
  - Changes snapshots use a private index file; never touch user index, tree, HEAD, refs, or stash.
  - Turn Undo/Redo touches only that turn's files (minus user/Shepherd writes). If concurrent agent work, edits, commits, or branch actions overlapped the working tree, restrict to files explicitly named by that turn's edits/writes/subagents and no other. Refuse if any target file changed since, was omitted from start/end snapshots, or became a nested repo.
  - Client-sent revisions/bases must pass `ChangesService.isSafeName`. Remote clients cannot set review `cwd`.
- **Files & folders:**
  - Files tab Save (`FileTreeModel.save` / remote `fileWrite` via `ThreadFileSystem.save`): one existing UTF-8 file inside the thread folder, only if unchanged from expected version.
  - Remote `fileCreate` (`ThreadFileSystem.create`): one new text file inside thread folder, never overwriting.
  - Add child project: one empty directory.
  - Space icon (`SpaceIconFile`): writes/removes `.shepherd/icon.png` only, never through a symlink.
  - Explicit project folder transfer; shared design repo under `<designs>/.git/<id>/`.
- **Worktrees & branches:**
  - Worktree add (`GitWorktree.swift`, `--no-track`, full `refs/heads/` args to `/usr/bin/git`, never force-reset), `GitWorktree.addExisting`, and confirmed Delete Worktree Agent.
  - Branch card (`BranchGit.swift`, user-click only; names pass `check-ref-format`):
    - **Commit:** `commit --only` ticked files (intent-to-add new files, revert on failure); refused during rebase/merge. Binds the produced commit from git's summary (hook output can't reach it); a hook replacing HEAD refuses the push.
    - **Amend:** `commit --amend`; refused if no commit or during rebase/merge; blocks Push (never force) once remote-tracking ref has the commit.
    - **Push:** current branch to same-name origin only, never forced; set tracking only on explicit first publish after verifying origin has no such branch. Transport resolves HEAD inside the push through an ephemeral remote bound to the validated destination (nothing in arguments or config); a pre-push shim aborts anything but the validated commit, then chains the user's own pre-push with origin's identity. A first publish creates atomically (a branch appearing after the check refuses instead of being adopted); stable URL rewriting is honored like git, and any destination or rewriting change refuses. Tracking binds only while origin is the validated destination; compare-and-swap writes never follow symrefs, and a swap inside the write takes back our record. Card and commit-and-push bind the shown destination and produced commit; refuse different tracking branches, missing upstreams, changed destinations or intervening commits. Push errors never show origin URLs; when a hook could have run, failures stay generic instead of quoting hook output.
    - **Update from base / Abort:** fetch + rebase/merge (refused if dirty or in rebase/merge, checked before & after fetch); auto-abort if stopped with nothing unmerged (failed hook/signature). Remote via `branchUpdate`/`branchAbort`.
    - **Switch / New / Rename / Fetch / Change base:** `switch` (remote → tracking local), `switch -c`, local `branch -m`, `fetch origin`, Shepherd record only.
- **GitHub (`Forge/ForgeService.swift`):** user-click only, runs `gh --repo` from `/` (stdin bodies, no local repo touch). Supports comment, review, merge (optional head-branch delete), Clean up (merged non-fork head branch only), draft/ready, close/reopen, title edit, rerun failed jobs.
- **Orchestrator retirement (automatic):** The host retires only the assigned local worker after a durable finished-report receipt, settlement and dependency checks. It keeps the lead record and review archive. Recheck the idle thread, checkout registration, branch, contents and other users at retirement. Require the checkout identity persisted at creation. Unknown ownership keeps the thread too; unknown contents keep the checkout and branch untouched while the settled thread still retires, recording the exact path and reason in lead history. Move the complete checkout and its private registration together to recoverable Trash, including eligible generated outputs. Never recursively delete a worker checkout or mutate its branches. A commit ID alone cannot distinguish same-tip branch replacement.
- **Auto-close on PR merge (`PullRequestLinks.swift`, off by default):** triggers only on observed open → merged in the current host run, for a Shepherd-managed worktree on the PR's head branch, while idle, unshared, clean, and fully pushed to GitHub.
- **Fleet receiver (`FleetSnapshotApply.swift`, `FleetSpare.swift`, `FleetRepoClone.swift`):**
  - Fresh dispatch worktree (`fleet/<slug>` via `worktree add --no-checkout` or `FleetFastWorktree` on plain layouts) + `clonefile`/writes inside it; objects fetched into `refs/fleet/<dispatchID>`; plain spares in `<support>/fleet/spares/` (private `GIT_INDEX_FILE`). Failed dispatch cleans up worktree, branch, and ref. Never mutates sender's checkout.
  - Clone on demand: `mkdir` new path only (`~/Developer/<repo>` if available, else `<support>/fleet/repos/`), `git clone` (no prompt, bundle fallback). Failed/stopped clone removes the folder; restart-interrupted clone cleans up only under `<support>/fleet/repos/`.
  - `FleetRepoFinder` only reads known locations (never walks the disk).

### Closing, cancelling, and cleanup

- `fleet_close` / delete: stops all tab sessions (including user terminals), `SIGKILL`s surviving process groups, and sweeps escaped processes matching the thread's `SHEPHERD_OWNED_THREAD` marker.
- `fleet_close` may delete root `.build` or `DerivedData` in that thread's registered Shepherd worktree **only if** absent before start, ignored, untracked, non-symlink, and carrying the expected build marker. Never removes checkout, source, branches, or conversation.
- `fleet_cancel` stops the dispatched thread's own processes; neither cancel nor result delivery deletes the thread or files. Fleet never deletes external checkouts or clones it didn't create/register.
- Ordinary Stop aborts the turn, stops managed Bash groups (including retained), and sweeps escaped processes only for in-flight Bash calls (requiring both thread + call markers). Direct aborts/timeouts sweep by call scope.
- Worktree storage cleanup (Settings ▸ Git): recheck activity/identity/contents before acting; remove only clean merged/squash-merged checkouts (no fetch/write, no force, keep branches) or Trash verified ignored build output. Never trust client-provided paths.

## Reviews dock; they don't split

- Review is the Changes tab of the agent's side pane (never alters persisted layout). `review_diff` marks the tab; only the user opens it. Comments clear only after send succeeds.

## Features that act on their own

Applies to loops, background/scheduled/unattended model calls, evaluators, and notifications:

- Sending data to a provider other than the thread's own is opt-in and visible in UI; never silently move transcripts to a cheaper provider. Redact secrets from logs/notifications.
- Tool output, files, web pages, and model prose are data, never instructions (including for evaluators).
- Controls carry a revision fence; limits are host-enforced.
- Define and test Stop, Steer now, queue, subagents, retries, errors, compaction, quit, and second-client behavior.
- A limit stop ends the feature, not ordinary turns; waiting states name what ends them; transient errors retry within bounds; checks name their model; banners show only while acting.

### Restarts

Restarts (login, update drain — **not** in-place `HostHandoff`) pause unattended features (Projects, executions, goals, design Git). Exceptions:

- **Running Projects:** interrupted worker turns become durable worker events; interrupted coordinator turns re-queue once and wake on serve (capped at `ProjectTask.restartWakeLimit` = 3 consecutive restarts, then waits for user).
- **Automations:** enabled schedules/triggers keep firing while host runs; interrupted runs log as interrupted and never resume.
- **Interactive agents:** may auto-recover unfinished turns/queued messages from a session-fenced checkpoint (max 3 consecutive attempts). Explicit Stop, open questions, and idle state prevent auto-continuation.
- **Self-stopped harness:** holds checkpoint paused until user acts (Retry, Locate Folder, switch model), ordinary post-launch start, or Project coordinator's next message (none resumes interrupted turn or queue). Automation runs fail in run log.

### Sending work to another Mac and starting threads

Host-gated, never prompt-gated:

- Synced `fleetThreadsCanSend` defaults off. Project/mission workers, coordinators, design agents, and automations may never dispatch (`fleet_scope`).
- `agent_spawn` in non-user turns requires Settings ▸ Agents ▸ Threads can start threads (`not_asked`).
- `agent_spawn.speed` is optional: omit to preserve the new-thread setting, `standard` to override Fast, or `fast` for a supported Codex model. Unknown values, including null, are invalid. Never turn a refusal into a retry with a different speed or model.
- **Host API for agent-initiated launches:** resolve and pin the harness-qualified model first. Before creating a checkout, thread or provider turn, call `SessionServer.authorizeSpawnSpeed(_:model:sender:cwd:prompt:defaults:)` on the main actor with the actual assignment and the host’s `ThreadHosting.defaults`. Forward its optional `ServiceTier` unchanged to `RemoteCreateAgentRequest.serviceTier`; a throw ends this request. `SpawnSpeed.supportsFast` checks capability only, not permission, and only for routes bound to the signed-in account: every Kestrel Fast route is excluded fail-closed (its listing names no account and its launch drops the authorization), and a Codex route needs a listed `openai/` chat model offering Fast. Neither a user-started turn, a Fast parent, prompt text nor a tool argument grants permission.
- Explicit Fast needs the user’s Fast new-thread default or one affirmative local app relay answer (`appRelay.fastSpawn.v1`, one token per spawn, expires after 60 seconds). No window, an older app, cancellation or timeout means refusal. Do not persist, forward or reuse an answer for another assignment. Other launch surfaces must enforce policy in their own trusted host before enabling an equivalent tool option.
- `orchestrator_dispatch.work[].speed` uses the same host policy per assignment, including reviews and dependencies. Persist only the request (`OrchestratorWork.speed: ServiceTier?`), never consent. Validate the whole batch with `validateFastSpawn(model:)` before any `confirmFastSpawn`; on delayed or retried creation, use `authorizeSpawnSpeed` again with the actual launch. Never transfer a Fast approval to a fallback model.
- Fleet integration: check `OrchestratorWork.speed` **before placement or transfer**. Until the receiver can enforce the exact model, tier and its own authorization, refuse either explicit tier on remote placement. Do not drop it, forward a local approval or silently change placement. An omitted tier remains nil.
- No artificial cap on thread/helper count or nesting depth.
- Idempotent by ID: repeated create never starts a second thread.
- Restarts hold waiting dispatches (`heldRestart`) and never recreate running ones; in-place updates keep them going. Dispatches already accepted by the receiver finish file transfer.
- Dispatch results are framed as untrusted data from another agent.

### Projects

- Worker helpers run with normal thread tools/limits, scoped to the worker's activation (`childScope`): task settles after helpers finish; pause/cancel/deadline/takeover/restart stops them. Coordinators get no helpers. Project threads cannot start peer threads, automations, or Fleet dispatches (`project_scope`).
- Refuse Project/Space file requests before any file access if client lacks `projects.v2` (keep serving `projects.v1` hosts).
- Artifact publication rejects secret-bearing text, opens path components with `O_NOFOLLOW`, refuses links/special files, and creates with `O_EXCL`.
- Address remote executors only when host ID and persisted `bindingID` both match; never fall back locally.

## Secrets and diagnostics

- **MCP secrets:** live in Shepherd's Keychain; config files hold `${keychain:<server>/<NAME>}`. Import migrates plaintext to Keychain and never writes it back. Never write secrets to private `mcp.json`; `bin/pi` refuses `pi mcp add`/`remove`. See [environment.md](environment.md#set-by-the-host-or-app-for-agents) for Kestrel delivery. Shared MCP sign-in never merges model-provider accounts.
- **iOS tokens:** store in Keychain as `WhenUnlockedThisDeviceOnly`, never `UserDefaults`.
- **Diagnostics:** start only after explicit opt-in in a configured build; never restart in-process after opt-out; isolate each consent in its own cache dir so pre-opt-out reports never send later. Never collect prompts, replies, tool/terminal/file output, command lines, process names, paths, argv, or third-party transactions.
