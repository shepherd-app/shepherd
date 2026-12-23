# Gotchas

> Read when something odd happens with sockets, frame sizes, replay, skills, pi's folders or quitting.

- **Socket paths:** `sun_path` caps Unix socket paths at 104 bytes.
- **Frame sizes:** RPC stdout records may be up to 256 MiB (history is read in pages of an eighth of
  that). Extension-socket and TCP frames are capped at 1 MiB; the app's `host.sock` allows 16 MiB.
- **Replay** into a fresh surface is a `SessionScreen.snapshot()`: an ANSI reconstruction (up to 2000
  lines of styled scrollback, the alt screen, cursor and modes), not raw bytes. Cosmetic artifacts
  are acceptable; lost bytes are not. The watermark protocol prevents duplication and loss. A paired
  device is replayed the newest 500 lines, and one too slow for a terminal's output skips to the
  current screen instead of receiving every byte.
- **Shared skills and subagent profiles live outside the pi home.** Settings ▸ Skills installs into
  `<support>/skills/installed`; disabled and removed skills, git caches and records stay under
  `<support>/skills/`. Profiles live in `<support>/agents`. `PiHome` migrates the old `pi/skills` and
  `pi/agents` entries without overwriting shared names. Pi reads shared skills through
  `settings.json`, Kestrel through `--skills`. A space's `.agents/skills` is not the user's
  `$HOME/.agents/skills`, which pi's settings filter out and the children bridge never lists. Nothing
  of Shepherd's writes `~/.agents/skills` or `~/.pi`.
- **Never write anything into the user's pi** (`~/.pi/agent/`, or wherever their
  `PI_CODING_AGENT_DIR` points), lock folders included. Everything Shepherd writes for pi is in its
  own home, `<support>/pi`. `PiSessionFile` writes only session files there, which pi treats as data.
- **Instructions:** Settings ▸ Instructions keeps its root files in Shepherd's support directory.
  `shepherd-instructions.ts` supplies them to pi, not to pi run by hand. `KestrelLaunch` builds
  Kestrel's own prompt with the shared `AGENTS.md`, not pi's `APPEND_SYSTEM.md`.
- **pi's formats** are not our contract, so `PiConfig` (models.json, settings.json) and
  `PiModelCatalog` (`get_available_models` over one-shot RPC) parse defensively.
- **Binding:** `SessionServer.start()` refuses to bind over a live socket (it probes with a connect)
  and replaces stale socket files. The remote listener reports bind failures rather than silently
  serving nothing.
- **Transcript search** (the palette, and a host's answer to a remote `agentQuery(.search)`) reads
  only the last 512 KiB of the Pi session or Kestrel transcript, and matches only user and assistant
  text (`PaletteContentSearch`), never the system prompt, tools or the JSON around it.
- **`piSessionID` doesn't identify the harness.** Read `Agent.engine` (absent means Pi). Kestrel
  keeps a session and a transcript in `<support>/kestrel/sessions/`; use `KestrelSessionFile` to
  fork or move them together.
- **Launching the binary bare** from a terminal starts a background process; the `AppDelegate`
  promotes it to `.regular` and activates it.
- **Quitting** while agents are working or blocked asks first (`QuitDialog`), because it stops them
  mid-turn. A log out, restart or shut down never waits on it (`QuitPolicy`).
