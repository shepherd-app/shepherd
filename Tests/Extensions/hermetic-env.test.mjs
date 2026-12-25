// The extension suite must give the same result in any agent thread: every test file starts from hermetic-env.mjs.
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import { rmSync } from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { runnerControls } from "./hermetic-env.mjs";

const dir = path.dirname(fileURLToPath(import.meta.url));

// The environment hermetic-env.mjs leaves when the process starts with `env`.
const after = (env) => JSON.parse(execFileSync(process.execPath, ["--input-type=module", "-e",
  `await import(${JSON.stringify(path.join(dir, "hermetic-env.mjs"))}); const fs = await import("node:fs"), os = await import("node:os");
   console.log(JSON.stringify({ env: process.env, homedir: os.homedir(), exists: fs.existsSync(process.env.HOME) }))`],
{ env: { PATH: process.env.PATH, ...env }, encoding: "utf8" }));
// What survives of the PI_ and SHEPHERD_ variables, beside the scratch hooks home it sets itself.
const surviving = (env) => Object.fromEntries(Object.entries(after(env).env).filter(([k]) => /^(PI|SHEPHERD)_/.test(k) && k !== "SHEPHERD_HOOKS_HOME"));

test("hermetic-env gives every test a scratch home, for its hooks too, never the person's", () => {
  const real = "/Users/someone-real";
  const { env, homedir, exists } = after({ HOME: real, SHEPHERD_HOOKS_HOME: real });
  assert.notEqual(env.HOME, real);
  assert.ok(exists, "the scratch home exists while the test runs");
  assert.equal(homedir, env.HOME, "os.homedir() is the scratch home");
  assert.equal(env.SHEPHERD_HOOKS_HOME, env.HOME, "the hooks runtime reads the scratch home's hook files");
  assert.ok(!fs.existsSync(env.HOME), "and it is removed when the process exits");
});

test("hermetic-env drops the surrounding thread's PI_ and SHEPHERD_ variables", () => {
  const thread = { PI_MODEL: "m", PI_CODING_AGENT_DIR: "/home", SHEPHERD_EXT_VISION: "/v", SHEPHERD_CLI_SOCKET: "/s", SHEPHERD_SOCKET: "/s", SHEPHERD_AGENT_ID: "a",
    SHEPHERD_MCP_EXECUTABLE: "/not/a/fixture", SHEPHERD_TEST_UNLISTED: "1", PI_TEST_UNLISTED: "1" };
  assert.deepEqual(surviving(thread), {});
});

// Pinned here on purpose: the implementation's own list must not be the oracle for what survives.
const expectedControls = ["PI_PACKAGE_DIR", "PI_TEST_KEEP_FIXTURES", "SHEPHERD_TEST_MCP_EXECUTABLE", "SHEPHERD_TEST_PI_LAUNCHER", "SHEPHERD_TEST_PI_HOME", "SHEPHERD_TEST_SPECKIT_PYTHON"];

test("hermetic-env keeps every runner control and nothing else", () => {
  assert.deepEqual([...runnerControls].sort(), [...expectedControls].sort());
  const controls = Object.fromEntries(expectedControls.map((key) => [key, `value of ${key}`]));
  assert.deepEqual(surviving({ ...controls, SHEPHERD_EXT_VISION: "/v", PI_MODEL: "m" }), controls);
});

// Every target is in a folder this test made: were the guard broken, nothing else could be lost. That folder is in the
// checkout, so it isn't a temporary one. Never name a folder here that the test didn't make, to be refused or not.
test("a recursive delete outside a temporary folder is refused", async (t) => {
  const outside = fs.mkdtempSync(path.join(dir, "not-scratch-"));
  const kept = path.join(outside, "kept");
  const inside = fs.mkdtempSync(path.join(os.tmpdir(), "guard-"));
  const link = path.join(inside, "link");
  t.after(() => { // nothing recursive: the test leaves only what it made, empty
    for (const folder of [kept, outside]) if (fs.existsSync(folder)) fs.rmdirSync(folder);
  });
  fs.mkdirSync(kept);
  fs.symlinkSync(outside, link);
  const all = { recursive: true, force: true };
  const refused = /refusing to delete/;
  for (const target of [outside, kept, `${link}/`, path.join(link, "kept")]) {
    assert.throws(() => fs.rmSync(target, all), refused, target);
  }
  assert.throws(() => rmSync(kept, all), refused, "the named export is guarded too");
  assert.throws(() => fs.rmdirSync(kept, { recursive: true }), refused);
  await assert.rejects(fs.promises.rm(kept, all), refused);
  assert.ok(fs.existsSync(kept));
  fs.rmSync(inside, all); // a link inside scratch goes, never what it names
  assert.ok(fs.existsSync(kept));
});

// The scrub import must be the first statement: only blank lines and comments may precede it.
const scrubFirst = (source) => /^(?:\s|\/\/[^\n]*(?:\n|$)|\/\*[\s\S]*?\*\/)*import\s*"\.\/hermetic-env\.mjs"\s*;/.test(source);

test("the scrub-first check accepts only the scrub as the first statement", () => {
  const scrub = 'import "./hermetic-env.mjs";\n';
  assert.ok(scrubFirst(scrub + 'import test from "node:test";\n'));
  assert.ok(scrubFirst('// note\n/* block\n import x from "y"; */\n\n  ' + scrub));
  assert.ok(!scrubFirst('import{test} from "node:test";\n' + scrub));
  assert.ok(!scrubFirst('  import test from "node:test";\n' + scrub));
  assert.ok(!scrubFirst('import test from "node:test";\n' + scrub));
  assert.ok(!scrubFirst('const x = 1;\n' + scrub));
});

test("every extension test file imports hermetic-env before anything else", () => {
  const files = fs.readdirSync(dir).filter((name) => name.endsWith(".test.mjs"));
  assert.ok(files.length > 0, "found no test files to check");
  for (const file of files) {
    assert.ok(scrubFirst(fs.readFileSync(path.join(dir, file), "utf8")), `${file} must start with import "./hermetic-env.mjs"`);
  }
});
