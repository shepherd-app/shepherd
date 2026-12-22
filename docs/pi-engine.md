# The Pi engine

> Read when you change, stage or debug Pi or how Shepherd launches it.

Standard Mac builds bundle Node and the stock npm Pi SDK. Shepherd never edits the published
JavaScript or manifest and never rebuilds Pi's bundle; its adapter is `Extensions/shepherd-pi/`.
**Change Shepherd behavior there or in Swift, not in the staged package.** Running Pi's CLI directly
tests upstream Pi, not a thread.

The [private managed Dev build](build-and-run.md) instead resolves installed runtimes under
`<support>/harnesses`, using the same adapter; it is a test path, not an update feed. Runtimes are
separate from the data directories (`<support>/pi`, `<support>/kestrel`). Kestrel runs separately, linked
in standard builds and at `Helpers/kestrel` in managed Dev.

## Launch and ownership

`PiHome.install` writes the private `bin/pi` launcher and `bin/shepherd-pi/` adapter from app resources,
and `PiLaunch` uses that launcher, never `pi` on PATH. With a packaged engine it runs Node on
`shepherd-pi/cli.mjs`. See [environment](environment.md) for the variables it pins.

`main.mjs` imports the SDK (`dist/index.js`). Before importing it points `PI_PACKAGE_DIR` at a temporary
package root configured for `.shepherd`, then restores the stable path; the published manifest still
says `.pi`. `PI_CODING_AGENT_DIR` is Shepherd's home. Projects are discovered from `.shepherd/`, not Pi's
`.pi/`: a space gets `--approve` and the home folder `--no-approve`, with no trust prompt. Don't copy
configuration from `~/.pi/agent`.

| Change | Owner |
| --- | --- |
| Launch, home, settings, extension selection, thread lifecycle | `PiLaunch`, `PiHome`, `StatusExtension`, `SessionServer`, `RPCSession` |
| RPC framing, extension UI, commands, events, shutdown | `rpc.mjs`; `main.mjs` binds session commands |
| Skills and prompt templates | `resources.mjs`, `resource-watch.mjs`; `refresh_skills` runs at idle and reloads no extensions or settings |
| History, images, compaction | `history.mjs` |
| Recovery grants and receipts | `recovery.mjs`; the host authorizes continuation. Opening or inspecting a session must not run a turn. |
| Models and credentials | `provider.mjs`; sign-in, vision and loop helpers use its helper runtime |
| External MCP servers | `mcp.mjs` and `Shepherd --thread-mcp` |

These are Shepherd contracts, not stock Pi exports. In thread extensions use Pi's extension imports, not
a second copy of the core loaded by path. Keep version-sensitive SDK imports in the adapter and check
them on every upgrade.

### MCP, tool search and codemode

`builtin:mcp` is a selection key: the adapter substitutes Shepherd's factory for Pi's MCP client.
`--no-mcp` or a missing `SHEPHERD_MCP_EXECUTABLE` disables it. `ShepherdSessions/MCP/ThreadMCP.swift`
watches configuration and runs the thread's servers. MCP sign-ins are separate from model-provider
accounts. `Shepherd --tools-mcp` is the opposite direction: Shepherd's tools for an MCP client.

Keep secrets out of the derived `mcp.json`: use literals, environment references or supported Keychain
references, never `!` command expressions. Test credential scope, insecure-HTTP rejection, live
configuration changes and process cleanup through the native path (start with `ThreadMCPTests` and
`ThreadMCPStdioTests`), not Pi's CLI.

`shepherd-status.ts` runs Pi's codemode with direct model calls disabled, a five-minute deadline and 128
tool calls per script; bare `builtin:codemode` stays excluded. Settings ▸ Pi ▸ Context and tools controls
codemode, and a space can override it in `.shepherd/settings.json`; changes apply at the next start. See
[context budget](context-budget.md#deferred-tools) for deferred tools.

### Model catalog and sign-in

The host runs `PiLaunch.refreshModels` at startup and daily (`update --models` only, never a package
update); a changed `models-store.json` invalidates the host's cache. `Extensions/shepherd-sign-in.mjs`
finds sign-in methods from enabled providers without starting a conversation. Sign-out uses the
credential store without loading extensions, so a broken one can't block removing a login.

### Usage and balance from provider extensions

Pi has no usage API. The sign-in bridge (`{"type":"usage"}`) reads a provider extension's `usage(auth)`
hook. An extension can report for a provider it doesn't own by emitting `shepherd:usage` while it loads:

```ts
export default pi => {
  pi.events.emit("shepherd:usage", {
    provider: "deepseek",
    async usage(auth) {
      const response = await fetch("https://api.deepseek.com/user/balance", {
        headers: { Authorization: `Bearer ${auth.apiKey}` },
      });
      const info = (await response.json()).balance_infos?.[0];
      return info && { balance: { amount: Number(info.total_balance), currency: info.currency } };
    },
  });
};
```

`auth` is Pi's resolved request auth (`apiKey`, `headers`). The hook returns
`{ windows?: [{ name, usedPercent, resetsAt? }], balance?: { amount, currency, label? } }`. The bridge
keeps four windows at most, clamps percentages, masks the provider's key and drops a hook that throws or
exceeds 10 seconds. `Extensions/shepherd-usage.mjs` supplies Anthropic and OpenAI Codex readings.

## What ships

| Path in `Contents/` | Contents |
| --- | --- |
| `Helpers/node` | Node's published `darwin-arm64` binary, never stripped |
| `Helpers/ShepherdComputerUse.app` | Background app with the arm64 slice of the pinned `cua-driver` |
| `Resources/pi-engine/` | Pi's manifest, `dist/` (SDK, CLI, `bundle/`, themes, assets), README, docs, examples, changelog, licenses and notices |
| `Resources/pi-engine/node_modules/` | Locked dependencies; no esbuild, optional platform packages, TUI native addons or QuickJS side modules |

## The pin and staging

`python3 scripts/pi_engine.py stage` reads `scripts/pi-engine-pin.json` and checks Node, the driver and
every npm tarball against pinned checksums. Installed modules must match Pi's non-optional production
dependencies except esbuild. For versions without a published shrinkwrap, the pin's `lock` names a file
in `scripts/pi-engine-lock/` by SHA-256.

Staging extracts files without npm or package scripts and rejects links, devices, traversal and multiple
roots. `verify_sdk` checks `sdkSha256` (all staged SDK paths and contents, except `NODE-LICENSE`), the
stock manifest, required entries and versions, and rejects native code and unpinned modules. A pin with a
patch or bundler is invalid. `.build/pi-engine` is replaced only after verification.

Downloads are cached in `.build/pi-engine-cache`; `--offline` needs a complete cache. A transient failure
is tried at most three times in total; a checksum failure is never retried.

Extension CI uses `python3 scripts/pi_engine.py stage-sdk --out DIR` (the same package without Mac
helpers, into an empty directory; set `PI_PACKAGE_DIR` to it). It does not replace full staging for Xcode
or release checks.

## Upgrading and testing

1. Update the pin from `https://nodejs.org/dist/vX.Y.Z/SHASUMS256.txt` and
   `https://registry.npmjs.org/<name>/<version>` (`dist.integrity`). Check Pi's `engines`. Refresh the
   lock from `https://pi.dev/api/installer/releases/<version>/package-lock.json` and its hash, preserving
   nested install locations. Review `MODULE_KEEP` and `MODULE_REQUIRED`.
2. Recalculate `sdkSha256` from reviewed inputs: call `pi_engine.build_sdk` with the pin and verified
   `download_sdk` results, then pass `sdk_digest` a map from each relative path to the lowercase SHA-256
   hex digest of that file's bytes. Don't bless a modified installation.
3. Run the commands below and [build the app](build-and-run.md). Compare RPC replies, events and
   saved-session behavior with the previous pin, exercising the adapter as well as upstream canaries.

```bash
python3 scripts/pi_engine.py check-pin
python3 -m unittest discover -s Tests/Release -p test_pi_engine.py
python3 scripts/pi_engine.py stage
SHEPHERD_ENGINE_SMOKE=.build/pi-engine \
  python3 -m unittest discover -s Tests/Release -p test_pi_engine_sdk.py
PI_PACKAGE_DIR="$PWD/.build/pi-engine/Resources/pi-engine" NODE="$PWD/.build/pi-engine/Helpers/node" \
  python3 scripts/node_tests.py all
SHEPHERD_ENGINE_SMOKE=.build/pi-engine scripts/check.py ShepherdSessionsIntegrationTests EngineSmokeTests
SHEPHERD_ENGINE_SMOKE=.build/pi-engine scripts/check.py ShepherdSessionsIntegrationTests EngineThreadTests
```

`EngineSmokeTests` covers the real launcher, isolation, extensions, catalog and signing;
`EngineThreadTests` goes through `SessionServer`. Test managed installations separately if that path
changes.

## The Xcode phase

Xcode's Resources phase copies the staged `pi-engine` folder. The sandboxed “Embed pi engine” phase checks
the staged pin, then copies node and the driver to `Contents/Helpers` and signs them when the build
signs. Neither downloads. Its file lists omit SDK paths because thousands would exceed `sandbox-exec`'s
argument limit. A stale pin needs restaging; an adapter-only change needs only an app rebuild.

## Signing

V8 needs `com.apple.security.cs.allow-jit` under the hardened runtime (`App/Engine.entitlements`).
`scripts/sign-engine.sh` signs Node with it, identifier `node`, arm64 only; `scripts/sign-app.sh` calls
it. The driver is signed ad hoc at staging and again by the build, without entitlements. Ad-hoc Dev
builds don't exercise the hardened runtime; the smoke test signs a scratch copy to check it.
`release.py verify-app` checks the engine before signing.
