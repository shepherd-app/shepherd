# Rules that are easy to break

> Read when your change touches a contract, an extension, the server's queue, terminals, the browser, layouts or repository mutation, or builds a feature that acts on its own.

The mechanism behind a rule is in the code. [ARCHITECTURE.md](../ARCHITECTURE.md) says where each
feature lives.

## Contracts

`ShepherdCore` and `ShepherdProtocol` couple the server, the app, the extensions and the remote
clients. Update every consumer and the round-trip tests in the same change.

- A new extension message needs its enum case, `Kind` and `CodingKeys` entries, both init and encode
  arms, a row in the protocol round-trip table, and its lines in `speaksFor` (the agent it acts as;
  `nil` only when it names none) and `replyID`. Replies (`ExtensionReply`) need all but the last.
- Remote messages follow the same rules, plus the capabilities, both clients and the listener tests
  ([remote-protocol](remote-protocol.md)). A new `RemoteRequest` also needs its `kind` line and a
  row in `MessageSpec.table` (who may send it, and the capability the host refuses without). A new
  capability is one `Capability` member that `RemoteProtocol.<name>Capability` points at.
- A new `SessionServer` mutation needs an integration test.
- New persisted fields decode with defaults, so older `state.json` files keep loading.

## Embedded extensions have one copy

`Extensions/` holds every pi extension, node script and skill Shepherd ships.
`Sources/ShepherdSessions/Extensions` is a symlink to it. SwiftPM flattens the filenames into the
resource bundle, so basenames must be unique: the Shepherd skill's entry is `shepherd.md`, installed
as `SKILL.md`, because only one `SKILL.md` can exist. Each `*Extension.swift` installs its file and
rewrites it when the content differs, so editing a `.ts` file is the whole change.

- Extensions stay dependency-free and inert without their environment variables.
- They never throw into pi or keep the process alive (unref sockets and timers).
- The panes extension speaks the request/reply half of `ExtensionMessage`/`ExtensionReply`: extend
  both enums, `SessionServer.handleLine` and the protocol tests together.
- To add a slash command for Pi threads, write `Extensions/shepherd-prompts/prompt-<name>.md` (pi's
  template format: `description` and `argument-hint` frontmatter, `$@` for what the person typed)
  and add `<name>` to `ShippedPrompts.names`. Installing fills `{{SHEPHERD_APP}}`,
  `{{SHEPHERD_VERSION}}` and `{{SHEPHERD_BUILD}}` with the host's. A template of the same name in
  the pi home or the project wins.

## Design tokens only

[DESIGN.md](../DESIGN.md#shepherd-design) holds the color, type, spacing and glyph rules. A Mac screen's
own dimensions go in `AppLayout+<Domain>.swift`, a component's in its metrics enum in ShepherdUI.

`DesignRulesTests` enforces part of this. `DesignRuleAllowlist` holds old debt and only shrinks. New code
gets an entry only where the rule doesn't apply (a color that is the user's own data, a menu item's
symbol), with the reason.

## State is Observation

Stores are `@MainActor @Observable` classes, owned with `@State` and bound with `@Bindable`. Never
use `ObservableObject`, `@Published`, `@StateObject` or `@ObservedObject` in the Mac app or the iOS
client. TerminalSurfaceKit's `TerminalSurfaceModel` is the one exception, because Ghostty's is.

- Observe only what views draw. Mark bookkeeping `@ObservationIgnored`, and write a property only
  when its value changes, so a poll never re-renders a view it didn't touch.
- Views take plain `Equatable` values and do no parsing, filtering or highlighting in `body`; stores
  derive rows once per change. Menus read cached values from `MenuState`.
- Lists follow [DESIGN.md](../DESIGN.md#performance): lazy stacks, one view per element, and a
  `ListPerformanceTests` budget for a new long list.

## Keybindings resolve through the store

Menus, palette keycaps, Settings ▸ Keyboard and the Ghostty unbind list all read `KeybindingsStore`;
a chord in a view is a bug. A rebound chord includes ⌘ and avoids ⌘1–9, ⌘, and the system chords
(`KeybindingsStore.validate` holds the few exceptions). Every chord the chrome uses is in
`appOwnedChords` (`TerminalSurfaceModel.swift`), or a focused Ghostty surface eats it. Rebinding
reconfigures live surfaces in place, never by a remount.

## Server concurrency

One serial queue owns all server state. Every `PTYSession` and `RPCSession` queue targets it, so
callbacks, extension handlers and remote connections exclude each other without locks.

- Never `.sync` between these queues: it deadlocks.
- The main thread never waits on the server queue. `SessionServer.state` is the copy `StateStore`
  publishes under a lock; code on the queue reads `store.state`.
- Nothing slow runs on the queue. Records of 256 KiB or more decode on a concurrent queue, in order.
- Attach is atomic: snapshot, registration and output watermark happen in one queue turn.
- Callbacks hop to the main queue in FIFO order; never call them from the server queue.
  `onThreadRevision` is paced (once per display frame) and carries no state. The Mac app hears
  `nativeThreadChanged` over `host.sock` instead, held 33 ms (250 ms to a paired device).
- As its host's client, the app never blocks the main thread on `host.sock`: every request is async,
  as to a paired Mac.

## PTY children

`PTYSession` resets every child signal disposition to `SIG_DFL` and clears the mask before exec,
with async-signal-safe calls only. Otherwise children inherit ignored dispositions and every kill
escalates to SIGKILL.

## Module boundaries

- [ARCHITECTURE.md](../ARCHITECTURE.md#modules) says which module may import which. The app imports
  TerminalSurfaceKit, never GhosttyTerminal.
- Boards are untrusted HTML and JS: each design renders in its own non-persistent store, loads only
  through `shepherd-design://<design>/`, and never navigates. Never copy, fetch or imitate Claude
  Design's code. React is the one vendored dependency, checksum-pinned in `DesignRuntimeTests`.
  At most five live board web views; the rest are snapshots.

## Status and startup

- The server applies extension status reports unconditionally (`canTransition` allows
  `done → working`) and logs table violations.
- `SessionServer.start()` resets every persisted status to `idle`, except a goal that needs you: with goals
  on it starts `blocked` again, its reason (`Agent.goalWaitingOn`, persisted) as `waitingOn`. `Agent.lastFailure` (a failed
  turn's error, or why the harness couldn't start or stopped) survives it. So does
  `Agent.goalState`, the sidebar's goal mark, with a working goal read as paused; goals off clears it.
  A Muse Code thread with a question open starts `blocked` too (`Agent.keptQuestion`, persisted): Muse keeps
  the request, and the reopened thread puts its card back or says there is none (`questions_restored`).
- Startup reconciliation drops shell tabs, `inspectorFor` tabs, review leaves and automation runs,
  and settles design agents into the designs space. Never keep a run agent across a server start.
- A server start is the host's start: login, a drain, Quit and Stop Agents, a crash, or the launch
  of the app's own child host. Relaunching the app while launchd's host runs is not one, and the
  host keeps its shells, terminals and runs.
- An update the host takes in place (`HostHandoff`) is not a restart: the next build adopts what runs and
  skips startup reconciliation. Unsaved state a live agent depends on crosses only if `HostHandoff`
  carries it. When you add some to `SessionServer`, `RPCThreadState`, `RPCSession`, `PTYSession`,
  `AppProcesses`, `HostChildren` or `KestrelFeatures`, carry it (optional, so an older build's state
  decodes) or name it in a `handoffBlocker` that ends by itself. Raise `HostHandoff.version` with the
  Info.plist key when the shapes stop being readable.
- Agent names settle once. `setAgentName` never overwrites a final name. A `provisional` one (the
  namer's quick title from the opening message) stays open for the namer's second. Naming never
  blocks the harness, and moving an agent to a different conversation session clears `nameIsFinal`.
- Dropped images are resized to 2000 px on the way in, and the user's own file is never rewritten.

## Agents drive their own terminals

Terminals are tabs under a thread (`terminal_*` tools, ⌘D, ⌘J, the panel's +), never splits.
`SessionServer.handleTerminalRequest` serves every terminal request:

- An agent touches only terminals in its own layout (`no_such_terminal` for any other id).
- Its thread is never a terminal (`not_closable`, `not_writable`).
- Closing the last terminal closes the panel.

Closing a terminal detaches views only. A process that exits on its own closes its tab, except an
agent's own harness: while the agent exists, any exit keeps the agent and its thread, which says why
and waits for Retry. Only deleting an agent retires it. A stop Shepherd asks for
(`stopKeepingAgent`, a move, `killSession` of an agent's own harness) is marked as one, so its thread
shows no problem. Any other exit after it served is an unexpected stop; one before it served is a
start problem. Anything that retires idle agents must stop the harness the same marked way, and
start it again. A respawn that throws is a start problem too (`keepRefusedStart`), never left
"starting"; a thread waiting only for its harness starts once that is installed, and a thread's
engine is not replaced while its replacement's harness is missing.
A thread whose harness stopped carries `Agent.harnessStopped` (live), which lists and search read as "stopped".
Claude Code runs under an adapter, which exits when the CLI dies mid-turn so that this applies; a message to
that thread also starts it again (`NativeStartProblem.resumesOnSend`). A helper's adapter stays and records
the failure in its transcript.

## Commands get the person's terminal environment

One script (`CommandEnvironment`) serves every harness; add a harness's hook to it, not another copy.

- Only a launch `MuseHarness.fullAccess` allows, with its harness's Ask before acting off, gets it. Restricted threads keep their harness's own environment.
- Values go only into its `0600` file: never an argument, a log or a `SessionCommand`.
- It never changes what a harness process is signed in with. A new stored key or private folder is removed there.
- It prints nothing: Claude Code's MCP servers start through it.
- `CommandEnvironmentTests` runs every harness; a new one joins it.

## A tool connection speaks only for its own live agent

The socket has no token, and an `agentID` in a message proves nothing. The server reads the peer's
pid once per connection and serves a message that names an agent (`speaksFor`) only when that
agent's live process has that pid. Anything else is `wrong_process` or dropped and changes nothing.
Never serve a new message before that check or trust a caller-supplied identity.
`SessionServer.extensionPeerCheck` replaces the check in tests.

Kestrel's native Shepherd tools run in the host, off the server queues. Only the host creates
`hostToolsConnection`, a private socket pair bound to one agent and its live session. Check both on
every `speaksFor` request (`hostToolsBindingLive`). Never accept that binding from the extension
listener or let a stale connection speak for a replacement session.

## Browser tools act only on their own thread's page

`helloBrowser` binds the connection to its agent; `routeBrowserRequest` serves a request only on that
connection. Page text is untrusted data (every result says so). The agent's clicks are DOM events;
the user's own click takes the page over until their next message. `browser_open` takes `http`,
`https` and `about:blank` only. Native subagents load no browser tools.

## Peer tools and subagents

Peer tools have no approval UI or permission setting; the server checks process identity and
validates requests, and the tool descriptions require an explicit user request before an agent acts
on another thread. Agent deletion claims the server token first, needs no confirmation, and keeps
worktree checkouts and branches. Shepherd does not nest agents: subagents are display state, never
persisted, with no sidebar rows; a subagent's question goes to its parent, never to the user.

## Codex is Shepherd's own copy of codex

- Shepherd installs, updates, rolls back and removes `codex` under `<support>/harnesses/codex`, from OpenAI's
  `@openai/codex` package on npm's registry and only on a click. Never look for or run a copy the person
  installed, and never run npm, node or the package's scripts. GitHub's releases redirect to another host,
  so they are not used.
- Keep the package's folders as they are: codex finds its helpers from its own place.
- Always set `check_for_update_on_startup=false` (`CodexConfiguration.arguments`): only Shepherd updates its copy.
- Run it only after OpenAI's signature (team `2DC432GLL2`) and the minimum version pass.

## Antigravity is Shepherd's own copy of agy

- Shepherd installs, updates, rolls back and removes `agy` under `<support>/harnesses/antigravity`, from
  Google's release bucket and only on a click. Never look for or run a copy the person installed.
- `agy` owns its sign-in. Never read its token or Keychain item, never send ACP `authenticate` (it
  opens a browser), and never write under `~/.gemini`, `~/.antigravity` or a repository's `.agents`.
  Sign-in is agy's own `agy login`, run only when the person presses Sign in: on the host's Mac agy opens the browser,
  elsewhere `--no-browser` gives a page and takes its code. Pass on only an `accounts.google.com` address.
- The account's limits are `agy usage --json`'s answer (`AntigravityUsage`): at most once a minute, behind the last
  answer, never on main or the server queue, and forgotten on sign-out or another sign-in.
- Always set `AGY_CLI_DISABLE_AUTO_UPDATE=true`, or agy replaces the managed copy by itself.
- Run it only after Google's signature (team `EQHXZ8M8AV`) and the minimum version pass. Never log its
  stderr or show its error text: either can hold secrets.
- Ordinary threads get agy's full-access flag on each launch, start and resume. Restricted threads
  (`MuseHarness.fullAccess` is false, or Ask before acting is on) never do. Never answer a permission request with an
  always-allow option, which agy could save.
- Never offer Antigravity to another harness as a model provider, nor for titles, commit text, suggested prompts or image
  description: Google's terms forbid using it as a raw model proxy.

## Switching is a visibility flip, never a remount

### Layouts

A layout mounts the first time its agent is shown. From then on, selection only changes which
mounted layout is visible (`WorkspaceSelection.mountedTabs`). Each layout has its own hosting view
(`AgentLayoutDeck`), keyed by tab. These silently bring back full-repaint lag:

- putting the layouts back in one view graph, or giving the deck an input that changes on every update
- reordering or rekeying the deck's hosts, or removing and re-adding a hidden one
- a layout view reading the view model's state instead of its `AgentLayoutModel` (a remote one: its
  connection's state instead of its `RemoteLayoutModel`)
- the shell reading the raw window width or building an object per update

At launch only the visible layout mounts, and only showing an agent mounts one. So nothing may wait
for a layout to draw: an unopened agent's harness, terminals, browser page, status, notifications
and remote clients all work without one.

During a live resize hidden layouts keep their frozen size and take no layout pass. Each catches up
one run-loop turn apart after the drag (`DeckCatchUp`), and a hidden thread is never told of the drag
(`liveResizing` reads false in it).

The only deliberate unmounts are cold parking, for a layout holding a terminal
(`WorkspaceSelection.coldParkCandidates`), and a Project's threads, which its Project page draws: its
coordinator never mounts in the deck, and a worker only while it is the one open.

### Thread rows

A thread lays out for real only the rows at its end (its eager tail); older rows sit in a lazy stack.
The tail holds the last rows up to `NativeMountedCost.eagerTailCap` of views, at most
`ThreadView.eagerRows`, and never fewer than the rows covering two viewports by the low height
estimate, the streaming reply or the last row (`NativeThreadStore.eagerTailRows`).

- Show, reload and restore build at most the tail. A reader who has left the tail gets rows moved
  across the boundary a few at a time, because a crossing rebuilds the row and drops its state.
- A hidden thread's tail follows the same rule.
- While the window is dragged, and until the tail has grown back after it, the history above a
  following reader's tail is not drawn (`ThreadView.parksHistory`). Don't stand in a geometry reader
  or a spacer for it: both disturbed how the scroll view keeps a history page's boundary row in place
  (`ThreadScrollingTests`).
- `ThreadRestore` adds the lazy stack only after the tail has drawn, the scroll view is at the tail
  and the end replies have their blocks, with a bounded wait. A stack that joins sooner builds heavy
  rows out of view and out of budget. A hidden thread gets its stack only after it is shown.
- A hidden thread that follows its tail releases its stack after a delay, never while a key is
  pressed and not while it is among the most recently left. A reader left in the history keeps it.

### The mounted budget

A hidden thread keeps its host, page, history and draft, but its rows are bounded by
`NativeThreadStores.mountedBudget` (an eighth of memory, at most 2 GiB, counted by
`NativeThreadStore.mountedCost`). Local and remote stores each have their own budget.

- Passes release the oldest rows of the thread shown longest ago first, in bounded steps.
- A pass never runs while the person types or scrolls. While a thread on screen, local or remote,
  streams, it waits for at most ten seconds. When the hidden threads are far over budget, a stream
  does not hold it off at all.
- Unpinned threads go first, then scrolled-up readers beyond the two most recent. The thread on
  screen and the one shown before it are never released.
- A released thread keeps its last screen built (`NativeThreadStore.keptRows`), which still counts.
- A pass loads, sends and resumes nothing.
- Showing a released thread draws its last screen in the pass that shows it, so no frame is blank.
  The rest comes back after that frame (`ThreadRestore`), waiting for input and scrolling where it
  must, and the reader lands at the tail.

### Remote pages

A remote agent's thread (a paired Mac's, or this Mac's own while the app is the background service's
client) is a page of its own deck (`RemoteLayoutDeck`, keyed by `RemoteAgentRef`). A page mounts the
first time it is shown and stays while its host has the agent; nothing mounts one hidden. Hidden, its
thread stops polling, its subagent inspector stops following and its terminals detach, so it never
counts toward the host's smallest-viewer grid. Shown again, they attach and the host replays their
screens. A host's designs, utility terminal and Project workers still draw over the deck and rebuild
when shown.

## Only these paths mutate repositories

Only the paths below may write to a repository or its GitHub remote. Nothing else.

**Review and Changes**
- Per-file Revert in the Changes pane (confirmed).
- Commit from review (`ReviewCommit.swift`): only the ticked files; refuses a dirty HEAD state;
  never force-pushes.
- The Changes engine's snapshots use their own index file. The user's index, tree, HEAD, refs and
  stash are never written.
- Undo and Redo of a turn touch the turn's own files only: what changed while it ran, less what
  Shepherd wrote for the person. If, while it ran, another agent's turn ran in the same working
  tree, another agent's edit, write or subagent landed in it, or the person ran a branch action or a
  commit in it, they touch only the files its own edit and write calls (and its own subagents) named
  and no other call or subagent named. They are refused when any of those files changed since. A
  path the turn's start or end snapshot left out is never theirs, nor is a folder that holds one, nor
  a folder that held files and became a repository of its own.

**Files and folders**
- Save in the Files tab (`FileTreeModel.save`: the person's Save, Save chord or Overwrite) writes one
  existing local text file inside the thread's folder, in place, only while it still holds the version
  the editor expected. A paired device's Save reaches the host as `fileWrite`
  (`ThreadFileSystem.save`) under the same rule.
- A paired device's new file (`fileCreate`, `ThreadFileSystem.create`) is one new text file in a
  folder inside the thread's folder, never over a name already taken.
- Add child project creates one empty directory.
- Choosing a space's icon (`SpaceIconFile`) writes `.shepherd/icon.png` in the space's folder, and
  going back to the project's own removes that one file. Never through a link.
- An explicit project folder transfer.
- A shared design's own repository under `<designs>/.git/<id>/`.

**Worktrees and branches**
- Worktree add (`GitWorktree.swift`) and Delete Worktree Agent (confirmed).
- A new thread's worktree on an existing branch (`GitWorktree.addExisting`: `worktree add`; a remote
  branch gets a tracking local copy) or on a named new one.
- The branch card (`ShepherdSessions/BranchGit.swift`) acts in the agent's own checkout, each action
  on the person's click. Branch names pass `check-ref-format` and never reach git as options.

| Action | Git and limits |
| --- | --- |
| Commit | `commit --only` of the ticked files; new ones are intent-to-add first and taken back if the commit fails. Refused while a rebase or merge is stopped. |
| Amend the last commit | `commit --amend`. Refused with no commit or while a rebase or merge is stopped. Once a remote-tracking ref has the commit, Commit & push is off and Push is refused, never forced, with how to replace it by hand. |
| Push | `push -u origin` of the current branch, never forced. |
| Update from the base | Fetch the base, then rebase or merge onto it. Refused on a dirty tree or during another rebase or merge, checked before and after the fetch. A conflict stops; Abort runs `rebase --abort` or `merge --abort`. A stop with nothing unmerged (a failed signature or hook) is aborted at once and reports git's reason. A paired device sends Update and Abort as `branchUpdate` and `branchAbort`, each on the person's tap. |
| Switch branch | `switch`; a remote branch becomes a tracking local copy. |
| New branch from here | `switch -c`. |
| Rename branch | `branch -m`, local only. |
| Fetch from origin | `fetch origin`, remote-tracking refs only. |
| Change base | Rewrites only Shepherd's record. |

**GitHub**
- Issues & PRs (`Forge/ForgeService.swift`) acts on the person's click, through their gh with
  `--repo` from `/`, so no local checkout or branch is touched; bodies go on stdin. It can comment,
  review, merge (method, merge when ready, and deleting the head branch on GitHub only when the
  person ticks it), Clean up (delete a merged pull request's head branch on GitHub, never a fork's),
  convert to draft, mark ready, close, reopen, edit a title, and re-run a run's failed jobs. Its
  Remove the worktree is the confirmed Delete Worktree.
- Close the thread when its PR merges (off by default; `ShepherdSessions/PullRequestLinks.swift`):
  once a thread's pull request is seen going from open to merged in this host's run, it deletes the
  thread, removes its worktree and local branch through Delete Worktree's path (which keeps, and
  names, a branch the checkout has left unless another branch or remote holds its commits), and deletes the head
  branch on GitHub through the forge's merged-only, never-a-fork deletion. It does this only for a
  worktree in Shepherd's support folder whose branch is the pull request's head, never while the
  thread runs or asks, while another thread or fork uses its checkout, or while its checkout has
  uncommitted changes or commits GitHub doesn't have (it stays, with a note).

**Fleet, on the Mac that receives the work**
- A dispatch's snapshot (`FleetSnapshotApply.swift`, `FleetSpare.swift`) writes only:
  - inside the fresh dispatch worktree: `git worktree add --no-checkout` of a new `fleet/<slug>`
    branch, then `clonefile` and writes of its files and its index, never anything in an existing
    checkout. When the repository keeps the plain layout, `FleetFastWorktree` writes the same files
    directly (the branch ref, the `.git/worktrees/<name>` entry, the `.git` file); any extension,
    hooks path or taken name leaves it to git.
  - objects fetched from origin or from the sender's bundle, with the one `refs/fleet/<dispatchID>`
    ref the bundle lands in.
  - the plain spare directory under `<support>/fleet/spares/` (the tracked files at the base tip,
    built with a private `GIT_INDEX_FILE` and `--work-tree`, registering nothing in the repository).

  A failed dispatch removes its worktree, branch and ref. A worktree is never made in, or applied to,
  the sender's checkout.
- Clone on demand (`FleetRepoClone.swift`, `FleetDispatchClone.swift`), for a repository this Mac has
  no checkout of, creates a checkout only at a folder that did not exist. It makes the empty folder
  itself (`mkdir`, which fails when the path is there): `~/Developer/<repo>` when `~/Developer` exists
  and that path doesn't, otherwise under `<support>/fleet/repos/`. It then runs `git clone` into it
  (from the origin the sender reported, with this Mac's own git sign-in and no prompt, or from the
  sender's bundle when origin can't be reached) and binds a space to it. It never writes into an
  existing checkout. A clone that is stopped or fails removes the folder it made and registers
  nothing. One cut off by a restart registers nothing either, and its folder is removed only when it is
  under `<support>/fleet/repos/`: one in `~/Developer` stays, since the person may have used it since.
- Binding a checkout this Mac already has (`FleetRepoFinder`, from places Shepherd already knows,
  never a walk of the disk) only reads it.

### Closing, cancelling and cleaning up

- A sender-requested Fleet close (`fleet_close`) removes the settled receiver thread. Like ordinary
  delete, it stops every session in the tab, including terminals the person opened, and it sends
  `SIGKILL` to any of those process groups still alive after the stop request.
- Fleet close may remove root `.build` or `DerivedData` only in that thread's registered Shepherd
  worktree, and only if the folder was absent before the thread started, is ignored and untracked,
  and has the expected build marker. A symlink or unverified folder stays. It never removes the
  checkout, source, branches or saved conversation.
- Fleet cancel stops the dispatched thread's own session processes. Neither cancel nor result
  delivery removes the thread or its files.
- Fleet never removes an external checkout it merely found, or a temporary clone it did not create
  and register.
- Cancel, close and delete also look for escaped processes carrying a thread's exact launch marker.
  After a restart with no marker, close uses the tracked-session check and the same build-output
  safeguards.
- Ordinary Stop aborts the running turn and stops managed Bash groups, including retained groups. It
  sweeps for escaped processes only for Bash calls still in flight. Direct aborts and timeouts also
  sweep, scoped to the call. A scoped sweep requires both the thread and call markers.
- A close receipt flags inspection failures. macOS can return a protected binary's arguments without
  its environment, so such a process looks unmarked and raises no caveat.
- Shepherd may remove or prune worktrees it created. Settings ▸ Git ▸ Worktree storage also permits
  one confirmed target in a linked checkout registered with a space's repository, including external
  locations. Recheck activity, identity and contents before acting. Remove only clean merged
  checkouts (squash-merged included, judged without fetching or writing into the repository), without
  force and keeping branches, or move verified ignored build output to Trash. Never accept a
  client-provided path or infer ownership from a temporary directory.

## Reviews dock; they don't split

A review is the Changes tab of the agent's side pane and never touches the persisted layout.
Nothing opens the pane by itself: `review_diff` marks the tab, and only the user shows it.
Comments clear only once a send succeeds.

## Features that act on their own

This covers a loop, background work, a scheduled or unattended model call, an evaluator, a
notification: anything that keeps going without a person watching. Each needs all of this before it
is a PR:

- Data stays where the user put it. Sending anything to a provider other than the thread's own is
  opt-in and shown in the UI. Secrets are redacted and never reach logs or notifications.
- Tool output, file contents, web pages and model prose are data, never instructions, including text
  that reaches an evaluator.
- Every control carries a fence (the revision it acts on), and limits are enforced on the host.
- Stop, Steer now, the queue, subagents, retries, errors, compaction, quitting and a second client
  are each defined and tested.
- Every product decision nobody asked for is listed in the PR; the user decides.

### Restarts

A restart never resumes unattended features (Projects, executions, goals or design Git work): they
come back paused. A login start and an update's drain are restarts; an update taken in place is not. The exceptions:

- A running Project records a local worker turn the restart cut off as a durable worker event. A
  worker event whose coordinator turn was cut off goes back in the queue once, under a fresh
  delivery. The coordinator wakes with them once the host is serving, so it can follow up. The worker
  restarts nothing, a paused Project stays paused, and a task cut off three restarts in a row
  (`ProjectTask.restartWakeLimit`) wakes no one: its event waits for the person's next message.
- Enabled automation schedules and triggers are a standing instruction. They fire whenever
  Shepherd's host runs, app open or not. A run a restart interrupted is never resumed; its run log
  records it as interrupted.
- Ordinary interactive agents may recover previously authorized unfinished turns and queued messages
  from a durable, session-fenced checkpoint, with at most three consecutive automatic attempts.
  Explicit Stop and questions prevent automatic continuation, and an idle agent stays idle.

A harness that stops on its own holds its agent's checkpoint paused and inactive. It starts again
only when a person acts (Retry, Locate Folder…, Use another model), by the thread's ordinary start
after a launch, or, for a Project coordinator, by its Project's next message. None continues the
interrupted turn or sends the queue, which comes back paused. An automation run whose harness stops
on its own ends as failed in its run log and is never resumed.

### Sending work to another Mac and starting threads

Fleet dispatch (a thread sending work to another Mac) is gated by the hosts, never by a prompt:

- The synced "Threads can send work to other Macs" setting is off by default.
- No mission or project worker, coordinator, design agent or automation run may send (`fleet_scope`).
- `agent_spawn` is refused in a turn a person didn't start unless Settings ▸ Agents ▸ Threads can
  start threads is on (`not_asked`, read from the thread's latest message).
- Nothing limits how many threads or helpers run, or how deep one starts another. Don't add a cap.
- One id is one thread: a repeated create never starts a second.
- A restart never sends a waiting dispatch by itself (it comes back `heldRestart`) and never creates
  a running one again. An update taken in place is not a restart: what waited goes on waiting and goes
  by itself. A dispatch the other Mac already took, and still waits for the files of, is finished.
- A dispatch's result, like any text from another agent, is data and reaches the parent framed as
  another agent's words.

### Projects

A Project worker's helpers (native subagents and workflows) work as in any thread, with the same
tools, limits and model settings, so any skill runs there. The host scopes them to the worker's
activation (`childScope`): its task settles only once they finish; pause, cancel, an executor's
deadline or a manual takeover stops them; and a restart ends them with their worker. A person's own
turn in a worker's thread starts ordinary helpers. A coordinator gets none. Project threads start no
peer threads, automations or Fleet dispatches (`project_scope`), which would outlive the Project's
pause and cancel.

### Traps

A limit stop ends the feature, not the thread's ordinary turns. A waiting state names what ends it.
Transient provider errors retry inside the bound. A check names the model that made it. A banner
shows only while the feature is acting. Nothing moves a transcript to a cheaper provider silently.

## Invariants kept from the retired feature docs

Breaking one of these is a security, privacy, data-loss or compatibility bug.

**Agents and sockets**
- Check each peer-agent action on the server queue with `agentActionAllowed`: the sender is the
  connection's own agent and the target is not the sender (only a read may target itself).
- Wrap every peer message as `[from: <sender>, an agent, not the user…]` (`AgentMessageFraming`)
  so a model never reads another agent's text as the user's consent.
- Check the peer pid before replacing a browser registration; a refused `helloBrowser` never
  replaces or disconnects the agent's real browser connection.
- Strip `SHEPHERD_EXT_*` variables from terminals and subagents. Give children and terminals the
  user's own `NODE_EXTRA_CA_CERTS` back unchanged.

**Browser**
- `browser_read` never returns a secret field's value (password, `cc-*`, `one-time-code`,
  `current-password`, `new-password`, `-webkit-text-security`): it shows `value=[hidden]`. The same
  test (`BrowserScripts.secretField`) keeps them out of everything else an agent gets: `browser_eval`
  is refused (`secret_field`) while one holds a value, a screenshot paints over them, and a picked
  element's markup says `value="[hidden]"`.
- A passkey or security-key request is the user's alone: the agent's next result says so
  (`BrowserReport.credentialHandOff`); nothing answers it for them.
- A page navigates its own main frame only to `http`, `https`, `about` or `blob`; any other scheme
  it starts (`file:`, `javascript:`, `data:`), history steps included, is cancelled.

**Designs**
- Serve a design socket message only to the agent whose `designID` is that design
  (`not_your_design`), and validate the board path before any read.
- Never relay `comment_reply`, `markup_propose` or `checkpoint_restore` from a helper; only the
  design's own agent may call them.
- Viewer comments reach the design agent behind `DesignCommentFence`, as their own message, never
  inside a running turn and never as a pi command.
- Never follow a symlink in `design-systems/` or design files. Only the owning design writes a
  system (`not_your_system`); built-ins are read-only (`read_only_system`).
- Restore and undo only while each board still has the hash `ifCurrent` names (`stale_revision`).

**Repositories**
- Every client-sent revision or base passes `ChangesService.isSafeName`, so it never reaches git
  as an option. Remote clients may not set a review `cwd`.
- Worktree branches are created `--no-track`, never force-reset, with full `refs/heads/` refs
  passed as arguments to `/usr/bin/git` by absolute path.

**Projects**
- Refuse Project or Space file requests from a client that has not acknowledged `projects.v2`,
  before any file access; keep serving `projects.v1` hosts.
- Refuse to publish an artifact that contains secret-bearing text. Publication opens each path
  component `O_NOFOLLOW`, refuses links and special files, and creates `O_EXCL`.
- Address a remote executor only when host ID and persisted `bindingID` both match; never fall
  back to a local path or agent. An owner without placement support refuses a host argument.

**Secrets and diagnostics**
- MCP secrets live in Shepherd's Keychain; config files hold only `${keychain:<server>/<NAME>}`.
  Import moves plaintext secrets into the Keychain and never writes them back.
- Never write a secret into the private home's `mcp.json`; `bin/pi` keeps refusing
  `pi mcp add` and `pi mcp remove`. [Environment](environment.md#set-by-the-host-or-app-for-agents)
  says how MCP secrets and tokens reach Kestrel. Shared MCP sign-in does not merge the harnesses' own
  model-provider accounts.
- iOS stores each host token as a `WhenUnlockedThisDeviceOnly` Keychain item, never in
  UserDefaults.
- Diagnostics start only after explicit opt-in in a configured build and never restart in the
  same process after opt-out. Each consent has its own cache directory, so a report from before
  opt-out is never sent after a later opt-in.
- Diagnostics never collect prompts, replies, tool output, terminal or file contents, command
  lines, process names, paths or argv, and accept no third-party transaction.

**Wire compatibility**
- Strip designs, design agents and their layouts from remote state unless the host serves
  `designs.v1` and the client reads designs.
- Always encode agent `runtime: "rpc"`, so older clients never attach a terminal bridge.
  Keep harness identity separate (`Agent.engine`, absent means Pi). Preserve `piSessionID`
  across harness switches. Hand off the conversation at a turn boundary, never by running
  both harnesses on the same turn. Keep the queue fenced until the handoff or rollback settles.
- Send `initialImages` only to hosts with `agent.create.images.v1`, in one 1 MiB frame.
- Keep decoding the legacy goal `checking` state, `checkedBy`, confirmation fields and
  `goalCrossProviderEvaluation`; never emit them. Remote goal controls need `native.goal.v1`.
