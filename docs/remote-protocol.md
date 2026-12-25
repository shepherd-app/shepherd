# Remote

> Read when you change the remote listener, its protocol, its auth, or a client's connection.

The wire types live in `Sources/ShepherdProtocol` (`RemoteMessage.swift`, `Capability.swift`,
`MessageSpec.swift`, `Fleet*Wire.swift`). Read them for request and reply shapes. This file holds
the rules the types don't show.

## Connections

- **TCP listener** (`SessionServer.startRemoteListener(port:)`) binds **all interfaces**: port 7433,
  7434 in Shepherd Nightly so both apps can serve, 0 for ephemeral. **There is no TLS.** A VPN or
  trusted network is the transport boundary. Never describe the listener as internet-safe.
- A fresh host listens on nothing. Fleet opens the port while a Mac or device is paired, a code window
  is open or a pairing is under way, and closes it otherwise. Settings ▸ Fleet ▸ Serve this Mac keeps
  it open. The host opens it (`ShepherdHost.serveSettings`), so under the background service it stays
  reachable while the app is quit. Bind failures show in Settings.
- **Local socket** (`startLocalListener(path:)`): `<support>/host.sock`, mode 0600, the path within a
  unix socket's 104 bytes. Only the headless host (`Shepherd --host`) starts it, and the app is always
  that host's client. At accept, before any frame, `LocalPeer` checks that the peer is this user's and
  that its code satisfies the host's own designated requirement. That checks the executable's
  signature, not its role or arguments. Local `hello` needs no token. Closing the TCP listener leaves
  local clients connected.

## Framing, handshake and errors

- NDJSON: one message per line, binary as base64. A frame is at most 1 MiB
  (`NDJSON.maxPayloadBytes`), or 16 MiB from the host to a local client
  (`localMaxPayloadBytes`). Terminal output is chunked at 256 KiB.
- The first frame is `hello` with a token, `RemoteProtocol.version` (1) and the client's capabilities
  (`RemoteProtocol.clientCapabilities`; older clients list none). The only requests served before it
  are `fleetIdentify`, `fleetPair` and `fleetPairDevice`, rate limited per connection
  (`FleetService.unauthenticatedRequestLimit`).
- `helloOk` carries the offered capabilities and, from newer hosts, `hostBuild` (`CFBundleVersion`)
  and `hostID`. A client that expects a `hostID` asks `fleetIdentify` first, so it never sends a
  token to an address that answers as another Mac (`wrong_host`).
- The token is a paired **device's** or a **peer Mac's**. Each client makes its own and the host keeps
  only a hash. There is no password, pasted token or shared token, and the old `remote-token` file is
  ignored. Any other token, revoked devices' included, gets `shared_token_retired`; the client shows
  "Pair again" (iPhone: with an Add a Mac button) and doesn't retry. Older hosts said `unauthorized`.
- A version mismatch is refused `protocol_version`. Neither refusal is retried automatically.
- An authenticated request the host can't decode (a newer client's) is answered `unsupported` and the
  connection stays. A frame with no `id`, or an undecodable one before `hello`, closes it.
- `MessageSpec.table` holds, per request kind, the checks that need only the connection: served before
  `hello`, any authenticated client, local only, or never a fleet member, plus the capability it
  requires. A kind with no row is never routed. Other checks stay in the route. Most member-only fleet
  requests are plain `authenticated` in the table and are refused `forbidden` in `FleetService.serve`,
  so a new one needs its check there. Some payloads are local only too (`changesWriteBegan`,
  `changesWriteEnded`, `setRunPullRequest`).
- Client request timeout is 10 s by default, longer for slow operations (`RemoteHostClient`). On TCP
  a timeout closes the connection. On the local socket only that request fails; the handshake gets
  60 s. A mutation is never cancellable: its outcome is known only from its reply or a timeout.
  A request that waits on slow work on the host (`slowRequest`) keeps the connection when it times
  out; while it waits, the client asks for the host's state, and that unanswered closes TCP.
- Reconnect backoff is 1, 2, 4 s up to 30 s (`RemoteReconnectBackoff`).

## Capabilities and compatibility

- A capability gates each newer feature (`Capability.swift`). A client checks the host offers it
  before sending, and hides or disables the feature (or falls back) against an older host. The host
  enforces only what a `MessageSpec` row or its route names, so the client check is required.
- What a client lists in `hello` matters too: hosts push new message kinds only to clients that can
  decode them.
- New wire fields are optional or decode with defaults. Older peers must be able to ignore them.
- `capabilitiesChanged` re-offers capabilities when an experiment switches on or off.
- [Rules](rules.md#contracts) lists what a new message or capability must touch.

## Server and client behaviour

- **Terminal sizing** is smallest-viewer-wins: each attached remote viewer reports its grid and the
  PTY takes the minimum; with no remote viewers the local viewport rules. Unattached clients'
  reports are ignored. Detaching never kills the host session.
- **Attach is atomic** on the server queue: viewport, snapshot, attachment and replay watermark
  happen in one turn.
- Remote terminal, agent-creation and host-settings requests go through `onRemotePaneRequest`,
  `onRemoteCreateAgent` and `onRemoteHostSettings`, with the same authorization as local ones. A
  server without the handlers rejects them.
- **Saved hosts:** `RemoteHostStore` keeps configs, **including tokens**, in UserDefaults
  (`shepherd.remote.hosts`). Remote hosts are not part of `ShepherdState`. Each config's `bindingID`
  changes with its address, port or token, not its name or a reconnect; older configs use their host
  ID. It names a configured destination, not an authenticated machine.
- `RemoteHostFailure` (ShepherdRemote) is the one place that turns a failed connect into copy and a
  retry rule. A failed handshake is reported only by what `connect` throws, never `onDisconnected`.

## Background host and its app

Only local clients are offered `local.v1`, `changes.writes.v1`, `terminal.flow.v1` (if the client
lists it) and `host.drain.v1` (if the host can drain). Requests marked `localOnly` in `MessageSpec`
are refused to TCP clients, including `spaceAction`, `projectRequest` and `startThread` (the host adds
a new worktree's thread before it makes the checkout).

- **Drain:** an app with a higher build sends `drain` after `helloOk`, before fetching state, and the
  host drains on its own when its bundle's `CFBundleVersion` changes or the bundle is gone. The host
  becomes the new build in place (`HostHandoff`): every connection closes and dials back in, and
  sessions keep their ids. For a build that can't take over, agents hold at a clean boundary and the
  host exits once none is working, blocked or starting, or after two hours (`HostDrain`). Nothing holds
  while an agent that can't be held is busy (a question, an unattended agent).
- **Flow control:** while its terminal parser is behind, the app sends `terminalFlow(sessionID,
  paused)` and keeps reading the socket, so replies aren't stuck behind output. The host stops reading
  those PTYs until unpause, detach or disconnect. A terminal also stops being read while the app has
  4 MiB unwritten; the app's queue may reach 64 MiB.
- **Changes writes:** the app sends `changesWriteBegan` (a Files save or Revert names the paths; a
  branch action or commit names none), waits for `ok`, writes, then sends `changesWriteEnded`, so no
  turn takes the write for the agent's. The host closes what a dropped connection left open, and
  notes a paired device's `fileWrite` itself.
- **Banners:** an app listing `local.threads.v1` shows the host's threads as its own and posts their
  turn, question, notify and automation banners, so the host doesn't while it is connected.
  `focusThread` names the thread and pane it shows (phone pushes wait until the Mac is idle; `terminal_list` marks it
  focused).
- **Relays:** a headless host has no web view. It hands an agent's unclaimed browser call
  (`browserDrive`), drawing and export jobs (`designRelay`, needs `designRelay.v2`) and window-only
  jobs (`appRelay`, `appRelay.v1`: `review_diff`'s Changes tab, the Remove space confirmation,
  `browserPageURL` and `hostUpdate`; see `AppRelayJob`) to the connected app. With none connected they
  fail (`unavailable`, `render_unavailable`, `export_unavailable`). A `designRelay` job travels as a
  file named by `jobFile` under `design-relay/`, since it outgrows a frame.
- The host pushes state the app needs (settings changes, tool activity, notices, automations, start
  problems, pull request links; see `RemoteReply`), sending start problems and links again on connect.
- A host answers thread, terminal, design, settings, inventory, worktree, commit, subagent, search and
  working-tree review requests itself. Review panes and the inspector are refused.

## Spaces

A paired device, never a fleet member (`forbidden`), may send `spaceLifecycle`
(`spaces.lifecycle.v1`): rename, hide, reorder or remove one of the host's own shown spaces. A
reserved, unknown or other host's space is `no_such_space`. Remove forgets the space and stops its
agents; no folder or file is touched.

Under the same rules, `spaceIcon` (`spaces.icon.v1`) carries a PNG the host saves as the space's
`.shepherd/icon.png`, or none to remove that file. `ShepherdState.chosenSpaceIcons` lists the spaces
whose icon was chosen this way. A link or special file at that path is `unsafe_path`.

`projects.v1`/`v2` is the **space** feature, not logical Projects:

- `projects.v1` hosts inventory native `.pi` configuration, `projects.v2` hosts `.shepherd`. Current
  hosts advertise only v2 and require the client to list v2 before any project request reaches files,
  else `update_required`. Current clients accept either host.
- Only allowlisted space files are writable, never host-global configuration.
- Extensions, each gated separately by the client: `projects.details.v1`, `projects.resources.v1`,
  `projects.inheritance.v1`, `projects.inheritance.resources.v1`, `projects.parent.v1` and
  `projects.mcp.v1`. Resource delete works only while the file holds the text the client read.
- `projects.mcp.v1` sign-in: the host owns the bounded OAuth bridge; the viewer gets only status,
  server names and the authorization URL, and returns the callback URL over the connection, never
  tokens. Runs are scoped to the paired device (or the local connection), directory and file. When a
  device's last connection drops, its waiting runs are cancelled after 60 s unless it reconnects; a
  local disconnect cancels them at once. A fleet peer is refused `forbidden`.
- `projects.trust.v1` is no longer offered. Current hosts answer an older client's `approveProject`
  and report `projectTrusted: true`.

**Logical Projects are retired.** A current host (`retiresLogicalProjectsByDefault`) offers none of
`RemoteProtocol.logicalProjectCapabilities` (`logicalProjects.*`, `logicalProjectRuntime*`,
`experiments.projects.v1` and related), refuses their requests and keeps their records
unchanged. The wire shapes still decode. Clients may use them only with an older host that offers
them. Don't remove or repurpose the shapes. See [ADR 0009](adr/0009-replace-projects-without-migration.md).

**Sidebar icons** need no capability (older clients ignore the keys). `ShepherdState.sidebarIcons` holds a 48px PNG per space ID, drawn by
the owning host (`SidebarIconResolver`) and never saved to `state.json`. A push that changes them carries the images and a
`sidebarIconRevision`; later pushes on that connection carry the revision alone. A state over the reader's frame limit goes without them.

## Usage

- `usage.dashboard.v1` gates `RemoteRequest.usage`. `.dashboard(UsageDashboardQuery)` answers what
  every thread the host holds, and its helpers, spent in the period: 24 hourly or 7, 30 or 90 daily
  buckets in the client's time zone, by harness, model and space. Each harness's own records are
  read off the server queue (pi session files, Kestrel's `.harness-transcript`, Muse Code's runtime
  `sessions/**/session.jsonl`), and each call counts once.
- A call's cost is `reported` when the harness priced it, else `estimated` at the person's price or
  the list price in pi's catalog, else its tokens are `unpricedTokens`, never $0.
- `.setPrice(model:price:)` keeps or clears a price in the host's `usage-prices.json`. The client
  sends it to one Mac (the one the page is narrowed to, else the first that answers, the next if it
  fails); fleet sync takes it to the others (`usagePrice:`).
- The client asks every Mac at once and adds the answers. A Mac that is offline, lacks the
  capability or fails becomes a coverage line. Older hosts are refused before transmission.

## Orchestrators

- An Orchestrator is a thread whose `Agent.orchestrator` holds its work, sent with the rest of the state.
  Reading and writing to it is `nativeThread`, as for any thread.
- `orchestrators.v2` is offered only while the host has them on; clients refuse with `update_required`
  otherwise. `RemoteRequest.orchestrators` starts one (answered `agentCreated`), or stops or resumes all
  its work (`ok`). `experiments.orchestrators.v1` offers the switch even when off
  (`orchestratorsEnabled`, default false). Off stops new ones being made; those there keep working.
- Agent tools use `ExtensionMessage.orchestrator` (`OrchestratorCall`), served only on the calling
  thread's own connection and only for work that thread dispatched.
- `orchestrators.v1` was a separate team with its own conversation. Neither side of it is spoken now.

## Native threads

`NativeThreadRequest` and `NativeThreadSnapshot` (`NativeThread.swift`) are the shapes.

| Capability | Rule |
| --- | --- |
| `native.startup-dialogs.v1` | Both peers list it. Startup questions don't replace history or release sends; older clients get update-required, not a partial snapshot they would read as empty history. |
| `native.thread.stalled.v1` | A host answers `native_stalled` for a start that is stuck (no CPU over 2 s past a 3 s grace, or no harness within 5 s). Still a start: poll on, hold sends. Clients time it themselves on older hosts. |
| `native.preview.v1` | A snapshot of a thread with no running harness is read from its saved conversation without starting it: `preview == true`, no `supportedActions`, a `generation` no request can name. A client that doesn't list it starts the harness. A stopped harness's preview carries `startProblem`, and the client wakes nothing. |
| `native.transcript.v1` | Pages saved user and assistant text, pre-compaction too, never starting a harness. Follow `olderCursor` with the first page's `piSessionID`; discard the copy if session or generation changes. |
| `native.revisions.v1` | `nativeThreadSubscribe` replaces the watch set (64 visible ordinary threads; empty unsubscribes). `nativeThreadChanged` is an invalidation, at most one per thread per 250 ms (33 ms to this Mac's app over `host.sock`), never a snapshot or permission to send. Reconnect starts unsubscribed; keep fallback polling. |
| `native.fleetDigest.v1` | Home metadata without messages. 4 concurrent and 64 requests/s per connection (`busy`), replies capped at 32 KiB (`too_large`, never truncated: use a snapshot). Previews always return a digest. |
| `native.queue.v1`, `native.queueSubagent.v1` | The host holds messages sent while a turn runs. A client listing nothing gets one queued message per turn. Subagent start waits up to 65 s for the host. |
| `native.interrupt.v1` | Steer now stops the turn and sends at once. Return queues (`followUp`); clients offer no steer choice. `.steer` stays on the wire for older clients and as the fallback on older hosts. |
| `native.images.v1` | Snapshots name saved images; `.image` returns one in 256 KiB pieces. |
| `native.replyImages.v1` | An assistant text block's `replyImages` names each local image its Markdown shows (`source` as written, `imageID`, type, pixels, bytes; 200 per history read, newest first), and `.image` serves that id. A client never sends a path: the host reads it from its own copy of the reply and resolves it against the thread's folder. Only a regular file on a local volume, a PNG, JPEG, GIF or WebP; a still one past `NativeImage`'s limits (up to 24 MB and 48 megapixels) is offered as a smaller copy, whose type, size and hash are the ones named; no symlink is followed but the folder's own and `/tmp`, `/var`, `/etc`. The id carries the SHA-256 of what is served: after a change it answers `unknown_image` and the next snapshot names the new file. Web images are never named or fetched. No entry, or an older host: a chip. |
| `native.context.v1`, `native.retry.v1`, `native.checkpointRecovery.v1`, `native.serviceTier.v1` | Context meter and Compact; Retry in place (safe recovery needs the checkpoint capability too); Speed control. Hidden on older hosts. |
| `native.goal.v1` | Pause, Resume and Confirm need the shown goal ID, revision and state plus the session generation. Set and Edit carry only condition text. `ready` goals go only to clients listing `native.goal.ready.v1`. Times are epoch ms. Confirm is user attestation, not verification. Stop and Steer now pause the goal first. |

A question that takes several answers needs no capability. Its dialog (and `FleetDigest`'s question)
carries `multiple`, and only such a dialog is answered `choices`, which the host checks against the
options and bounds, so an older host is never sent it. An older client ignores `multiple` and answers
with one, which the harness may refuse and ask again if it needs more. One-tap answers open the thread.

`experiments.goals.v1` switches Goals (`goalsEnabled`, default off). Off pauses and hides goal work
without restarting agents or clearing saved goals; On leaves them Paused.

## Threads and agent actions

- `createAgent`: `initialImages` needs `agent.create.images.v1` (older hosts drop them silently, so
  refuse). An empty `spaceID` needs `agent.create.noSpace.v1`. A client-chosen `agentID`
  (`agent.create.id.v1`) is pushed before checkout and harness are ready; a taken ID is `invalid`.
  `thinking.levels.v1` hosts take every level; older clients get levels clamped to
  `ThinkingLevel.legacy`.
- Uploads are chunked at 256 KiB, 32 MiB per file.
- `agent.move.v1` moves an idle ordinary thread between spaces on one host, not between hosts.
- `agent.seen.v1`: the host names completions (`Agent.completedAt`) and keeps the newest one a person
  opened (`seenCompletedAt`, never lowered), so Done clears everywhere. Clients of older hosts keep
  their own Done.
- `agent.sideChat.v1` (`/btw`): the host forks a read-only side chat, unlisted and deleted with its
  thread, replacing any previous one. Every close sends `deleteKeepingWorktree` on it.
- `push.mute.v1`: the host keeps the mute (`Agent.pushMuted`).
- `agent.children.v1`: a client that lists it is pushed each thread's subagent rows as they change
  (`agentChildrenChanged`, empty clears), and every thread's as it connects. It asks older hosts.
- `agent.restart.v1`: Retry for a stopped harness, never for a missing folder.
- Commit from review (`review.commit.v1`) is an operation polled with `worktreeStatus`.

**Terminals.** Terminals are tabs, never splits. A current host ignores `openPane`'s `axis` and
`relativeTo` and opens a tab; `resizePaneSplit` is `unsupported`; closing the thread's own pane is
`not_closable`. Current clients never offer Split, and draw an older host's split tabs as one tab per
terminal. `pane.control.v1`, `terminal.activity.v1` and `terminal.control.v1` (rename, kill; never on
the agent's thread) gate the rest. `startTerminal(paneID:)` (`terminal.start.v1`) starts only the
selected auxiliary terminal; demand it on activation even with a saved session ID. Primary, review,
deleted and foreign panes are refused, and hidden views and activity polls never start processes.

**Files** (`files.v1`, offered only to a client that lists it):

- Paths are relative to the thread's folder: no leading `/` or `~`, no `.` or `..`, no escape through
  symlinks.
- A listing scans 10,000 entries and returns 2,000 (`truncated`). Reads, saves (both the new and the
  `expected` text) and creates are UTF-8, at most 256 KiB.
- `files.write.v1` saves only over the `expected` text (otherwise `.changed`) and never creates.
  `files.create.v1` never overwrites a name and adds `modified` to listings. The iPhone Files provider
  needs both, and keeps a conflicting save as "name (iPhone).ext".

**Changes** (`changes.v1`): older hosts review the working tree only. `changes.revert.v1` reverts one
uncommitted file to HEAD and is refused if the file changed since the listed revision.
`changes.cwd.v1` reviews only the thread's own folder or the one its `review_diff` asked for.
`checkout.read.v1`, `pullrequest.link.v1` and `branch.status.v1` make the host re-read branch, pull
request and base state, and run Update from base or Abort.

## Host settings and catalogs

Each is served by the host through the same stores its own Settings use. Older hosts hide the page or
show it read-only. A file the host can't read is never treated as empty: replies carry a problem
(`historyProblem`, `pinsProblem`, `settingsProblem`, `problem`, `threadNotesWarning`, `originsProblem`,
`turnHistoryProblem`, `recentsProblem`) and writes are refused until it is repaired.

- **`hostSettings.v1`**: one change per request (`HostSettingChange`); the host refuses one whose
  capability it doesn't offer that connection. Later fields have their own capabilities
  (`hostSettings.v2`, the other `hostSettings.*` strings and `experiments.*.v1`); a missing field
  means the Mac's default, and experiments are off. `experiments.designTool.v1` and
  `experiments.threadGroups.v1` are offered while off. Thread groups stay on the thread even when off;
  agents' `agent_group` is refused then.
- **`hostInventory.v1`** (read-only) and **`hostConfig.v1`** (changes): a reply never carries a
  secret. Secrets go to the host's Keychain and files get references; other env and header values are
  masked `••••••••`, and saving the mask keeps the host's value. Subagent profile writes are fenced by
  the fingerprint read. Sign-ins run on the host and open nothing there: at most four at once, each
  gone after 330 s. A pasted loopback callback is relayed only when `redirect_uri` and `state` match.
- **`hostExtensions.v1`**: add from Git takes `https` or ssh only, never `file://`, a path, `http://`
  or `git://`. Files and folders are added on the Mac only.
- **`harnesses.v1`**, **`harnessAccounts.v1`**: use the host's model offer, not the client's installs.
  Pi models are bare, others qualified (`kestrel:…`, `codex:openai/…`). A bare `setModel` stays on the current harness.
  Mid-turn, acceptance means a handoff is scheduled, not done. `providers` requests are Pi only.
  Codex signs in two ways: `signIn` answers a code to enter on OpenAI's page, from any client;
  `signInInBrowser` answers a page that returns to the host's own loopback, so only the app on that
  Mac sends it. Host and client open only an `https` page on `openai.com`, `chatgpt.com` or a
  subdomain of either.
  `antigravity` is the harness id of the host's installed `agy` (`antigravity:google/…` models). Its switch row
  carries the optional `installed`, as Claude Code's and Codex's do: false for a missing, old or unsigned one,
  absent when the host doesn't say. `harnessAccounts("antigravity")` answers one row (`google`) with the version
  in `detail`, or why no thread can run in `problem`, with the account's limits in the optional `usage` and
  `usageObservedAt` once the host has them; newer ones follow as a `harnessAccounts` change. The only account action it takes is `check` (look again),
  sent only to hosts that list the harness. A thread's context may carry `supportsManualCompaction: false`;
  hide Compact then. Moving an Antigravity thread to another Mac is refused.
  A `models` reply's optional `failedHarnesses` names the harnesses whose list the host couldn't read, for now
  `codex` and `antigravity`: say so and offer to try again, not to sign in. `listModels` with `retryFailed: true`
  asks those again at once; an older host ignores it and names none.
- **`instructions.v1`**, **`suggestions.v1`**, **`dictation.vocabulary.v1`**: the host is the one
  owner; clients keep a copy of dictation vocabulary for offline use.
- **`skills.v1`**, **`hooks.v1`**: hook Save and Delete name the slot and the hash read
  (`hook_changed`); Save writes only catalog JSON files (`not_a_hooks_file`); Test runs only in home
  or a space (`no_such_space`), with output cut at 64 KiB.
- **`apps.v1`**: run and stop a space's apps (`no_such_space`, `no_such_app`, `start_failed`).
  `apps.v2` is how this Mac's app drives its host, the one owner of app processes.
- **`issuesAndPRs.v1`** (`issuesAndPRs.browse.v1` adds browsing, issues and reviews): the host's own
  `gh`. Reads are cached 60 s, nothing polls, commands are bounded to 15 s. All GitHub text is
  untrusted (`ForgeBriefs` fences it for agents).
- **`automations.v1`**, **`automationTriggers.v1`**, **`loops.v1`**: a nil draft field keeps the host's
  value, so an older client's edit never clears a trigger or loop. A damaged `automation-runs.json`
  answers `run_history_damaged` and starts no run. Cycle controls are fenced by `revision`
  (`stale_revision`). `journal` pages by `before` with `beforeID`.
- **`push.notifications.v1`**: only paired devices and the local app, never peer Macs. 16
  registrations per host, two per device. The reply at capacity is the same for another device's ID
  as for an unused one, and a foreign register writes nothing. Revocation removes registrations and
  pending deliveries. Only the opaque ID and send credential reach the host; the APNs token stays with
  phone and relay. Alert text is redacted and truncated before it leaves (title 100, preview 240
  scalars), and thinking and tool logs are never sources. A question's
  `eventID` is made from the question (`NotificationAnswer.eventID`), so an answer from the phone
  reaches that one or none; for an older host's random id the phone answers only when the alert's words
  single out one waiting question. A damaged registration file answers
  `push_registration` and suspends delivery. An alert skipped only because the Mac isn't idle yet is
  held in memory, one a thread, and sent once it is, unless it stopped being news.
- **`host.update.v1`** (only an installed, supported app has it; a headless host relays to the app):
  install needs explicit confirmation of the current offer (expires in 5 min); no channel switch or
  force install. Installs use Sparkle's signed feed. Clients poll, and never retry an install after a
  disconnect. Ordinary running turns and queues are checkpointed and continue after the restart, so
  they don't block it. Open terminals, agents waiting for input, agent startup, message delivery,
  helper work, pending transfers, busy automation, design, goal or Project agents and active
  Orchestrator work do, and the status says why. Checks time out at 60 s, installs at 10 min; a
  timeout after installer handoff is an unknown outcome, never success.

A `models` reply may carry `names`, what each harness calls its models. Where a harness gives no name or repeats the ID, the
host spells the ID as a name ("muse-wonder-1.0" is "Muse Wonder 1.0"). A model left out, and any from an older host, shows its ID.

## Designs

`designs.v1` is offered only while the host's Design tool is on, with further `design.*` capabilities
for delete, agent, lifecycle, systems, references, boards, import, thread notes and Git
(`Capability.swift`). Boards render on the client. Files up to 256 KiB are inline, larger ones move in
resumable pieces. Only this Mac's own app may import from a path on the shared disk, read
`mentionCatalog` and get `designNotesChanged`, `designGitChanged` and import progress.

## Browser

- **Tunnel** (`browser.tunnel.v1`, negotiated): **loopback only.** The host connects to `127.0.0.1`,
  then `::1`, on the named port, for a thread the client can see. It is not a proxy. Data frames are
  at most 48 KiB, each direction credit-paced (256 KiB window); 64 tunnels per client, 256 per host;
  idle tunnels close after 5 minutes without bytes or keepalive (`BrowserTunnelLimits`).
- **Drive** (`browser.drive.v1`): a viewer claims a thread's browser and the host routes the agent's
  requests to it. One owner per thread, last claim wins, 32 per viewer, never a design agent's.
  Answers from anyone but the owner are ignored. A request ends `viewer_gone` or `timeout` (120 s,
  and the owner loses the browser). A claim ends 30 s after the tab goes out of sight. The viewer
  applies `BrowserViewerPolicy`: only the host's loopback ports and public addresses
  ([SECURITY.md](../SECURITY.md)).
- **Tabs** (`browser.tabs.v1`) and **show** (`browser.show.v1`): a host answers `unavailable` rather
  than push what the owner can't decode. At most 8 live tabs per thread, not restored after restart.
  Remote tab lists mask titles and URLs outside the policy.

## Fleet: Macs and devices

Fleet is how Macs connect; it has no off switch. A current host offers `fleet.*` whenever it runs.

### Access

`FleetAccess` is `local`, `member` (a peer Mac's token), `device` (phone, iPad or a Mac's app) or
`unauthenticated`. Only `local` and `member` take part in the fleet store. A device is offered nothing
in `RemoteProtocol.fleetMemberCapabilities` (add new member-only ones there) and member requests are
refused `forbidden`. Devices get `fleet.view.v1`, `fleet.follow.v1`, `fleet.move.view.v1` and
`fleet.update.view.v1`. `fleetRead`, `fleetAction` and pairing actions are otherwise for this Mac's own
app over `host.sock`.

### Pairing and revocation

- Pairing uses a 6-digit code: 5 minutes, 5 wrong tries, stored as a hash. Identify before sending it.
- Each Mac hands the other a token of its own (`peers.json`); the checking side keeps the hash.
  `fleetIntroduce` spreads a new Mac to all members; `fleetRevoke` leaves a tombstone, so a stale
  pairing never undoes a newer one.
- A device pairs with `fleetPairDevice` (Add a device's own code window) and sends only its token's
  hash; the host shares it with other members (`devices.json`, tombstones included, revocation always
  wins). A revoked device ID can't pair again (`device_revoked`).
- The app connects to another Mac only as a fleet member (`FleetConnections`); older non-fleet saved
  hosts are listed to add by code, not connected. It tries every route the fleet holds for that Mac,
  asking who answers first, and asks a silent connection `fleetIdentify` so a dead one is noticed.
- A Mac's saved name follows what it calls itself (`hello` when it dials, `fleetIdentity` when dialled).
- Older hosts with Fleet switched off answer `fleetEnabled: false` and refuse `fleet_off`.
- **Pairing link** `<scheme>://fleet/join?...` (`shepherd`, `shepherd-nightly`, `shepherd-dev` per
  edition; iOS registers all and takes only `use=device`). Untrusted input, strictly parsed
  (`FleetPairingLink`); it works only while the code does. `FleetAction.pairAt` refuses an expired code
  (`link_expired`) and never sends the code to a route that answers as another Mac.
- **SSH** discovery runs the user's `ssh` with `BatchMode=yes` (15 s) for `shepherd-cli fleet-where`,
  which only reads. The code is still typed.
- Discovery: `_shepherd._tcp`, falling back to probing hosts that announce `_ssh._tcp`,
  `_companion-link._tcp` or `_device-info._tcp` with `fleetIdentify` on ports 7434 and 7433. The TXT
  record holds a hash of the host ID, the name and the build, never the ID itself. Every browsed type
  must be in `NSBonjourServices` in both `App/Info.plist` and `App/iOS/Info.plist`.

### Links, routes and views

- `fleet.link.v1`: a pair keeps one connection, whichever side dialled. The host sends its requests
  back over a peer's connection (`fleetPeerCall`/`fleetPeerAnswer`); only fleet request kinds are
  accepted that way, and answers only from the Mac called. If both dial, the lower `hostID`'s
  connection wins. Without the capability each Mac uses only what it dialled.
- Routes (`fleetRoutes`, at most 32) replace the last report; addresses the user gave are never
  dropped. Loopback and link-local are never reported.
- `fleet.view.v1`: a device reads `FleetSnapshot.clientView` (never peer addresses, codes, devices or
  sync state) and may set `fleetWeight` and `watching`.
- `fleet.follow.v1`: `FleetSnapshot.members` carries ids, names, ports and routes;
  `fleetViewChanged` is a hint to read again. A phone matches Macs by fleet id, never address, adds and
  removes only Macs learned from that fleet, and never re-adds a forgotten one. A host without the
  capability says nothing, so a client never prunes from it. Verify `hostID` on every route before
  sending the token.

### Sync (`fleet.sync.v1`, members only)

An append-only op log per origin Mac plus content-addressed blobs (`FleetSyncWire.swift`; files mode
0600). `seq` has no gaps; a skipped op is never stored. Every op is validated; limits are in
`FleetSyncProtocol` (64 KiB inline, 32 MiB blob, 256 KiB chunk, 512 KiB batch).

- The later write wins by hybrid clock then Mac id; losers go to history. First-sync `seed` ops lose to
  any person's write.
- A kind this build doesn't know is stored and relayed, never applied. The store holds no machine
  paths.
- The receiver applies nothing directly: the materializer writes through the store that owns each unit
  (under pi's lock for its files), and its own writes never return as ops.
- A skill or extension arrives whole, verified against its digest before pi can see it.
- Sign-ins (`credential:`, `mcpAuth:`) sync to fleet Macs only, unsealed, never to a device. Before a
  harness starts, the host catches up on rotated credentials (at most 3 s).
  `fleet/credentials-excluded.json` keeps providers out.
- Designs (`fleet.designs.v2`) sync; revision counters, checkpoints, agents and Recents stay local. A
  design's `comments.json` is merged by comment and reply id as it is written, and the merge sent back.
- Usage prices (`usagePrice:<model>`, inline) sync a model at a time: the later write wins, and a
  clear is the unit's deletion, so a Mac that slept through it drops the price instead of resending it.
  A prices file that doesn't read is waited out, never read as no prices.
- `fleet.sync.compact.v1` folds ops every known peer acked into a snapshot. Ops older than 30 days
  fold past a silent peer that has the capability; it resyncs from the snapshot. A peer without it
  blocks folding past its last ack and is never sent a snapshot. With no known peer nothing folds, so
  a Mac that pairs later can still take the whole log.

### Pressure, check and index

- `fleet.pressure.v1`: samples every 5 s plus readiness reports, members only. A sample is filed under
  the authenticated peer, clamped, and stamped with the receiver's clock; older than 15 s counts for
  nothing. Sampling runs only while linked or watched. Provider rate limits are shared: dispatches wait
  (`waitingRoom`) for them, and a Mac never relays another's limit.
- `fleet.check.v1`: each Mac checks itself, read only. Of its findings, only a provider that can't start
  blocks placement; the rest warn. Never ask or send to a Mac without it.
- `fleet.snapshot.v1` also carries repository manifests (content hashes; `resend: true` on any
  mismatch). The content index lives under `<support>/fleet/index/`, never inside a repository.

### Dispatch (`fleet.dispatch.v1`, members only)

Shapes are in `FleetDispatchWire.swift`, `FleetSnapshotTransferWire.swift`, `FleetMoveWire.swift`.

- [Rules](rules.md#sending-work-to-another-mac-and-starting-threads) has who may send and what a
  restart does. The setting is `fleetThreadsCanSend` (`send_off` while
  off); a thread a person sends from New thread, a move and a loop step don't need it. No
  limit applies to how many. `fleetThreadCap` is still synced only for older Macs, which hold a dispatch
  past it (`heldLimit`) and refuse one three deep (`too_deep`). A receiver refuses new work under 20 GiB free (`disk_low`).
- A Mac can't take a dispatch when it lacks git, lacks Xcode for a repository with an Xcode project at
  its top level, or can't start the model's provider (`host_not_ready`), or when the thread's model
  isn't in the models it reported (`model_missing`). Auto passes it by and naming it is refused. A
  missing MCP command never blocks: the thread starts without that server.
- The sender a create names must be the authenticated Mac. After a sender restart, running dispatches are
  queried. Stop or delete on the parent cancels both ends.
- A named Mac skips scoring, never safety; a refusal is reported, never rerouted.
- A result is at most 32 KiB.
- `fleet_read`'s list shows other threads' rows without a title or branch unless the title was given,
  since an untitled dispatch is named from its task text. Every field there is one line, 120 characters.
  Listing is the only thing a thread may do with another thread's dispatch: every other `fleet_*` tool
  reaches only the asking thread's own (`unknown_dispatch`).
- **Snapshot transfer:** the receiver validates the manifest paths (no absolute, `.`, `..`, empty,
  `.git`, nesting or case-colliding entries) and digest before reading more, checks every blob's hash,
  and starts the thread only after the rebuilt tree's digest matches; any failure removes the worktree
  and ref. Over 1 GiB warns; over 4 GiB nothing is sent (`snapshot_too_large`).
- **Clone on demand:** a receiver with no checkout clones (into a new folder, never an existing one;
  no prompt), falling back to a bundle from the sender, then `repo_missing`. Passwords and https
  users never leave the sender. A commit it can't fetch comes as a bundle (`commit_unreachable` first).
- `fleet.dispatch.close.v1` retires a settled receiver thread; checkout, branches and conversation
  stay. `fleet.dispatch.rename.v1` renames a running one. A message to a preparing dispatch gets
  `starting`.
- **Loop steps** (`fleet.dispatch.loop.v1`): a Mac without it is skipped by Auto and refused when
  named, so nothing reaches an older Shepherd.

### Moving a thread and updating a Mac

- **Move** (`fleet.move.v1`; other harnesses also need `fleet.move.harness.v1`; `fleet.move.view.v1`
  lets clients ask): ordinary threads only, not one with dispatches running elsewhere
  (`has_dispatches`); older Macs are `target_old` or `sender_old`. The sender writes the tombstone
  (`Agent.movedTo`) before `commit`, so **exactly one Mac ever holds the thread live**: a tombstone is
  never started or shown, and a receiver never starts before the handover. `moveID` makes it
  idempotent. Terminals and browser tabs stay behind. Queued messages don't travel, so a move that
  would leave any is refused (one that waits for the turn lets a running queue go first), as is a
  Muse Code, Claude Code, Codex or Antigravity thread. A message still on its way to pi, such as a new thread's first one, isn't queued:
  the move waits until its turn has begun, then stops pi. An in-place host update carries a move that
  only waits and holds off for one that has stopped its turn.
- **Update** (`fleet.update.v1`; `fleet.update.view.v1` for clients): the asked host relays
  `hostUpdate` to the target and follows it. Each Mac installs only from its own signed Sparkle feed;
  nothing is copied between Macs. The job is in memory only and ends after twelve hours; a target that
  can't open its app ends `needsApp`.
