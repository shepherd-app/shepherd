# Gotchas

> Read when something odd happens with sockets, frame sizes, replay, skills, pi's folders, quitting or xcodebuild.

- **Socket paths:** `sun_path` caps Unix socket paths at 104 bytes. Tests build sockets under
  short temporary paths.
- **Frame sizes:** RPC stdout records may be up to 256 MiB (history is read in pages of an eighth
  of that), but extension-socket and TCP frames stay capped at 1 MiB.
- **Replay** into a fresh surface is a `SessionScreen.snapshot()`: an ANSI reconstruction (up to
  2000 lines of styled scrollback, the alt screen, cursor, and modes), not raw bytes. Cosmetic
  artifacts are acceptable; lost bytes are not. The watermark protocol prevents duplication and
  loss.
- **Shared skills and subagent profiles live outside the pi home.** Settings ▸ Skills installs
  into `<support>/skills/installed`; disabled and removed skills, git caches and records stay
  under `<support>/skills/`. Profiles live in `<support>/agents`. `PiHome` migrates the old
  `pi/skills` and `pi/agents` entries without overwriting shared names. Pi reads shared skills
  through `settings.json`, Kestrel through `--skills`. A space's `.agents/skills` is not the
  user's `$HOME/.agents/skills`, which pi's settings filter out and the children bridge never
  lists. Nothing of Shepherd's writes `~/.agents/skills` or `~/.pi`.
- **Pi project discovery:** The stock package says `.pi`. The [adapter](pi-engine.md#launch-and-ownership)
  selects `.shepherd/` before importing Pi. Shepherd passes `--approve` for a space and
  `--no-approve` for the home folder, without a trust prompt. Don't test this by launching
  the upstream CLI directly. Never write anything into the user's pi (`~/.pi/agent/`, or
  wherever their `PI_CODING_AGENT_DIR` points), lock folders included: everything Shepherd
  writes for pi is in its own home, `<support>/pi`. `PiSessionFile` writes only session files
  there, which pi treats as data. Settings ▸ Instructions keeps its root files in
  Shepherd's support directory. `shepherd-instructions.ts` supplies them to pi, not to pi run
  by hand. `KestrelLaunch` builds Kestrel's own prompt with shared `AGENTS.md`, not Pi's
  `APPEND_SYSTEM.md`.
- **pi's formats:** `PiConfig` (models.json, settings.json) and `PiModelCatalog`
  (`get_available_models` over one-shot RPC) parse defensively, because pi's formats are not our contract.
- **Binding:** `SessionServer.start()` refuses to bind over a live socket (it probes with a
  connect) and replaces stale socket files. The remote listener reports bind failures rather than
  silently serving nothing.
- **Transcript search** in the palette (and a host's answer to a remote `agentQuery(.search)`)
  reads only the last 512 KiB of the Pi session or Kestrel transcript, and matches only user and assistant
  text (`PaletteContentSearch`), never the system prompt, tools, or JSON around it.
- **`piSessionID` doesn't identify the harness.** Read `Agent.engine` (absent means Pi).
  Kestrel keeps a session **and** a transcript in `<support>/kestrel/sessions/`; use
  `KestrelSessionFile` to fork or move them together.
- **Launching the binary bare** from a terminal starts a background process; the `AppDelegate`
  promotes it to `.regular` and activates it.
- **Quitting** while agents are working or blocked asks first, in `QuitDialog` on the main
  window (reopened if it was closed; its own window if the main one isn't back within a second),
  because it stops them mid-turn. A log out, restart or shut down never waits on it
  (`QuitPolicy`; only loginwindow's quit counts as a power-off).
- **xcodebuild and `Package.resolved`:** a build from a fresh DerivedData resolves packages
  again and rewrites the Xcode project's
  `Shepherd.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` with newer
  versions (Sparkle and SwiftTerm, for example). Pass `-onlyUsePackageVersionsFromResolvedFile`,
  and never commit a bumped `Package.resolved` by accident.
