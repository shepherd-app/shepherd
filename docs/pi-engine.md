# The Pi engine

> Read when you change, stage or debug Pi or how Shepherd launches it.

Standard Mac builds bundle Node and the stock npm Pi SDK, including Pi's official bundle.
Shepherd neither edits the published JavaScript or manifest nor rebuilds the bundle. The app
supplies its own adapter in `Extensions/shepherd-pi/`. **Change Shepherd behavior there or in
Swift, not in the staged package.** Running Pi's CLI directly tests upstream Pi, not a thread.

This is still a bundled release. The [private managed Dev build](build-and-run.md) instead
resolves active runtime installations under `<support>/harnesses` and uses the same Shepherd
adapter for Pi. That's a separate test path, not a production update feed. Neither runtime
location is the data directory (`<support>/pi` or `<support>/kestrel`). Kestrel runs separately,
using the linked Swift runtime in standard builds and `Helpers/kestrel` in managed Dev.

## Launch and ownership

`BundledPiEngine` locates Node and the package. `PiHome.install` writes the private `bin/pi`
launcher and `bin/shepherd-pi/` adapter from app resources. `PiLaunch` uses that launcher, not
`pi` on PATH. With a packaged engine the launcher runs Node on `shepherd-pi/cli.mjs`; a test
CLI override owns its own entry point. See [environment](environment.md) for the launch pins
and what the model's shell gets back.

`main.mjs` imports the modular SDK (`dist/index.js`) and composes session services. Before
import it points `PI_PACKAGE_DIR` at a temporary package root with a `.shepherd` configuration
and links to the stock resources. It restores the stable package path for prompts and helpers.
The **published** manifest still says `.pi`. `PI_CODING_AGENT_DIR` points at Shepherd's own
home. Project discovery uses approved `.shepherd/` resources, not standalone Pi's `.pi/`;
the host passes `--no-approve` for the home folder. Don't copy configuration from `~/.pi/agent`.

| Change | Owner |
| --- | --- |
| Launch, home, settings, extension selection and thread lifecycle | `PiLaunch`, `PiHome`, `StatusExtension`, `SessionServer` and `RPCSession` in `ShepherdSessions` |
| RPC and extension UI | `rpc.mjs` handles framing, startup UI answers, command dispatch, events and shutdown. `main.mjs` binds the session-specific commands. |
| Skills and prompt templates | `resources.mjs` and `resource-watch.mjs` select and observe sources. The host requests `refresh_skills` at an idle boundary; this isn't an extension or settings reload. |
| History and compaction | `history.mjs` serves paged `get_messages`, image references and `get_image`. It can release summarized payloads from memory and hydrate them from the saved file. Windowed summaries use Pi's compaction hook. |
| Recovery | `recovery.mjs` validates checkpoint and restart grants and records receipts. The host authorizes continuation. Inspecting recovery or opening a session must not run a turn. |
| Models and credentials | `provider.mjs` composes the model runtime, guards configuration expressions, handles brokered worker auth and bounds idle streams. Sign-in, vision and loop helpers use its helper runtime. |
| External MCP servers | `mcp.mjs` registers Pi tools and `/mcp`; `Shepherd --thread-mcp` runs the native client. See below. |

These are Shepherd contracts, not additional exports or RPC methods in stock Pi. Use Pi's
extension imports rather than loading another copy of the core by file path in a thread
extension. Keep version-sensitive SDK imports in the adapter and check them on every upgrade.

### MCP, tool search and codemode

The host decides whether a launch enables `builtin:mcp`. That's a selection key: the adapter
substitutes Shepherd's factory for Pi's built-in MCP client. `--no-mcp` or a missing
`SHEPHERD_MCP_EXECUTABLE` disables it. `mcp.mjs` starts the executable with `--thread-mcp`
and exchanges tool definitions, calls, cancellations and results over pipes.

`ShepherdSessions/MCP/ThreadMCP.swift` watches configuration and manages the thread's servers.
Look in `KestrelMCP`, `NativeMCP`, `NativeMCPHTTP` and `KestrelMCPCredentials` for shared
selection, transport and credential handling. Settings also uses native MCP for packaged
engines. MCP sign-ins are distinct from model-provider accounts. `Shepherd --tools-mcp` is the
opposite direction: it exposes Shepherd tools to an MCP client.

Keep secrets out of the derived `mcp.json`. Use literal values, environment references or
supported Keychain references, not `!` command expressions. An explicit stdio server command
is distinct from a configuration value. Test credential scope, insecure HTTP rejection, live
configuration changes and process cleanup through the native path, not just Pi's CLI.
Start with `ThreadMCPTests` (tool selection, scoped sign-in and HTTP credentials) and
`ThreadMCPStdioTests` (a running server changes its tool list).

Pi still supplies tool search and the QuickJS codemode executor. `shepherd-status.ts` uses
`createCodemodeExtension` with direct model calls disabled, a five-minute deadline and a
128-call limit. The bare `builtin:codemode` stays excluded. See [context budget](context-budget.md)
for deferred tools. Settings ▸ Pi ▸ Context and tools controls codemode; a space can override
it in `.shepherd/settings.json`. Changes apply at the next start or restart.

### Model catalog and sign-in

The host schedules `PiLaunch.refreshModels` at startup and daily. The launcher allows
`update --models`, not a package update. The adapter asks the model runtime to refresh the
catalog; a change to `models-store.json` invalidates the host cache for pickers and new agents.
`EngineSmokeTests` uses a local stand-in for pi.dev to exercise this path.

`Extensions/shepherd-sign-in.mjs` runs on the engine's Node. It discovers authentication methods
from enabled providers without starting a conversation. Sign-out uses the credential store
without loading extensions, so a broken extension needn't block removing a login.

### Usage and balance from provider extensions

Pi has no usage or balance API. Shepherd's sign-in bridge (`{"type":"usage"}`) reads a
provider extension's `usage(auth)` hook. An extension can also report for a provider it doesn't
own by emitting `shepherd:usage` while it loads. Pi itself ignores both.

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

`auth` is Pi's resolved request auth (`apiKey`, `headers`; OAuth refreshes as for a request).
The hook returns `{ windows?: [{ name, usedPercent, resetsAt? }], balance?: { amount, currency,
label? } }`. The bridge keeps at most four windows, clamps percentages to 0–100, shortens text,
masks the provider's own key and drops a hook that throws or takes more than 10 seconds.
`Extensions/shepherd-usage.mjs` supplies Anthropic and OpenAI Codex readings when the bridge
sets `SHEPHERD_USAGE_EXTENSION=1`. Inactive saved accounts use their stored credential without
refresh; a returned reading and `email` are saved with the account.

## What ships

| Path in `Contents/` | Contents |
| --- | --- |
| `Helpers/node` | Node's published `darwin-arm64` binary, never stripped |
| `Helpers/ShepherdComputerUse.app` | Background app with the arm64 slice of the pinned `cua-driver` release |
| `Resources/pi-engine/package.json` | Pi's manifest, including its exports and `piConfig` |
| `Resources/pi-engine/dist/` | Modular SDK and CLI, official `bundle/`, themes, interactive assets and HTML export templates |
| `Resources/pi-engine/README.md`, `docs/`, `examples/`, `CHANGELOG.md` | References for Pi's system prompt |
| `Resources/pi-engine/node_modules/` | Locked dependencies with nested versions; no esbuild, optional platform packages, TUI native addons or QuickJS side modules |
| `Resources/pi-engine/LICENSE`, `NODE-LICENSE`, `THIRD-PARTY-NOTICES` | Pi, Node and third-party notices |

## The pin and staging

`python3 scripts/pi_engine.py stage` uses `scripts/pi-engine-pin.json` and the Python standard
library. It checks Node's `SHASUMS256.txt` and archive SHA-256, the driver archive SHA-256,
and npm tarballs against their SHA-512 integrity. The installed module locations must match
Pi's non-optional production dependencies except esbuild. For versions without a published
shrinkwrap, `lock` identifies the release lockfile in `scripts/pi-engine-lock/` by SHA-256.

Staging extracts selected files without npm or package scripts. It rejects links, devices,
traversal and multiple archive roots. `sdkSha256` covers the paths and contents of the staged
SDK tree, including dependencies and generated notices, excluding `NODE-LICENSE`.
`verify_sdk` checks that digest, the stock manifest, required entries and module versions,
and rejects native code and unpinned modules. A pin with a patch or bundler is invalid.
Staging verifies the new tree before replacing `.build/pi-engine`.

Downloads are cached in `.build/pi-engine-cache` and reused only while they match the pin.
`--offline` requires a complete cache. Uncached downloads retry transient connection, DNS,
short-read and HTTP 408/429/500/502/503/504 failures up to three attempts total, starting from
byte zero. The 60-second socket timeout isn't a whole-transfer deadline. A checksum failure
doesn't retry; only a verified download replaces a cache entry.

For extension CI, `python3 scripts/pi_engine.py stage-sdk --out DIR` stages the same verified
package into a new or empty directory without the Mac helpers. Set `PI_PACKAGE_DIR` to that
directory. This isn't a substitute for staging the full engine for Xcode or release checks.

## Upgrading and testing

1. Update the pin from Node's `https://nodejs.org/dist/vX.Y.Z/SHASUMS256.txt` and npm's
   `https://registry.npmjs.org/<name>/<version>` (`dist.integrity`). Check Pi's `engines`.
   Refresh the lock from `https://pi.dev/api/installer/releases/<version>/package-lock.json`
   and its hash. Preserve nested install locations. Review `MODULE_KEEP` and `MODULE_REQUIRED`
   against the new runtime imports and assets.
2. Recalculate `sdkSha256` from the reviewed inputs: use `pi_engine.build_sdk` with the pin
   and verified `download_sdk` results, then `sdk_digest` on the map of relative paths to
   lowercase SHA-256 hex digests of those bytes. Don't bless a modified installation.
3. Run the staging and package guards below. Build the app following [build and run](build-and-run.md).
   Exercise the adapter as well as the upstream canaries; compare RPC replies, events and
   saved-session behavior with the previous pin. See [testing](testing.md) for isolation and CI.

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

The SDK check imports peers and creates and disposes a session. `Tests/Extensions` separates
stock assumptions from adapter behavior: look for `stock-resources`, `stock-provider`,
`shepherd-pi-rpc`, `shepherd-pi-recovery` and `history-adapter`. `EngineSmokeTests` exercises
the real launcher, resource isolation, extensions, catalog and signing; `EngineThreadTests`
goes through `SessionServer`. Test managed installations separately when that path changes.

## The Xcode phase

Xcode's Resources phase copies `.build/pi-engine/Resources/pi-engine` as a folder resource.
The sandboxed “Embed pi engine” phase checks `pin.json`, copies Node and the driver to
`Contents/Helpers` and signs Node when the build signs. Neither phase downloads. The script
file lists cover the helpers and stamp rather than thousands of SDK paths, which would exceed
macOS's argument limit for `sandbox-exec`. Missing inputs or a stale pin require restaging.
An adapter-only change requires rebuilding the app, not changing the SDK digest.

## Signing

V8 needs `com.apple.security.cs.allow-jit` under the hardened runtime (`App/Engine.entitlements`).
`scripts/sign-engine.sh` signs Node with that entitlement under the identifier `node` and
refuses slices other than arm64. `scripts/sign-app.sh` calls it for `Contents/Helpers/node`.
The driver is signed ad hoc at staging and signed again by the build without entitlements.
Ad-hoc Dev builds don't exercise the hardened runtime; the smoke test signs a scratch copy to
check it. `release.py verify-app` checks the engine before signing.
