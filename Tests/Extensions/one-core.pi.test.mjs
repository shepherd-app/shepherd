// Shepherd's extensions run inside pi's bundle (dist/bundle/cli.js, what the app launches) and must share its one core.
// pi hands an extension the bundle's own modules for `@earendil-works/pi-coding-agent` and friends
// (dist/core/extensions/virtual-modules.js). Anything an extension loads from pi's modular dist or its node_modules
// copy of pi's packages is a second core: its SettingsManager, package and skill state would not be the ones pi runs,
// and it carries none of the bundle's state (docs/pi-engine.md › The bundled entry).
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { root, startThread } from "./context-harness.mjs";

const pkg = process.env.PI_PACKAGE_DIR;
const here = path.dirname(fileURLToPath(import.meta.url));

/** The files under pi's package that are a second copy of pi's code: everything in dist/ but the bundle, and pi's own packages in node_modules. */
function secondCore(files) {
  const real = fs.realpathSync(pkg);
  return files.map((file) => { try { return fs.realpathSync(file); } catch { return file; } })
    .filter((file) => file.startsWith(real + path.sep))
    .map((file) => path.relative(real, file))
    .filter((file) => /\.[cm]?js$/.test(file) && ((file.startsWith("dist/") && !file.startsWith("dist/bundle/"))
      || /^node_modules\/(@earendil-works|@mariozechner)\//.test(file)));
}

test("a thread's extensions load no second copy of pi's core beside the bundle", { timeout: 120000 }, async (t) => {
  const loads = path.join(fs.mkdtempSync(path.join(fs.realpathSync("/tmp"), "one-core-")), "loads.json");
  t.after(() => fs.rmSync(path.dirname(loads), { recursive: true, force: true }));
  const thread = await startThread({ pkg, env: { NODE_OPTIONS: `--import=${pathToFileURL(path.join(here, "fixtures", "module-loads.mjs")).href}`, MODULE_LOADS_OUT: loads } });
  try {
    await thread.turn("Hello");
  } finally {
    await thread.stop();
  }
  const files = JSON.parse(fs.readFileSync(loads, "utf8"));
  // The recorder saw both loaders, so an empty answer below means something.
  assert.ok(files.some((file) => file.endsWith(path.join("dist", "bundle", "cli-runtime.js"))), "Node's loader is recorded");
  assert.ok(files.some((file) => file.endsWith(path.join("Extensions", "shepherd-children.ts"))), "jiti's reads are recorded");
  assert.deepEqual(secondCore(files), []);
});

// What the run above can't reach: a module an extension imports by path only on some call (shepherd-cli's prompt
// expansion did, for `pi -p /template`). An extension gets pi's code from the modules pi hands it, never by a path
// into pi's package.
test("no extension imports pi's code by a path into its package", () => {
  const virtual = new Set([...fs.readFileSync(path.join(pkg, "dist/core/extensions/virtual-modules.js"), "utf8")
    .matchAll(/^\s*"([^"]+)":\s*bundled/gm)].map((match) => match[1]));
  assert.ok(virtual.has("@earendil-works/pi-coding-agent"), "pi's virtual modules are readable");
  // The extensions pi loads and the modules they import, not the scripts Shepherd runs on node by themselves.
  const folder = path.join(root, "Extensions");
  const pending = fs.readdirSync(folder).filter((name) => name.endsWith(".ts")).map((name) => path.join(folder, name));
  const loaded = new Set();
  const problems = [];
  while (pending.length) {
    const file = pending.pop();
    if (loaded.has(file)) continue;
    loaded.add(file);
    const source = fs.readFileSync(file, "utf8");
    for (const [, specifier] of source.matchAll(/(?:\bfrom\s*|\bimport\s*\(\s*)["']([^"']+)["']/g)) {
      if (specifier.startsWith(".")) { const target = path.resolve(path.dirname(file), specifier); if (fs.existsSync(target)) pending.push(target); }
      else if (/^@(earendil-works|mariozechner)\//.test(specifier) && !virtual.has(specifier)) problems.push(`${path.basename(file)}: ${specifier}`);
    }
    for (const [call] of source.matchAll(/\bimport\s*\((?!\s*["'])[^;]*/g)) {
      if (/getPackageDir|PI_PACKAGE_DIR|["'`]dist[/"'`]/.test(call)) problems.push(`${path.basename(file)}: ${call.slice(0, 120)}`);
    }
  }
  assert.ok(loaded.has(path.join(folder, "shepherd-cli.ts")));
  assert.deepEqual(problems, []);
});
