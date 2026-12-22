# Architecture

Shepherd's session server runs in one process, the host: the app's own executable run as
`Shepherd --host` (`SessionHost`, `ShepherdHost`). Whichever host holds `<support>/server.lock`
owns:

- the workspace
- each thread's harness process (Pi or Kestrel)
- the PTYs behind the terminals
- persistence
- the extension socket
- the remote listeners

The app never runs agents. It is always the host's client over `<support>/host.sock`, through the
remote-host paths it uses for a paired Mac plus `local.v1` and `local.threads.v1` for what only this
Mac's app gets: the host's whole workspace (threads, designs, automations, Projects,
Settings) as the app's own, why a thread's harness can't start (`agentStartProblem`, opened or not), and
what needs a window (the Browser, design drawing, `review_diff`, Update this Mac) relayed to it.
The host on this Mac is transport only: no host list, picker or page shows it, and no view asks
whether a connection is this Mac's (`RemoteHostStore.connections` is the paired hosts). Only the
app holds connections to paired Macs, so a Project the host owns places work on one through the
app (`projectExecutors`, `AppRelayJob.projectPlacement`) while it runs, and says to open it
otherwise. Who starts the host:

- **The background service** (installed Shepherd and Shepherd Nightly, while Login Items allows it): launchd runs it
  (`Contents/Library/LaunchAgents/<bundle id>.host.plist`, registered by `BackgroundService`).
  Quitting the app leaves agents running. When an update replaces the bundle, the host becomes the new
  build in place (`HostHandoff`): it hands its live state and open descriptors to itself across
  `execve`, so its pid, its agents' processes, their turns, terminals, dev servers, helpers and open
  questions go on, and no agent is told anything. It waits (`HostDrain`, moments) only for an instant
  when it owes no answer (`SessionServer.handoffBlocker`), after running the new build once to see that it starts; an Orchestrator team's calls and a Kestrel
  workflow script run inside the host, so those finish first (after two hours it falls back to the drain below). Clients dial back in. Each agent keeps the
  engine it has and moves to the new one once idle and unwatched (`refreshAdoptedEngines`). A build
  whose Info.plist lacks the current `ShepherdHostHandoffVersion` is not handed anything: agents hold
  at their next clean boundary, the host exits, and launchd's new host resumes them.
- **The app's own child** (Dev, Prod, the service off, a failed registration): `HostSupervisor`
  runs `Shepherd --host --supervised`, restarts it after a crash with backoff (shown after three
  failed starts in a row, with Try Again or Quit; a child alive but silent on `host.sock` for 10 s is
  stopped and counts as failed), and stops it when the app quits (SIGTERM, then
  SIGKILL), so agents end with the app as they always have. The child also stops when its stdin
  pipe from the app closes, so an app crash takes it down. Quit asks first while agents are
  mid-turn. The child has no bundle watch and no drain. A host that finds the workspace owned
  exits with `SessionHost.ownedExitStatus`, and the app follows the owner until it lets go. An owner
  holding the lock 15 s with no socket is shown as a failure (Try Again, Quit) and never stopped.
  Relaunching restores the workspace and resumes agents using their saved harness and session.

The app never runs a `SessionServer`. App tests serve one in process over a scratch `host.sock`
and connect the app to it the way it connects to a real host.

Both hosts are the same executable and log the same way: `ShepherdLog.connection` lines (the
supervisor's lifecycle among them) reach unified logging under `com.shepherd.app`; the other
`ShepherdLog` lines go to stderr, which is the app's console for its child.

Either host can also serve its agents to other devices over an authenticated TCP listener.

[DESIGN.md](DESIGN.md) holds the UI rules. This document covers module boundaries, ownership,
and where each feature lives. The code and its tests are the detail. [AGENTS.md](AGENTS.md) is
the short rule sheet; [docs/rules.md](docs/rules.md) has the rules that are easy to break.

## Modules

```text
ShepherdCore
├── ShepherdProtocol
│   ├── ShepherdRemote
│   │   └── ShepherdSessions ── SwiftTerm, ShepherdPTYSpawn (C)
│   └── shepherd-cli

TerminalSurfaceKit ── GhosttyTerminal (Vendor/libghostty-spm)

DesignSurfaceKit ── Core, Protocol, WebKit (+ React 18.3.1 UMD, a resource)

ShepherdUI (local package, Packages/ShepherdUI) ── nothing

ShepherdSidebar ── Core, Protocol, Remote, ShepherdUI

ShepherdSpeech ── Protocol, FluidAudio (speech recognition only), Speech, AVFoundation

ShepherdApp ── Core, Protocol, Sessions, ShepherdSidebar, ShepherdSpeech, ShepherdUI, TerminalSurfaceKit, DesignSurfaceKit, WebKit (the Browser), Sparkle, SwiftTreeSitter
Shepherd iOS (Xcode target) ── Core, Protocol, Remote, ShepherdSidebar, ShepherdSpeech, ShepherdUI, DesignSurfaceKit, SwiftTerm
```

| Module | Owns | Depends on |
| --- | --- | --- |
| `ShepherdCore` | Codable workspace models (`Space`, `Tab`, `Agent`, `Automation`, `Design`, `ShepherdState`), typed IDs, the `PaneNode` layout tree (a thread with its terminals hung beside it), `AgentStatus` and its transition table, `ThinkingLevel`, and structural validation | nothing |
| `ShepherdProtocol` | Wire contracts: `ExtensionMessage`/`ExtensionReply` (extension socket), `RemoteRequest`/`RemoteReply` and `RemoteProtocol` (version, capabilities), the native thread contract (`NativeThreadRequest`/`Result`/`Snapshot`), pi's RPC wire types (`RPCWire`, decoded leniently), NDJSON framing (1 MiB frame cap; 16 MiB from the host to its own app over `host.sock`), `ShepherdPaths`, `ShepherdEdition` (Shepherd or Shepherd Nightly), Settings ▸ Instructions' files and requests (`Instructions.swift`), Settings ▸ Experiments ▸ Suggested instructions (`Suggestions.swift`), Settings ▸ Skills' skills, repositories and requests (`Skills.swift`), a host's settings as a client sees them (`HostSettings.swift`), and the Design tool's format (`DesignIndex`, `DesignPath`, `DesignTemplate`/`DesignElementID`, `DesignBoardCheck`, Tweak's `DesignStyleEdit`, `DesignTokens` and `DesignProps`, and `DesignCanvasLayout`'s pages, notes and a duplicate's place) | Core |
| `ShepherdRemote` | `RemoteHostClient` (TCP client: handshake, reconnect, bounded writes), `TunnelEndpoint`, `BrowserTunnelHub` and `BrowserPortForwarder` (a Browser tunnel's sockets and flow control, a connection's tunnels, and which ports of a remote thread's host are forwarded here), `BrowserDriveClaimant` and `BrowserViewerPolicy` (when a viewer claims an agent's browser, and where a host's agent may take the viewer's page), `NativeThreadStore` (the `@Observable` thread client used by local, remote, and iOS views; it derives the rows a thread draws once per change), the pure derivations (`NativeThreadPresentation`, `NativeTurnPresentation` for a turn's items, `NativeActivity` for activity lines and the changes card, `InstructionsText` and `InstructionsPresentation` for Settings ▸ Instructions, `SuggestionsPresentation` for its experiment), the Settings models the Mac and the iOS client share (`ClientSettings`, and `ClientSkills` with `SkillsText`, `SkillsPresentation` and `SkillsDirectory`, skills.sh's client, for Settings ▸ Skills), a host's designs (`RemoteDesignLibrary`, `RemoteDesignSource` and the per-host, per-design `RemoteDesignCache`), the Tweak tab's model the Mac and the iPad share (`DesignTweakModel` and `DesignTweakControls`), the iPad's live-board plan and design Recents (`DesignTouchPlan.swift`), and `ShepherdLog` | Core, Protocol |
| `ShepherdSidebar` | The sidebar's lists as plain values, the same code for the Mac and the iPhone and iPad: `SidebarDerivation.lists` (Needs you, Working, Done, Pinned, Recents, Designs, Automations, with the threads a thread sent nested under it), `SidebarLists.items` (headers with counts, folds, the automation and project rows), the row's value types, `SidebarPins` and `SidebarCompletions`, and `SidebarPaired` (the inputs of a client with no thread host of its own: each paired Mac is a host, and `FleetSidebarState` keeps the pins and what was seen). It imports ShepherdUI for the row's own value types only | Core, Protocol, Remote, ShepherdUI |
| `ShepherdUI` | Shepherd Design, the design system, in its own local package (`Packages/ShepherdUI`, macOS 26 and iOS 27): `ThemeDefinition` and Shepherd Design, `ThemeStore` (with the resolved `SHPalette` and `SHTypeRamp`), `Color.sh`, `Font.sh` (SF Pro and SF Mono, Dynamic Type on iOS), the `SH` scales, motion, elevation, `AgentState`, and the shared SwiftUI components by domain (Controls, Status, Containers, Navigation, Thread, Composer, Agents, Review, Dialogs, DesignTool: the design canvas, board frames, cards and header, and a design system's page parts). SwiftUI only; no app state | nothing |
| `ShepherdSpeech` | Speech to text on the device, for the Mac and the iPhone and iPad: `SpeechToTextEngine` with Apple's `SpeechAnalyzer` (`AppleSpeechEngine`) and Parakeet v3 through FluidAudio (`ParakeetEngine`; its model downloaded by Settings into `<support>/speech-models`, `ParakeetModel` and `ParakeetDownload`, never bundled), and dictation's settings (`DictationPreferences`), rules (`DictationKeyGesture` for hold-to-talk, `DictationInsertion` for the words at the caret, `DictationStart`), microphone session, run and the driver both apps wrap (`DictationSession`, `DictationRun`, `DictationDriver`). The shared vocabulary lives on the host (`ShepherdSessions/DictationVocabularyStore`, `RemoteRequest.dictation`). Screen capture uses its engines too | Protocol, FluidAudio |
| `ShepherdPTYSpawn` | `shepherd_forkpty_exec`: the PTY child side in C (reset signal dispositions and mask, close stray descriptors, exec), so no Swift runs between fork and exec | nothing |
| `ShepherdSessions` | `SessionServer`, the authoritative state store and every session. Agents run as `RPCSession` + `RPCThreadState`, terminals as `PTYSession` + `SessionScreen`. Also `StateStore`, the extension socket, the remote listener, `PiSessionPreview` (a thread read from pi's session file while pi starts), `InstructionsStore` (Settings ▸ Instructions' files and history), `SuggestionsStore` (Suggested instructions), `SkillsStore` and `SkillsGit` (Shepherd's shared skills in `<support>/skills/installed/`, installed from partial clones), `YourPiImport` and `YourPiResources` (Shepherd's own pi-home state: what is kept there long ago, and its extensions' switches and adds; Shepherd never reads standalone pi's home), `PiSignIn` (the sign-in bridge: pi's own login run on the engine's node against Shepherd's pi home, over JSON lines) and `PiSignInCatalog`, `DesignStore` (each design's files and each board's last 20 versions, on its own queue), `DesignSystemStore` (design systems in `design-systems/`, on its own queue; built-ins registered by the app), `PiEngine` (which pi runs) and `PiLaunch` (every line that starts pi or the node beside it), `PiSetup` (the engine, pi's home and its catalog, passed in), and `PiModelCatalog`/`PiConfig` | Core, Protocol, Remote, ShepherdPTYSpawn, SwiftTerm |
| `TerminalSurfaceKit` | The libghostty adapter for terminals (see its [NOTES.md](Sources/TerminalSurfaceKit/NOTES.md)). Knows nothing about agents or workspaces | GhosttyTerminal |
| `DesignSurfaceKit` | The Design tool's board renderer, for macOS and iOS: `DesignSurface` (one design's sandbox, over its folder or over files in memory), `DesignBoardView` (one board's `WKWebView`: load, `replaceSource`, `snapshot`, events), the `shepherd-design://` scheme handler with its CSP and content rules, and Shepherd's clean-room board runtime on vendored React. Reads a design's folder; writes nothing | Core, Protocol, WebKit |
| `ShepherdApp` | Everything on screen: view model, selection, thread views, review, palette, settings, sheets, appearance, keybindings, embedded extensions, the layout-to-session bridge, and the remote host store | all of the above, Sparkle, tree-sitter |
| `shepherd-cli` | `shepherd --import herdr`: writes herdr workspaces into `state.json` while Shepherd is not running | Core, Protocol |

Dependencies point inward:

- Core and Protocol import neither Sessions nor App.
- Sessions imports neither App, ShepherdUI, nor TerminalSurfaceKit; only Sessions imports
  ShepherdPTYSpawn.
- ShepherdUI imports no Shepherd module; the app maps its states onto `AgentState`.
- Only `ShepherdApp/TerminalHost.swift` imports TerminalSurfaceKit, and only
  `ShepherdApp/DesignHost.swift` imports DesignSurfaceKit (on iOS, only
  `App/iOS/Designs/DesignHost.swift` for the iPhone's screens and
  `App/iOS/DesignPad/PadDesignRenderer.swift` for the iPad's).
- Only `ShepherdApp/BrowserHost.swift` imports WebKit in the app: the side pane's Browser.
- Only TerminalSurfaceKit imports GhosttyTerminal.
- DesignSurfaceKit imports neither Sessions nor App: it is handed a design's folder (or a
  design system's files in memory, for its specimens) and serves it read-only.

The Mac app target is a shim, `App/ShepherdLauncher.swift`, that calls `ShepherdMacApp.main()`.
The iOS target compiles `App/iOS` (one synchronized folder) against Core, Protocol, Remote, and
ShepherdUI; it never links ShepherdApp.

## Runtime ownership

**`SessionServer` is the single source of truth.** It holds the persisted `ShepherdState`
(spaces, per-agent layout tabs, agents, automations) and every live session. One serial queue
owns all server state. Each session's internal queue targets that queue, so session callbacks,
extension handlers, and remote connections are mutually exclusive without locks. Callbacks
(`onStateChanged`, `onOutput`, …) hop to the main queue in FIFO order. `onThreadRevision` is the
exception: a hint to pull, delivered at most once per display frame and only for the agents the
app watches (its threads on screen). `onDesignRevision` is paced the same way (one pacer type,
`RevisionPacer`), for the designs on screen.
Nothing waits on the queue from outside: `SessionServer.state` returns the copy `StateStore`
publishes under a lock as it commits, and an RPC record of 256 KiB or more (a long history)
decodes on a concurrent queue while its session holds its later records in order.

**`ShepherdViewModel`** (split across `ShepherdViewModel+*.swift`) holds only presentation state:

- selection and focus
- collapsed spaces
- the side pane (its Changes tab, or the subagent inspector over it) and pi's dots on it
- sheets, settings, appearance, and remote hosts

It never starts a server (`BackgroundHostClient`): it takes its host's workspace as its own over
`host.sock` (`ShepherdViewModel+LocalHost`); every terminal is the host's (`HostTerminalLeaf`). A
persistence task tail keeps user mutations ordered. If the host rejects a mutation, the view
model adopts the host's state again. It adopts the newest of the host's pushes: one with a newer
push already queued behind it (`RemoteHostClient.newerStateQueued`) is skipped, though its status
changes still run their effects, and at least every 32nd push is adopted (`StateAdoption`). The
connection holds a skipped push without the host projection (`RemoteHostStore.onProjectionChanged`),
which the push behind it runs once.

**Observation.** The view model and the app's stores (`NativeThreadStore`, `AppSettings`,
`KeybindingsStore`, `ThemeManager`, `RemoteHostStore`, `AppUpdater`, the
worktree models, terminal panels) are `@MainActor @Observable`. Views read only what they draw and
take plain `Equatable` values, so a status report or a poll re-renders just the views whose
values changed. The menu bar reads `MenuState` (`AppCommands.swift`), narrow cached values that
change only when a menu's own value does.

## Where each feature lives

Start at these files, then follow the code. There is no per-feature doc.

| Feature | Start at |
| --- | --- |
| Agent thread (harness RPC, turns, queue, questions) | `ShepherdSessions/RPCSession.swift`, `RPCThreadState*.swift`; `ShepherdRemote/NativeThreadStore`; `ShepherdApp/Thread/` |
| Subagents (native children) | `Extensions/shepherd-children*.ts`, `ShepherdSessions/ChildrenExtension.swift`, `ShepherdRemote/NativeSubagent*.swift` |
| Changes pane, Undo/Redo, review | `ShepherdSessions/Changes/`, `ShepherdApp/Changes*.swift`, `ShepherdSessions/ReviewCommit.swift` |
| Worktrees | `ShepherdSessions/GitWorktree.swift`, `ShepherdApp/*Worktree*.swift`, `WorktreeQueries.swift` (also the host's `agentQuery`) |
| Browser | `Extensions/shepherd-browser.ts`, `ShepherdApp/Browser*.swift`, `ShepherdRemote/Browser*.swift` |
| Design tool | `Extensions/shepherd-design*.ts`, `Extensions/design-skill/`, `ShepherdSessions/Design*Store.swift`, `DesignSurfaceKit` |
| Skills, instructions, hooks | `ShepherdSessions/Skills*.swift`, `InstructionsStore.swift`, `Hooks/`; matching `Extensions/shepherd-*.ts` |
| MCP | `ShepherdSessions/MCP/`, `ShepherdApp/MCP/`, `ShepherdSessions/ProjectMCP*.swift`, `Extensions/shepherd-pi/mcp.mjs` |
| Projects, automations | `ShepherdSessions/SessionServer+*Project*.swift`, `SessionServer+Automations.swift` (runs and triggers), `ShepherdApp/Automation*.swift`; the Project runtime (`ShepherdApp/Project*Controller.swift`) runs where the agents run, in `Shepherd --host` (`RuntimeHosting.headless`) |
| Goals | `Extensions/shepherd-goal.ts`, `ShepherdProtocol/NativeGoal.swift`, `ShepherdApp/Thread/GoalCard.swift` |
| Remote listener and iOS client | `ShepherdSessions/Remote*.swift`, `ShepherdRemote/RemoteHostClient.swift`, `App/iOS/`, [remote protocol](docs/remote-protocol.md) |
| Terminals | `ShepherdSessions/PTYSession.swift`, `ShepherdApp/HostTerminalLeaf.swift`, `TerminalHost.swift` |
| Issues & PRs | `ShepherdSessions/Forge/`, `ShepherdApp/Forge/`; threads' pull request links and close on merge in `ShepherdSessions/PullRequestLinks.swift` |
| Pi engine, launch, home | `PiLaunch.swift`, `PiEngine.swift`, `PiHome.swift`, `Extensions/shepherd-pi/`, [Pi engine](docs/pi-engine.md) |
| Harness choice, launch and handoff | `AgentHarness.swift`, `AgentLaunch.swift`, `SessionServer+HarnessSwitch.swift`; see below |
| Private runtime installation | `ShepherdApp/HarnessManager.swift`, `ShepherdSessions/HarnessCatalog.swift`, `HarnessInstaller.swift` |

## Harnesses

`Agent.engine` records which harness owns a thread. A model ID alone isn't enough: both
harnesses can offer the same provider and model under different accounts. The host builds
the catalog, resolves the choice and launches the adapter. Older unqualified model IDs
still work. A paired client uses the catalog and accounts of the Mac running the thread.

```mermaid
flowchart LR
    UI[Mac or mobile client] --> Host[SessionServer]
    Host --> Session[RPCSession]
    Session --> Pi[Shepherd Pi adapter]
    Pi --> SDK[Stock Pi SDK]
    Session --> K[Kestrel RPC]
    Pi --> Ext[Shepherd extensions]
    K --> Native[ShepherdHostTools]
    Ext --> Tools[Host services]
    Native --> Tools
```

- **Handoff.** `SessionServer+HarnessSwitch.swift` holds a running turn at a safe boundary,
  transfers the conversation through `HarnessHistory` and uses restart recovery to continue.
  Tool aliases let a model follow older calls in the transcript after switching.
- **Tools and helpers.** Pi loads extensions. Kestrel registers tools over its control channel.
  `ShepherdHostTools` runs requests off the server queues on a connection bound to the thread.
  `HostChildren` and `shepherd-children.ts` handle helpers; `SessionServer+HarnessPeers.swift`
  routes messages and reports. A helper's model can select another harness.
- **MCP.** For external servers, Pi's adapter talks to `Shepherd --thread-mcp`. `ThreadMCP`
  uses shared Swift server selection, transports and credentials rather than Pi's MCP client.
  MCP sign-ins are separate from model-provider accounts. `Shepherd --tools-mcp` goes the
  other direction: it exposes Shepherd tools to an MCP client.
- **Packaging.** Standard builds stage Pi and link KestrelRPC. In the private managed Dev
  build, the host resolves versioned executables under `<support>/harnesses`. Activating a
  runtime changes later launches, not already-running processes. Versions are separate from
  sessions and credentials. The private catalog is not a production update feed.

## Where new code belongs

| Change | Place |
| --- | --- |
| A model, ID, tree operation, or invariant | `ShepherdCore` |
| A wire message or framing rule | `ShepherdProtocol`, plus every consumer and its round-trip tests |
| A persisted mutation, process, PTY, RPC projection, socket, or screen behavior | `ShepherdSessions` |
| Thread-client behavior or a pure presentation rule shared with remote and iOS (turn items, activity lines, pills) | `ShepherdRemote` |
| A color role, type token, size, or reusable component | `ShepherdUI` (roles in every theme variant, contrast rules where text is involved; components under `Components/<Domain>/` with a `#Preview`) |
| A surface dimension of a Mac screen | `AppLayout`, in its domain's `AppLayout+<Domain>.swift` |
| Mapping an app lifecycle onto a status color | `AgentStateMapping.swift` (onto `AgentState`) |
| Ghostty configuration or surface behavior | `TerminalSurfaceKit`, exposed through `TerminalHost.swift` |
| Selection, presentation, settings, or interaction | `ShepherdApp`, in the narrowest existing file |

Keep one-use logic inline, and add an abstraction only when it has several callers. Every new
server mutation needs a test, and every lifecycle change needs an integration test against a real
server.
