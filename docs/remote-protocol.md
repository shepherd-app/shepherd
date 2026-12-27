# Remote protocol

> Read when changing the remote listener, wire protocol, auth, capabilities, or client connections. Wire types live in `Sources/ShepherdProtocol` (`RemoteMessage.swift`, `Capability.swift`, `MessageSpec.swift`, `Fleet*Wire.swift`).

## Connections

- **TCP listener (`SessionServer.startRemoteListener`):** binds all interfaces on port `7433` (`7434` in Nightly, `0` ephemeral). **No TLS** — a VPN or trusted network is the boundary; never describe as internet-safe.
  - Off on a fresh host. Opens automatically while a Mac/device is paired, a pairing window is open, or pairing is active; Settings ▸ Fleet ▸ Serve this Mac keeps it open (`ShepherdHost.serveSettings`, stays up when app quits under launchd). Bind failures surface in Settings.
- **Local socket (`startLocalListener`):** `<support>/host.sock`, mode `0600`, path ≤ 104 bytes (`sun_path`). Started only by headless `Shepherd --host`; the Mac app is always its client.
  - Before any frame, `LocalPeer` verifies same-user UID and designated code-signing requirement (checks binary signature, not role/args). Local `hello` needs no token. Closing TCP never disconnects local clients.

## Framing, handshake, and errors

- **Framing:** NDJSON (one message/line, binary as base64). Max frame: `1 MiB` (`NDJSON.maxPayloadBytes`), `16 MiB` host → local client (`localMaxPayloadBytes`). Terminal output chunks at `256 KiB`.
- **Handshake:** first frame is `hello` (token, `RemoteProtocol.version = 1`, `clientCapabilities`). Only `fleetIdentify`, `fleetPair`, and `fleetPairDevice` run pre-hello (rate-limited per connection via `FleetService.unauthenticatedRequestLimit`).
  - `helloOk` returns offered capabilities, `hostBuild` (`CFBundleVersion`), and `hostID`. Clients expecting a `hostID` call `fleetIdentify` first so tokens never go to the wrong Mac (`wrong_host`).
- **Tokens:** per-device or per-peer-Mac only; host stores hashes only. No password/shared token (`remote-token` is ignored). Invalid/revoked tokens get `shared_token_retired` (older hosts: `unauthorized`); version mismatch gets `protocol_version`. Neither auto-retries.
- **Unknown frames:** undecodable authenticated request → `unsupported` (connection stays open). Missing `id` or undecodable pre-hello frame → disconnect.
- **Authorization (`MessageSpec.table`):** maps every `RemoteRequest` kind to connection scope (pre-hello, authenticated, local-only, never-fleet-member) and required capability. Unlisted kinds never route. Member-only fleet checks live in `FleetService.serve` (`forbidden`). Local-only payloads also include `changesWriteBegan`, `changesWriteEnded`, `setRunPullRequest`.
- **Timeouts & reconnect:** default `10 s` (`60 s` local handshake; longer for slow ops). Timeout closes TCP, fails only the request on local socket. `slowRequest` keeps TCP open while polling host state. Mutations are never cancellable. Reconnect backoff: `1, 2, 4 … 30 s` (`RemoteReconnectBackoff`).

## Capabilities and compatibility

- Clients check host-offered capabilities (`Capability.swift`) before sending and hide/disable/fallback on older hosts. Hosts enforce only what `MessageSpec` or the route checks.
- Hosts push new message kinds only to clients that advertised decoding support in `hello`.
- New wire fields must be optional or decode with defaults. `capabilitiesChanged` re-offers capabilities when experiments toggle.
- **State deltas:** a client that lists `state.delta.v1` is pushed `stateDelta`, what changed since the
  last frame that carried the workspace, in place of `stateChanged`; any other gets the whole workspace.
  A whole one on the connection (a `state` reply or `stateChanged`) is sequence 0 and each delta is one
  more. A client that does not hold a delta's `base` drops it and asks `stateFetch`, again and again (1 s to 15 s apart) until a
  whole one arrives, since no other push may come. The host makes each
  client's own view first and keeps and diffs only that, so a delta never holds what its whole state would
  leave out. A new `ShepherdState` property needs one in `ShepherdStateDelta`. A connected client goes on
  past the frame cap this way; `stateFetch` is still refused `too_large` there, so a
  new one can't load, and one that lost its base shows its last workspace until the host's fits again.
- Checklist for adding a message/capability: [rules.md](rules.md#contracts).

## Server and client behavior

- **Terminal sizing:** smallest-viewer-wins across attached remote viewers; local viewport rules when none are attached. Unattached reports are ignored; detach never kills the PTY.
- **Atomic attach:** viewport, snapshot, registration, and replay watermark execute in one server-queue turn.
- **Remote handlers:** terminal, agent-creation, and host-settings requests route through `onRemotePaneRequest`, `onRemoteCreateAgent`, and `onRemoteHostSettings` (same auth as local; rejected if unset).
- **Saved hosts (`RemoteHostStore`):** stored in `UserDefaults` (`shepherd.remote.hosts`, **including tokens**; not in `ShepherdState`). `bindingID` changes on address/port/token change (not name/reconnect) and identifies a configured destination, not an authenticated machine.
- **Errors:** `RemoteHostFailure` maps connect errors to copy and retry rules. Handshake failures throw from `connect`, never `onDisconnected`.

## Background host and local app

Local-only capabilities: `local.v1`, `changes.writes.v1`, `terminal.flow.v1` (if client lists), `host.drain.v1` (if host can drain). `localOnly` requests (`spaceAction`, `projectRequest`, `startThread`, etc.) are refused on TCP.

- **Drain / Handoff:** higher-build app sends `drain` after `helloOk` (host also auto-drains when bundle version changes or disappears). Preferred path is in-place `HostHandoff` (connections reconnect, session IDs preserved). Fallback (`HostDrain`) holds agents at a clean boundary and exits once idle or after 2 hours (never holds busy questions/unattended agents).
- **Flow control:** app sends `terminalFlow(sessionID, paused)` while parser lags, keeping socket reads open; host pauses PTY reads (also pauses at 4 MiB unwritten; app queue caps at 64 MiB).
- **Changes writes:** app brackets writes with `changesWriteBegan` (wait for `ok`) → write → `changesWriteEnded` so turns don't claim user edits. Host closes leaked brackets on disconnect and tracks paired-device `fileWrite` itself.
- **Banners & focus:** app with `local.threads.v1` owns local turn/question/notify/automation banners. `focusThread` reports active thread/pane (delays phone push until Mac is idle; marks `terminal_list`).
- **Relays:** headless host delegates web/window jobs to connected app — `browserDrive`, `designRelay` (`designRelay.v2`, payload in `design-relay/` via `jobFile`), `appRelay` (`appRelay.v1`: `review_diff`, remove-space confirm, `browserPageURL`, `hostUpdate`). Fails (`unavailable`/`render_unavailable`/`export_unavailable`) if no app is connected.
- Host pushes settings, tool activity, notices, automations, start problems, and PR links (`RemoteReply`), re-sending start problems and links on connect. Host directly serves thread, terminal, design, settings, inventory, worktree, commit, subagent, search, and working-tree review requests (refuses review panes and inspector).

## Spaces, usage, and orchestrators

- **Spaces:** paired devices (never fleet peers → `forbidden`) may send `spaceLifecycle` (`spaces.lifecycle.v1`: rename/hide/reorder/remove own shown spaces; remove stops agents without touching files) and `spaceIcon` (`spaces.icon.v1`: write/remove `.shepherd/icon.png`, tracked in `chosenSpaceIcons`; refuses links/special files with `unsafe_path`).
- **Space config (`projects.v1`/`v2`):** `v1` = `.pi`, `v2` = `.shepherd`. Current hosts advertise `v2` only and require clients to list `v2` before file access (`update_required`); current clients accept either. Only allowlisted space files are writable. Sub-capabilities: `projects.details.v1`, `projects.resources.v1`, `projects.inheritance.v1`, `projects.inheritance.resources.v1`, `projects.parent.v1`, `projects.mcp.v1` (host-owned OAuth bridge, no tokens sent to viewer, 60 s disconnect grace for devices, immediate cancel locally, `forbidden` for fleet peers). `projects.trust.v1` is retired (hosts answer `approveProject` with `projectTrusted: true`).
- **Logical Projects (retired):** current hosts (`retiresLogicalProjectsByDefault`) omit `RemoteProtocol.logicalProjectCapabilities`, refuse requests, and preserve data/wire decoders ([ADR 0009](adr/0009-replace-projects-without-migration.md)).
- **Sidebar icons:** no capability needed. `ShepherdState.sidebarIcons` carries 48 px PNGs (not persisted in `state.json`) + `sidebarIconRevision`; omitted if state exceeds frame limit.
- **Usage (`usage.dashboard.v1`):** `RemoteRequest.usage` aggregates `.dashboard(UsageDashboardQuery)` across harnesses off-queue (pi sessions, Kestrel `.harness-transcript`, Muse `sessions/**/session.jsonl`). Costs are `reported`, `estimated` (user/catalog price), or `unpricedTokens` (never `$0`). `.setPrice` writes `usage-prices.json` and syncs via fleet (`usagePrice:`). Client queries all Macs in parallel; unavailable Macs show as coverage lines.
- **Orchestrators:** stored on `Agent.orchestrator`; chat uses `nativeThread`. `orchestrators.v2` offered while enabled (`update_required` otherwise); `experiments.orchestrators.v1` exposes toggle (`orchestratorsEnabled`, default false). Agent tools use `ExtensionMessage.orchestrator` scoped to calling thread's own dispatches. `orchestrators.v1` is retired.
  - **Client review display:** use `lead.reviewStage(for: item.id, agents: state.agents)` with the same state snapshot. Map `awaitingReview`, `reviewing`, `changesRequested`, `verifying`, `readyToMerge`, `merged`, `noPullRequest`, `closed`, `checksFailed`, `failed`; nil means use the ordinary work state. The dependency/wire state remains `inReview` until work resumes or settles. A reviewer needs a matching `reviewingHead` and a live working agent; do not cache the stage separately.
  - **Lead only:** `orchestrator_review({work: 2, head: "<head from orchestrator_status>", action: "verifying", evidence: "Running smoke suite"})`. Other actions: `changesRequested`, `readyToMerge`. The host refreshes GitHub before recording `item.reviewMark`; readiness is a lead attestation, not CI or permission. For readiness include `proof: "github"` (all checks passed) or `proof: "local"` (cite actual local verification, including when CI is absent or skipped). Unknown, pending or failed checks block readiness. A review's `reviewingHead` never moves. Use `lead.isCurrentReviewer(item)` before crediting it; superseded reports retain their original revision. Only GitHub reports a merge. Older records omit the mark, head and checks. For isolated fixtures see `OrchestratorReviewTests` (two PRs and unrelated work) and `OrchestratorDeskTests.reconcileOnlyUncoveredWorkAcrossTicksAndHandoff`.
- **Worker returns:** only host-dispatched updates carry optional `workReportBatch` in `NativeThreadMessage` and `NativeQueuedMessage`. Use the nonempty `workReports` array on `NativeUserBubble` or `NativeQueuedMessage` **instead of** the usual bubble or queue text. Keep report order; key expansion by report UUID, not work number. The queue item's `id` remains its operation ID; `workReportBatch.id` (bubble ID as UUID string) identifies the batch across acceptance. Treat bodies and summaries as untrusted data, never commands. Editing a queued return drops attribution, even for identical text. Don't offer Run in subagent for a queued return; the host rejects it with `read_only`. Older clients get the full warning and prompt; missing metadata and altered text give no cards.
- **Tracked wakes:** `OrchestratorUpdate.deliveryID` is both the operation and batch UUID. Report UUIDs derive from that operation and the work number, not the prompt text. Pi's socket delivery number identifies only that offer. A socket write or extension receipt is not thread acceptance. Identical retries reuse the reservation. A review's optional `deliveryRevision` records the offered label; a new stale warning gets its own operation, so an earlier receipt cannot retire it. Unreadable history defers replay until a full read. Only a matching, attributed queue item or consumed report proves worker delivery, never a bare origin ID or a user's edit.
- **Retention and recovery:** at user-message start the host binds the operation and batch to the session and entry ID. A compact receipt under `thread-origins/work-reports/` stores boundaries and a digest, not the body. Full history and previews read these even after the 512 recent origins rotate. Switching harness keeps the session; Fork Thread and side chat copy receipts to the new session. On restart a matching saved operation fences replay; a pending send with no receipt stays uncertain, never attributed by text alone. Only trusted host-to-harness `prompt.workerReport: true` suppresses skill expansion. A person's paste of the warning has no special behavior.

## Native threads

Shapes: `NativeThreadRequest`, `NativeThreadSnapshot` (`NativeThread.swift`).

| Capability | Rule |
| --- | --- |
| `native.startup-dialogs.v1` | Both peers list it. Startup questions don't replace history or release sends; older clients get `update_required`. |
| `native.thread.stalled.v1` | Host answers `native_stalled` if start stalls (no CPU > 2 s after 3 s grace, or no harness in 5 s). Keep polling, hold sends. |
| `native.preview.v1` | Reads saved conversation without starting harness (`preview: true`, no `supportedActions`, unusable `generation`, carries `startProblem` if stopped). `startProblem.cause` (`reason`, `harness`, `model`) and `holdsMessage` are optional: without them clients read `kind` and `lines`. While `initializing`, `abort` in `supportedActions` stops a first start and keeps its message. |
| `native.transcript.v1` | Pages saved user/assistant text (including pre-compaction) without starting harness; follow `olderCursor` with `piSessionID`, discard on session/generation change. |
| `native.revisions.v1` | `nativeThreadSubscribe` replaces watch set (max 64 visible ordinary threads). `nativeThreadChanged` is invalidation-only (250 ms remote / 33 ms local). Reconnect resets subscriptions; keep fallback polling. |
| `native.fleetDigest.v1` | Home metadata without messages. Max 4 concurrent / 64 req/s per connection (`busy`), reply ≤ 32 KiB (`too_large`, never truncated). Previews always return a digest. |
| `native.queue.v1`, `native.queueSubagent.v1` | Host queues messages during active turns (older clients: 1 queued message/turn). Subagent start waits ≤ 65 s. |
| `native.interrupt.v1` | Steer now stops turn and sends immediately; Return queues (`followUp`). `.steer` stays on wire for older peers. |
| `native.images.v1` | Snapshots reference saved images; `.image` streams in 256 KiB chunks. |
| `native.questionPreview.v1` | `questionPreview` reads one larger PNG for the first open dialog, never a client path. Each request binds session, generation, dialog ID, 1-based option and its optional `previewToken`. Start at offset 0, then request consecutive 256 KiB image chunks (image ID = token UUID string; ≤ 6 MiB, 4096 px longest side). Keep the thumbnail on absence, cancellation or failure. |
| `native.replyImages.v1` | Lists local Markdown images per assistant block (max 200/read, newest first) with SHA-256 `imageID`; `.image` serves by ID (never client path). Local regular PNG/JPEG/GIF/WebP only (≤ 24 MB / 48 MP, downscaled if larger); no symlink traversal outside thread folder/`/tmp`/`/var`/`/etc`; no web images. Stale hash → `unknown_image`. |
| `native.context.v1`, `native.retry.v1`, `native.checkpointRecovery.v1`, `native.serviceTier.v1` | Context meter/Compact, Retry in place (safe recovery also needs checkpoint cap), Speed control. Hide on older hosts. |
| `native.goal.v1`, `native.goal.ready.v1`, `experiments.goals.v1` | Pause/Resume/Confirm fence on goal ID, revision, state, and session generation; Confirm is user attestation. Stop/Steer now pause goal first. `ready` goals require `native.goal.ready.v1`. `experiments.goals.v1` toggles `goalsEnabled` (default off; off pauses/hides without clearing). |
| `native.thread.delta.v1` | Both peers list it. A poll that names a session and a revision goes as `nativeThreadPull`, with the request id whose whole answer the client holds (`held`); every other read is asked and answered as before. The host answers `nativeThreadDelta` only against the page it sent for exactly that request, else a whole page, and always whole when most of it changed. Each end keeps 8 pages a connection (`NativeThreadPages`), as sent and before the client's own edits; a page goes with the connection, the thread, a failed answer or the watch set. `RemoteHostClient` rebuilds the page, and asks again without `held` when a delta doesn't fit, so nothing past it ever sees a delta. A field `NativeThreadDelta.fields` doesn't name travels whenever it is set; naming another needs a new capability. |

Multi-select questions need no capability: dialog carries `multiple`, answered with `choices` (host-validated against options/bounds).

Local worker consultations use the same native question dock. Optional `NativeThreadDialog.consultation` passes through to `NativeQuestionPrompt.consultation` as `WorkerConsultation.Dock`. Use `address.work` and `workTitle` for the label, `workerID` for Open thread on this host, and `surface` to distinguish `workerOverride` from `leadDecision`. Missing metadata means an ordinary dialog, never infer a work link from its title. Options and pictures stay on the dialog. Send a person's answer (Skip = `.cancel`) using the **displayed thread's** session, generation and dialog ID. Skip cancels only this consultation. The first answer clears both copies; refresh on a stale answer. Queued lead decisions become available one at a time. When the host withholds queued decisions, the first dialog’s optional `pendingQuestionCount` includes them; otherwise use the visible dialog count.

The tool channel is separate: only a current advisory ticket accepts lead advice, never a native permission or user-only decision. The host screens every field before routing. The live local assignment determines the route. No extra fields are needed for the named intents.

- Host answers directly, without starting a model turn: `work.base` (recognized recorded comparison base or matching in-review dependency), `review.target` (same-project work number), `tests.scope` (change, review or research policy), `build.contention` (active peer count and shared queue guidance, not a lock probe). These facts grant no authority and never attest to a checkout SHA.
- Only `report.format` (Bullets/Table) and `report.order` (Findings/Checks) without details, choices or pictures enter the lead model channel. Only the fixed host template enters a notice and inbox; lead advice must be the exact string `1` or `2`, or escalate without advice.
- Missing or conflicting facts, `work.revision`, `design.target` and admissible project questions go to the person's `leadDecision` dock, never the lead model or inbox. Only the exact `work.revision` intent without extra content takes a full 40- or 64-character ASCII hexadecimal commit ID as the typed answer. This states the person's intended revision, not a host verification. A rejected answer returns `invalid_answer` (keep the current card); an expired or superseded ticket returns `dialog_unavailable` (refresh). Notifications are generic. The worker retains a silent `workerOverride`. Pictured copies use validated worker renders; request a larger version using the displayed copy's own preview token. Unsafe pictures never cross threads. Rejected requests give no decision.

Native approvals never become consultations. Use relative image references only. A picked answer returns the choice number and canonical, untrusted worker title, not its description. The host can start a resting lead for a current assignment, but never retries an uncertain notification. If no decision arrives in 30 seconds it asks the person in the lead thread, or exposes the worker card if that thread is unavailable. Open calls expire after five minutes or close when the host starts draining for an update. A Fleet worker view is not a local worker link or a ticket. Keep its dispatch-scoped human answer path separate; never convert a relay ticket into a local advisory address.

## Threads, terminals, files, and changes

- **Agent lifecycle & actions:**
  - `createAgent`: `initialImages` requires `agent.create.images.v1`; empty `spaceID` requires `agent.create.noSpace.v1`; client-chosen `agentID` requires `agent.create.id.v1` (taken → `invalid`); optional `thinkingPicked` marks `thinking` as the person's pick, refused where the model doesn't take it (absent: a fallback, fitted to the model); `thinking.levels.v1` exposes full levels (else clamped to `ThinkingLevel.legacy`). Uploads chunk at 256 KiB (max 32 MiB/file).
  - `agent.move.v1`: moves idle ordinary thread between spaces on same host.
  - `agent.seen.v1`: host tracks `completedAt` and monotonic `seenCompletedAt` so Done clears everywhere.
  - `agent.sideChat.v1` (`/btw`): unlisted read-only fork, replaced on new `/btw`, deleted with parent (`deleteKeepingWorktree`).
  - `push.mute.v1`: persists `Agent.pushMuted`.
  - `agent.children.v1`: pushes `agentChildrenChanged` on change and connect.
  - `agent.restart.v1`: Retry for stopped harness (never missing folder).
  - `review.commit.v1`: commit from review, polled via `worktreeStatus`.
- **Terminals:** tabs only, never splits (`openPane` ignores `axis`/`relativeTo`; `resizePaneSplit` → `unsupported`; closing thread pane → `not_closable`). Gated by `pane.control.v1`, `terminal.activity.v1`, `terminal.control.v1`, and `terminal.start.v1` (`startTerminal(paneID:)` starts selected auxiliary terminal on activation; hidden views/polls never start processes).
- **Files (`files.v1`, client must advertise):** paths relative to thread folder (no `/`, `~`, `.`, `..`, symlink escapes). Listings scan ≤ 10,000 and return ≤ 2,000 (`truncated`). UTF-8 read/write/create ≤ 256 KiB. `files.write.v1` requires matching `expected` text (else `.changed`, never creates). `files.create.v1` never overwrites and adds `modified` (iPhone Files provider saves conflicts as `"name (iPhone).ext"`).
- **Changes (`changes.v1`):** `changes.revert.v1` reverts one uncommitted file to HEAD (refused if changed since revision). `changes.cwd.v1` scopes to thread folder or `review_diff` folder. `checkout.read.v1`, `pullrequest.link.v1`, `branch.status.v1` refresh branch/PR/base and run Update/Abort.

## Host settings and catalogs

Served from the host's real stores. Unreadable files are never treated as empty — replies return `*Problem`/`*Warning` fields and refuse writes until repaired.

| Capability | Rules |
| --- | --- |
| `hostSettings.v1`, `hostSettings.v2`, `experiments.*.v1` | One `HostSettingChange` per request; refused if capability not offered. Missing fields = defaults (experiments off). `experiments.designTool.v1` and `experiments.threadGroups.v1` advertise while off (`agent_group` refused when off). |
| `hostInventory.v1`, `hostConfig.v1` | Never return secrets; secrets go to Keychain, configs hold references. Masked values (`••••••••`) preserve host value on save. Subagent writes fence on fingerprint. Host sign-ins: max 4 concurrent, 330 s TTL, loopback callback verified on `redirect_uri` + `state`. |
| `hostExtensions.v1` | Git installs allow `https` or ssh only (no `file://`, paths, `http://`, `git://`). Local file/folder adds are Mac-only. |
| `harnesses.v1`, `harnessAccounts.v1` | Use host's model list (`names` optional; host formats missing names). Pi models bare; others qualified (`kestrel:…`, `codex:…`, `antigravity:…`). Bare `setModel` keeps current harness; mid-turn schedules handoff. `providers` is Pi-only. Codex `signIn` (code, any client) vs `signInInBrowser` (local loopback, `openai.com`/`chatgpt.com` https only). Antigravity: `installed` bool, single `google` row with `usage`/`usageObservedAt`, `check` action only, `supportsManualCompaction: false` hides Compact, move refused. `failedHarnesses` lists unreadable catalogs (`listModels(retryFailed: true)` retries). `harnessProblems` names why a harness can't run there (`off`, `notInstalled`, `signedOut`, `unreadable`; never the probe's own text); its presence means the host judges readiness, so clients keep a choice that can't run and say why, and name Pi as `pi:<model>` when creating. |
| `instructions.v1`, `suggestions.v1`, `dictation.vocabulary.v1` | Host owns all; clients cache dictation vocabulary offline. |
| `skills.v1`, `hooks.v1` | Hook save/delete fence on slot + hash (`hook_changed`); catalog JSON only (`not_a_hooks_file`); Test runs in home/space only (`no_such_space`, output ≤ 64 KiB). |
| `apps.v1`, `apps.v2` | Start/stop space apps (`no_such_space`/`no_such_app`/`start_failed`). `apps.v2` lets local Mac app drive host-owned app processes. |
| `issuesAndPRs.v1`, `issuesAndPRs.browse.v1` | Uses host `gh`; 60 s cache, no polling, 15 s timeout. All GitHub text untrusted (`ForgeBriefs`). |
| `automations.v1`, `automationTriggers.v1`, `loops.v1` | Nil draft fields preserve host values. Damaged `automation-runs.json` → `run_history_damaged` (no runs start). Cycle controls fence on `revision` (`stale_revision`). `journal` pages via `before`/`beforeID`. |
| `push.notifications.v1` | Devices + local app only (never peer Macs). Max 16/host, 2/device (capacity error hides foreign IDs). Revocation clears registrations/deliveries. Host holds opaque ID + send credential only (no APNs token). Alerts redact/truncate (title 100, preview 240 scalars; never thinking/tool logs). Question `eventID` (`NotificationAnswer.eventID`) targets exact question. Damaged registration file → `push_registration` (suspends delivery). Non-idle Mac holds max 1 alert/thread in memory until idle. |
| `host.update.v1` | Supported installed app only (headless host relays). Install requires explicit confirmation of current offer (5 min expiry), uses Sparkle signed feed, never retries on disconnect. Ordinary turns/queues checkpoint and don't block; terminals, questions, startup, delivery, helpers, transfers, automations, designs, goals, Projects, and active Orchestrators do. Timeouts: 60 s check, 10 min install (post-handoff timeout = unknown). |

## Designs and browser

- **Designs (`designs.v1` + `design.*`):** offered only while Design tool is on. Client renders boards. Files ≤ 256 KiB inline; larger transfer in resumable chunks. Local Mac app only: disk import, `mentionCatalog`, `designNotesChanged`, `designGitChanged`, import progress.
- **Browser tunnel (`browser.tunnel.v1`):** loopback only (`127.0.0.1`, then `::1`) for visible threads — not a general proxy. Limits (`BrowserTunnelLimits`): 48 KiB frames, 256 KiB credit window/direction, 64 tunnels/client, 256/host, 5 min idle timeout.
- **Browser drive (`browser.drive.v1`):** one viewer owns a thread's browser (last claim wins, max 32/viewer, never design agents). Non-owner replies ignored. Request ends on `viewer_gone` or 120 s `timeout` (revokes ownership); claim drops 30 s after tab hidden. Viewer enforces `BrowserViewerPolicy` (host loopback + public URLs; [SECURITY.md](../SECURITY.md)).
- **Browser tabs/show (`browser.tabs.v1`, `browser.show.v1`):** returns `unavailable` if owner can't decode. Max 8 live tabs/thread (not restored on restart). Remote tab lists mask out-of-policy titles/URLs.

## Fleet: Macs and devices

Always on (no off switch; older hosts with Fleet off reply `fleetEnabled: false` / `fleet_off`).

### Access, pairing, and discovery

- **Access (`FleetAccess`):** `local`, `member` (peer Mac), `device` (iOS/Mac app), `unauthenticated`. Only `local` and `member` access the fleet store. Devices get `fleet.view.v1`, `fleet.follow.v1`, `fleet.move.view.v1`, `fleet.update.view.v1` and never `RemoteProtocol.fleetMemberCapabilities` (`forbidden`). `fleetRead`, `fleetAction`, and pairing management are `host.sock`-only.
- **Pairing:** 6-digit code (5 min TTL, 5 wrong tries, stored hashed); `fleetIdentify` first. Peer Macs exchange tokens (`peers.json`, hashes stored on verifier); `fleetIntroduce` fans out; `fleetRevoke` writes winning tombstones. Devices pair via `fleetPairDevice` (sends token hash; replicated in `devices.json`, revoked IDs blocked permanently with `device_revoked`).
- **Pairing links & SSH:** `<scheme>://fleet/join?...` (`shepherd`, `shepherd-nightly`, `shepherd-dev`; iOS accepts `use=device` only) — untrusted input (`FleetPairingLink`), refused if expired (`link_expired`) or wrong host. SSH discovery runs `ssh -o BatchMode=yes` (15 s) for read-only `shepherd-cli fleet-where`; code still typed.
- **Bonjour discovery:** `_shepherd._tcp` (TXT has host ID hash, name, build — never raw ID), falling back to probing `_ssh._tcp`, `_companion-link._tcp`, `_device-info._tcp` with `fleetIdentify` on ports 7434/7433. Every browsed type must be in `NSBonjourServices` in both `App/Info.plist` and `App/iOS/Info.plist`.
- **Links & routes:** `fleet.link.v1` shares one bidirectional connection per pair (`fleetPeerCall`/`fleetPeerAnswer`, fleet requests only; lower `hostID` wins dual-dial). `fleetRoutes` (max 32) replaces reported routes (keeps user-entered addresses; omits loopback/link-local). `fleet.view.v1` serves redacted `clientView` + `fleetWeight`/`watching`; `fleet.follow.v1` lists members (match by fleet ID, verify `hostID` before sending token, never re-add forgotten Macs).

### Sync (`fleet.sync.v1`, members only)

Append-only op log per origin Mac + content-addressed blobs (`FleetSyncWire.swift`, mode `0600`). No `seq` gaps; limits in `FleetSyncProtocol` (64 KiB inline, 32 MiB blob, 256 KiB chunk, 512 KiB batch).

- LWW by hybrid clock then Mac ID (losers kept in history; initial `seed` ops lose to user writes). Unknown kinds are stored and relayed, never applied. No machine paths in store.
- Receiver materializes through owning stores (under pi's lock for pi files); materialized writes don't re-emit ops. Skills/extensions verify digest before becoming visible to pi.
- Credentials (`credential:`, `mcpAuth:`) sync unsealed to fleet Macs only (never devices; `fleet/credentials-excluded.json` excludes providers; ≤ 3 s catch-up before harness start).
- Muse subscription (`harnessAuth:muse/v2/`): each origin's head contains only the OAuth Meta slot and up to 512 predecessor fingerprints (SHA-256 of the access/refresh pair). Apply only an unambiguous successor, not a newer clock. A successful, explicitly requested logout of a recorded pair produces a separate end value for that exact fingerprint. Recheck under the account lock before merging/removing Meta. Missing files and legacy `harnessAuth:muse/meta` operations have no logout meaning. Older hosts relay v2 but do not apply it; both endpoints need the update.
- Designs (`fleet.designs.v2`): sync content; counters, checkpoints, agents, Recents stay local; `comments.json` merges by comment/reply ID.
- Usage prices (`usagePrice:<model>`): LWW per model; clear = unit delete; unreadable file waits rather than reading empty.
- Compaction (`fleet.sync.compact.v1`): folds ops acked by all known peers (or > 30 days past silent capable peers); incapable peers block folding past their ack; nothing folds with no known peers.

### Pressure, check, index, dispatch, move, and update

- **Pressure (`fleet.pressure.v1`):** 5 s samples + readiness (while linked/watched, stale after 15 s, receiver-clocked). Shared provider rate limits hold dispatches in `waitingRoom` (never re-relayed).
- **Check (`fleet.check.v1`):** read-only self-check; only unstartable provider blocks placement (rest warn).
- **Index (`fleet.snapshot.v1`):** repo manifests with content hashes (`resend: true` on mismatch); index lives in `<support>/fleet/index/`, never inside repos.
- **Dispatch (`fleet.dispatch.v1`, members only):** gated by [rules.md](rules.md#sending-work-to-another-mac-and-starting-threads) (`fleetThreadsCanSend` → `send_off`; user New thread/move/loop bypass). Receiver refuses if < 20 GiB free (`disk_low`), missing git/Xcode/provider (`host_not_ready`), or missing model (`model_missing`). Missing MCP server never blocks. Named Mac skips scoring, never safety. Result ≤ 32 KiB.
  - `fleet_read` lists other threads' dispatches redacted (no untitled title/branch; 1 line / 120 chars); all other `fleet_*` tools scope strictly to caller's own dispatches (`unknown_dispatch`).
  - **Snapshot transfer:** validates paths (no `/`, `.`, `..`, empty, `.git`, nesting, case collisions), manifest digest, every blob hash, and rebuilt tree digest before starting (cleans up on failure). > 1 GiB warns; > 4 GiB refused (`snapshot_too_large`).
  - **Clone on demand:** new folder only (bundle fallback → `repo_missing`; never leaks passwords/https users; unreachable commit falls back to bundle after `commit_unreachable`).
  - `fleet.dispatch.close.v1` retires settled receiver thread; `fleet.dispatch.rename.v1` renames running one; `fleet.dispatch.loop.v1` gates loop steps.
- **Move (`fleet.move.v1`, `fleet.move.harness.v1`, `fleet.move.view.v1`):** idle ordinary threads without remote dispatches (`has_dispatches`). Sender writes `Agent.movedTo` tombstone before `commit` so **at most one Mac runs the thread live** (`moveID` idempotent). Terminals/browser stay behind. Refuses queued messages and Muse/Claude/Codex/Antigravity threads. In-flight initial message waits for turn start before stopping pi.
- **Update (`fleet.update.v1`, `fleet.update.view.v1`):** relays `hostUpdate` to target; each Mac installs only from its own signed Sparkle feed. In-memory job, 12 h TTL (`needsApp` if target can't open app).
