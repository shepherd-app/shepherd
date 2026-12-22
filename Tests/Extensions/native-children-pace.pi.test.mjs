// Helpers stay reachable and finish what they started: a steer reaches a helper that is waiting on a job within a second
// or two, a long run's oversized end-of-run frame no longer stops it, a broken model is reported as one, and what start,
// resume and cancel hand the parent stays small.
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as path from "node:path";
import { projectConfigHost } from "./fixtures/project-config-host.mjs";
import { children, childrenSource, harness, jiti, providerServer, scratchHome, tempDir, until, withEnv } from "./fixtures/children-harness.mjs";

const PARENT = (dir, home) => ({
  HOME: dir, PI_CODING_AGENT_DIR: home, PI_OFFLINE: "1", SHEPHERD_CLIPROXYAPI_CONFIG: undefined,
  SHEPHERD_NATIVE_CHILDREN: "1", SHEPHERD_AGENT_ID: "fixture", SHEPHERD_SOCKET: path.join(dir, "shepherd.sock"), SHEPHERD_EXT_CHILDREN: childrenSource,
});
async function withParent(label, respond, fn, homeOptions = {}) {
  const dir = tempDir(label), fixture = providerServer(respond);
  const port = await fixture.listen();
  const host = await projectConfigHost(path.join(dir, "shepherd.sock"));
  try {
    const home = scratchHome(dir, { port, ...homeOptions });
    return await withEnv(PARENT(dir, home), async () => {
      const h = await harness(dir);
      try { return await fn(h, { dir, fixture }); } finally { await h.shutdown(); }
    });
  } finally { await host.close(); await fixture.close(); fs.rmSync(dir, { recursive: true, force: true }); }
}
const result = (h, id) => h.tools.get("shepherd_child_result").execute("c", { id }, undefined, undefined, h.ctx).then((r) => r.details);
const settle = async (h, id, timeout = 30000) => {
  let done;
  await until(async () => ["complete", "failed", "stopped"].includes((done = await result(h, id)).state), timeout);
  return done;
};
const transcript = (run) => fs.readFileSync(run.sessionFile, "utf8");
const toolResults = (messages) => messages.filter((m) => m.role === "tool").length;

test("a steer reaches a helper waiting on a job within seconds, and a long sleep is refused", { timeout: 120000 }, async () => {
  await withParent("wait", ({ text, last, body }) => {
    if (last.role === "user" && text.includes("WAIT_ON_JOB")) {
      return { toolCalls: [{ name: "bash", args: { command: "sleep 120; echo done" } }, { name: "wait", args: { seconds: 60 } }] };
    }
    if (last.role === "user") return { text: `reply:${text}` };
    return { text: `after ${toolResults(body.messages)} tools` };
  }, async (h) => {
    const run = await h.call("start", { task: "WAIT_ON_JOB", agent: "worker" });
    assert(run.tools.includes("bash"));
    // The wait is underway once it was the last tool to start.
    await until(async () => (await result(h, run.id)).latestTool === "wait");
    await new Promise((resolve) => setTimeout(resolve, 300));
    const sent = Date.now();
    await h.call("message", { id: run.id, message: "STEER_NOW change of plan" });
    const done = await settle(h, run.id);
    assert.equal(done.state, "complete");
    assert.match(done.output, /reply:STEER_NOW change of plan/);
    assert(Date.now() - sent < 15000, `the steer arrived in ${Date.now() - sent} ms, not after the 60 second wait`);
    assert.match(transcript(run), /your parent sent you a message/);
    assert.match(transcript(run), /This command sleeps for a minute or more/, "the bash sleep was refused, not run");
  });
});

test("a run whose end-of-run frame passes 8 MiB completes and hands over its answer", { timeout: 120000 }, async () => {
  const turn = "x".repeat(3 * 1024 * 1024);
  await withParent("frame", ({ text, last, body }) => {
    if (last.role === "user" && text.includes("BIG_TURNS") || last.role === "tool" && toolResults(body.messages) < 3) {
      return { text: turn, toolCalls: [{ name: "ls", args: {} }] };
    }
    return { text: "final answer after three big turns" };
  }, async (h) => {
    const run = await h.call("start", { task: "BIG_TURNS", agent: "scout" });
    const done = await settle(h, run.id, 60000);
    assert.equal(done.state, "complete", done.error);
    assert.equal(done.output, "final answer after three big turns");
  }, { contextWindow: 100_000_000 });
});

test("a helper whose first model request fails is reported as a model problem, with what it had said", { timeout: 120000 }, async () => {
  await withParent("setup", () => ({ status: 400, error: "this client version does not support this model" }), async (h) => {
    const run = await h.call("start", { task: "anything", agent: "scout" });
    // Wait on the notice itself: reading the result takes a notice that hasn't gone out yet.
    await until(() => h.messages.some((m) => m.message.content.includes(run.id)));
    assert.equal((await result(h, run.id)).state, "failed");
    const notice = h.messages.find((m) => m.message.content.includes(run.id)).message.content;
    assert.match(notice, /does not support this model/);
    assert.match(notice, /failed before doing any work, so the cause is its model or provider/);
  });
});

test("a helper whose later request fails hands over what it had said, without blaming its setup", { timeout: 120000 }, async () => {
  await withParent("midrun", ({ last }) => last.role === "user"
    ? { text: "I looked around and found the config", toolCalls: [{ name: "ls", args: {} }] }
    : { status: 400, error: "invalid tool schema" }, async (h) => {
    const run = await h.call("start", { task: "look around", agent: "scout" });
    await until(() => h.messages.some((m) => m.message.content.includes(run.id)));
    assert.equal((await result(h, run.id)).state, "failed");
    const notice = h.messages.find((m) => m.message.content.includes(run.id)).message.content;
    assert.match(notice, /invalid tool schema/);
    assert.match(notice, /Its last message before that:\nI looked around and found the config/);
    assert.doesNotMatch(notice, /before doing any work/);
  });
});

test("start, resume and cancel hand back the task cut short; the result keeps it whole", { timeout: 120000 }, async () => {
  const task = `LONG_TASK ${"detail ".repeat(800)}`;
  await withParent("brief", ({ text }) => ({ text: `reply:${text}` }), async (h) => {
    const run = await h.call("start", { task, agent: "scout" });
    assert(Buffer.byteLength(run.task) <= 200, `start receipt task is ${run.task.length} chars`);
    await settle(h, run.id);
    const resumed = await h.call("resume", { id: run.id, message: "again" });
    assert(Buffer.byteLength(resumed.task) <= 200);
    const done = await settle(h, run.id);
    assert.equal(done.task, task);
    const cancelled = await h.call("cancel", { id: run.id });
    assert(Buffer.byteLength(cancelled.task) <= 200);
    assert.equal(cancelled.state, "complete");
  });
});

test("steering a workflow's finished child says so, and a script stuck in a loop names why it failed", { timeout: 120000 }, async () => {
  await withParent("workflow", ({ text }) => ({ text: `reply:${text}` }), async (h) => {
    const script = `const a = await runs.run("a", { agent: "scout", task: "first" });
      try { await runs.steer("a", "more"); return "steered"; } catch (error) { return error.message; }`;
    const w = (await h.tools.get("shepherd_workflow").execute("w", { workflowScript: script, async: false }, undefined, undefined, h.ctx)).details;
    assert.equal(w.state, "complete");
    assert.match(w.output, /has finished \(complete\) and takes no more messages/);
  });
  const { executeWorkflow } = await jiti.import(path.join(path.dirname(childrenSource), "shepherd-workflow.ts"));
  await assert.rejects(executeWorkflow("while (true) {}", async () => {}), /Workflow script failed: .*timed out/);
});

test("an oversized frame nobody reads is dropped and reading goes on; one that is read still fails", () => {
  const big = JSON.stringify({ type: "agent_end", messages: ["y".repeat(8 * 1024 * 1024)] });
  const events = [], errors = [];
  const read = children.jsonLines((event) => events.push(event), (error) => errors.push(error.message), { skip: (type) => type === "agent_end" });
  for (let i = 0; i < big.length; i += 65536) read(Buffer.from(big.slice(i, i + 65536)));
  read(Buffer.from('\n{"type":"agent_settled"}\n'));
  assert.deepEqual(events, [{ type: "agent_settled" }]);
  assert.deepEqual(errors, []);
  const needed = [], failures = [];
  children.jsonLines((event) => needed.push(event), (error) => failures.push(error.message), { skip: (type) => type === "agent_end" })(
    Buffer.from(JSON.stringify({ type: "message_end", text: "z".repeat(8 * 1024 * 1024) }) + "\n"));
  assert.deepEqual(needed, []);
  assert.match(failures[0], /exceeds 8 MiB \(message_end\)/);
});

test("sleep detection, and wait on a file's pattern, a process and plain seconds", async () => {
  assert.equal(children.sleepSeconds("sleep 1500; tail log"), 1500);
  assert.equal(children.sleepSeconds("make && sleep 2m"), 120);
  assert.equal(children.sleepSeconds("sleep 30; sleep 40"), 70);
  assert.equal(children.sleepSeconds("python3 sleeper.py --sleep=900"), 0);
  assert.equal(children.sleepSeconds("sleep 5"), 5);
  assert.equal(children.sleepSeconds("sleep 1e2"), 100);
  assert.equal(children.sleepSeconds("sleep infinity"), Infinity);
  assert.equal(children.sleepSeconds("(sleep 90; echo x) > log &"), 0, "a backgrounded sleep returns at once");
  assert.equal(children.sleepSeconds("nohup sleep 90 >/dev/null 2>&1 &\necho started"), 0);
  assert.equal(children.sleepSeconds('git commit -m "fix sleep 90 loop"'), 0, "quoted text is not a command");
  assert.equal(children.sleepSeconds("make 2>&1 | tee log; sleep 120"), 120, "a redirect is not a background job");
  assert.equal(children.sleepSeconds("sleep 90 & sleep 100"), 100, "only the backgrounded sleep returns at once");
  assert.equal(children.sleepSeconds("sleep 100; sleep 2 &"), 100);
  assert.equal(children.sleepSeconds("cd /tmp && sleep 70 | cat"), 70);
  const dir = tempDir("waitfile"), log = path.join(dir, "job.log");
  try {
    const tool = children.waitTool({ tick: 20 });
    const ctx = { cwd: dir, hasPendingMessages: () => false };
    setTimeout(() => fs.writeFileSync(log, "building\nTest run with 3 tests passed\n"), 100);
    const met = await tool.execute("w", { seconds: 10, file: "job.log", pattern: "Test run with" }, undefined, undefined, ctx);
    assert.equal(met.details.outcome, "met");
    assert.match(met.content[0].text, /Last lines of job.log:\nbuilding\nTest run with 3 tests passed/);
    const gone = await tool.execute("w", { seconds: 10, pid: 2 ** 22 + 12345 }, undefined, undefined, ctx);
    assert.equal(gone.details.outcome, "met");
    assert.match(gone.content[0].text, /was not running when this wait began/, "not reported as done: it may have been stopped");
    const plain = await tool.execute("w", { seconds: 1 }, undefined, undefined, ctx);
    assert.equal(plain.details.outcome, "timeout");
    const interrupted = await tool.execute("w", { seconds: 30, file: "never.log" }, undefined, undefined, { cwd: dir, hasPendingMessages: () => true });
    assert.equal(interrupted.details.outcome, "message");
    await assert.rejects(tool.execute("w", { seconds: 1, pattern: "x" }, undefined, undefined, ctx), /pattern needs file/);
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test("without fd, a helper's find lists files with ripgrep the way fd would", async (t) => {
  const rg = children.commandPath("rg");
  if (!rg) { t.skip("no rg on PATH"); return; }
  assert.equal(children.helperFindOperations((name) => name === "fd" ? "/bin/fd" : rg), undefined, "an installed fd is used as before");
  const ops = children.helperFindOperations((name) => name === "rg" ? rg : undefined);
  const dir = tempDir("find");
  try {
    for (const file of ["src/a/x.ts", "y.ts", ".hidden.ts", "node_modules/q/n.ts", "src/z.js", "ignored.ts"]) {
      fs.mkdirSync(path.dirname(path.join(dir, file)), { recursive: true }); fs.writeFileSync(path.join(dir, file), "");
    }
    fs.writeFileSync(path.join(dir, ".gitignore"), "ignored.ts\n");
    const rel = async (pattern, limit) => (await ops.glob(pattern, dir, { ignore: ["**/node_modules/**", "**/.git/**"], limit })).map((f) => path.relative(dir, f)).sort();
    assert.deepEqual(await rel("*.ts"), [".hidden.ts", "src/a/x.ts", "y.ts"]);
    assert.deepEqual(await rel("a/*.ts"), ["src/a/x.ts"]);
    assert.deepEqual(await rel("*.swift"), []);
    assert.deepEqual(await rel("src/**/*.{ts,js}"), ["src/a/x.ts", "src/z.js"]);
    assert.deepEqual(await rel("[xy].TS"), [], "a pattern with capitals is case-sensitive, as fd's smart case");
    assert.deepEqual(await rel("[xy].ts"), ["src/a/x.ts", "y.ts"]);
    assert.equal((await rel("*", 2)).length, 2);
    assert.equal(await ops.exists(dir), true);
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test("a helper that can run commands gets wait, and the parent's tool-output trimming with its limits", () => {
  const dir = tempDir("launch");
  try {
    const trim = path.join(dir, "shepherd-context.ts"); fs.writeFileSync(trim, "export default function () {}\n");
    const run = { attempt: "a1", tools: ["read", "bash"], cwd: dir, dir, sessionFile: path.join(dir, "s.jsonl"), model: "fixture/fixture", thinking: "low" };
    const { env, args } = children.childLaunch({ run, bridge: childrenSource,
      parentEnv: { PATH: "/usr/bin", SHEPHERD_EXT_CONTEXT: trim, SHEPHERD_CONTEXT_TRIGGER_PERCENT: "40", SHEPHERD_AGENT_ID: "parent" } });
    assert.equal(env.SHEPHERD_CHILD_WAIT, "1");
    assert.deepEqual(JSON.parse(env.SHEPHERD_CHILD_TOOLS), ["read", "bash", "shepherd_parent_message", "wait"]);
    assert.equal(args[args.indexOf("--tools") + 1], "read,bash,shepherd_parent_message,wait");
    assert.equal(env.SHEPHERD_EXT_CONTEXT, trim);
    assert.equal(env.SHEPHERD_CONTEXT_TRIGGER_PERCENT, "40");
    assert.equal(env.SHEPHERD_AGENT_ID, undefined);
    assert(args.some((arg, i) => arg === "-e" && args[i + 1] === trim));
    const readOnly = children.childLaunch({ run: { ...run, tools: ["read"] }, bridge: childrenSource, parentEnv: { PATH: "/usr/bin" } });
    assert.equal(readOnly.env.SHEPHERD_CHILD_WAIT, undefined);
    assert.equal(readOnly.env.SHEPHERD_EXT_CONTEXT, undefined);
    assert(!readOnly.args.includes(trim));
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});
