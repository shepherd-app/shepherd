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
import fs from "node:fs";
import { syncBuiltinESMExports } from "node:module";
import * as os from "node:os";
import * as path from "node:path";
import { fileURLToPath } from "node:url";

export const runnerControls = [
  "PI_PACKAGE_DIR",              // the installed pi package: fixtures/pi-rpc-harness.mjs needs it (CI, pi_engine.py stage)
  "PI_TEST_KEEP_FIXTURES",       // "1" keeps each withPi temp directory for inspection (fixtures/pi-rpc-harness.mjs)
  "SHEPHERD_TEST_MCP_EXECUTABLE", // isolated test helper supporting --thread-mcp (MCP fixture runner)
  "SHEPHERD_TEST_PI_LAUNCHER",   // the real Shepherd launcher to run pi through (EngineSmokeTests; cli-subprocess*.test.mjs)
  "SHEPHERD_TEST_PI_HOME",       // the home that launcher installed (EngineSmokeTests; cli-subprocess*.test.mjs)
  "SHEPHERD_TEST_SPECKIT_PYTHON", // a Python with upstream specify-cli; unset skips the upstream case (cli-subprocess.pi.test.mjs)
];

for (const key of Object.keys(process.env)) if (/^(PI|SHEPHERD)_/.test(key) && !runnerControls.includes(key)) delete process.env[key];

// Each test process has its own temporary folder, under /tmp: short (a Unix socket's path holds 103 bytes) and never
// inside the person's ~/Library, wherever the caller's TMPDIR points.
const callersTmp = fs.realpathSync(os.tmpdir());
const systemTmp = fs.realpathSync("/tmp");
export const scratchTmp = fs.mkdtempSync(path.join(systemTmp, "sh-t-"));
process.env.TMPDIR = scratchTmp;

// A recursive delete works only inside a temporary folder. A test once deleted the dirname of a path it had read
// out of text and cut at a space, which was ~/Library. scripts/node_tests.py also sandboxes the whole run on macOS.
const within = (root, file) => file.startsWith(root + path.sep);
const home = os.userInfo().homedir; // the password database, not $HOME
const holdsOrIsInHome = callersTmp === "/" || callersTmp === home || within(home, callersTmp) || within(callersTmp, home);
const roots = [systemTmp, ...(holdsOrIsInHome ? [] : [callersTmp])];
function refuseOutsideScratch(target) {
  const file = target instanceof URL ? fileURLToPath(target) : String(target);
  const name = path.basename(file);
  let real;
  try { // A link is removed itself, so only its folder is resolved; "x/", "." and ".." are followed whole.
    real = file.endsWith(path.sep) || name === "." || name === ".." ? fs.realpathSync.native(file)
      : path.join(fs.realpathSync.native(path.dirname(file)), name);
  } catch (error) {
    if (error.code === "ENOENT" || error.code === "ENOTDIR") return; // nothing there to delete
    throw error;
  }
  if (!roots.some((root) => within(root, real))) throw new Error(`refusing to delete ${real}: not inside a test's temporary folder`);
}
for (const [api, names] of [[fs, ["rm", "rmSync", "rmdir", "rmdirSync"]], [fs.promises, ["rm", "rmdir"]]]) {
  for (const name of names) {
    const remove = api[name];
    api[name] = (target, ...rest) => {
      if (!name.startsWith("rmdir") || rest[0]?.recursive) {
        try { refuseOutsideScratch(target); } catch (error) {
          if (api === fs.promises) return Promise.reject(error);
          throw error;
        }
      }
      return remove.call(api, target, ...rest);
    };
  }
}
syncBuiltinESMExports();

// Nor may a test, or a pi or node it starts, read the person's own home (~/.claude, ~/.codex, ~/.pi, ~/.agents): HOME, and
// with it os.homedir(), is a scratch folder, and so is the home the hooks runtime reads This Mac's hook files from
// (SHEPHERD_HOOKS_HOME, shepherd-hooks.ts), which stays scratch when a test moves HOME elsewhere.
export const scratchHome = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "shepherd-test-home-")));
process.env.HOME = scratchHome;
process.env.SHEPHERD_HOOKS_HOME = scratchHome;
process.on("exit", () => fs.rmSync(scratchTmp, { recursive: true, force: true }));
