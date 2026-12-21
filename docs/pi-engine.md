# The pi engine

> Read when you change, stage or debug the bundled pi engine or how Shepherd launches it.

This page covers the Pi harness. Standard Mac builds bundle the official Node binary, Pi's CLI
and modular SDK. Pi threads and Pi-backed helpers use the launcher in Shepherd's own Pi home,
not `pi` on the user's PATH. The Pi sign-in bridge imports `index.js` on that Node. Kestrel
threads use a separate Swift runtime, not the Pi launcher or Pi extensions.

In the [private managed Dev build](build-and-run.md), `PiSetup.resolve` looks for Pi and Node
in the active installation under `<support>/harnesses` instead of the app. Kestrel likewise
runs the active `Helpers/kestrel` rather than Shepherd's executable. Runtime installs are
separate from the harnesses' data in `<support>/pi` and `<support>/kestrel`.

## What ships

| Path in `Contents/` | What |
| --- | --- |
| `Helpers/node` | Node for `arm64` only (Shepherd runs on Apple silicon only), Node's release binary as published. Never stripped |
| `Helpers/ShepherdComputerUse.app` | The computer-use driver for Settings ▸ Experiments ▸ Computer use: the `arm64` slice of the pinned `cua-driver` release (MIT, noticed in `THIRD-PARTY-NOTICES`) in a background app bundle, so the service each thread starts can draw the agent's cursor. Staging signs it ad hoc; the build signs it with Shepherd's identity and no entitlements |
| `Resources/pi-engine/package.json` | pi's, with its version and config-dir name |
| `Resources/pi-engine/dist/` | Pi's modular CLI at `cli.js` and SDK at `index.js`, and `bundle/`, rebuilt at staging from the patched modular files ([The bundled entry](#the-bundled-entry)) |
| `Resources/pi-engine/dist/modes/interactive/{theme,assets}/`, `dist/core/export-html/` | the themes, interactive assets and export templates pi finds beside the bundle |
| `Resources/pi-engine/README.md`, `docs/`, `examples/`, `CHANGELOG.md` | what pi's system prompt points the model at |
| `Resources/pi-engine/node_modules/` | Pi's pinned SDK dependency tree, retaining nested versions. No esbuild, optional platform packages, TUI native addons or QuickJS side modules |
| `Resources/pi-engine/LICENSE`, `NODE-LICENSE`, `THIRD-PARTY-NOTICES` | pi's MIT notice, Node's licence verbatim, and the packages the bundle compiles in |

Nothing lives in `Contents/MacOS` (the release strips everything there), and no path matches pi's
install-method detection (`/node_modules/`, `/npm/`, …, above the entry), so pi never offers to
update itself. esbuild and its platform packages never ship. Chord's root and `context` exports
work without esbuild; its separate bundler API is not supported by this engine.

`BundledPiEngine` (ShepherdSessions) finds this layout in an app and gives the command prefix,
the package directory and pi's version.

## The pin and staging

`scripts/pi-engine-pin.json` pins Node (version, and the SHA-256 of its `darwin-arm64.tar.xz`), the
computer-use driver (version, and the SHA-256 of its universal release archive) and
Pi and its SDK modules by install location, version, registry tarball and `sha512` integrity, and
the bundler that rebuilds pi's bundle (`bundler`: `esbuild-wasm`, the same way).

`python3 scripts/pi_engine.py stage` (stdlib only):

1. Downloads Node's `SHASUMS256.txt` and checks it lists the pinned archive with the pinned
   hash, then the archive, checked against the pin.
2. Downloads Pi's and the modules' tarballs, checked against their integrity. The module set must
   match Pi's non-optional production shrinkwrap entries, except esbuild. Pi stopped publishing
   `npm-shrinkwrap.json` after 1.0.0, so the pin's `lock` names pi.dev's release lockfile for the
   pinned version (`scripts/pi-engine-lock/`, checked by SHA-256), which stands in for it. Each
   module's version and any integrity recorded in it must match. Scoped packages have distinct cache keys.
3. Unpacks with `tarfile`: no npm, and no package script ever runs. Links, devices, traversal and
   multiple archive roots are refused. Named roots used by `@types` packages are supported.
4. Sets the staged package's `piConfig` to `name: "pi", configDir: ".shepherd"`. Pi reads this
   manifest at runtime for project resource discovery; keeping `name` preserves `PI_*` environment
   names. Projects discover settings, skills, prompts, themes, extensions, system prompts
   and MCP in `.shepherd/` only: the pinned patches make `getProjectConfigDirs` return
   `.shepherd` alone, so a project's `.pi/` (standalone pi's folder) is never read, and
   Shepherd's own extensions hand pi only the space's `.shepherd/` resources. Relative settings
   paths use the selected settings file's folder. Both SDK and bundled child CLI use the same
   discovery. There is no trust step: every launch passes `--approve` (the home folder
   `--no-approve`), and a space's `.shepherd/agents` subagent profiles load beside Shepherd's
   own, overriding a profile of the same name.
   Shepherd is isolated from standalone pi: its global agent home is always `<support>/pi`
   (`PI_CODING_AGENT_DIR` is pinned there on every launch, terminals blank it), it never reads
   `~/.pi/agent` or a project's `.pi/`, and nothing is copied from either; what is already in
   Shepherd's home is its own. Terminal pi is unchanged. Verification rejects
   an engine with a different primary project directory or application name.
5. Applies the [pinned patches](#pinned-runtime-patches) and rebuilds `dist/bundle` from the
   patched files ([The bundled entry](#the-bundled-entry)).
6. Keeps the files above (Node's binary as it comes), writes the licences, and swaps the tree
   into `.build/pi-engine` whole.
7. Verifies the result the way `release.py verify-app` does.

Downloads are cached in `.build/pi-engine-cache` and reused only while they still match the pin,
so a second stage is offline (`--offline` insists on it). Each uncached URL gets at most three
attempts, each using a 60-second timeout for blocking socket operations. Only timeouts,
dropped/refused connections, reported incomplete HTTP bodies, temporary DNS failures and HTTP
408/429/500/502/503/504 retry, immediately.
Every retry truncates the partial download and starts from byte zero; only a verified complete file
atomically replaces the cache entry. Failure cleans up the partial and preserves any existing entry.
Checksum mismatches, `--offline` cache misses, missing archives, permanent HTTP/DNS/TLS errors and
filesystem failures do not retry. Download errors name the pinned public URL and attempt out of three.
The socket timeout is **not a whole-transfer deadline**: a progressing transfer can take longer,
and DNS resolution is not bounded by the socket timeout. The CI/release build workflow's 60-minute
job timeout remains the outer bound. Nothing is written outside the repo's `.build`.

**Bumping the pin:** take the `darwin-arm64` archive's SHA-256 from
`https://nodejs.org/dist/vX.Y.Z/SHASUMS256.txt` (Node 24 LTS or a later even line; pi's
`engines` is checked at staging), and each package's `dist.integrity` from
`https://registry.npmjs.org/<name>/<version>`. The module versions must match the release lockfile (`https://pi.dev/api/installer/releases/<version>/package-lock.json`).
Then stage, build, and run the smoke test.

A new Pi can need modules the old one didn't. Update the locked SDK dependency tree as well as
bundle runtime files (`MODULE_KEEP`, `MODULE_REQUIRED`). Run the SDK check against the staged
engine, not an npm install, then the extension tests, `EngineSmokeTests` and `EngineThreadTests`
(docs/testing.md › Rules, Opt-in runs). Compare the real engine's RPC replies and events with the last pin's.

## Extension SDK

Shepherd ships the modular SDK and its locked dependencies alongside the CLI bundle. Native
child extensions and isolated extension tests import these modules without relying on an
external subagent package. The launcher is unchanged.

```bash
SHEPHERD_ENGINE_SMOKE=.build/pi-engine \
  python3 -m unittest discover -s Tests/Release -p test_pi_engine_sdk.py
```

This check imports the host peers and creates/disposes a session. CI runs it after staging;
release runs it against the signed app before notarization. An old bundle-only engine fails
with `ERR_MODULE_NOT_FOUND`.

## Pinned runtime patches

`scripts/pi-engine-patches/skills.json` is a narrowly scoped, tracked patch to pi 1.10.0's readable
modular resource loader, package discovery, agent session and RPC mode, plus the small native
watcher source `skill-watch.js`. It also removes command-based configuration value resolution
from the modular runtime and SDK bundle, and finishes MCP's owned process group when its server
leader closes, including descendants that ignore SIGTERM. MCP shutdown also closes clients still
initializing or listing tools, without waiting for their request timeout. The MCP fixes cover the
modular runtime, pinned stdio dependency and bundled SDK. RPC input starts before extension
initialization finishes so startup UI answers can get through; all other commands wait for
initialization. MCP's OAuth store keys a server the global `mcp.json` doesn't name by the space in
`SHEPHERD_MCP_SPACE` (a space's parent when it has one, the owning space for a worktree), so two spaces
can sign the same server name and URL into different accounts; a space takes over its old unscoped
sign-in. MCP OAuth (sign-in, code exchange and refresh, in pi-mcp's flow) refuses a server
on plain `http://`, or an authorization server advertising an `http://` authorization, token or registration
endpoint, before it registers, opens a page or sends a token: "<host> uses an insecure http:// address. Sign-in
needs https://." Loopback (`localhost`, `127.0.0.0/8`, `::1`) is exempt, and servers without sign-in still
connect over http. `mcp-insecure-sign-in.test.mjs` covers it. pi-mcp's Streamable HTTP transport likewise never attaches a credential (a sign-in saved before that refusal, or an `auth.provider` token) to a
non-loopback `http://` server: the connection fails with the same words plus "Change the server's address to
https://, or sign out of it.", which Settings ▸ MCP servers shows on the row and a tool call reports.
A credential header written into `mcp.json` (`Authorization`, `Proxy-Authorization`, `Cookie`, or any name
containing "token", "key", "secret" or "auth", such as `X-API-Key`; environment-interpolated values too) gets the
same refusal before any request, ending "…or remove its <name> header." Other headers still go over http.
`mcp-insecure-credentials.test.mjs` covers both. Its hash is recorded in the engine pin.
The same patch adds message-free checkpoint recovery to the readable SDK, RPC and bundled SDK/CLI.
`checkpoint-recovery.js` owns validation and append-only receipts; its declaration file describes
that SDK contract. This is a Shepherd patch, not a claim that unpatched upstream Pi exposes recovery.
It reuses Pi's provider-context omission. Empty assistant completions (including thinking-only
and whitespace-only responses) use Pi's existing automatic retry budget and abortable backoff:
three additional requests by default, to the same chosen model and provider. No user message is
invented, and completed tool results stay in context. Stop, disabled retries, authentication,
quota and context-limit errors remain terminal. Recovery never resumes automatically on restart.

Checkpoint seals validate the configured prompt separately from the extension-adjusted run
prompt. Unchanged guidelines can be restored for a manual retry without treating their cleanup
after a failed run as a user configuration change. Real prompt, model, thinking, tool and
session changes, plus uncertain tool execution, still reject recovery.
Staging verifies the pi version, full original file hashes, unique replacement anchors and final
file hashes; verification also checks the shipped patched files. A source, patch or pin mismatch
fails closed. The Linux extension-test job applies the same verified patches to its isolated npm
install with `pi_engine.py patch-package`; it accepts an already-patched cache only when hashes match.
Update the patch hash in the pin and restage whenever the patch changes, so Xcode's
existing pin stamp cannot reuse an older unpatched engine.

The patch also adds image references to RPC history (`history-images.js`). `get_messages` with
`images: "refs"` replaces each saved image's base64 with its SHA-256, byte count and header pixel size,
and `get_image {sha256}` answers one image's `{ mimeType, data }` from the saved branch. Without the
flag `get_messages` is unchanged. A long design session's renders had made its history one record
over the host's 256 MiB limit, so the agent never became ready. `history-images.pi.test.mjs` covers
png, gif, jpeg and webp headers, a mislabelled image and an unknown hash.

`get_messages` with `maxBytes` answers the history in pages (`historyPage` in the same file): the messages of the
branch entries after the one `after` names, up to about `maxBytes` of JSON and at least one entry, with `next` naming
the last entry sent while more remain, or `history_changed` when `after` left the branch. The host asks for pages of
an eighth of its record limit and joins them into one history. A 23-hour thread's history was 270 MB in one record
(OpenAI's encrypted reasoning was half of it), so it never became ready. `history-images.test.mjs` checks pages join
up to the whole answer.

The patch also releases summarized payloads after a compaction (`compaction-memory.js`, wired into
`session-manager.js`). Upstream keeps every entry of a session in memory for the life of the process, so a
multi-day thread's image bytes, tool output and thinking signatures grow pi to about 1.2 GB even after
compactions have summarized them away from model context, and restarting reloads the same file whole. Once a
compaction lands, and on load after the latest one, the entries it summarized are replaced in memory by
skeletons: identity, tree links, role, provider/model, usage and tool-call ids and names stay; message
content, images, thinking blocks and older summaries go. The session file is untouched and stays the source of
the full entries. Readers that need a payload read hydrated copies back from the file (`getHydratedEntries` /
`getHydratedBranch` on the manager, never installed in place of the skeletons): RPC history whole and paged
(the page resolver loads each stripped payload once per page), `get_image`, `get_entries`, `get_tree`, the
recovery transcript and the restart-recovery fence, fork selection, and Shepherd's own
`shepherd-children` snapshot, `shepherd-panes` read and namer. Tree navigation installs the target branch's
payloads back from disk (except what its own latest compaction summarizes) and re-releases them on the way
back, and a branch summary is generated from hydrated copies. Session files are written only from hydrated
entries: `_rewriteFile`, the first-flush write and `createBranchedSession` refuse rather than write a
skeleton. In-memory sessions are never stripped, because there is no file to reload from. State entries
(custom records, labels, model/thinking changes, usage, context edits) are never stripped, so the
`shepherd-children` and goal restore scans are unaffected. `compaction-memory.pi.test.mjs` covers the guard
(retained entry payload bytes stay bounded after repeated compactions; it fails on unpatched pi) and the
flows above on both the modular and bundled entrypoints.

The patch also bounds a model request that goes quiet (`stream-idle.js`, wrapped around the provider stream in
`sdk.js`). pi's `httpIdleTimeoutMs` (default 5 minutes) counts bytes, so a
provider that holds a stalled response open with keep-alives (Anthropic's `ping` events) never tripped it and the turn
stayed working for hours. The wrapper counts pi's own stream events, and after `retry.provider.timeoutMs` (by default
`httpIdleTimeoutMs`) without one it aborts the request and ends it with a "timed out" error, which pi's automatic retry
and the thread's failed-turn state already handle. `disabled` turns it off; Stop still ends as aborted.
`stream-idle.pi.test.mjs` covers both entrypoints, API key and subscription streams.

The same wrapper wraps the request's fetch. When a connection fails before any response, the provider SDKs
replace the reason with a bare "Request timed out." or "Connection error." (the Anthropic SDK drops the undici
cause entirely on its timeout path), leaving connect timeouts, DNS failures, resets and header stalls
indistinguishable in the session file and the logs. The wrapped fetch keeps the deepest cause, and a
pre-response failure's message gains the endpoint host, the elapsed time and that cause — "Request timed out.:
couldn't reach api.anthropic.com after 60s (UND_ERR_CONNECT_TIMEOUT: …)" — with the original generic words
first, so retry classification is unchanged. A request the idle timer ends is named the same way once its
aborted fetch lands. Only a failure before the first stream event is enriched; HTTP errors and mid-stream
failures stand as they are. The host logs these failures beside the thread's error, and the error card reads
the suffix into its "Couldn't reach …" line. `provider-failure.test.mjs` covers the wrapper over stub
servers; `stream-idle.pi.test.mjs` covers it through a real provider stream.

The patch supplies `refresh_skills`, native file observation and the `skills_changed` /
`skills_watch_error` RPC events, covering prompt templates as well as skills. The host coalesces dirty state and refreshes immediately at an
idle boundary, without periodic requests. It does not
reload extensions, tools, providers or settings. The same watcher also reloads the built-in MCP extension's
`mcp.json` servers in a running session. Host launches go through `PiLaunch` and
`BundledPiEngine.entryPath`, the bundled `dist/bundle/cli.js`: agents, catalog, MCP and print launches
run the bundle staging rebuilt from the patched modules ([The bundled entry](#the-bundled-entry)). The checkpoint-recovery helper also exposes `get_restart_recovery` / `resume_session` for
host-authorized restart continuation. Both SDK variants continue the existing session without
synthetic user/custom messages; a durable accepted receipt precedes any provider call. Incomplete
or unhandled failed tool evidence and unknown accepted operations since the latest explicit user
input refuse continuation; a Shepherd hook's own row (`shepherd.hook`) after the boundary does not. Old receipts remain unknown after new input; they are never replayed.
This does not relax manual Continue's failed-turn executable seal.

Native children launch `dist/bundle/cli.js` too, and SDK-only sign-in and
definition-discovery imports use `bundle/index.js`. Provider behavior comes from Pi and
separately installed provider extensions. Settings sign-in discovers interactive authentication
methods from the home's enabled providers, without starting a conversation or running session
event handlers. Sign-out uses Pi's credential store without loading extensions, so a broken
extension cannot prevent removing a saved login.

### Usage and balance from provider extensions

Pi has no usage or balance API, so Shepherd adds a convention its sign-in bridge reads
(`Extensions/shepherd-sign-in.mjs`, `{"type":"usage"}`). A provider an extension registers may
have `usage(auth)`. An extension can also report for a provider it doesn't own, such as a
built-in's API key, by emitting `shepherd:usage` while it loads. Pi itself ignores both.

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

`auth` is Pi's resolved request auth for the provider (`apiKey`, `headers`; an OAuth login is
refreshed as a request would be). The hook returns `{ windows?: [{ name, usedPercent, resetsAt? }],
balance?: { amount, currency, label? } }`. The bridge keeps at most four windows, clamps percentages
to 0–100, cuts words short, masks the provider's own key out of them, and drops a hook that throws
or takes more than 10 seconds. Sign-in reads usage when it opens; a paired device's provider list
reads it again once it is five minutes old. Shepherd reads no provider's usage itself: Anthropic's and OpenAI Codex's come from
`Extensions/shepherd-usage.mjs`, a provider extension like any other that only the bridge loads
(Settings ▸ Pi ▸ Subscriptions ▸ Subscription usage; `SHEPHERD_USAGE_EXTENSION=1` switches it on). A
usage request also lists each saved account that isn't active (`accounts`); the hook gets that
account's stored credential as it is, never refreshed, and a reading and `email` it returns are
saved with the account. Rows show the fullest window and the balance
("Credit $18.40"); a three-letter ISO currency is formatted as money, any other unit as a number and its word.

Configuration values beginning with `!` never execute a command. MCP env, headers, OAuth
client secrets and model credentials must use literal values or environment-variable references;
Shepherd's own MCP translation also supports Keychain references. Explicit MCP stdio commands
remain available. `config-command-values.test.mjs` verifies the pinned resolver patch against
both upstream and staged Pi; `mcp-parent.pi.test.mjs` checks real bundled MCP startup rejects
command values in global, project and inherited config.

`EngineSmokeTests` runs trust, busy preflight, Stop and prompt/history/extension-preservation
checks from `Tests/Extensions/engine-live-skills.mjs`, including CLI, loaded local-package and
extension-provided paths and their collision precedence against project and global skills,
native-event delivery for missing/replaced roots and symlink targets, and watcher cleanup.
`EngineThreadTests` proves a real existing
thread's menu follows additions, edits and removals. Existing smoke tests also cover the bundled
launch, TypeScript extensions, MCP, catalogs, launcher inheritance and hardened signing.

## The bundled entry

The patches edit pi's readable modular files only. Staging then rebuilds `dist/bundle` from them
(`scripts/pi-engine-bundle.mjs`), which is how pi builds its published bundle: its
`build-coding-agent-bundle.mjs` bundles the tsc output, with the monorepo's paths moved to the
installed package layout. It runs on the pinned Node with the pinned `esbuild-wasm` (pi's own esbuild
version, WebAssembly, so nothing native runs), takes about 5 seconds, and its output is the same
on every run. esbuild never ships. Built from unpatched files, it matches pi's published bundle but for
identifier numbering, module path labels and `supports-color`, an optional package the monorepo had installed. So a patch
needs no twin in a minified chunk, and an engine update ports each edit once.

The bundler reports which package files each output was built from. Staging fails if a patched
runtime file isn't among them (`engine patch misses the bundle`), so a patch can't reach only the
modular copy. `patch-package` rebuilds the test install's bundle the same way, on the test's
`node`. A pin with patches and no bundler is refused.

Under the bundle, pi hands an extension its own modules for `@earendil-works/pi-coding-agent`,
`pi-ai`, `pi-agent-core`, `pi-tui` and `typebox` (`dist/core/extensions/virtual-modules.js`), so pi
and Shepherd's extensions share one core. An extension never imports pi's code by a path into its
package: that would load a second copy of pi's core beside the bundle, with its own settings, package
and skill state. The patch exports `loadPromptTemplates` and `expandPromptTemplate` from pi's index for
`shepherd-cli.ts`, which used to import `dist/core/prompt-templates.js`. `one-core.pi.test.mjs` runs a
thread's extensions in the bundle and fails on any module loaded from pi's modular `dist/` or its own
packages in `node_modules`, and on an extension that imports pi's code by path.

Every pi Shepherd starts runs the bundled CLI (`BundledPiEngine.entryPath`, `pi_engine.ENTRY`), as pi's
own `pi` command does. It loads a few large chunks instead of hundreds of modules, and turns on Node's
compile cache (`module.enableCompileCache()`, in the system temporary folder), so a later start skips
compiling them. The extension tests' `withPi` runs it too; a test names `entrypoint: "dist/cli.js"` to
check the modular CLI as well. Measured on an M-series Mac busy with other work (load average 13–23), staged engine, median.
pi alone, to `get_state` and `get_messages` answered, with four of Shepherd's extensions (9 starts):

| Start | `dist/cli.js` | `dist/bundle/cli.js` |
| --- | --- | --- |
| Compile cache empty (the first start after an update) | 432 ms | 216 ms |
| Compile cache warm | 396 ms | 163 ms |
| Memory once idle (RSS) | 152 MB | 128 MB |

Through a host on real pi (`HostStartTimingTests`, `SHEPHERD_START_TIMING=1`,
`SHEPHERD_START_TIMING_ENGINE=.build/pi-engine`, the two entries run back to back):

| From the request | `dist/cli.js` | `dist/bundle/cli.js` |
| --- | --- | --- |
| A later new thread: pi ready | 477 ms | 237 ms |
| The first thread in a host: pi ready | 1009 ms | 740 ms |
| A worktree thread: first snapshot | 768 ms | 522 ms |
| A saved thread opened: first snapshot | 479 ms | 239 ms |
| A saved thread with 200 KB of history woken: pi serves it | 995 ms | 737 ms |
| A huge thread, 250 MB of history, woken: pi serves it | 3760 ms | 2634 ms |
| Host restart, 5 of 30 threads recovering: each usable | 1997 ms | 941 ms |

## The model catalog overlay

Pi overlays newer catalog data from pi.dev (`models-store.json` in its home) on its bundled
catalog, but only `pi update --models` and interactive mode fetch it; RPC mode and the launcher's
`PI_OFFLINE=1` never do. The app's `SessionServer` runs `PiLaunch.refreshModels` (the launcher
passes exactly `update --models` and refuses every other update) at start and daily
(`PiModelCatalog.refreshDaily`); the store's change invalidates the cached catalog, so the
pickers and new agents see the new models. Running agents keep the catalog they started with.
`EngineSmokeTests.aRefreshOverlaysPiDevsCatalogOnTheHostsCatalog` proves it against a local
stand-in for pi.dev (`Tests/Extensions/fixtures/catalog-stub.mjs`), never the network.

## The Xcode phase

Xcode's Resources phase copies `.build/pi-engine/Resources/pi-engine` as a native folder resource.
The sandboxed "Embed pi engine" phase remains last in all three Mac configurations. It checks
`pin.json`, copies Node and the computer-use driver into `Contents/Helpers`, and signs Node with `scripts/sign-engine.sh`
when the build signs. Neither phase downloads.

Script sandboxing stays on. `inputs.xcfilelist` declares only the two helpers and the stamp;
`outputs.xcfilelist` declares `Helpers` and the two helpers. Listing the SDK's thousands of individual
paths exceeded macOS's argument limit when Xcode launched `sandbox-exec`. The native folder
copy avoids that limit without disabling sandboxing. A build before staging fails on missing
inputs; one after a pin change fails on the stamp. Stage and build again.

## Signing

Under the hardened runtime V8 needs JIT pages: `com.apple.security.cs.allow-jit`
(`App/Engine.entitlements`), tested with Node 24.21.0 on arm64. `scripts/sign-engine.sh` signs node
with it, under the identifier `node`, and refuses a node with any slice but arm64.
`scripts/sign-app.sh` calls it for `Contents/Helpers/node`, and refuses to sign an app that carries
node without the file. Nothing else in the app gets this entitlement, and node gets none of the
app's hardened-process keys.

Ad-hoc builds (the Dev scheme, releases without the Developer ID) sign without the runtime, as
Xcode does for the app. The smoke test signs a scratch copy with the runtime to check the
entitlements anyway.

`release.py verify-app` checks the engine before signing: node is arm64 only at the pinned
version, Pi and each module are the pinned versions, including nested dependencies, `node_modules`
holds nothing else, nothing native or esbuild sits in the engine, and the licences are there.

## pi 1.0

What the move from 0.87.1 to 1.0.0 changed for Shepherd, as observed on the staged engine
(`Tests/Extensions` against the pinned modular package, `EngineSmokeTests`, `EngineThreadTests`),
not read off the changelog.

**The bundle.** pi 1.0 ships MCP, codemode (model-written JavaScript in a QuickJS WebAssembly
sandbox) and tool search as built-in extensions, and drops chord from the bundle's imports.
The initial bundle-only engine was 135 MB. The SDK dependency tree is now shipped too, as described
above. QuickJS's `extensions/*.so` side modules and Pi TUI's optional native addons remain excluded.

**MCP, tool search and codemode use Pi's implementations.** Agents use pi's own MCP, with Settings ▸
Tools on top of it.
The home's `settings.json` still carries `-builtin:mcp`, `-builtin:codemode` and `-builtin:tool-search`
(`PiHome.install`, under pi's lock, never replacing an entry that already names one in any form), so
anything that starts pi without saying otherwise loads none of them: the model catalog, drafts, native
children (`--no-extensions`) and a `pi` an agent types. **An agent's launch switches MCP on** with `-e
builtin:mcp -e builtin:tool-search`, which pi lets win over the home's switch (checked:
`Tests/Extensions/pi-mcp.pi.test.mjs`, and through the real launcher in `EngineSmokeTests`), while Settings ▸
Tools ▸ Built in ▸ MCP servers is on. Shepherd's derived `mcp.json` always names an exposure, and writes
a server on Search as `codemode`: scripts call its tools without loading them. Where codemode is off (a space can
turn it off), `shepherd-status.ts` turns `tool_search` on and says so in a rule line, and pi's search loads `codemode`
tools as well, so they stay reachable.

Settings ▸ Pi ▸ Context and tools ▸ Codemode defaults on. Before a primary agent launch, `PiHome.configureCodemode`
writes `codemode.enabled` in the host's Pi home under Pi's settings lock. A space's
`.shepherd/settings.json` can override it. `shepherd-status.ts` uses Pi's `createCodemodeExtension` factory
with `models: false` and `mode: "on"`. It caps each script at five minutes and 128 nested tool calls.
Pi still owns the QuickJS executor, discovery, tool hooks, nested-call metadata and cancellation.
Each nested tool has its own activity row. Pi's `nestedCalls` metadata restores its arguments and
status; Shepherd saves text excerpts in the parent's display-only details, up to 8,192 characters per call
and 32,768 per script. These excerpts do not enter model context. Missing and clipped data are disclosed.
The bare `builtin:codemode` stays excluded because it has no default deadline and exposes direct
classifier/image provider calls. Auxiliary launches and native children do not load the hosted tool.
Changes apply at the next start or restart, never by restarting an existing agent. The project
picker edits the existing JSON draft and requires Save.

pi 1.0's tool exposure (`deferred`, a namespace) and `tool_search` also carry Shepherd's own rarely used tools: the
extensions register the browser, other-thread, automation and review tools `deferred` while `SHEPHERD_DEFER_TOOLS=1`, and
the launch passes `-e builtin:tool-search` even with MCP off ([context-budget.md](context-budget.md) › Deferred tools has
what pi does with them, measured).

What pi's MCP adds to a launch is `/mcp` (over RPC it answers with this thread's servers, `name: connected, 9 tools
(codemode)`), a server section in the system prompt, `tool_search` where codemode is off, and `<home>/mcp-auth.json` for
sign-ins. A space's `.shepherd/mcp.json` is read too (a project's `.pi/mcp.json` never is). `llama.cpp`, the
fourth built-in, is a provider pi has always shipped and stays; `/llama` still does nothing over RPC and
the thread's command menu leaves it out. `PiConfig.installedExtensions` (Settings ▸ Tools on the phone for a host that predates `harnesses.v1`, a host's
`hostSettings`) ignore the `builtin:` entries.
`Tests/Extensions/builtin-extensions.canary.test.mjs` pins pi's side of the home's switch, so a pi that renames
it or loads the built-ins anyway fails before a release, and
`EngineSmokeTests.piRunsTheDerivedMCPFileOnlyWhenAnAgentsLaunchSwitchesItOn` runs the whole thing against
the shipped engine through Shepherd's launcher.

**RPC.** What the thread reads is unchanged (`EngineThreadTests` runs a turn, a tool call, a
reasoning block, Stop with a queued message, an extension's question, a command's notice, a
prompt template, a skill and Compact through the real `SessionServer`, on both 0.87.1 and 1.0.0;
the extension UI requests are identical for every kind). Additions, none read yet: `prompt`,
`steer` and `follow_up` replies carry `data.disposition` (`started`, `queued` or `handled`, the
last for an extension command's prompt), assistant messages carry `thinkingLevel`, a bash result
carries `structuredContent`, and `message_start` no longer carries `responseId` (it arrives at
`message_end`). `get_commands` lists a built-in extension's file as `builtin:<name>` with
`sourceInfo.source` `builtin`; 0.87.1 said `<inline:<name>>` and `inline`
(`RPCThreadState.isBuiltInExtension` takes both). Session files are the same version (3): a
seeded header is reused, and the warning for an unseeded `--session-id` has the same words.

**Sign-in.** The bridge works unchanged against 1.0 for the logins Sign-in offers: Anthropic
(whose login now asks for a method first, "Browser login" or "Copy code login (headless)"; the
bridge answers with the browser, and the sheet's paste still works), OpenAI Codex (the provider
pi now labels "legacy") and key logins. Not offered, on purpose: Sign in with ChatGPT on the
`openai` provider (the bridge passes no `getDeviceId`, so pi answers "requires a device ID"; it
would need `SettingsManager.getOrCreateDeviceId` and a catalog row), Anthropic's copy-code method
(the sheet is on the machine with the browser), and the classifier-only `typesafe` provider.

## Size

The staged Node, Pi bundle and modular SDK contain about 236 MB of file data, with 121 pinned
module locations. The original bundle-only engine was about 135 MB. The additional SDK files
and dependencies are required by detached extension runners, not by Shepherd's native children.
