# Gotchas

> Quick reference for subtle limits and behaviors across sockets, replay, skills, Pi homes, and quitting.

- **Socket path limit:** Unix `sun_path` caps paths at `104` bytes.
- **Frame limits:** RPC stdout ≤ `256 MiB` (history paged at 1/8); extension socket & TCP ≤ `1 MiB`; local `host.sock` ≤ `16 MiB`.
- **Terminal replay:** `SessionScreen.snapshot()` reconstructs ANSI state (≤ 2000 scrollback lines, alt screen, cursor, modes — not raw bytes; watermark prevents drops/dupes). Paired devices replay newest 500 lines and skip to current screen if too slow.
- **Shared skills & profiles:** live outside Pi home in `<support>/skills/installed` (metadata/caches in `<support>/skills/`) and `<support>/agents`. `PiHome` migrates old `pi/skills` and `pi/agents` without overwriting. Pi reads them via `settings.json`, Kestrel via `--skills`. Never write to `~/.agents/skills` or `~/.pi`.
- **User Pi isolation:** never touch `~/.pi/agent/` or user `PI_CODING_AGENT_DIR` (including locks). Shepherd writes only under `<support>/pi`.
- **Instructions:** Settings ▸ Instructions live in `<support>`. `shepherd-instructions.ts` injects them into Shepherd's Pi only; `KestrelLaunch` builds Kestrel's prompt from shared `AGENTS.md` (not Pi's `APPEND_SYSTEM.md`).
- **Defensive Pi parsing:** `PiConfig` and `PiModelCatalog` parse Pi's files/RPC defensively — Pi's formats are not our contract.
- **Socket binding:** `SessionServer.start()` probes via connect before binding (refuses live sockets, replaces stale files). Remote listener surfaces bind failures.
- **Transcript search (`PaletteContentSearch`):** scans only the last `512 KiB` of Pi/Kestrel transcripts, matching user and assistant text only (never system prompt, tools, or JSON).
- **Harness identity:** `piSessionID` does not identify the harness — check `Agent.engine` (nil = Pi). Use `KestrelSessionFile` to fork/move Kestrel's paired session + transcript in `<support>/kestrel/sessions/`.
- **Bare binary launch:** starts as a background process; `AppDelegate` promotes to `.regular` and activates it.
- **Quitting:** prompts via `QuitDialog` when agents are working/blocked; OS logout/restart/shutdown never waits (`QuitPolicy`).
