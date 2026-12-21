// Imported first by every Tests/Extensions/*.test.mjs. The suite runs inside agent threads whose environment
// describes that thread (PI_MODEL, SHEPHERD_EXT_VISION, SHEPHERD_CLI_SOCKET, ...). Left in place, those change what the
// extensions do (a text-only model's thread sets SHEPHERD_EXT_VISION, which makes board_render attach a picture), so
// the result would depend on who ran it. Drop every PI_* and SHEPHERD_* variable except the runner controls below;
// a test that needs anything else sets it itself.
//
// Runner controls are inputs a person or a runner (EngineSmokeTests.swift, CI, a shell) passes to the suite on
// purpose. They are an exact list, not a prefix rule: a prefix such as SHEPHERD_TEST_* would also let through a
// variable a thread or a later change happens to name that way, and PI_PACKAGE_DIR would not match it anyway.
// Adding a control means adding it here, with what it does and who sets it.
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";

export const runnerControls = [
  "PI_PACKAGE_DIR",              // the installed pi package: fixtures/pi-rpc-harness.mjs needs it (CI, pi_engine.py stage)
  "PI_TEST_KEEP_FIXTURES",       // "1" keeps each withPi temp directory for inspection (fixtures/pi-rpc-harness.mjs)
  "SHEPHERD_TEST_MCP_EXECUTABLE", // isolated test helper supporting --thread-mcp (MCP fixture runner)
  "SHEPHERD_TEST_PI_LAUNCHER",   // the real Shepherd launcher to run pi through (EngineSmokeTests; cli-subprocess*.test.mjs)
  "SHEPHERD_TEST_PI_HOME",       // the home that launcher installed (EngineSmokeTests; cli-subprocess*.test.mjs)
  "SHEPHERD_TEST_SPECKIT_PYTHON", // a Python with upstream specify-cli; unset skips the upstream case (cli-subprocess.pi.test.mjs)
];
// (PI_SMOKE_MODEL and PI_SMOKE_SINGLE belong to native-children.smoke.mjs, which is not a test file and does not import this.)

for (const key of Object.keys(process.env)) if (/^(PI|SHEPHERD)_/.test(key) && !runnerControls.includes(key)) delete process.env[key];

// Nor may a test, or a pi or node it starts, read the person's own home (~/.claude, ~/.codex, ~/.pi, ~/.agents): HOME, and
// with it os.homedir(), is a scratch folder, and so is the home the hooks runtime reads This Mac's hook files from
// (SHEPHERD_HOOKS_HOME, shepherd-hooks.ts), which stays scratch when a test moves HOME elsewhere.
export const scratchHome = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "shepherd-test-home-")));
process.env.HOME = scratchHome;
process.env.SHEPHERD_HOOKS_HOME = scratchHome;
process.on("exit", () => fs.rmSync(scratchHome, { recursive: true, force: true }));
