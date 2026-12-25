# The Pi engine

> Read when changing, staging, upgrading, or debugging Pi or how Shepherd launches it.

Standard Mac builds bundle Node and the stock npm Pi SDK untouched; Shepherd's adapter is `Extensions/shepherd-pi/`. **Change Shepherd behavior in the adapter or Swift, never in the staged package.** Running Pi's CLI directly tests upstream Pi, not a thread.

Private managed Dev builds ([build-and-run.md](build-and-run.md)) resolve runtimes under `<support>/harnesses` using the same adapter (runtimes are separate from `<support>/pi` and `<support>/kestrel`).

## Launch and ownership

- `PiHome.install` writes `<support>/pi/bin/pi` and `bin/shepherd-pi/` from app resources; `PiLaunch` always runs that launcher (never `pi` on `PATH`), invoking Node on `shepherd-pi/cli.mjs` ([environment.md](environment.md)).
- `main.mjs` points `PI_PACKAGE_DIR` at a temp root configured for `.shepherd` before importing `dist/index.js`, then restores the stable path. Projects load from `.shepherd/` (not `.pi/`): spaces get `--approve`, home gets `--no-approve` (no trust prompt). Never copy from `~/.pi/agent`.
- Thread extensions must use Pi's extension imports (not a second core copy loaded by path). Keep version-sensitive SDK imports in the adapter.

| Area | Owner |
| --- | --- |
| Launch, home, settings, extensions, lifecycle | `PiLaunch`, `PiHome`, `StatusExtension`, `SessionServer`, `RPCSession` |
| RPC framing, UI, commands, events, shutdown | `rpc.mjs`; `main.mjs` binds session commands |
| Skills and prompt templates | `resources.mjs`, `resource-watch.mjs` (`refresh_skills` runs at idle; no extension/settings reload) |
| History, images, compaction | `history.mjs` |
| Recovery grants and receipts | `recovery.mjs` (host authorizes continuation; inspecting a session never runs a turn) |
| Models and credentials | `provider.mjs` (also used by sign-in, vision, and loop helpers) |
| External MCP servers | `mcp.mjs` + `Shepherd --thread-mcp` |

### MCP, codemode, models, and usage

- **MCP (`builtin:mcp`):** adapter swaps in Shepherd's factory (`ThreadMCP.swift` watches config and runs servers); disabled by `--no-mcp` or missing `SHEPHERD_MCP_EXECUTABLE`. (`Shepherd --tools-mcp` exposes Shepherd's own tools to external clients.) Keep secrets out of derived `mcp.json` (literals, env refs, or Keychain refs only — never `!` commands). Test via `ThreadMCPTests`/`ThreadMCPStdioTests`.
- **Codemode:** `shepherd-status.ts` enables Pi codemode with direct model calls off, 5-min deadline, 128 calls/script; bare `builtin:codemode` stays excluded. See [context-budget.md](context-budget.md#deferred-tools).
- **Models & sign-in:** `PiLaunch.refreshModels` runs `update --models` at startup and daily (never package update); `models-store.json` changes invalidate host cache. `Extensions/shepherd-sign-in.mjs` discovers sign-in methods without starting a session; sign-out touches only the credential store.
- **Usage hooks:** sign-in bridge (`{"type":"usage"}`) calls provider extensions' `usage(auth)` hook or `shepherd:usage` event (`{ provider, usage(auth) }`), returning `{ windows?: [{ name, usedPercent, resetsAt? }], balance?: { amount, currency, label? } }`. Bridge keeps ≤ 4 windows, clamps %, masks keys, and drops throws or > 10 s hangs. `Extensions/shepherd-usage.mjs` covers Anthropic and OpenAI Codex.

## What ships and staging

| Bundle path (`Contents/`) | Contents |
| --- | --- |
| `Helpers/node` | Published `darwin-arm64` Node binary (never stripped) |
| `Helpers/ShepherdComputerUse.app` | Background app with arm64 slice of pinned `cua-driver` |
| `Resources/pi-engine/` | Pi manifest, `dist/`, docs, examples, licenses, notices |
| `Resources/pi-engine/node_modules/` | Locked prod deps (no esbuild, optional platform pkgs, TUI addons, QuickJS side modules) |

- `python3 scripts/pi_engine.py stage` reads `scripts/pi-engine-pin.json` (and `scripts/pi-engine-lock/` if needed), verifies SHA-256 checksums (cached in `.build/pi-engine-cache`; `--offline` uses cache; retries transient errors ≤ 3×, never checksum failures), extracts without npm/scripts (rejecting links/devices/traversal), runs `verify_sdk` against `sdkSha256` (rejecting native code/unpinned modules), and atomically replaces `.build/pi-engine`.
- Extension CI uses `python3 scripts/pi_engine.py stage-sdk --out DIR` (SDK only, no Mac helpers).

## Upgrading the pin

1. Update `scripts/pi-engine-pin.json` from `nodejs.org/dist/vX.Y.Z/SHASUMS256.txt`, npm `dist.integrity`, and `pi.dev/api/installer/releases/<version>/package-lock.json`; review `MODULE_KEEP`/`MODULE_REQUIRED`.
2. Recompute `sdkSha256` from reviewed inputs via `pi_engine.build_sdk` + `sdk_digest` (never bless a dirty local dir).
3. Run verification and [build the app](build-and-run.md):

```bash
python3 scripts/pi_engine.py check-pin
python3 -m unittest discover -s Tests/Release -p test_pi_engine.py
python3 scripts/pi_engine.py stage
SHEPHERD_ENGINE_SMOKE=.build/pi-engine python3 -m unittest discover -s Tests/Release -p test_pi_engine_sdk.py
PI_PACKAGE_DIR="$PWD/.build/pi-engine/Resources/pi-engine" NODE="$PWD/.build/pi-engine/Helpers/node" python3 scripts/node_tests.py all
SHEPHERD_ENGINE_SMOKE=.build/pi-engine scripts/check.py ShepherdSessionsIntegrationTests EngineSmokeTests
SHEPHERD_ENGINE_SMOKE=.build/pi-engine scripts/check.py ShepherdSessionsIntegrationTests EngineThreadTests
```

## Xcode phase and signing

- Xcode Resources copies `pi-engine/`; the sandboxed "Embed pi engine" phase verifies the pin, copies `node` and the driver to `Contents/Helpers`, and signs them (never downloads). Stale pin → restage; adapter-only edit → app rebuild.
- `scripts/sign-engine.sh` (called by `scripts/sign-app.sh`) signs `node` arm64-only with `App/Engine.entitlements` (`com.apple.security.cs.allow-jit`), identifier `node`. Driver signs ad-hoc without entitlements. `release.py verify-app` checks the engine pre-signing.
