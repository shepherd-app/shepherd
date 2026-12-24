# Architecture

Module boundaries, ownership and where each feature lives. The code and its tests are the detail.
UI rules are in [DESIGN.md](DESIGN.md), the short rule sheet in [AGENTS.md](AGENTS.md), and the
rules that are easy to break in [docs/rules.md](docs/rules.md).

## Host and clients

The session server runs in the host: the app's executable run as `Shepherd --host`
(`SessionHost`, `ShepherdHost`). The host holding `<support>/server.lock` owns the workspace, each
thread's harness process, terminal PTYs, persistence, the extension socket and the remote
listeners (authenticated TCP, for other devices).

**The app never runs agents or a `SessionServer`.** It is the host's client over
`<support>/host.sock`, through the same remote-host paths it uses for a paired Mac, plus
`local.v1` and `local.threads.v1` for what only this Mac's app gets: the whole workspace, why a
harness can't start, and relayed work that needs a window (the Browser, design drawing,
`review_diff`, Update this Mac).

- This Mac's host is transport only. No host list, picker or page shows it, no view asks whether
  a connection is this Mac's, and `RemoteHostStore.connections` holds only paired hosts.
- A Project's work on a paired Mac goes through the app's connection
  (`AppRelayJob.projectPlacement`), so it needs the app open. Fleet does not: the host keeps its
  own links to paired Macs (`ShepherdSessions/Fleet/FleetService.swift`).

Who starts the host:

- **Background service** (installed Shepherd and Shepherd Nightly, while Login Items allows it):
  launchd runs it (`BackgroundService`). Quitting the app leaves agents running. When an update
  replaces the bundle, the host becomes the new build in place (`HostHandoff`, `execve`): same pid,
  with its agents' processes, turns, terminals, dev servers, helpers and open questions carried,
  and nothing sent to any agent.
  - `HostDrain` waits only for an instant when the host owes no answer
    (`SessionServer.handoffBlocker`), after running the new build once to see that it starts. An
    Orchestrator team and a Kestrel workflow script run inside the host, so those finish first.
  - Each agent keeps its engine process and moves to the new engine once idle and unwatched
    (`refreshAdoptedEngines`).
  - A build without the current `ShepherdHostHandoffVersion` in its Info.plist, or two hours
    without such an instant, falls back: agents hold at a clean boundary, the host restarts, and
    the new build resumes them.
- **The app's child** (Dev, Prod, service off or registration failed): `HostSupervisor` runs
  `Shepherd --host --supervised`, restarts it with backoff after a crash, and stops it when the
  app quits or its stdin pipe closes, so agents end with the app. It has no drain. If another
  host already owns the workspace, the app follows that one and never stops it.

`ShepherdLog.connection` lines reach unified logging under `com.shepherd.app`; other
`ShepherdLog` lines go to stderr. App tests serve a `SessionServer` in process over a scratch
`host.sock` and connect to it as to a real host.

## Modules

| Module | Owns | Depends on |
| --- | --- | --- |
| `ShepherdCore` | Codable workspace models, typed IDs, the `PaneNode` layout tree (a thread with its terminals beside it), status transitions, structural validation | nothing |
| `ShepherdProtocol` | Wire contracts (extension socket, remote, native thread, pi RPC, settings, design formats), NDJSON framing (1 MiB cap; 16 MiB host to app over `host.sock`), `ShepherdPaths`, `ShepherdEdition` | Core |
| `ShepherdRemote` | TCP client and browser tunnels, `NativeThreadStore` (the thread client for local, remote and iOS views), presentation rules and models the Mac and iOS share, `ActionRegistry`, `ShepherdLog` | Core, Protocol |
| `ShepherdSidebar` | The sidebar's lists as plain values, shared by Mac and iOS | Core, Protocol, Remote, ShepherdUI (row value types only) |
| `ShepherdViews` | SwiftUI views the Mac and the iPhone and iPad client both draw from the app's models (a thread's activity line, error, hook, compaction and goal rows). A view belongs here when both draw the same content from the same model; what one platform alone does comes in as an optional action | Protocol, Remote, ShepherdUI |
| `ShepherdUI` | The design system, in `Packages/ShepherdUI`: tokens, themes, fonts and SwiftUI components. No app state | nothing |
| `ShepherdSpeech` | On-device speech to text (Apple and Parakeet) and dictation rules, Mac and iOS | Protocol, FluidAudio |
| `ShepherdPTYSpawn` | The PTY child side in C, so no Swift runs between fork and exec | nothing |
| `ShepherdSessions` | `SessionServer`, the authoritative state and every session; harness launch, stores, sockets and remote listener | Core, Protocol, Remote, PTYSpawn, SwiftTerm |
| `TerminalSurfaceKit` | The libghostty adapter ([NOTES.md](Sources/TerminalSurfaceKit/NOTES.md)). Knows nothing about agents | GhosttyTerminal (`Vendor/libghostty-spm`) |
| `DesignSurfaceKit` | Sandboxed board renderer (one `WKWebView` per board, `shepherd-design://`) and Shepherd's own board runtime on vendored React. Reads a design; writes nothing | Core, Protocol, WebKit |
| `ShepherdApp` | Everything on screen on the Mac | the modules above except PTYSpawn; Sparkle, Sentry, tree-sitter, KestrelRPC |
| `shepherd-cli` | herdr import (with Shepherd quit), `fleet-where`, and `loop list`, `context` and `signal` | Core, Protocol |

Boundaries:

- Core and Protocol import neither Sessions nor App.
- Sessions imports neither App, ShepherdUI nor TerminalSurfaceKit.
- ShepherdUI imports no Shepherd module; the app maps its states onto `AgentState`
  (`AgentStateMapping.swift`).
- Only TerminalSurfaceKit imports GhosttyTerminal. The app uses it through `TerminalHost.swift`;
  two view model files also import it to detect which view has focus.
- DesignSurfaceKit imports neither Sessions nor App. It is handed a folder or files in memory and
  serves them read-only. Only `DesignHost.swift` imports it on the Mac, and only
  `App/iOS/Designs/DesignHost.swift` and `App/iOS/DesignPad/PadDesignRenderer.swift` on iOS.

The Mac target is a shim (`App/ShepherdLauncher.swift`). The iOS target compiles `App/iOS` and
never links ShepherdApp or ShepherdSessions.

## Runtime ownership

**`SessionServer` is the single source of truth** for the persisted `ShepherdState` and every
live session. One serial queue owns all of it; [rules](docs/rules.md#server-concurrency) says how to
work with that queue. `onThreadRevision`, `onDesignRevision` and `nativeThreadChanged` are only hints
to pull, only for what is on screen: the callbacks at most once per display frame, the thread hint
every 33 ms to this Mac's app and 250 ms to a paired device.

**`ShepherdViewModel`** (`ShepherdViewModel+*.swift`) holds only presentation state. It takes the
host's workspace as its own (`+LocalHost`), keeps user mutations ordered, and re-adopts the host's
state when a mutation is rejected. It may skip superseded pushes (`StateAdoption`).

The view model and app stores are `@MainActor @Observable`. Views read only what they draw and
take plain `Equatable` values; the menu bar reads the cached `MenuState`.

Splitting both large types is planned in the
[foundation plan](docs/plans/foundation-audit.md), with rules for moving code out of them.

## Where each feature lives

Start at these files. Paths are under `Sources/` unless they begin with `App/`, `Extensions/` or
`docs/`. iOS screens are in the matching folder of `App/iOS/`; other folders in `App/` hold the
iOS widgets, Files provider and notification extensions and their shared code.

| Feature | Start at |
| --- | --- |
| Agent thread: turns, queue, questions | `ShepherdSessions/RPCSession.swift`, `RPCThreadState*.swift`; `ShepherdRemote/NativeThreadStore.swift`; `ShepherdApp/Thread/`; [thread scroll plan](docs/plans/thread-scroll.md) |
| Harness choice, launch and switching | `ShepherdSessions/AgentHarness.swift`, `AgentLaunch.swift`, `SessionServer+HarnessSwitch.swift`; see [Harnesses](#harnesses) |
| Pi engine, launch and home | `ShepherdSessions/PiLaunch.swift`, `PiEngine.swift`, `PiHome.swift`; `Extensions/shepherd-pi/`; [docs/pi-engine.md](docs/pi-engine.md) |
| Kestrel, Muse Code, Claude Code and Codex | `ShepherdSessions/Kestrel*`, `Muse*`, `Claude*`, `Codex*`; `Adapter*` (what Muse Code and Codex share) |
| Antigravity | `ShepherdSessions/Antigravity*` (release, discovery, adapter, models, sign-in status, limits); `ShepherdApp/SettingsAntigravity.swift`, `AntigravityAccountStore.swift`; `ShepherdRemote/AntigravityPresentation.swift` |
| Runtime installation, sign-in | `ShepherdApp/HarnessManager.swift`; `ShepherdSessions/HarnessCatalog.swift`, `HarnessInstaller.swift`, `PiSignIn.swift`; `ShepherdApp/*AccountStore.swift` |
| Subagents and workflows | `Extensions/shepherd-children*.ts` (Pi parents; the spec); `ShepherdSessions/Children/HostChildren*.swift` (parents on other harnesses, same behavior); `ShepherdRemote/NativeSubagent*.swift` |
| Agents messaging and starting agents | `Extensions/shepherd-panes.ts` (Pi); `ShepherdSessions/SessionServer+HarnessPeers.swift` (other harnesses), `SessionServer+Agent*.swift`, `AgentMessageFraming.swift` |
| Changes pane, undo, review, commit | `ShepherdSessions/Changes/`, `ReviewCommit.swift`; `ShepherdApp/Changes*.swift`, `DiffReview*.swift` |
| Worktrees | `ShepherdSessions/GitWorktree.swift`, `WorktreeQueries.swift`; `ShepherdApp/*Worktree*.swift` |
| Terminals | `ShepherdSessions/PTYSession.swift`; `ShepherdApp/HostTerminalLeaf.swift`, `TerminalHost.swift` |
| Browser | `Extensions/shepherd-browser.ts`; `ShepherdApp/Browser*.swift`; `ShepherdRemote/Browser*.swift` |
| Computer use | `Extensions/shepherd-computer-use.ts`; `ShepherdSessions/ComputerUseExtension.swift` |
| Dev server apps | `ShepherdSessions/App*.swift`; `ShepherdApp/AppsModel.swift` |
| Design tool | `Extensions/shepherd-design*.ts`, `Extensions/design-skill/`; `ShepherdSessions/Design*.swift`; `DesignSurfaceKit/`; `ShepherdApp/Design*.swift` |
| Skills, instructions, suggestions, hooks | `ShepherdSessions/Skills*.swift`, `InstructionsStore.swift`, `SuggestionsStore.swift`, `Hooks/`; matching `Extensions/shepherd-*.ts` |
| MCP | `ShepherdSessions/MCP/`, `ProjectMCP*.swift`; `ShepherdApp/MCP/`; `Extensions/shepherd-pi/mcp.mjs` |
| Goals (`/goal`) | `Extensions/shepherd-goal.ts`; `ShepherdProtocol/NativeGoal.swift`; `ShepherdApp/Thread/GoalCard.swift` |
| Loops and automations | `ShepherdSessions/SessionServer+Loop*.swift`, `+Automations.swift`, `Loop*.swift`, `Automation*.swift`; `ShepherdApp/Pages/` |
| Orchestrators | `ShepherdSessions/SessionServer+Orchestrators.swift`, `OrchestratorDesk.swift`; `ShepherdCore/OrchestratorLead.swift`; `Extensions/shepherd-orchestrator.*`; [decision](docs/adr/0010-orchestrators-are-threads.md), [glossary](GLOSSARY.md) |
| Projects (older; replaced by Orchestrators in Experiments) | `ShepherdSessions/SessionServer+*Project*.swift`; `ShepherdApp/Project*.swift`, `LogicalProject*.swift`. The runtime (`ShepherdApp/Project*Controller.swift`) runs in `Shepherd --host`, not in the app (`RuntimeHosting.headless`) |
| Fleet (paired Macs, sync, dispatch) | `ShepherdSessions/Fleet/`; `ShepherdRemote/Fleet*.swift`; `ShepherdApp/Fleet*.swift` |
| Remote listener and iOS client | `ShepherdSessions/Remote*.swift`; `ShepherdRemote/RemoteHostClient.swift`; `App/iOS/`; [docs/remote-protocol.md](docs/remote-protocol.md); [open iOS gaps](docs/plans/platform-parity.md) |
| Issues and PRs | `ShepherdSessions/Forge/`, `PullRequestLinks.swift`; `ShepherdApp/Forge/` |
| Usage page | `ShepherdSessions/SessionServer+Usage.swift`, `UsageDashboardReader.swift`, `ProjectUsageReader.swift`; `ShepherdRemote/UsageDashboardModel.swift`, `UsagePresentation.swift`; `ShepherdApp/Pages/UsagePage.swift`; `App/iOS/Usage/` |
| Sidebar, palette, shortcuts, settings | `ShepherdSidebar/`; `ShepherdApp/SidebarView.swift`, `CommandPalette*.swift`, `Keybindings.swift`, `Settings*.swift`; `ShepherdRemote/ActionRegistry.swift`, `SettingsCatalog*.swift` (the pages and rows both apps draw) |
| Screen capture and dictation | `ShepherdApp/Capture/`; `ShepherdSpeech/`; [capture plan](docs/plans/screen-capture.md) |

## Harnesses

A thread runs on Pi, Kestrel, Muse Code, Claude Code, Codex or Antigravity, recorded in `Agent.engine`. A model ID alone isn't
enough, because two harnesses can offer the same model under different accounts. The host builds
the catalog, resolves the choice and launches the adapter. In a model list, an ID with no harness
prefix is Pi's. In a request to change a thread's model, it means a model on the thread's current
harness. A paired client uses the catalog and accounts of the Mac running the thread.

```mermaid
flowchart LR
    UI[Mac or mobile client] --> Host[SessionServer]
    Host --> Session[RPCSession]
    Session --> Pi[Shepherd Pi adapter]
    Pi --> SDK[Stock Pi SDK]
    Session --> K[Kestrel RPC]
    Session --> M[Muse adapter]
    M --> MC[Muse Code]
    Session --> C[Claude adapter]
    C --> CC[Claude Code]
    Session --> X[Codex adapter]
    X --> CA[codex app-server]
    Session --> A[Antigravity adapter]
    A --> AGY[agy acp]
```

- **Handoff.** `SessionServer+HarnessSwitch.swift` holds a running turn at a safe boundary,
  transfers the conversation through `HarnessHistory` and continues through restart recovery
  (a move to Muse Code, Claude Code, Codex or Antigravity, which have none, waits for the run to end).
  Tool aliases let the model follow older calls in the transcript.
- **Tools.** Pi loads extensions. Kestrel registers tools over its control channel. Muse and Codex
  join through `MuseToolChannel` and Claude Code through `ClaudeToolRelay`. Antigravity uses Muse's relay, as a
  `shepherd` MCP server that a process up to three levels below Shepherd's own `agy` may join.
  `ShepherdSessions/ToolServer/` runs native tool requests off the
  server queue, bound to the thread. A helper's model can select another harness.
- **Adapters.** `Shepherd --muse-rpc`, `--claude-rpc`, `--codex-rpc` and `--antigravity-rpc` translate a harness's
  own protocol into the one the host speaks. Each keeps its own transcript of the thread under the harness's home.
- **Access.** An ordinary Muse, Codex or Antigravity thread runs with full access and asks for no approval, on
  start and on resume. Restricted threads, side chats and helpers get less
  ([SECURITY.md](SECURITY.md#codex-threads)).
- **Claude Code's home.** The CLI runs with `HOME` at `<support>/ClaudeCode`, so its account, config and sessions are
  Shepherd's. In a thread, what it runs for the person (shell commands and stdio MCP servers) gets their own home and
  their login shell's git and gh locations (`ClaudeCommandShell`), when they have git or gh settings. Account
  commands don't.
- **MCP.** For external servers, Pi's adapter talks to `Shepherd --thread-mcp` (`ThreadMCP`),
  which uses Shepherd's Swift server selection, transports and credentials, not Pi's MCP client.
  MCP sign-ins are separate from model accounts. `Shepherd --tools-mcp` goes the other way: it
  exposes Shepherd's tools to an MCP client.
- **Packaging.** Standard builds stage Pi and link KestrelRPC. Every build installs Muse Code,
  Claude Code, Codex and Antigravity from their makers under `<support>/harnesses`, when the person asks. Antigravity's
  sessions are Shepherd's own files under `<support>/antigravity`. Codex runs
  with `<support>/codex` as its `CODEX_HOME`. Both run only when their maker signed them and they are new enough
  (`HarnessDiscovery`). The private managed Dev build also resolves versioned Pi
  and Kestrel runtimes there. Activating a runtime affects later launches only. The private
  catalog is not a production update feed.

## Where new code belongs

| Change | Place |
| --- | --- |
| A model, ID, tree operation or invariant | `ShepherdCore` |
| A wire message or framing rule | `ShepherdProtocol`, plus every consumer and its round-trip tests |
| A persisted mutation, process, PTY, RPC projection, socket or screen behavior | `ShepherdSessions` |
| Thread-client behavior or a presentation rule shared with iOS | `ShepherdRemote` |
| A color role, type token, size or reusable component | `ShepherdUI` (roles in every theme variant, contrast rules where they carry text; components under `Components/<Domain>/` with a `#Preview`) |
| A Mac screen's own dimension | `AppLayout+<Domain>.swift` |
| Ghostty configuration or surface behavior | `TerminalSurfaceKit`, exposed through `TerminalHost.swift` |
| Selection, presentation, settings or interaction | `ShepherdApp`, in the narrowest existing file |

Keep one-use logic inline; add an abstraction only for several callers. Every lifecycle change needs an
integration test against a real server.
