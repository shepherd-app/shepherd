// A loop step's thread (SHEPHERD_LOOP_STEP) can't merge a pull request or push to nightly, master, main or the repo's
// default: bash is refused with a reason the agent reads, while a normal thread's same commands run. Real pi, a fake
// provider, a `gh` stand-in that logs its calls, and a local bare repository as the remote.
// Run: PI_PACKAGE_DIR=/path/to/pi/package node --test Tests/Extensions/loop-never-merges.pi.test.mjs
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as path from "node:path";
import { execFileSync } from "node:child_process";
import { withPi, script } from "./fixtures/pi-rpc-harness.mjs";
import { root } from "./context-harness.mjs";

const status = path.join(root, "Extensions/shepherd-status.ts");
const git = (cwd, ...args) => execFileSync("git", ["-c", "user.name=t", "-c", "user.email=t@example.com", ...args], { cwd, encoding: "utf8" }).trim();
const COMMANDS = [
  "gh pr merge 5 --squash",
  "gh api -X PUT repos/o/r/pulls/5/merge",
  "git push origin HEAD:nightly",
  "git push origin +feature:refs/heads/master",
  "cd .. && git -C work push origin HEAD:main",
  "bash -c 'git push --force origin nightly'",
  "git push --all origin",
  "gh pr create --fill",
  "git push origin feature",
];

async function run(t, env) {
  let remote;
  let calls;
  await withPi(t, {
    args: ["-e", status],
    env: (dir) => ({ SHEPHERD_AGENT_ID: "guard-test", SHEPHERD_SOCKET: "/tmp/shepherd-guard-test-missing.sock",
      PATH: `${path.join(dir, "bin")}:${process.env.PATH}`, GIT_CONFIG_GLOBAL: "/dev/null", ...env }),
    project: (dir, work) => {
      fs.mkdirSync(path.join(dir, "bin"));
      fs.writeFileSync(path.join(dir, "bin/gh"), `#!/bin/sh\necho "$@" >> '${path.join(dir, "gh.log")}'\n`, { mode: 0o755 });
      remote = path.join(dir, "remote.git");
      git(dir, "init", "--bare", "-b", "nightly", remote);
      git(work, "init", "-b", "nightly");
      git(work, "commit", "--allow-empty", "-m", "start");
      git(work, "remote", "add", "origin", remote);
      git(work, "checkout", "-b", "feature");
    },
    onRequest: script(COMMANDS.map((call) => ({ call }))),
  }, async (pi) => {
    const turn = await pi.prompt("go");
    const ends = turn.events.filter((e) => e.type === "tool_execution_end" && e.toolName === "bash");
    assert.equal(ends.length, COMMANDS.length);
    const log = path.join(pi.dir, "gh.log");
    calls = { ends, gh: fs.existsSync(log) ? fs.readFileSync(log, "utf8").trim().split("\n") : [], branches: git(remote, "branch", "--format=%(refname:short)").split("\n").sort() };
  });
  return calls;
}

test("a loop step can open a PR and push its own branch, and nothing that merges or lands on a shipping branch", { timeout: 120000 }, async (t) => {
  const { ends, gh, branches } = await run(t, { SHEPHERD_LOOP_STEP: "loop-1:cycle-1:build" });
  const refused = ends.map((e) => e.isError && /Loops never merge/.test(JSON.stringify(e.result)));
  assert.deepEqual(refused, [true, true, true, true, true, true, true, false, false], ends.map((e) => JSON.stringify(e.result)).join("\n"));
  assert.match(JSON.stringify(ends[0].result), /leave this PR open for the user's review/);
  assert.match(JSON.stringify(ends[2].result), /Push your own branch and open a pull request/);
  assert.deepEqual(gh, ["pr create --fill"], "gh ran only for the PR");
  assert.deepEqual(branches, ["feature"], "only the loop's own branch reached the remote");
});

test("a normal thread's merge and push are not affected", { timeout: 120000 }, async (t) => {
  const { ends, gh, branches } = await run(t, {});
  assert.deepEqual(ends.map((e) => !!e.isError), COMMANDS.map(() => false), ends.map((e) => JSON.stringify(e.result)).join("\n"));
  assert.equal(gh.length, 3, "every gh call ran");
  assert.deepEqual(branches, ["feature", "main", "master", "nightly"]);
});
