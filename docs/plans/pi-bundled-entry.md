# Starting pi from its bundled entry

Not started. This is the plan, the measured gain and the risks, written while making thread start and wake feel instant
(#1155, #1160, #1162, #1164). It was not done there: the engine patches can't be moved over safely in one change.

## The gain

Shepherd starts pi as `node dist/cli.js --mode rpc` (`PiLaunch`). The engine also ships an esbuild bundle,
`dist/bundle/rpc-entry.js`, which loads a few large chunks rather than hundreds of modules. On an M-series Mac, warm, with the
`get_state` and `get_messages` answers as the end point (`/tmp` bench, real engine 1.5.1):

| Entry | No extensions | With `shepherd-status` and `shepherd-children` |
| --- | --- | --- |
| `dist/cli.js --mode rpc` | 420 ms | 405–438 ms |
| `dist/bundle/rpc-entry.js` | 225 ms | 240–250 ms |

About 170–200 ms per pi start. Since #1155 and #1160 a message is taken while pi starts, and since #1162 "Starting…" shows
only for a stuck pi, so this no longer stands between the person and the composer. What it would still shorten is the time
until the first answer starts.

## Why it isn't a switch of entry

1. **The patches are on the module files, not the bundle.** `scripts/pi-engine-patches/skills.json` patches 35 files with
   about 160 edits. 18 are module files under `dist/`: `rpc-mode.js` (17 edits), `package-manager.js` (15),
   `agent-session.js` (13), `resource-loader.js` (8), `resolve-config-value.js` (7), and more. Only five bundle chunks are
   patched today, plus a bundle copy of `shepherd-stream-idle.js`. Each module patch would need a twin in a minified chunk
   whose name (`chunk-ZKNSXGL5.js`) and identifiers change with every pi release. A `before` hash pins each file, so a
   missed or stale twin fails the stage rather than shipping silently. But every engine update would then mean porting
   most edits twice.
2. **Extensions would load a second pi.** The bundle's extension loader still points `@earendil-works/pi-coding-agent` at
   `dist/index.js` (`packageIndex` is resolved from the chunk's `__dirname`, two folders up). Shepherd's extensions import
   values from it: `SettingsManager`, `DefaultPackageManager`, `loadSkills`, `SessionManager` and the tool factories
   (`shepherd-children.ts`, `shepherd-children-config.ts`, `shepherd-cli.ts`, `shepherd-status.ts`). Under the bundle those
   are a second, separately patched copy of pi's core in the same process. Settings, package and skill state can then differ
   between what pi runs and what an extension reads. That is the risk that rules a blind switch out.
3. **The checkpoint, history-image and stream-idle modules** (`shepherd-*.js`) are installed beside the modules and
   imported by patched module code. The bundle needs them imported from its chunks too: only `stream-idle` has a bundle copy
   today.

## The plan, if it is worth doing

1. Make the patches bundle-first: patch pi's TypeScript source and rebuild the bundle in `scripts/pi_engine.py`, rather
   than hand-editing minified chunks. The stage would need pi's source at the pinned version and esbuild, neither of
   which it fetches today. This is the one step that makes engine updates no more work than today.
2. Point the bundle's extension aliases at the bundle's own `index.js`, so pi and its extensions share one module graph.
   That is a one-line change to the generated loader, and a test that an extension's `SettingsManager` is pi's own.
3. Switch `PiLaunch` to `dist/bundle/rpc-entry.js` behind the existing engine pin, and keep `dist/cli.js` for one release
   as the fallback when the bundle is missing.
4. Guards: extend `BundledPiEngineTests` to check every patch reached the bundle. `EngineThreadTests` runs with
   `SHEPHERD_ENGINE_SMOKE` against the bundled entry. `HostStartTimingTests` (`SHEPHERD_START_TIMING=1`) shows the start
   gain on the same Mac.

Estimated risk: high until step 1 exists. Low after it, because steps 2 to 4 are small and testable.
