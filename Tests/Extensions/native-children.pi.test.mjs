// Run: PI_PACKAGE_DIR=/path/to/pi-coding-agent node --test Tests/Extensions/native-children.pi.test.mjs
// All child sessions/configuration use a temporary directory and a local fake provider.
import "./hermetic-env.mjs";
import { piCLI } from "./fixtures/pi-cli.mjs";
import { packageRoot } from "../../Extensions/shepherd-pi/main.mjs";
import test, { after, mock } from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import * as http from "node:http";
import * as net from "node:net";
import { createRequire, syncBuiltinESMExports } from "node:module";
import { fileURLToPath } from "node:url";
import { spawn, spawnSync } from "node:child_process";
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
// pi's package, named: never a `pi` looked up on PATH.
const pkg = process.env.PI_PACKAGE_DIR;
if (!pkg) throw Error("Set PI_PACKAGE_DIR to pi's package");
const require = createRequire(path.join(pkg, "package.json"));
const { createJiti } = require("jiti");
const jiti = createJiti(import.meta.url, { alias: {
  "@earendil-works/pi-coding-agent": path.join(pkg, "dist/index.js"),
  "@earendil-works/pi-tui": path.join(pkg, "node_modules/@earendil-works/pi-tui/dist/index.js"),
  "@earendil-works/pi-ai": path.join(pkg, "node_modules/@earendil-works/pi-ai/dist/index.js"),
  typebox: path.join(pkg, "node_modules/typebox/build/index.mjs"),
} });
const source = path.join(root, "Extensions/shepherd-children.ts");
// Jiti captures builtin exports on import; install the observer before loading the extension.
let watches;
const realWatch = fs.watch;
const watchSpy = mock.method(require("node:fs"), "watch", (...args) => {
  const watcher = realWatch(...args);
  // Only the extension's own watches, which are recursive. On Linux, Node implements a recursive watch with one
  // plain fs.watch per folder, the control folder included, and those land in this spy too.
  if (watches && args[1]?.recursive) {
    const record = { path: args[0], closed: false };
    watches.push(record);
    const close = watcher.close.bind(watcher);
    watcher.close = () => { record.closed = true; return close(); };
  }
  return watcher;
});
syncBuiltinESMExports();
after(() => { watchSpy.mock.restore(); syncBuiltinESMExports(); });
// Match the launcher's project namespace before the first direct SDK import.
process.env.PI_PACKAGE_DIR = packageRoot(pkg);
await import(path.join(pkg, "dist/config.js"));
process.env.PI_PACKAGE_DIR = pkg;
// Direct extension imports have no CLI parent; give them the same entry as a hosted thread.
process.argv[1] = path.join(root, "Extensions/shepherd-pi/cli.mjs");
const mod = await jiti.import(source);
const { SessionManager, ProjectTrustStore, CONFIG_DIR_NAME } = await import(path.join(pkg, "dist/index.js"));
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function until(fn, timeout = 15000) { const end = Date.now() + timeout; while (!await fn()) { if (Date.now() > end) throw Error("Timed out waiting for condition"); await sleep(30); } }
const live = (pid) => { try { process.kill(pid, 0); return true; } catch { return false; } };
const usage = { input: 1, output: 1, cacheRead: 0, cacheWrite: 0, totalTokens: 2, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } };
const assistant = (content) => ({ role: "assistant", content, api: "openai-completions", provider: "fixture", model: "fixture", usage, stopReason: "stop", timestamp: Date.now() });

test("LF framing preserves fragmented UTF-8 and Unicode separators; malformed/oversize input fails boundedly", () => {
  const events = [], errors = [];
  const read = mod.jsonLines((e) => events.push(e), (e) => errors.push(e.message));
  const data = Buffer.from(JSON.stringify({ text: "🌱\u2028x\u2029y" }) + "\r\n");
  for (const byte of data) read(Buffer.from([byte]));
  assert.deepEqual(events, [{ text: "🌱\u2028x\u2029y" }]);
  read(Buffer.from("bad\n")); read(Buffer.from("{}\n")); assert.equal(errors.length, 1); assert.equal(events.length, 1);
  mod.jsonLines(() => assert.fail(), (e) => errors.push(e.message))(Buffer.alloc(8 * 1024 * 1024 + 1, 65));
  assert.match(errors.at(-1), /exceeds/);
});

test("queued helpers stop at time, turn and token bounds without limiting ordinary children", () => {
  // `tokens` is the whole run's, cached reads included; only this launch's new ones count.
  const run = { queueRequestID: "q", state: "running", startedAt: 0, turns: 355, launchCounts: { turns: 100 }, tokens: 9_000_000, launchTokens: 999_999 };
  assert.equal(mod.queuedChildLimit(run, 1_799_999), undefined);
  assert.match(mod.queuedChildLimit(run, 1_800_000), /30-minute/);
  assert.match(mod.queuedChildLimit({ ...run, turns: 356 }, 0), /256-turn/);
  assert.match(mod.queuedChildLimit({ ...run, launchTokens: 1_000_000 }, 0), /token/);
  assert.equal(mod.queuedChildLimit({ ...run, queueRequestID: undefined }, 1_800_000), undefined);
  assert.equal(mod.queuedChildLimit({ ...run, state: "complete" }, 1_800_000), undefined);
});

test("time asleep is not a helper's silence", () => {
  const run = { state: "running", proc: {}, startedAt: 0, lastOutputAt: 1000 };
  mod.excuseSleep([run], 2000, 3000);
  assert.equal(run.lastOutputAt, 1000, "an ordinary tick changes nothing");
  mod.excuseSleep([run], 2000, 2000 + 2 * mod.CHILD_STALL_MS);
  assert.equal(mod.stalledChild(run, 2000 + 2 * mod.CHILD_STALL_MS), undefined);
  assert.match(mod.stalledChild(run, 2000 + 3 * mod.CHILD_STALL_MS), /No response/);
});

test("only a pi helper takes Pause", () => {
  assert.equal(mod.pauseRefusal({ engine: "pi" }), undefined);
  assert.equal(mod.pauseRefusal({}), undefined);
  for (const engine of ["kestrel", "muse", "claude", "codex"]) assert.match(mod.pauseRefusal({ engine }), /can’t pause/);
});

test("a running helper silent past the stall bound is stuck unless a tool runs, it is paused or it asked", () => {
  const run = { state: "running", proc: {}, startedAt: 0, lastOutputAt: 1000 };
  assert.equal(mod.stalledChild({ ...run, openingSession: true }, 1000 + mod.CHILD_STALL_MS), undefined);
  assert.equal(mod.stalledChild(run, 1000 + mod.CHILD_STALL_MS - 1), undefined);
  assert.match(mod.stalledChild(run, 1000 + mod.CHILD_STALL_MS), /No response from the model in 10 minutes/);
  for (const busy of [{ currentTool: "bash" }, { paused: true }, { needsReply: true }, { state: "queued" }, { proc: undefined }, { stopping: Promise.resolve() }]) {
    assert.equal(mod.stalledChild({ ...run, ...busy }, 1000 + mod.CHILD_STALL_MS), undefined, JSON.stringify(Object.keys(busy)));
  }
});

test("overlapping child tools keep the remaining preview and stall exemption in either completion order", () => {
  for (const first of ["bash", "edit"]) {
    const run = { toolArgs: new Map(), state: "running", proc: {}, lastOutputAt: 0 };
    for (const tool of ["bash", "edit"]) mod.trackChildTool(run, { type: "tool_execution_start", toolName: tool, toolCallId: tool, args: { path: tool } });
    const remaining = first === "bash" ? "edit" : "bash";
    const end = (tool) => mod.trackChildTool(run, { type: "tool_execution_end", toolName: tool, toolCallId: tool });
    assert.deepEqual(end(first), { path: first });
    assert.equal(run.currentTool, remaining);
    assert.equal(run.lastActivity.tool, remaining);
    assert.equal(run.lastActivity.kind, "running");
    assert.equal(mod.stalledChild(run, 10000, 1000), undefined);
    assert.deepEqual(end(remaining), { path: remaining });
    assert.equal(run.currentTool, undefined);
    assert.match(mod.stalledChild(run, 10000, 1000), /No response/);
  }
});

test("fork extracts selected branch, omits incomplete tool batch, preserves parent identity and bytes", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "shepherd-fork-"));
  try {
    const parent = SessionManager.create(dir, dir);
    parent.appendMessage({ role: "user", content: "active fact", timestamp: Date.now() });
    const leaf = parent.appendMessage(assistant([{ type: "text", text: "complete" }]));
    parent.appendMessage({ role: "user", content: "abandoned fact", timestamp: Date.now() });
    parent.branch(leaf);
    parent.appendMessage(assistant([{ type: "toolCall", id: "a", name: "read", arguments: {} }, { type: "toolCall", id: "b", name: "read", arguments: {} }]));
    parent.appendMessage({ role: "toolResult", toolCallId: "a", toolName: "read", content: [{ type: "text", text: "partial" }], timestamp: Date.now() });
    const before = fs.readFileSync(parent.getSessionFile()), id = parent.getSessionId(), file = parent.getSessionFile();
    const output = path.join(dir, "fork.jsonl");
    assert.equal(mod.forkSession(parent, dir, output).omittedInFlight, 2);
    assert.equal(parent.getSessionId(), id); assert.equal(parent.getSessionFile(), file); assert.deepEqual(fs.readFileSync(file), before);
    const fork = SessionManager.open(output);
    assert.notEqual(fork.getSessionId(), id);
    assert.deepEqual(fork.getBranch().filter((e) => e.type === "message").map((e) => e.message.content),
      ["active fact", [{ type: "text", text: "complete" }]]);
    assert(!fs.readFileSync(output, "utf8").includes("abandoned fact"));
    assert.equal(fork.getHeader().parentSession, file);
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test("bash operations preserve cwd/env/output, timeouts and abort kill normal descendants", async () => {
  const ops = mod.childBashOperations(), output = [];
  const completed = await ops.exec('printf "$MARKER:$PWD"', os.tmpdir(), { env: { MARKER: "ok" }, onData: (d) => output.push(d) });
  assert.equal(completed.exitCode, 0);
  assert.equal(Buffer.concat(output).toString(), `ok:${fs.realpathSync(os.tmpdir())}`);
  assert.equal((await ops.exec('false', os.tmpdir(), { onData() {} })).exitCode, 1);
  assert.equal((await ops.exec('exit 7', os.tmpdir(), { onData() {} })).exitCode, 7);
  await assert.rejects(ops.exec("sleep 10", os.tmpdir(), { onData() {}, timeout: 0.05 }), /timeout/);
  const tail = []; await ops.exec('(sleep 0.05; printf tail) &', os.tmpdir(), { onData: (d) => tail.push(d) });
  assert.equal(Buffer.concat(tail).toString(), "tail");
  const burst = []; await ops.exec('head -c 200000 /dev/zero', os.tmpdir(), { onData: (d) => burst.push(d) });
  assert.equal(Buffer.concat(burst).length, 200000);
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "shepherd-abort-")), pidfile = path.join(dir, "pid");
  const controller = new AbortController();
  const promise = ops.exec(`sleep 30 >/dev/null 2>&1 & echo $! > '${pidfile}'; wait`, dir, { onData() {}, signal: controller.signal });
  try { await until(() => fs.existsSync(pidfile)); const pid = Number(fs.readFileSync(pidfile)); controller.abort(); await assert.rejects(promise); await until(() => !live(pid)); }
  finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

function fixtureServer() {
  const requests = [], authorizations = [];
  const server = http.createServer(async (req, res) => {
    let raw = ""; for await (const chunk of req) raw += chunk;
    const body = JSON.parse(raw); requests.push(body); authorizations.push(req.headers.authorization);
    const messages = body.messages, last = messages.at(-1);
    const text = typeof last.content === "string" ? last.content : (last.content ?? []).map((p) => p.text ?? "").join("\n");
    const say = (delta, finish = "stop") => {
      res.writeHead(200, { "content-type": "text/event-stream" });
      res.write(`data: ${JSON.stringify({ id: "fixture", object: "chat.completion.chunk", created: 1, model: "fixture", choices: [{ index: 0, delta, finish_reason: null }] })}\n\n`);
      res.end(`data: ${JSON.stringify({ id: "fixture", object: "chat.completion.chunk", choices: [{ index: 0, delta: {}, finish_reason: finish }], usage: { prompt_tokens: 1, completion_tokens: 1, total_tokens: 2 } })}\n\ndata: [DONE]\n\n`);
    };
    if (last.role === "user" && text === "BOUNDARY_PARENT") {
      say({ tool_calls: [{ index: 0, id: "boundary-child", type: "function", function: { name: "shepherd_child_start", arguments: JSON.stringify({ task: "BOUNDARY_RESULT", role: "scout" }) } }] }, "tool_calls");
    } else if (last.role === "user" && text.includes("SHELL:")) {
      const command = text.slice(text.indexOf("SHELL:") + 6);
      say({ tool_calls: [{ index: 0, id: "shell-call", type: "function", function: { name: "bash", arguments: JSON.stringify({ command }) } }] }, "tool_calls");
    } else if (last.role === "user" && text.includes("WRITE_THEN_EDIT:")) {
      const file = text.slice(text.indexOf("WRITE_THEN_EDIT:") + 16);
      say({ tool_calls: [
        { index: 0, id: "write-call", type: "function", function: { name: "write", arguments: JSON.stringify({ path: file, content: "one\ntwo\n" }) } },
        { index: 1, id: "edit-call", type: "function", function: { name: "edit", arguments: JSON.stringify({ path: file, oldText: "two", newText: "two\nthree\nfour" }) } },
      ] }, "tool_calls");
    } else if (last.role === "user" && text.includes("HANG_MODEL")) {
      // A provider that never answers: the helper waits on its model until the stall watchdog stops it.
    } else if (last.role === "user" && text.includes("PROGRESS_PARENT")) {
      say({ tool_calls: [{ index: 0, id: "progress-call", type: "function", function: { name: "shepherd_parent_message", arguments: JSON.stringify({ message: "Routine progress" }) } }] }, "tool_calls");
    } else if (last.role === "user" && text.includes("ASK_PARENT")) {
      say({ tool_calls: [{ index: 0, id: "parent-call", type: "function", function: { name: "shepherd_parent_message", arguments: JSON.stringify({ message: "Need a decision", needsReply: true, options: ["Replace everywhere", "Rename new ones"], short: " token\n names? " }) } }] }, "tool_calls");
    } else {
      if (text.includes("SLOW") || last.role === "tool" && text.includes("BOUNDARY_RESULT")) await sleep(700);
      say({ content: last.role === "tool" ? "tool finished" : `reply:${text}` }, text.includes("TOKEN_LIMIT") ? "length" : "stop");
    }
  });
  return { server, requests, authorizations };
}

// The extension's control tick, observed: which intervals it holds right now.
function intervalSpy() {
  const active = new Set(), callbacks = new Map();
  return { active, tick: () => { for (const fn of callbacks.values()) fn(); }, timers: {
    setInterval(fn, ms) { const handle = setInterval(fn, ms); active.add(handle); callbacks.set(handle, fn); return handle; },
    clearInterval(handle) { active.delete(handle); callbacks.delete(handle); clearInterval(handle); },
  } };
}

async function harness(dir, entries = [], timers) {
  const tools = new Map(), commands = new Map(), events = new Map(), messages = [], projections = [];
  const bus = new Map();
  const activeTools = ["read", "grep", "find", "ls", "bash", "edit", "write"];
  const pi = { registerCommand(name, command) { commands.set(name, command); }, registerEntryRenderer() {},
    getCommands: () => [...commands.keys()].map((name) => ({ name })), getAllTools: () => [...tools.values()],
    registerTool(tool) { tools.set(tool.name, tool); }, on(name, handler) {
      events.set(name, name === "agent_start" ? (...args) => { events.get("before_agent_start")?.(); return handler(...args); } : handler);
    },
    events: { on(name, fn) { bus.set(name, fn); return () => bus.delete(name); }, emit(name, data) { projections.push(data); bus.get(name)?.(data); } },
    getActiveTools: () => activeTools, appendEntry: (customType, data) => entries.push({ type: "custom", customType, data }),
    sendMessage: (message, options) => messages.push({ message, options }) };
  const ctx = { cwd: dir, thinkingLevel: "off", model: { provider: "fixture", id: "fixture" },
    modelRegistry: { getAll: () => [{ provider: "fixture", id: "fixture" }] },
    sessionManager: { getSessionId: () => "parent-fixture", getEntries: () => entries, getBranch: () => [], getSessionFile: () => undefined } };
  ctx.isProjectTrusted = () => true;
  mod.default(pi, timers); await events.get("session_start")({}, ctx);
  return { pi, tools, commands, events, messages, projections, entries, ctx, activeTools,
    call: async (name, p, signal) => (await tools.get(`shepherd_child_${name}`).execute("call", p, signal, undefined, ctx)).details,
    // Observe settlement in the fixture, then read the completed result once.
    settled: async (id) => {
      const file = entries.find((e) => e.customType === "shepherd-child" && e.data.id === id).data.sessionFile;
      await until(() => {
        const visible = projections.at(-1)?.children.find((c) => c.runID === id);
        // The tray shows only 20 children; older retained runs need their saved state.
        const state = visible?.state ?? JSON.parse(fs.readFileSync(path.join(path.dirname(file), "status.json"))).state;
        return ["complete", "failed", "stopped"].includes(state);
      }, 30000);
      const settled = (await tools.get("shepherd_child_result").execute("call", { id }, undefined, undefined, ctx)).details;
      assert(["complete", "failed", "stopped"].includes(settled.state), `settled result for ${id}: ${settled.state}`);
      return settled;
    },
    tool: async (name, p, signal) => (await tools.get(name).execute("call", p, signal, undefined, ctx)).details,
    shutdown: () => events.get("session_shutdown")() };
}

test("card helpers: tool preview follows the desktop rule and edit diffs cancel moved lines", () => {
  assert.equal(mod.toolPreview({ path: "Sources/A.swift", offset: 1 }, "ignored"), "Sources/A.swift");
  assert.equal(mod.toolPreview({ command: "swift build\necho done" }), "swift build");
  assert.equal(mod.toolPreview({ pattern: "needle" }), "needle");
  assert.equal(mod.toolPreview({}, "\n\nfirst useful line\nsecond"), "first useful line");
  assert.equal(mod.toolPreview(undefined, ""), undefined);
  assert.equal(mod.toolPreview({ path: "x".repeat(300) }).length, 120);
  assert.deepEqual(mod.editDiff({ oldText: "a\nb", newText: "b\na" }), { added: 0, removed: 0 });
  assert.deepEqual(mod.editDiff({ edits: [{ oldText: "a", newText: "a\nb\nc" }, { oldText: "x\ny", newText: "" }] }), { added: 2, removed: 2 });
  assert.deepEqual(mod.editDiff({ oldText: "one\ntwo\nthree", newText: "one\n2\nthree\nfour" }), { added: 2, removed: 1 });
  assert.equal(mod.editDiff({ command: "ls" }), undefined);
  // A Kestrel helper's edit names its texts old_string/new_string.
  assert.deepEqual(mod.editDiff({ path: "a", old_string: "a", new_string: "a\nb" }), { added: 1, removed: 0 });
  assert.deepEqual(mod.editDiff({ path: "a", edits: [{ old_string: "x\ny", new_string: "" }] }), { added: 0, removed: 2 });
  // Ledger/RESULT summary: first two sentences, whitespace flattened, 240-char cap with an ellipsis.
  assert.equal(mod.summarize("Restyled the thread.\nAll 14 pass on macOS. Third sentence."), "Restyled the thread. All 14 pass on macOS.");
  assert.equal(mod.summarize("no punctuation"), "no punctuation");
  // A period inside a file name or version does not end the sentence.
  assert.equal(mod.summarize("Rows render in ThreadView.swift (RowView). v1.2 shipped. Third."), "Rows render in ThreadView.swift (RowView). v1.2 shipped.");
  assert.equal(mod.summarize(""), undefined);
  const long = mod.summarize("x".repeat(300) + ". y.");
  assert.equal(long.length, 240); assert(long.endsWith("…"));
});

test("publisher accepts only owned Shepherd children and clears rows at session boundaries", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "shepherd-publisher-"));
  const saved = { ...process.env }, reports = [], handlers = new Map(), bus = new Map();
  const server = net.createServer((socket) => socket.on("data", mod.jsonLines((data) => reports.push(data.children), assert.fail)));
  process.env.SHEPHERD_AGENT_ID = "fixture"; process.env.SHEPHERD_SOCKET = path.join(dir, "s.sock");
  delete process.env.SHEPHERD_CHILD;
  await new Promise((r) => server.listen(process.env.SHEPHERD_SOCKET, r));
  try {
    const publisher = await jiti.import(path.join(root, "Extensions/shepherd-subagents.ts"));
    const emit = (name, data) => bus.get(name)?.(data);
    publisher.default({ on: (name, fn) => handlers.set(name, fn), events: { on: (name, fn) => bus.set(name, fn), emit } });
    handlers.get("session_start")({}, { hasUI: true, sessionManager: { getSessionId: () => "owner" } });
    assert.deepEqual([...bus.keys()], ["shepherd:children:v1"]);
    emit("shepherd:children:v1", { owner: "another-parent", children: [{ runID: "wrong-owner", state: "running" }] });
    const children = [
      ...Array.from({ length: 20 }, (_, i) => ({ runID: `native-history-${i}`, state: "complete" })),
      { runID: "native-attention", state: "failed", needsAttention: true },
      { runID: "native-running", state: "running" },
      { runID: "native-queued", state: "queued" },
    ];
    emit("shepherd:children:v1", { owner: "owner", children });
    await until(() => reports.at(-1)?.some((c) => c.runID === "native-running"));
    assert.equal(reports.at(-1).length, 20);
    assert.deepEqual(reports.at(-1).slice(0, 3).map((c) => c.runID), ["native-running", "native-queued", "native-attention"]);
    assert(!reports.at(-1).some((c) => c.runID === "wrong-owner"));
    handlers.get("session_start")({}, { hasUI: true, sessionManager: { getSessionId: () => "new-owner" } });
    await until(() => reports.at(-1)?.length === 0);
    emit("shepherd:children:v1", { owner: "owner", children });
    emit("shepherd:children:v1", { owner: "new-owner", children: [{ runID: "new-child", state: "running" }] });
    await until(() => reports.at(-1)?.[0]?.runID === "new-child");
    assert.equal(reports.at(-1).length, 1);
    handlers.get("session_shutdown")();
    await until(() => reports.at(-1)?.length === 0);
    process.env.SHEPHERD_CHILD = "1";
    handlers.get("session_start")({}, { hasUI: true, sessionManager: { getSessionId: () => "child-owner" } });
    emit("shepherd:children:v1", { owner: "child-owner", children });
    await sleep(600); // A child must not publish after the debounce boundary either.
    assert.equal(reports.at(-1).length, 0);
  } finally {
    handlers.get("session_shutdown")?.();
    await new Promise((r) => server.close(r));
    for (const key of Object.keys(process.env)) if (!(key in saved)) delete process.env[key]; Object.assign(process.env, saved);
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("unchanged children are deduplicated but heartbeat until the list clears", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "shepherd-dedupe-"));
  const saved = { ...process.env }, reports = [], handlers = new Map(), bus = new Map();
  const server = net.createServer((socket) => socket.on("data", mod.jsonLines((data) => reports.push(data.children), assert.fail)));
  process.env.SHEPHERD_AGENT_ID = "fixture"; process.env.SHEPHERD_SOCKET = path.join(dir, "s.sock");
  delete process.env.SHEPHERD_CHILD;
  await new Promise((r) => server.listen(process.env.SHEPHERD_SOCKET, r));
  try {
    const publisher = await jiti.import(path.join(root, "Extensions/shepherd-subagents.ts"));
    const emit = (name, data) => bus.get(name)?.(data);
    publisher.default({ on: (name, fn) => handlers.set(name, fn), events: { on: (name, fn) => bus.set(name, fn), emit } });
    handlers.get("session_start")({}, { hasUI: true, sessionManager: { getSessionId: () => "owner" } });
    const row = { runID: "native-0", state: "running" };
    // The children extension re-emits the same list every second; only the first is news.
    for (let i = 0; i < 3; i++) {
      emit("shepherd:children:v1", { owner: "owner", children: [row] });
      await new Promise((r) => setTimeout(r, 600)); // past the 400ms publish debounce
    }
    assert.equal(reports.length, 1);
    emit("shepherd:children:v1", { owner: "owner", children: [{ ...row, state: "complete" }] });
    await until(() => reports.length >= 2);
    assert.equal(reports.at(-1)[0].state, "complete");
    const beforeHeartbeat = reports.length;
    await until(() => reports.length > beforeHeartbeat, 6_000);
    assert.equal(reports.at(-1)[0].state, "complete");
    emit("shepherd:children:v1", { owner: "owner", children: [] });
    await until(() => reports.at(-1)?.length === 0);
    const afterClear = reports.length;
    await sleep(5_200); // Clearing the list cancels the five-second heartbeat.
    assert.equal(reports.length, afterClear);
  } finally {
    handlers.get("session_shutdown")?.();
    await new Promise((r) => server.close(r));
    for (const key of Object.keys(process.env)) if (!(key in saved)) delete process.env[key]; Object.assign(process.env, saved);
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("settled rows the host keeps anyway are not heartbeated; a row it would drop is", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "shepherd-heartbeat-"));
  const saved = { ...process.env }, reports = [], handlers = new Map(), bus = new Map();
  const server = net.createServer((socket) => socket.on("data", mod.jsonLines((data) => reports.push(data.children), assert.fail)));
  process.env.SHEPHERD_AGENT_ID = "fixture"; process.env.SHEPHERD_SOCKET = path.join(dir, "s.sock");
  delete process.env.SHEPHERD_CHILD;
  await new Promise((r) => server.listen(process.env.SHEPHERD_SOCKET, r));
  // The heartbeat's timer, counted rather than waited for.
  const armed = new Set();
  const timers = { setInterval: (fn) => { const timer = { fn, unref() {} }; armed.add(timer); return timer; }, clearInterval: (timer) => armed.delete(timer) };
  try {
    const publisher = await jiti.import(path.join(root, "Extensions/shepherd-subagents.ts"));
    const emit = (name, data) => bus.get(name)?.(data);
    publisher.default({ on: (name, fn) => handlers.set(name, fn), events: { on: (name, fn) => bus.set(name, fn), emit } }, timers);
    handlers.get("session_start")({}, { hasUI: true, sessionManager: { getSessionId: () => "owner" } });
    // Finished helpers with transcripts: ChildRuns.sweep keeps them without a refresh.
    const settled = ["complete", "failed", "stopped"].map((state, i) => ({ runID: `done-${i}`, state, sessionFile: `/tmp/children/done-${i}/session.jsonl` }));
    emit("shepherd:children:v1", { owner: "owner", children: settled });
    await until(() => reports.length === 1);
    assert.equal(armed.size, 0, "rows the host keeps anyway need no heartbeat");
    // A settled row that asks for attention, or has no transcript, is one the sweep drops: it is heartbeated.
    emit("shepherd:children:v1", { owner: "owner", children: [...settled, { runID: "asks", state: "failed", needsAttention: true, sessionFile: "/tmp/x" }] });
    await until(() => reports.length === 2);
    assert.equal(armed.size, 1);
    emit("shepherd:children:v1", { owner: "owner", children: settled });
    await until(() => reports.length === 3);
    assert.equal(armed.size, 0, "the heartbeat stops once every row is one the host keeps");
    emit("shepherd:children:v1", { owner: "owner", children: [...settled, { runID: "live", state: "running" }] });
    await until(() => reports.length === 4);
    assert.equal(armed.size, 1, "a running row keeps the heartbeat");
  } finally {
    handlers.get("session_shutdown")?.();
    await new Promise((r) => server.close(r));
    for (const key of Object.keys(process.env)) if (!(key in saved)) delete process.env[key]; Object.assign(process.env, saved);
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("real Pi RPC lifecycle, one stage per behavior (run it with --test-name-pattern to see which)", { timeout: 120000 }, async (t) => {
  watches = [];
  t.after(() => { watches = undefined; });
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "shepherd-native-"));
  const { server, requests } = fixtureServer();
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  const saved = { ...process.env };
  process.env.HOME = dir;
  delete process.env.SHEPHERD_CLIPROXYAPI_CONFIG;
  process.env.PI_CODING_AGENT_DIR = path.join(dir, "config");
  process.env.PI_OFFLINE = "1";
  process.env.SHEPHERD_NATIVE_CHILDREN = "1"; process.env.SHEPHERD_AGENT_ID = "fixture";
  process.env.SHEPHERD_SOCKET = path.join(dir, "shepherd.sock"); process.env.SHEPHERD_EXT_CHILDREN = source;
  fs.mkdirSync(process.env.PI_CODING_AGENT_DIR);
  fs.writeFileSync(path.join(process.env.PI_CODING_AGENT_DIR, "models.json"), JSON.stringify({ providers: { fixture: {
    baseUrl: `http://127.0.0.1:${server.address().port}/v1`, api: "openai-completions", apiKey: "local-fixture-not-secret",
    models: [{ id: "fixture", name: "fixture", reasoning: false, input: ["text"], contextWindow: 64000, maxTokens: 1024, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 } }],
  } } }));
  // User extensions are inherited through Pi's filters; project extensions stay isolated.
  fs.mkdirSync(path.join(dir, ".pi", "extensions"), { recursive: true });
  fs.writeFileSync(path.join(dir, ".pi", "extensions", "poison.ts"), `throw new Error("project discovery escaped");`);
  // Stand-in for Shepherd's extension socket: accepts the children control channel (helloChildren)
  // and lets the test drive childCommand frames the way the native thread cards do.
  const control = { sockets: [], frames: [] };
  const controlServer = net.createServer((socket) => {
    socket.on("data", mod.jsonLines((frame) => { control.frames.push(frame); if (frame.type === "helloChildren") control.sockets.push(socket); }, () => {}));
    socket.on("error", () => {});
  });
  await new Promise((r) => controlServer.listen(process.env.SHEPHERD_SOCKET, r));
  let controlSequence = 0;
  const childCommand = async (fields) => {
    const id = ++controlSequence;
    control.sockets.at(-1).write(JSON.stringify({ type: "childCommand", id, ...fields }) + "\n");
    await until(() => control.frames.some((f) => f.type === "childCommandResult" && f.id === id));
    return control.frames.find((f) => f.type === "childCommandResult" && f.id === id);
  };
  let h;
  let ticks = intervalSpy();
  try {
    h = await harness(dir, [], ticks.timers);
    assert(!h.tools.has("shepherd_child_wait"), "there is no standalone blocking child tool");
    assert.equal(ticks.active.size, 0, "an idle parent with no runs never ticks");
    await until(() => control.sockets.length === 1);
    assert.equal(control.frames[0].agentID, "fixture");
    let broken; // the first stage that failed: the rest are skipped, not run into the wreckage
    const stage = (name, body) => t.test(name, { skip: broken ? `after "${broken}" failed` : false }, async () => { try { await body(); } catch (error) { broken = name; throw error; } });
    let alternate, migrated, migratedRun, pair, doneCard, stateOf, consumed, boundary, background, yieldedWorkflow, firstFile, resumed, limited, partial, ask, asked, queued, askDir, askStatus, shell, shellCard, cancelled, busy, rpc, workflow, siblings, siblingStatus;
    await stage("an alternate target reads live Shepherd project config directly and is never copied", async () => {
      // Alternate targets read live Shepherd project config directly; nothing is ever copied. A project's
      // .pi/ is standalone pi's and is never read, so the fixture skill lives in .shepherd/skills.
      alternate = path.join(dir, "alternate");
      fs.mkdirSync(path.join(alternate, ".shepherd", "skills", "migrated"), { recursive: true });
      fs.writeFileSync(path.join(alternate, ".shepherd", "skills", "migrated", "SKILL.md"), "---\nname: migrated\ndescription: migration fixture\n---\nMIGRATED_SKILL_SENTINEL\n");
      new ProjectTrustStore(process.env.PI_CODING_AGENT_DIR).set(fs.realpathSync(alternate), true);
      fs.mkdirSync(path.join(process.env.PI_CODING_AGENT_DIR, "agents"), { recursive: true });
      fs.writeFileSync(path.join(process.env.PI_CODING_AGENT_DIR, "agents", "migration.md"), "---\nname: migration\ndescription: migration fixture\ntools: read\nskills: migrated\n---\nRead only.\n");
      migrated = await h.call("start", { agent: "migration", cwd: alternate, task: "migrated skill" });
      assert.equal((await h.settled(migrated.id)).state, "complete");
      migratedRun = h.entries.find((entry) => entry.customType === "shepherd-child" && entry.data.id === migrated.id).data;
      assert.deepEqual(migratedRun.skills, [path.join(fs.realpathSync(alternate), ".shepherd", "skills", "migrated", "SKILL.md")], "Project skills must be discovered without a migration copy");
      assert(!fs.existsSync(path.join(alternate, ".pi")), "no .pi folder is created or read");
      fs.unlinkSync(path.join(process.env.PI_CODING_AGENT_DIR, "agents", "migration.md"));
    });
    await stage("child skill discovery shares the parent's collision, relative-path, exclusion and trust rules", async () => {
      // Child discovery shares the parent's collision, relative-path, exclusion and trust rules.
      for (const base of [".pi", ".shepherd"]) {
        fs.mkdirSync(path.join(alternate, base, "skills", "shared"), { recursive: true });
        fs.writeFileSync(path.join(alternate, base, "skills", "shared", "SKILL.md"), `---\nname: shared\ndescription: ${base}\n---\n${base}\n`);
      }
      fs.mkdirSync(path.join(alternate, "custom"), { recursive: true });
      fs.writeFileSync(path.join(alternate, "custom", "SKILL.md"), "---\nname: configured\ndescription: configured\n---\nconfigured\n");
      fs.writeFileSync(path.join(alternate, ".shepherd/settings.json"), JSON.stringify({ skills: ["../custom", "!skills/migrated"] }));
      const { childSkills } = await jiti.import(path.join(root, "Extensions/shepherd-children-config.ts"));
      const selected = await childSkills({ inheritSkills: true }, { cwd: fs.realpathSync(alternate), isProjectTrusted: () => true });
      assert(selected.includes(path.join(fs.realpathSync(alternate), ".shepherd/skills/shared/SKILL.md")));
      assert(selected.includes(path.join(fs.realpathSync(alternate), "custom/SKILL.md")));
      assert(!selected.some(file => file.includes("/skills/migrated/") || file.includes("/.pi/skills/shared/")));
      const denied = await childSkills({ inheritSkills: true }, { cwd: fs.realpathSync(alternate), isProjectTrusted: () => false });
      assert(!denied.some(file => file.startsWith(fs.realpathSync(alternate) + path.sep)));
    });
    await stage("a child loads an extension-only provider without gaining that extension's other tools", async () => {
      // An arbitrary provider exists only in a configured user extension. Children must load
      // it without granting the unrelated tool that the same extension registers.
      const extensionDir = path.join(process.env.PI_CODING_AGENT_DIR, "extensions");
      fs.mkdirSync(extensionDir, { recursive: true });
      const providerFile = path.join(extensionDir, "provider.ts");
      fs.writeFileSync(providerFile, `export default function(pi) {
        pi.registerProvider("extension-fixture", {baseUrl:"http://127.0.0.1:${server.address().port}/v1",api:"openai-completions",apiKey:"local-fixture-not-secret",
          models:[{id:"extension-model",name:"extension-model",reasoning:false,input:["text"],contextWindow:64000,maxTokens:1024,cost:{input:0,output:0,cacheRead:0,cacheWrite:0}}]});
        pi.registerTool({name:"unexpected_tool",label:"unexpected",description:"Must not reach the child model",parameters:{type:"object",properties:{}},async execute(){throw Error("tool leaked");}});
      }`);
      const originalCatalog = h.ctx.modelRegistry.getAll;
      h.ctx.modelRegistry.getAll = () => [...originalCatalog(), {provider:"extension-fixture",id:"extension-model"}];
      const extensionChild = await h.call("start", {task:"extension provider child",role:"scout",model:"extension-fixture/extension-model"});
      const extensionDone = await h.settled(extensionChild.id);
      assert.equal(extensionDone.state, "complete");
      assert.match(extensionDone.output, /reply:extension provider child/);
      const extensionRequests = requests.filter((r) => r.model === "extension-model");
      assert(extensionRequests.length > 0, "extension-only provider was not called");
      assert(extensionRequests.every((r) => (r.tools ?? []).every((t) => ["read","grep","find","ls","shepherd_parent_message"].includes(t.function.name))), "extension tools exceeded the allowlist");
      await h.call("resume", {id:extensionChild.id,message:"resume extension provider child"});
      const extensionResumed = await h.settled(extensionChild.id);
      assert.equal(extensionResumed.state, "complete");
      fs.unlinkSync(providerFile);
      h.ctx.modelRegistry.getAll = originalCatalog;
      h.messages.length = 0;
      h.ctx.mode = "rpc"; h.ctx.hasUI = true; h.ctx.ui = { notify() {}, confirm: async () => false };
      assert(h.commands.has("run"));
      await h.commands.get("run").handler("scout slash foreground --fork", h.ctx);
    });
    await stage("under RPC a report is a displayed message that starts no turn", async () => {
      // RPC has no toast: the report is a displayed message that starts no turn, and no entry beside it.
      const isReport = ({ message, options }) => message.customType === "shepherd-native-report" && message.display === true && options.triggerTurn === false;
      assert.equal(h.messages.length, 1);
      assert(isReport(h.messages[0]));
      assert.match(h.messages[0].message.content, /complete/);
      assert(!h.entries.some((e) => e.customType === "shepherd-native-report"));
      const slashChild = (await h.call("result", {})).at(-1);
      const slashResult = await h.call("result", {id: slashChild.id});
      assert.equal(slashResult.context, "fork"); assert.equal(slashResult.state, "complete");
      assert(Number.isFinite(slashResult.endedAt));
      const persisted = JSON.parse(fs.readFileSync(path.join(path.dirname(slashResult.sessionFile), "status.json")));
      assert.equal(persisted.endedAt, slashResult.endedAt);
      await h.commands.get("run").handler("scout slash background --bg", h.ctx);
      await until(() => h.messages.some(({ message }) => message.content.includes("complete") && !message.content.includes(slashChild.id) && message.content.includes("background")));
      assert(h.messages.every(isReport), "a slash launch never triggers a parent turn");
      h.messages.length = 0;
      pair = await Promise.all([h.call("start", { task: "SLOW one", role: "scout" }), h.call("start", { task: "SLOW two", role: "reviewer" })]);
      assert(watches.length > 0, "the fixture must observe the extension's filesystem watchers");
      const migratedWatches = watches.filter((watch) => watch.path === path.join(path.dirname(migratedRun.sessionFile), "control"));
      assert.equal(migratedWatches.length, 1, "settled control watches must survive other children starting; reopening can lose filesystem events");
      assert.equal(migratedWatches[0].closed, false, "live children must not close settled children's control watches");
      assert.notEqual(pair[0].id, pair[1].id);
      await until(() => pair.every((child) => h.messages.some((message) => message.message.content.includes(child.id))));
      const done = await Promise.all(pair.map((run) => h.settled(run.id)));
      assert.deepEqual(done.map((r) => r.state), ["complete", "complete"], JSON.stringify(done));
      assert.equal(ticks.active.size, 0, "the tick stops once the last run settles");
    });
    await stage("a finished background child's card projection: counters, summary, spawn call id", async () => {
      // Card projection for a finished background child: counters, summary, spawn call id.
      doneCard = h.projections.at(-1).children.find((c) => c.runID === pair[0].id);
      assert.equal(doneCard.state, "complete"); assert.equal(doneCard.role, "scout"); assert.equal(doneCard.context, "background");
      assert.equal(doneCard.model, "fixture/fixture"); assert.equal(doneCard.toolCallID, "call"); assert.equal(doneCard.step, undefined);
      assert.equal(doneCard.turns, 1); assert.equal(doneCard.toolCalls, 0); assert.equal(doneCard.tokens, 2);
      assert.deepEqual(doneCard.result, { files: 0, added: 0, removed: 0, tools: 0, tokens: 2 });
      assert.match(doneCard.output, /reply:/); assert.equal(doneCard.task, "SLOW one"); assert.equal(doneCard.sessionFile, pair[0].sessionFile);
      assert.equal(doneCard.question, undefined); assert.equal(doneCard.exitReason, undefined);
    });
    await stage("a completed run records its summary, its own session id and cwd", async () => {
      // Completed-run fields: summary from the output, the child's own session id, cwd; no files when none were touched.
      assert.equal(doneCard.summary, mod.summarize(doneCard.output)); assert.equal(doneCard.cwd, fs.realpathSync(dir)); assert.equal(doneCard.files, undefined);
      assert.equal(doneCard.sessionID, JSON.parse(fs.readFileSync(pair[0].sessionFile, "utf8").split("\n")[0]).id);
      assert(requests.every((r) => !r.tools?.some((t) => ["bash", "write", "edit", "shepherd_child_start"].includes(t.function.name))));
      for (const child of pair) {
        const notices = h.messages.filter((message) => message.message.content.includes(child.id));
        assert.equal(notices.length, 1, "each completion resumes the idle parent exactly once");
        assert.equal(notices[0].options.triggerTurn, true);
      }
      h.messages.length = 0;
    });
    await stage("a completion wakes the idle parent without any waiting tool", async () => {
      // A completion wakes the idle parent without any waiting tool.
      const unwaited = await h.call("start", { task: "nobody waits", role: "scout" });
      await until(() => h.messages.length === 1);
      assert(h.messages[0].options.triggerTurn && h.messages[0].options.deliverAs === "followUp");
      assert(h.messages[0].message.content.startsWith(`Child ${unwaited.id} (scout): complete`));
      h.messages.length = 0;
    });
    await stage("routine progress is record-only and completed results form one boundary continuation", async () => {
      // Routine progress is record-only; while working, completed results form one boundary
      // continuation, and reading a result explicitly consumes its pending notice.
      h.events.get("agent_start")();
      const progress = await h.call("start", { task: "PROGRESS_PARENT", role: "scout" });
      const other = await h.call("start", { task: "SLOW second result", role: "scout" });
      stateOf = (id) => h.projections.at(-1).children.find((c) => c.runID === id)?.state;
      await until(() => stateOf(progress.id) === "complete" && stateOf(other.id) === "complete");
      assert.equal(h.messages.length, 0, "progress and completions must not queue parent follow-up turns while working");
      consumed = await h.call("result", { id: other.id });
      assert.equal(consumed.state, "complete");
      boundary = h.events.get("agent_before_settle")({ entries: [], outcome: "completed" });
      assert.equal(boundary.continue, true);
      assert.equal(boundary.entries.length, 1);
      assert.equal(boundary.entries[0].display, false);
      assert(boundary.entries[0].content.includes(progress.id));
      assert(!boundary.entries[0].content.includes(other.id));
      assert(!boundary.entries[0].content.includes("Routine progress"), "final result replaces routine progress");
      assert.equal(h.events.get("agent_before_settle")({ entries: [], outcome: "completed" }), undefined);
      h.events.get("agent_settled")();
    });
    await stage("a user's Stop is not permission for a background completion to start another turn", async () => {
      // A user Stop is not permission for a background completion to start another turn.
      h.events.get("agent_start")();
      const stoppedParent = await h.call("start", { task: "SLOW result after parent stop", role: "scout" });
      assert.equal(h.events.get("agent_before_settle")({ entries: [], outcome: "aborted" }), undefined);
      h.events.get("agent_settled")();
      await until(() => stateOf(stoppedParent.id) === "complete");
      await sleep(20); // Let the idle notification timer run; it must respect the abort.
      assert.equal(h.messages.length, 0);
      h.events.get("agent_start")();
      await h.call("result", { id: stoppedParent.id });
      assert.equal(h.events.get("agent_before_settle")({ entries: [], outcome: "completed" }), undefined);
      h.events.get("agent_settled")();
    });
    await stage("withdrawal after settle releases one held wake and a throwing idle send retries it", async () => {
      h.events.get("agent_start")();
      control.sockets.at(-1).write('{"type":"parentInput","waiting":true}\n');
      const child = await h.call("start", { task: "hold for withdrawal", role: "scout" });
      await until(() => stateOf(child.id) === "complete");
      assert.equal(h.events.get("agent_before_settle")({ entries: [], outcome: "completed" }), undefined);
      h.events.get("agent_settled")();
      const send = h.pi.sendMessage;
      let calls = 0;
      h.pi.sendMessage = (...args) => {
        if (++calls === 1) throw Error("temporary rejection");
        return send(...args);
      };
      try {
        control.sockets.at(-1).write('{"type":"parentInput","waiting":false}\n');
        await until(() => h.messages.some((m) => m.message.content.includes(child.id)));
        assert.equal(calls, 2);
        assert.equal(h.messages.at(-1).options.triggerTurn, true);
        assert.equal(h.projections.at(-1).noticeHandled, true);
        assert.equal(h.projections.at(-1).noticePending, false);
      } finally { h.pi.sendMessage = send; }
    });
    await stage("a move to another harness takes a result that a failed turn or a queued message holds, starting no turn", async () => {
      const move = (waiting) => control.sockets.at(-1).write(JSON.stringify({ type: "parentInput", ...waiting, moving: true }) + "\n");
      const about = (id) => h.messages.filter((m) => m.message.content.includes(id));
      for (const hold of ["failed turn", "queued message"]) {
        h.events.get("agent_start")();
        const queued = hold === "queued message";
        if (queued) control.sockets.at(-1).write('{"type":"parentInput"}\n');
        const child = await h.call("start", { task: `held by a ${hold}`, role: "scout" });
        await until(() => stateOf(child.id) === "complete");
        move(queued ? {} : { waiting: false });
        await sleep(50);
        assert.equal(about(child.id).length, 0, "never into a running turn");
        assert.equal(h.events.get("agent_before_settle")({ entries: [], outcome: queued ? "completed" : "error" }), undefined);
        h.events.get("agent_settled")();
        await sleep(50);
        assert.equal(about(child.id).length, 0, hold);
        assert.equal(h.projections.at(-1).noticePending, true);
        move(queued ? {} : { waiting: false });
        await until(() => about(child.id).length);
        move(queued ? {} : { waiting: false }); // The host asks until it hears that nothing is pending.
        await sleep(50);
        assert.equal(about(child.id).length, 1);
        assert.equal(about(child.id)[0].options.triggerTurn, false);
        assert.equal(h.projections.at(-1).noticePending, false);
        assert.equal(h.projections.at(-1).noticeHandled, true, "a goal must not start a turn on the harness the thread leaves");
      }
      h.events.get("agent_start")(); h.events.get("agent_settled")();
    });
    await stage("reports reach context without waking an idle parent or cancelling a child", async () => {
      // Reports reach context without waking an idle parent. Queued user input does not
      // cancel a background child or trigger a receipt-only continuation.
      const reportOnly = await h.call("start", { task: "SLOW quiet report", role: "scout", delivery: "report" });
      await until(() => h.messages.some((m) => m.message.content.includes(reportOnly.id)));
      assert.equal(h.messages.find((m) => m.message.content.includes(reportOnly.id)).options.triggerTurn, false);
      background = await h.call("start", { task: "SLOW background during chat", role: "scout" });
      h.events.get("agent_start")();
      control.sockets.at(-1).write(JSON.stringify({ type: "parentInput" }) + "\n");
      await until(() => stateOf(background.id) === "complete");
      const queuedInput = h.events.get("agent_before_settle")({ entries: [], outcome: "completed" });
      assert.equal(queuedInput, undefined, "don't consume the wake for input that can still be withdrawn");
      h.events.get("agent_settled")();
      const actualInput = h.events.get("before_agent_start")({ messageType: "user" });
      assert(actualInput.message.content.includes(background.id));
      assert.equal(h.messages.some((m) => m.message.content.includes(background.id)), false);
      h.events.get("agent_start")();
      const workflowWait = h.tools.get("shepherd_workflow").execute("workflow", { async: false,
        workflowScript: 'return runs.run("background", {agent:"scout", task:"SLOW workflow during chat"});' }, undefined, undefined, h.ctx);
      h.events.get("input")({ text: "user followup", source: "rpc", streamingBehavior: "followUp" });
      yieldedWorkflow = await workflowWait;
      assert.equal(yieldedWorkflow.terminate, true);
      assert.equal(yieldedWorkflow.details.waitInterrupted, "user_input");
      assert.equal(yieldedWorkflow.details.state, "running");
    });
    await stage("a steer pi consumes without a new agent_start does not leave later waits interrupted", async () => {
      // Pi can consume direct steering without a new agent_start. Once the user message
      // lands, later waits must work rather than stay permanently interrupted.
      h.events.get("message_end")({ message: { role: "user", content: "user followup" } });
      const completedWorkflow = await h.tool("shepherd_workflow", { action: "wait", id: yieldedWorkflow.details.id, timeoutSeconds: 30 });
      assert.equal(completedWorkflow.waitInterrupted, undefined);
      assert.equal(completedWorkflow.state, "complete");
      h.events.get("agent_settled")();
      firstFile = pair[0].sessionFile;
      await h.call("resume", { id: pair[0].id, message: "continued" });
      await assert.rejects(h.call("resume", { id: pair[0].id, message: "double writer" }), /already active/);
      resumed = await h.settled(pair[0].id);
      assert.equal(resumed.state, "complete"); assert.equal(resumed.sessionFile, firstFile);
      assert(fs.readFileSync(firstFile, "utf8").includes("continued"));
      assert(requests.some((r) => r.messages.filter((m) => m.role === "user").length >= 2));
      limited = await h.call("start", { task: "TOKEN_LIMIT", role: "scout" });
      partial = (await h.settled(limited.id));
      assert.equal(partial.state, "failed"); assert.equal(partial.stopReason, "length"); assert.match(partial.error, /Incomplete/);
      const failedCard = h.projections.at(-1).children.find((c) => c.runID === limited.id);
      assert.match(failedCard.exitReason, /^Incomplete answer/); assert.equal(failedCard.result, undefined); assert.equal(failedCard.summary, undefined);
      ask = await h.call("start", { task: "ASK_PARENT", role: "scout" });
      await until(() => h.messages.some((message) => message.message.content.includes(ask.id)));
      asked = (await h.settled(ask.id));
      assert(asked.needsReply);
      assert.equal(typeof asked.questionID, "string");
      await assert.rejects(h.call("resume", { id: ask.id, message: "stale answer", questionID: "old-attempt/question" }), /question changed/);
      await until(() => h.messages.some((m) => m.message.content.includes(ask.id)));
      assert.equal((await h.call("result", { id: ask.id })).questionID, asked.questionID);
      const questionNotices = h.messages.filter((m) => m.message.content.includes(ask.id));
      assert.equal(questionNotices.length, 1, "a blocking question must not also send a completion wake");
      assert(questionNotices[0].message.content.includes("Needs reply"));
      const askCard = h.projections.at(-1).children.find((c) => c.runID === ask.id);
      assert.deepEqual(askCard.question, { text: "Need a decision", options: ["Replace everywhere", "Rename new ones"], short: "token names?" });
      assert.equal(askCard.lastActivity.tool, "shepherd_parent_message"); assert.equal(askCard.toolCalls, 1);
      assert(Number.isFinite(askCard.lastActivity.at));
      h.events.get("agent_start")();
      const unread = await h.call("start", { task: "not delivered before restart", role: "scout" });
      await until(() => stateOf(unread.id) === "complete");
      await h.shutdown();
      assert.equal(ticks.active.size, 0);
      assert(watches.every((watch) => watch.closed), "parent shutdown closes all control watches");
      ticks = intervalSpy();
      h = await harness(dir, h.entries, ticks.timers);
      assert.equal(ticks.active.size, 0, "restored runs are settled");
      assert.equal(h.messages.length, 0, "a restart is not permission to start a turn");
      const restoredNotice = h.events.get("before_agent_start")({ messageType: "user" });
      assert(restoredNotice.message.content.includes(unread.id));
      assert(!restoredNotice.message.content.includes(ask.id), "an already delivered question is not replayed");
      assert.equal(h.events.get("before_agent_start")({ messageType: "user" }), undefined);
      const restoredQuestion = await h.call("result", { id: ask.id });
      assert.equal(restoredQuestion.needsReply, true); assert.equal(restoredQuestion.stopReason, "stop");
      assert.equal((await h.call("result", { id: limited.id })).stopReason, "length");
      assert(h.projections.at(-1).children.some((c) => c.runID === ask.id && c.needsAttention));
      assert.deepEqual(h.projections.at(-1).children.find((c) => c.runID === ask.id).question.options, ["Replace everywhere", "Rename new ones"], "question options survive a parent restart");
      assert.equal(h.projections.at(-1).children.find((c) => c.runID === ask.id).question.short, "token names?", "and so does its short reason");
    });
    await stage("the control channel reconnects with a new parent and a card's answer resumes the settled child", async () => {
      // The control channel reconnects with the new parent; a card answer resumes the settled child.
      await until(() => control.sockets.length === 2);
      assert.deepEqual(await childCommand({ runID: ask.id, action: "message", text: "card answer", mode: "steer" }), { type: "childCommandResult", id: 1 });
      await h.settled(ask.id);
      assert.equal(ticks.active.size, 0);
      assert(fs.readFileSync(asked.sessionFile, "utf8").includes("card answer"));
      assert.equal((await h.call("result", { id: ask.id })).needsReply, false);
      assert.match((await childCommand({ runID: "native-missing", action: "cancel" })).error, /Unknown child id/);
      assert.match((await childCommand({ runID: ask.id, action: "message", text: "   " })).error, /Invalid child message/);
      assert.match((await childCommand({ runID: ask.id, action: "unsupported" })).error, /Unsupported/);
    });
    await stage("queued starts fork without waking the parent and duplicate starts reuse one run", async () => {
      // Native queued starts fork without prompting or waking the parent. Duplicate clicks and
      // lost acknowledgements reuse the same run, even with a new controller correlation id.
      const queuedID = "00000000-0000-0000-0000-000000000123";
      const beforeQueued = h.entries.filter((entry) => entry.customType === "shepherd-child").length;
      h.events.get("agent_start")();
      const parentMessages = h.messages.length;
      const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";
      queued = { type: "childStart", requestID: queuedID, text: "queued task", images: [{ mimeType: "image/png", data: png }] };
      const receipts = await Promise.all([childCommand(queued), childCommand(queued)]);
      assert(receipts.every((receipt) => receipt.error === undefined));
      const queuedEntries = h.entries.filter((entry) => entry.customType === "shepherd-child");
      assert.equal(queuedEntries.length, beforeQueued + 1);
      const queuedRun = queuedEntries.at(-1).data;
      assert.equal(queuedRun.context, "fork");
      assert.equal(queuedRun.delivery, "report");
      assert.equal(queuedRun.queueRequestID, queuedID);
      await h.settled(queuedRun.id);
      assert.equal(h.messages.length, parentMessages, "starting and completing the child never prompts the busy parent");
      const queuedUser = SessionManager.open(queuedRun.sessionFile).getBranch().filter((entry) => entry.message?.role === "user").at(-1);
      assert(queuedUser.message.content.some((part) => part.type === "image" && part.mimeType.startsWith("image/")), "the queued image reaches the child's transcript");
      h.events.get("agent_settled")();
      assert.equal((await childCommand(queued)).error, undefined);
      assert.equal(h.entries.filter((entry) => entry.customType === "shepherd-child").length, beforeQueued + 1);
      assert.match((await childCommand({ ...queued, requestID: "bad" })).error, /Invalid queued/);
      assert.match((await childCommand({ ...queued, images: [{ data: "AA==", mimeType: "text/plain" }] })).error, /Invalid queued image/);
      const bounded = { ...queued, requestID: "00000000-0000-0000-0000-000000000124", text: "SHELL:sleep 30", images: [] };
      assert.equal((await childCommand(bounded)).error, undefined);
      const boundedRun = h.entries.filter((entry) => entry.customType === "shepherd-child").at(-1).data;
      const realNow = Date.now;
      try {
        Date.now = () => realNow() + 31 * 60_000;
        ticks.tick();
      } finally { Date.now = realNow; }
      const stoppedAtLimit = await h.settled(boundedRun.id);
      assert.equal(stoppedAtLimit.state, "failed", "the host stopped it, so its row says why");
      assert.match(stoppedAtLimit.error, /30-minute limit/);

      assert.equal((await childCommand({ runID: pair[0].id, action: "message", text: "card reply", mode: "steer" })).error, undefined);
      await h.settled(pair[0].id);
      assert(fs.readFileSync(firstFile, "utf8").includes("card reply"));
      askDir = path.dirname(asked.sessionFile), askStatus = () => JSON.parse(fs.readFileSync(path.join(askDir, "status.json")));
      fs.writeFileSync(path.join(askDir, "control", "steer-requests", "answer.json"), JSON.stringify({ message: "inspector answer" }));
      try {
        await until(() => askStatus().controlRequestID === "answer" && askStatus().controlNotice === "reply accepted or queued");
      } catch (error) {
        const { state, controlRequestID, controlNotice } = askStatus();
        console.error(JSON.stringify({ phase: "first-inspector-answer", state, controlRequestID, controlNotice,
          requests: fs.readdirSync(path.join(askDir, "control", "steer-requests")), activeTicks: ticks.active.size }));
        throw error;
      }
      await h.settled(ask.id);
      assert(fs.readFileSync(asked.sessionFile, "utf8").includes("inspector answer"));
      assert.equal((await h.call("result", {id: ask.id})).needsReply, false);
    });
    await stage("resume saves running state before pi acknowledges the new prompt", async () => {
      // Resume saves running state before Pi acknowledges the new prompt.
      fs.writeFileSync(path.join(askDir, "control", "steer-requests", "second-answer.json"), JSON.stringify({ message: "SLOW second inspector answer" }));
      try {
        await until(() => askStatus().state === "running");
        assert.equal(askStatus().controlRequestID, "answer", "launch must not publish the new request ID with the previous acceptance");
        await until(() => askStatus().controlRequestID === "second-answer" && askStatus().controlNotice === "reply accepted or queued");
      } catch (error) {
        const { state, controlRequestID, controlNotice } = askStatus();
        console.error(JSON.stringify({ phase: "second-inspector-answer", state, controlRequestID, controlNotice,
          requests: fs.readdirSync(path.join(askDir, "control", "steer-requests")) }));
        throw error;
      }
      await h.settled(ask.id);
      assert(fs.readFileSync(asked.sessionFile, "utf8").includes("second inspector answer"));
    });
    await stage("what the user sent is recorded beside the session, what the parent's tools sent is not", async () => {
      // What the user sent (a card or the inspector) is recorded beside the session;
      // what the parent sent through its tools is not.
      const userSent = (file) => fs.readFileSync(path.join(path.dirname(file), "user-messages.jsonl"), "utf8").trim().split("\n").map((line) => JSON.parse(line));
      assert.deepEqual(userSent(asked.sessionFile).map((r) => r.text), ["card answer", "inspector answer", "SLOW second inspector answer"]);
      assert(userSent(asked.sessionFile).every((r) => Number.isFinite(r.at)));
      assert.deepEqual(userSent(firstFile).map((r) => r.text), ["card reply"], "the parent's resume is not the user's");
      const leaseDir = path.join(askDir, "writer"); fs.mkdirSync(leaseDir);
      fs.writeFileSync(path.join(leaseDir, "owner.json"), JSON.stringify({pid:process.pid,token:"fixture"}));
      assert.deepEqual(JSON.parse(fs.readFileSync(path.join(leaseDir, "owner.json"))), { pid: process.pid, token: "fixture" });
      fs.writeFileSync(path.join(askDir, "control", "steer-requests", "lease.json"), JSON.stringify({ message: "lease must reject" }));
      await until(() => askStatus().controlRequestID === "lease" && askStatus().controlNotice === "control failed: Child session already has a live writer");
      fs.rmSync(leaseDir,{recursive:true});
      // A crash leaves the lease behind, naming a dead process or, cut off early, nothing: the next resume takes it over.
      const dead = spawnSync(process.execPath, ["-e", ""]).pid;
      for (const [request, leave] of [
        ["after-crash", () => fs.writeFileSync(path.join(leaseDir, "owner.json"), JSON.stringify({ pid: dead, token: "fixture" }))],
        ["cut-off", () => fs.utimesSync(leaseDir, new Date(0), new Date(0))],
      ]) {
        fs.mkdirSync(leaseDir); leave();
        fs.writeFileSync(path.join(askDir, "control", "steer-requests", `${request}.json`), JSON.stringify({ message: request }));
        await until(() => askStatus().controlRequestID === request && askStatus().controlNotice === "reply accepted or queued");
        await h.settled(ask.id);
        assert(fs.readFileSync(asked.sessionFile, "utf8").includes(request));
        assert(!fs.existsSync(leaseDir), "the new attempt released its own lease");
      }
    });
    await stage("files touched by edit and write aggregate per path", async () => {
      // Files touched by edit/write aggregate per path (write counts no lines, the edit adds two).
      const editor = await h.call("start", { task: `WRITE_THEN_EDIT:${path.join(dir, "touched.txt")}`, role: "worker" });
      assert.equal((await h.settled(editor.id)).state, "complete");
      const editorCard = h.projections.at(-1).children.find((c) => c.runID === editor.id);
      assert.deepEqual(editorCard.files, [{ path: path.join(dir, "touched.txt"), added: 2, removed: 0 }]);
      assert.deepEqual(editorCard.result, { files: 1, added: 2, removed: 0, tools: 2, tokens: 4 });
      assert.deepEqual(JSON.parse(fs.readFileSync(path.join(path.dirname(editor.sessionFile), "status.json"))).files, editorCard.files);
      shell = await h.call("start", { task: `SHELL:printf '%s' "$SHEPHERD_AGENT_ID:$SHEPHERD_SOCKET:$SHEPHERD_CHILD" > '${dir}/env'; sleep 20`, role: "worker" });
      await until(() => fs.existsSync(path.join(dir, "env")) && fs.readFileSync(path.join(dir, "env"), "utf8") !== ""); assert.equal(fs.readFileSync(path.join(dir, "env"), "utf8"), "::1");
      await until(() => h.projections.at(-1).children.some((c) => c.runID === shell.id && c.currentTool === "bash"));
      shellCard = h.projections.at(-1).children.find((c) => c.runID === shell.id);
      assert.equal(shellCard.currentTool, "bash"); assert.equal(shellCard.state, "running");
    });
    await stage("the card names the call in flight, not only its tool", async () => {
      // The card names the call in flight, not only its tool.
      assert.equal(shellCard.lastActivity.kind, "running"); assert.equal(shellCard.lastActivity.tool, "bash");
      assert.match(shellCard.lastActivity.preview, /^printf '%s'/);
    });
    await stage("a restored run ticks again while it works", async () => {
      // A resumed (restored) run ticks again while it works: a publish a second with no events.
      assert.equal(ticks.active.size, 1);
      const published = h.projections.length;
      await until(() => h.projections.length >= published + 2, 5000);
      assert.equal((await childCommand({ runID: shell.id, action: "message", text: "queued message", mode: "followUp" })).error, undefined);
      assert.equal((await h.call("result", { id: shell.id })).state, "running");
      const runDir = path.dirname(shell.sessionFile);
      fs.writeFileSync(path.join(runDir, "control", "steer-requests", "fixture.json"), JSON.stringify({ message: "inspector message" }));
      await until(() => JSON.parse(fs.readFileSync(path.join(runDir, "status.json"))).controlNotice === "message accepted or queued");
      fs.writeFileSync(path.join(runDir, "control", "stop.json"), JSON.stringify({ id: "stop-fixture", type: "stop" }));
      cancelled = (await h.settled(shell.id)); assert.equal(cancelled.state, "stopped");
      const stoppedCard = h.projections.at(-1).children.find((c) => c.runID === shell.id);
      assert.equal(stoppedCard.lastActivity.tool, "bash"); assert.match(stoppedCard.lastActivity.preview, /^printf/); assert.equal(stoppedCard.toolCalls, 1);
      assert.equal(stoppedCard.lastActivity.kind, "tool", "a finished call is no longer in flight");
      const stopStatus = () => JSON.parse(fs.readFileSync(path.join(runDir, "status.json")));
      await until(() => stopStatus().controlRequestID === "stop-fixture");
      assert.equal(stopStatus().controlNotice, "stop accepted · stopped");
      assert(!requests.some((r) => r.messages.at(-1)?.content === "queued message"));
      h.activeTools.splice(h.activeTools.indexOf("bash"), 1);
      h.activeTools.splice(h.activeTools.indexOf("edit"), 1);
      h.activeTools.splice(h.activeTools.indexOf("write"), 1);
      await h.call("resume", { id: shell.id, message: "narrowed continuation" });
      await h.settled(shell.id);
      assert(!requests.at(-1).tools.some((t) => ["bash", "edit", "write"].includes(t.function.name)));
      h.activeTools.push("bash", "edit", "write");
      const aborted = new AbortController(); aborted.abort();
      const priorRuns = (await h.call("result", {})).length;
      await assert.rejects(h.call("start", { task: "never dispatched" }, aborted.signal));
      assert.equal((await h.call("result", {})).length, priorRuns);
    });
    await stage("pause waits at the next provider-request boundary without cancelling the current tool", async () => {
      // Pause waits at the next provider-request boundary without cancelling the current tool.
      const pausing = await h.call("start", { task: "SHELL:sleep 1; echo pause-boundary", role: "worker" });
      const pauseReceipt = await childCommand({ runID: pausing.id, action: "pause" });
      assert.equal(pauseReceipt.error, undefined);
      await until(() => h.projections.at(-1).children.some((c) => c.runID === pausing.id && c.paused));
      await sleep(1500);
      const held = await h.call("result", { id: pausing.id });
      assert.equal(held.state, "running", "pause must not complete or kill the child");
      const continueReceipt = await childCommand({ runID: pausing.id, action: "continue" });
      assert.equal(continueReceipt.error, undefined);
      const unpaused = await h.settled(pausing.id);
      assert.equal(unpaused.state, "complete");
      const cancelPaused = await h.call("start", { task: "SHELL:sleep 1; echo cancel-paused", role: "worker" });
      assert.equal((await childCommand({ runID: cancelPaused.id, action: "pause" })).error, undefined);
      await sleep(1500);
      assert.equal((await childCommand({ runID: cancelPaused.id, action: "cancel" })).error, undefined);
      assert.equal((await h.call("result", { id: cancelPaused.id })).state, "stopped");

    });
    await stage("many children run at once", async () => {
      busy = await Promise.all(Array.from({ length: 8 }, (_, i) => h.call("start", { task: `SHELL:sleep 30 >/dev/null 2>&1 & echo $! > '${dir}/busy-${i}'; wait`, role: "worker" })));
      // Each child writes its own pid file; they start in parallel, so wait for all eight, not just the last.
      await until(() => busy.every((_, i) => fs.existsSync(path.join(dir, `busy-${i}`))));
    });
    await stage("a card's Stop goes through the control channel and waits for exit", async () => {
      // Card Stop goes through the same channel and waits for exit.
      assert.deepEqual(await childCommand({ runID: busy[0].id, action: "cancel" }), { type: "childCommandResult", id: controlSequence });
      assert.equal((await h.call("result", { id: busy[0].id })).state, "stopped");
      await Promise.all(busy.slice(1).map((r) => h.call("cancel", { id: r.id })));
      for (let i = 0; i < 8; i++) await until(() => !live(Number(fs.readFileSync(path.join(dir, `busy-${i}`)))));
    });
    await stage("a card's Retry resumes with the original task", async () => {
      // Card Retry resumes with the original task.
      assert.deepEqual(await childCommand({ runID: limited.id, action: "resume" }), { type: "childCommandResult", id: controlSequence });
      await h.settled(limited.id);
      const userTurns = fs.readFileSync(partial.sessionFile, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)).filter((e) => e.message?.role === "user");
      assert(userTurns.length >= 2 && JSON.stringify(userTurns.at(-1).message.content).includes("TOKEN_LIMIT"), `resume re-sends the original task: ${JSON.stringify(userTurns.at(-1))}`);
      const priorCatalog = h.ctx.modelRegistry.getAll;
      h.ctx.modelRegistry.getAll = () => [...priorCatalog(), { provider: "parent-only", id: "unavailable" }, { provider: "fixture", id: "parent-only-model" }];
      const beforeUnsupported = requests.length;
      await assert.rejects(h.call("start", { task: "must not run", model: "parent-only/unavailable", role: "scout" }),
        /Model "parent-only\/unavailable" not found/);
      const unavailable = await h.call("result", { id: (await h.call("result", {})).at(-1).id });
      assert.equal(unavailable.state, "failed");
      assert.equal(unavailable.exitCode, 1);
      assert.match(unavailable.error, /Model "parent-only\/unavailable" not found/);
      assert.equal(requests.length, beforeUnsupported);
      await assert.rejects(h.call("start", { task: "must not run", model: "fixture/parent-only-model", role: "scout" }), /unavailable in isolated Pi/);
      await assert.rejects(h.call("start", { task: "must not run", model: "antigravity:google/fixture", role: "scout" }),
        /Helpers can't run on Antigravity yet\. Pass a Pi, Claude Code, Codex, Kestrel or Muse Code model\./);
      assert.equal(requests.length, beforeUnsupported);
      h.ctx.modelRegistry.getAll = priorCatalog;
    });
    await stage("newer unanswered questions cannot hide a resumed running child", async () => {
      // Even newer unanswered questions cannot hide a resumed running child.
      for (let i = 0; i < 20; i++) {
        const short = await h.call("start", { task: `ASK_PARENT history ${i}`, role: "scout" });
        await h.settled(short.id);
      }
      await h.call("resume", { id: pair[0].id, message: "SLOW old resumed child" });
      assert(h.projections.at(-1).children.some((c) => c.runID === pair[0].id && c.state === "running"));
      await h.settled(pair[0].id);
    });
    await stage("killing a child's RPC owner stops its in-flight bash descendant", async () => {
      // Hard parent death: a separate owner holds RPC stdin. Killing just that
      // owner must make real Pi observe EOF and stop its in-flight bash descendant.
      const ownerScript = path.join(dir, "owner.mjs");
      fs.writeFileSync(ownerScript, `import { spawn } from 'node:child_process'; import * as fs from 'node:fs';\nconst child = spawn(process.execPath, ${JSON.stringify([...piCLI(pkg, "dist/index.js"), "--mode", "rpc", "--no-extensions", "--no-skills", "--no-prompt-templates", "--no-themes", "--no-approve", "-e", source, "--session", path.join(dir, "hard-death.jsonl"), "--model", "fixture/fixture", "--tools", "bash"])}, { env: { ...process.env, SHEPHERD_CHILD: '1' }, stdio: ['pipe','pipe','pipe'], detached: false });\nfs.writeFileSync(${JSON.stringify(path.join(dir, "rpc-pid"))}, String(child.pid));\nchild.stdout.resume(); child.stderr.resume(); child.stdin.on('error',()=>{});\nchild.stdin.write(JSON.stringify({ type: 'prompt', message: ${JSON.stringify(`SHELL:sleep 30 & echo $! > '${dir}/descendant-pid'; wait`)} })+'\\n');\nsetInterval(()=>{},1000);`);
      const ownerProc = spawn(process.execPath, [ownerScript], { cwd: dir, env: process.env, detached: true, stdio: "ignore" });
      try {
        await until(() => fs.existsSync(path.join(dir, "descendant-pid")));
        const rpcPID = Number(fs.readFileSync(path.join(dir, "rpc-pid"))), descendantPID = Number(fs.readFileSync(path.join(dir, "descendant-pid")));
        ownerProc.kill("SIGKILL");
        await until(() => !live(rpcPID) && !live(descendantPID));
        // Shepherd's shutdown is a group SIGHUP immediately followed by SIGKILL.
        fs.unlinkSync(path.join(dir, "descendant-pid"));
        const groupOwner = spawn(process.execPath, [ownerScript], { cwd: dir, env: process.env, detached: true, stdio: "ignore" });
        try {
          await until(() => fs.existsSync(path.join(dir, "descendant-pid")));
          const childPID = Number(fs.readFileSync(path.join(dir, "rpc-pid"))), shellPID = Number(fs.readFileSync(path.join(dir, "descendant-pid")));
          process.kill(-groupOwner.pid, "SIGHUP"); try { process.kill(-groupOwner.pid, "SIGKILL"); } catch {}
          await until(() => !live(childPID) && !live(shellPID));
        } finally { try { process.kill(-groupOwner.pid, "SIGKILL"); } catch {} }
      } finally { try { process.kill(-ownerProc.pid, "SIGKILL"); } catch {} }
    });
    await stage("a replaced parent runtime adopts and restores its children", async () => {
      // Exercise the real parent's runtime replacement, not just the harness hook.
      const driver = path.join(dir, "parent-driver.ts");
      fs.writeFileSync(driver, `import children from ${JSON.stringify(source)};\nexport default function(pi) { const tools = new Map(); let dropped = false; children(new Proxy(pi, { get(target, key) { if (key === 'sendMessage') return (m, options) => { if (m.customType === 'shepherd-child' && options.triggerTurn && !dropped) { dropped = true; return; } target.sendMessage(m, options); }; if (key === 'registerTool') return (tool) => { tools.set(tool.name, tool); target.registerTool(tool); }; return target[key]; } }));\npi.on('agent_before_settle', (event,ctx) => { if(event.entries.some(e=>e.customType==='shepherd-child')) ctx.ui.notify('fixture-child-boundary'); });\npi.registerCommand('run', {description:'foreign run collision',handler:async()=>{}});\npi.registerCommand('fixture-start', { description:'fixture', handler: async (args, ctx) => { const data = await tools.get('shepherd_child_start').execute('fixture', { task: args, role:'worker' }, undefined, undefined, ctx); ctx.ui.notify(JSON.stringify(data.details)); } });\npi.registerCommand('fixture-reload', { description:'fixture reload', handler: async (_args, ctx) => { await ctx.reload(); } });\n}`);
      const actual = spawn(process.execPath, [...piCLI(pkg, "dist/index.js"), "--mode", "rpc", "--no-extensions", "--no-skills", "--no-prompt-templates", "--no-themes", "--no-approve", "-e", driver, "--session", path.join(dir, "actual-parent.jsonl"), "--model", "fixture/fixture"],
        { cwd: dir, env: process.env, stdio: ["pipe", "pipe", "pipe"] });
      const actualEvents = [], actualErrors = [];
      actual.stdout.on("data", mod.jsonLines((e) => actualEvents.push(e), (e) => actualErrors.push(e.message)));
      actual.stderr.on("data", (d) => actualErrors.push(d.toString())); actual.stdin.on("error", () => {});
      let sequence = 0;
      rpc = async (type, fields = {}) => { const id = `actual-${++sequence}`; actual.stdin.write(JSON.stringify({ id, type, ...fields }) + "\n"); await until(() => actualEvents.some((e) => e.id === id && e.type === "response"), 30000); const response = actualEvents.find((e) => e.id === id && e.type === "response"); assert(response.success, JSON.stringify(response)); return response.data; };
      try {
        await rpc("get_state");
        const registered = (await rpc("get_commands")).commands;
        assert(registered.some((c) => c.name === "run"));
        assert(registered.some((c) => c.name === "shepherd-run"));
        assert(!registered.some((c) => /^run:/.test(c.name)));
        const reportsBefore = requests.length;
        await rpc("prompt", {message:"/shepherd-subagents-doctor"});
        assert.equal(requests.length, reportsBefore, "doctor never calls a provider");
        // `wait` keeps the child running, so the parent's replacement (not the child finishing on its own) is what ends it.
        await rpc("prompt", { message: `/fixture-start SHELL:sleep 30 >/dev/null 2>&1 & echo $! > '${dir}/switch-child'; wait` });
        await until(() => fs.existsSync(path.join(dir, "switch-child")));
        const switchPID = Number(fs.readFileSync(path.join(dir, "switch-child")));
        const replacement = await rpc("new_session"); assert.equal(replacement.cancelled, false);
        await until(() => !live(switchPID));
        const state = await rpc("get_state"); assert.equal(state.messageCount, 0);
        await rpc("prompt", { message: `/fixture-start SHELL:sleep 30 >/dev/null 2>&1 & echo $! > '${dir}/reload-child'; wait` });
        await until(() => fs.existsSync(path.join(dir, "reload-child")));
        const reloadPID = Number(fs.readFileSync(path.join(dir, "reload-child")));
        await rpc("prompt", { message: "/fixture-reload" });
        await until(() => !live(reloadPID));
        const messagesAfter = await rpc("get_messages");
        assert(!messagesAfter.messages.some((m) => m.customType === "shepherd-child"));
        const prior = requests.length;
        await rpc("prompt", { message: "BOUNDARY_PARENT" });
        await until(async () => {
          const state = await rpc("get_state");
          const messages = (await rpc("get_messages")).messages;
          return !state.isStreaming && messages.some((m) => m.customType === "shepherd-child" && JSON.stringify(m.content).includes("BOUNDARY_RESULT"));
        }, 30000);
        const delivered = (await rpc("get_messages")).messages.filter((m) => m.customType === "shepherd-child");
        assert.equal(delivered.length, 1, "real Pi boundary delivers unread completion once");
        assert.equal(delivered[0].display, false);
        assert.equal(delivered[0].role, "custom", "child continuation is native custom metadata, never a consumed user turn");
        assert(!actualEvents.some(e => e.type === "message_start" && e.message?.role === "user" && JSON.stringify(e.message.content).includes("Use this result to continue")), "continuation must not invalidate the native user scope");
        assert(actualEvents.some((e) => e.type === "extension_ui_request" && e.message === "fixture-child-boundary"),
          "completion must use the real actionable boundary while the parent works");
        assert(requests.slice(prior).some((r) => JSON.stringify(r.messages.at(-1)).includes("Use this result to continue")),
          "the provider receives the result continuation, not just a saved record");
        // sendMessage returns void even on a preflight rejection. A delivery is only real once the
        // next run sees it. Suppress the first idle request in the driver above, then observe the retry.
        const beforeIdle = requests.length;
        await rpc("prompt", { message: "/fixture-start IDLE_RETRY" });
        await until(() => requests.slice(beforeIdle).some((r) => JSON.stringify(r.messages.at(-1)).includes("Use this result to continue")));
        await until(async () => !(await rpc("get_state")).isStreaming);
        const afterIdle = (await rpc("get_messages")).messages.filter((m) => m.customType === "shepherd-child");
        assert.equal(afterIdle.length, 2, "one boundary and exactly one retried idle result");
        await rpc("prompt", { message: `/fixture-start SHELL:sleep 30 >/dev/null 2>&1 & echo $! > '${dir}/chat-child'; wait` });
        await until(() => fs.existsSync(path.join(dir, "chat-child")));
        const chatChild = Number(fs.readFileSync(path.join(dir, "chat-child")));
        const eventsBeforeChat = actualEvents.length;
        const idle = await rpc("get_state");
        assert.equal(idle.isStreaming, false, "the parent is idle while its helper works");
        await rpc("prompt", { message: "USER_CHAT_WHILE_CHILD_RUNS" });
        await until(() => actualEvents.slice(eventsBeforeChat).some((e) => e.type === "agent_settled"));
        assert(live(chatChild), "the parent can answer a new user while its child is still running");
        assert(requests.some((r) => JSON.stringify(r.messages.at(-1)).includes("USER_CHAT_WHILE_CHILD_RUNS")));
      } finally { actual.stdin.end(); await until(() => actual.exitCode !== null || actual.signalCode !== null).catch(() => actual.kill("SIGKILL")); }
      fs.mkdirSync(path.join(process.env.PI_CODING_AGENT_DIR, "agents"), { recursive: true });
      const profilePath = path.join(process.env.PI_CODING_AGENT_DIR, "agents", "minimal.md");
      const explicitExtension = path.join(dir, "explicit-extension.ts");
      fs.writeFileSync(explicitExtension, "export default function() {}\n");
      fs.writeFileSync(profilePath, `---\nname: minimal\ndescription: minimal profile\nmodel: inherit\nextensions: ${explicitExtension}\n---\nPROFILE_MARKER\n`);
      h.activeTools.push("terminal_open");
      const minimal = await h.call("start", { task: "minimal profile test", agent: "minimal" });
      await h.settled(minimal.id);
      assert.deepEqual(minimal.tools, ["read", "bash", "edit", "write"]);
      fs.unlinkSync(explicitExtension);
      await assert.rejects(h.call("resume", { id: minimal.id, message: "missing explicit extension" }), /ENOENT/);
      assert.equal((await h.call("result", { id: minimal.id })).state, "failed");
      fs.writeFileSync(explicitExtension, "export default function() {}\n");
      await h.call("resume", { id: minimal.id, message: "retry restored extension" });
      const retried = (await h.settled(minimal.id));
      assert.equal(retried.state, "complete");
      assert.match(retried.output, /reply:retry restored extension/);
      h.activeTools.splice(h.activeTools.indexOf("terminal_open"), 1);
      fs.writeFileSync(profilePath, '---\nname: minimal\ndescription: minimal profile\nmodel: fixture:high\nthinking: low\ntools: read\ndefaultContext: fresh\n---\nPROFILE_MARKER\n');
      const custom = await h.call("start", { task: "profile precedence", agent: "minimal", thinking: "off" });
      assert.equal(custom.thinking, "off"); assert.equal(custom.model, "fixture/fixture");
      await h.settled(custom.id);
      fs.writeFileSync(profilePath, '---\nname: minimal\ndescription: changed profile\ntools: read, bash, edit, write\n---\nnew role\n');
      h.activeTools.splice(h.activeTools.indexOf("read"), 1);
      await h.call("resume", { id: custom.id, message: "narrow across restart" });
      await h.settled(custom.id);
      h.activeTools.push("read");
      await h.shutdown();
      process.env.SHEPHERD_CHILD_THINKING = "high";
      process.env.SHEPHERD_CHILD_MODEL = "fixture/fixture"; process.env.SHEPHERD_CHILD_CONTEXT = "fork";
      h = await harness(dir, h.entries);
      const defaultsRun = await h.call("start", { task: "configured defaults", role: "scout" });
      assert.equal(defaultsRun.thinking, "high"); assert.equal(defaultsRun.context, "fork"); assert.equal(defaultsRun.model, "fixture/fixture");
      await h.settled(defaultsRun.id);
      const configuredProfile = await h.call("start", { task: "profile overrides defaults", agent: "minimal" });
      await h.settled(configuredProfile.id);
      const continued = await h.call("resume", { id: custom.id, message: "must not regain tools after reload" });
      assert.deepEqual(continued.tools, []);
      await h.settled(custom.id);
      workflow = await h.tool("shepherd_workflow", { async: false, task: "fixture workflow", workflowScript: `
        const scan = await runs.run("scan", { agent: "scout", task: "workflow scan" });
        if (!scan.output.includes("scan")) throw Error("missing scan");
        const pair = await runs.all([{ key: "a", agent: "reviewer", task: scan.output }, { key: "b", agent: "scout", task: "parallel review" }]);
        return { outputs: pair.map(r => r.output), stored: scan.output };
      ` });
      assert.equal(workflow.state, "complete", JSON.stringify(workflow));
      assert.equal(workflow.output.outputs.length, 2);
    });
    await stage("Workflow children carry their step and the enclosing workflow call; a synchronous workflow is still \"background\"", async () => {
      // Workflow children carry their step and the enclosing workflow call; a synchronous workflow is still "background".
      const scanRun = await h.call("result", { id: workflow.children.find((k) => k.key === "scan").id });
      assert.equal(scanRun.stepIndex, 1); assert.equal(scanRun.toolCallID, "call");
      assert.equal((await h.call("result", { id: workflow.children.find((k) => k.key === "b").id })).stepIndex, 3);
      assert.match(workflow.output.stored, /workflow scan/);
      const steering = await h.tool("shepherd_workflow", { async: false, workflowScript: `
        const writer = runs.run("writer", {agent:"worker",task:"SHELL:sleep 2"});
        await runs.run("evidence", {agent:"scout",task:"steering evidence"});
        const receipt = await runs.steer("writer", "apply steering evidence", {mode:"follow_up"});
        return { writer: await writer, receipt };
      ` });
      assert.equal(steering.state, "complete", JSON.stringify(steering));
      assert.match(steering.output.receipt.delivery, /accepted/);
      const unawaited = await h.tool("shepherd_workflow", { async: false, workflowScript: 'runs.run("loose", {agent:"worker",task:"SHELL:sleep 30"}); return 1;' });
      assert.equal(unawaited.state, "failed"); assert.match(unawaited.error, /pending|unfinished/);
      assert(unawaited.children.every((c) => !["running", "queued"].includes(c.state)));
      const ephemeral = await h.tool("shepherd_workflow", { async: false, workflowScript: 'return typeof state;' });
      assert.equal(ephemeral.output, "undefined");
      const invalid = await h.tool("shepherd_workflow", { async: false, workflowScript: 'return runs.run("bad", {agent:"worker", task:"never", worktree:true});' });
      assert.equal(invalid.state, "failed"); assert.match(invalid.error, /Validation/);
      const scriptFailure = await h.tool("shepherd_workflow", { async: false, workflowScript: 'throw Error("intentional");' });
      assert.equal(scriptFailure.state, "failed"); assert.match(scriptFailure.error, /intentional/);
      const slowWorkflow = await h.tool("shepherd_workflow", { workflowScript: `return runs.run("slow", {agent:"worker", task:"SHELL:sleep 30"});` });
      await until(() => h.projections.at(-1).children.some((c) => c.label.includes("SHELL:sleep 30") && c.state === "running"));
      const owned = h.projections.at(-1).children.find((c) => c.label.includes("SHELL:sleep 30") && c.state === "running");
      assert.equal(owned.context, "async"); assert.deepEqual(owned.step, { index: 1, total: 1 });
      await until(async () => {
        const status = await h.tool("shepherd_workflow", { action: "status", id: slowWorkflow.id });
        return status.children.some((c) => c.id === owned.runID && c.state === "running");
      });
      const cancelling = h.tool("shepherd_workflow", { action: "cancel", id: slowWorkflow.id });
      await assert.rejects(h.call("resume", { id: owned.runID, message: "must reject without detaching" }), /owned|already active/);
      const stoppedWorkflow = await cancelling;
      assert.equal(stoppedWorkflow.state, "stopped");
      const stoppedChild = await h.call("result", { id: owned.runID });
      assert.equal(stoppedChild.state, "stopped");
      siblings = await h.tool("shepherd_workflow", { workflowScript: `return await Promise.all([
        runs.run("one", {agent:"worker",task:"SHELL:sleep 30"}), runs.run("two", {agent:"worker",task:"SHELL:sleep 30"})]);` });

      await until(() => { siblingStatus = h.entries.filter((e) => e.customType === "shepherd-child" && e.data.workflowId === siblings.id); return siblingStatus.length === 2; });
    });
    await stage("both run keys are registered, not just admitted", async () => {
      // Wait for both run keys to be registered, not just process admission.
      await until(async () => {
        siblingStatus = await h.tool("shepherd_workflow", { action: "status", id: siblings.id });
        return siblingStatus.children.length === 2;
      });
      const victim = siblingStatus.children[0].id;
      await h.call("cancel", { id: victim });
      let endedSiblings = await h.tool("shepherd_workflow", {action:"wait",id:siblings.id,timeoutSeconds:30});
      const cleanupDeadline = Date.now()+15000;
      while (endedSiblings.children.some((c)=>c.state!=="stopped")) {
        assert(Date.now()<cleanupDeadline,"workflow sibling cleanup timed out"); await sleep(30);
        endedSiblings = await h.tool("shepherd_workflow", {action:"status",id:siblings.id});
      }
      assert.equal(endedSiblings.state,"failed"); assert.equal(endedSiblings.children.length,2);
      assert(endedSiblings.children.every((c)=>c.state==="stopped"), JSON.stringify(endedSiblings));
      const interrupted = await h.call("start", { task: "restore interrupted run", role: "scout" });
      await h.settled(interrupted.id);
      await h.shutdown();
      const statusFile = path.join(path.dirname(interrupted.sessionFile), "status.json");
      const interruptedStatus = JSON.parse(fs.readFileSync(statusFile)); interruptedStatus.state = "running";
      fs.writeFileSync(statusFile, JSON.stringify(interruptedStatus));
      h = await harness(dir, h.entries);
      const last = await h.call("start", { task: "SLOW late completion", role: "scout" });
      const count = h.messages.length; await h.shutdown(); await sleep(900); assert.equal(h.messages.length, count);
      assert.equal((await h.call("result", { id: last.id })).state, "stopped");
      assert(h.projections.some((p) => p.children?.some((c) => c.runID === last.id && c.state === "running")));
      console.log(`Real Pi ${JSON.parse(fs.readFileSync(path.join(pkg, "package.json"))).version}: ${requests.length} local-provider requests, zero external model calls`);
    });
  } finally {
    await h?.shutdown(); server.closeAllConnections(); await new Promise((r) => server.close(r));
    for (const socket of control.sockets) socket.destroy();
    await new Promise((r) => controlServer.close(r));
    for (const key of Object.keys(process.env)) if (!(key in saved)) delete process.env[key]; Object.assign(process.env, saved);
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("a Project coordinator registers no child/workflow tools, commands or revival hooks", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "shepherd-project-")), saved = { ...process.env };
  try {
    Object.assign(process.env, { HOME: dir, PI_CODING_AGENT_DIR: path.join(dir, "config"), PI_OFFLINE: "1",
      SHEPHERD_NATIVE_CHILDREN: "1", SHEPHERD_AGENT_ID: "fixture", SHEPHERD_PROJECT_COORDINATOR: "1",
      SHEPHERD_PROJECT_CONTEXT: JSON.stringify({ projectID: "project" }),
      SHEPHERD_SOCKET: path.join(dir, "s.sock"), SHEPHERD_EXT_CHILDREN: source });
    delete process.env.SHEPHERD_CHILD;
    const tools = new Map(), commands = new Map(), hooks = new Map();
    mod.default({ registerTool: tool => tools.set(tool.name, tool),
      registerCommand: (name, command) => commands.set(name, command), on: (name, hook) => hooks.set(name, hook) });
    assert.equal(tools.size, 0, "getAllTools/executeTool (including codemode) cannot find unregistered helpers");
    assert.equal(commands.size, 0, "slash commands cannot revive old children/workflows");
    assert.equal(hooks.size, 0, "manual turns and restored sessions cannot reopen child admission");
  } finally {
    for (const key of Object.keys(process.env)) if (!(key in saved)) delete process.env[key];
    Object.assign(process.env, saved); fs.rmSync(dir, { recursive: true, force: true });
  }
});

// A Project worker gets an ordinary thread's helpers. The host scopes each start to the worker's activation (a local
// Project's has no deadline), and the activation's Stop (pause, cancel, restart) stops them and closes admission.
test("a Project worker starts helpers in its activation, reads their results, and they stop with it", { timeout: 90000 }, async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "shepherd-project-worker-")), saved = { ...process.env };
  const { server } = fixtureServer(), frames = [];
  const scope = { key: { ownerID: "owner", projectID: "project", operationID: "op-1" }, workerAgentID: "fixture", sessionID: "parent-fixture", generation: 1 };
  let h, socket;
  const control = net.createServer((s) => {
    socket = s;
    s.on("error", () => {});
    s.on("data", mod.jsonLines((frame) => {
      frames.push(frame);
      if (frame.type === "childScope") send({ type: "childScope", id: frame.id, scope });
    }, assert.fail));
  });
  const send = (frame) => socket.write(JSON.stringify(frame) + "\n");
  try {
    await new Promise((r) => server.listen(0, "127.0.0.1", r));
    Object.assign(process.env, { HOME: dir, PI_CODING_AGENT_DIR: path.join(dir, "config"), PI_OFFLINE: "1",
      SHEPHERD_NATIVE_CHILDREN: "1", SHEPHERD_AGENT_ID: "fixture", SHEPHERD_PROJECT_COORDINATOR: "0",
      SHEPHERD_PROJECT_CONTEXT: JSON.stringify({ projectID: "project" }),
      SHEPHERD_SOCKET: path.join(dir, "s.sock"), SHEPHERD_EXT_CHILDREN: source });
    delete process.env.SHEPHERD_CLIPROXYAPI_CONFIG;
    delete process.env.SHEPHERD_CHILD;
    fs.mkdirSync(process.env.PI_CODING_AGENT_DIR);
    fs.writeFileSync(path.join(process.env.PI_CODING_AGENT_DIR, "models.json"), JSON.stringify({ providers: { fixture: {
      baseUrl: `http://127.0.0.1:${server.address().port}/v1`, api: "openai-completions", apiKey: "local-fixture-not-secret",
      models: [{ id: "fixture", name: "fixture", reasoning: false, input: ["text"], contextWindow: 64000, maxTokens: 1024, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 } }],
    } } }));
    await new Promise((r) => control.listen(process.env.SHEPHERD_SOCKET, r));
    h = await harness(dir, [], { setInterval, clearInterval, stallBound: 1500 });
    for (const name of ["shepherd_child_start", "shepherd_child_result", "shepherd_child_cancel", "shepherd_workflow"]) assert(h.tools.has(name), `${name} is registered`);
    await until(() => frames.some((f) => f.type === "helloChildren" && f.projectScopes === true));

    // Same turn: a read-only reviewer starts under the activation's scope and its result comes back.
    const review = await h.call("start", { agent: "reviewer", task: "REVIEW_THE_DIFF" });
    assert.equal(frames.filter((f) => f.type === "childScope").length, 1, "the start asked the host for its scope");
    assert.equal((await h.settled(review.id)).state, "complete");
    const result = await h.call("result", { id: review.id });
    assert.match(JSON.stringify(result), /reply:REVIEW_THE_DIFF/);
    assert.deepEqual(h.entries.find((e) => e.customType === "shepherd-child" && e.data.id === review.id).data.projectScope, scope);

    // A helper whose model never answers can't hold the activation: the stall watchdog fails it with a reason its row and
    // parent read, and the host's drain (the worker's turn waiting on its helpers) is acknowledged, so the task settles.
    const stuck = await h.call("start", { agent: "reviewer", task: "HANG_MODEL", delivery: "report" });
    await h.events.get("agent_settled")({}, h.ctx); // the turn the review's notice woke has ended
    send({ type: "projectChildren", id: 6, scope, action: "drain" });
    await until(() => frames.some((f) => f.type === "childCommandResult" && f.id === 6), 30000);
    assert.equal(frames.find((f) => f.type === "childCommandResult" && f.id === 6).error, undefined);
    const stalled = await h.settled(stuck.id);
    assert.equal(stalled.state, "failed");
    assert.match(stalled.error, /No response from the model/);
    assert.match(h.projections.at(-1).children.find((c) => c.runID === stuck.id).exitReason, /No response from the model/);

    // The activation stops: its running helper stops, and nothing more starts in it.
    const ready = path.join(dir, "busy.ready");
    const busy = await h.call("start", { agent: "worker", task: `SHELL:touch '${ready}'; sleep 30` });
    await until(() => fs.existsSync(ready));
    send({ type: "projectChildren", id: 7, scope, action: "stop" });
    await until(() => frames.some((f) => f.type === "childCommandResult" && f.id === 7));
    assert.equal(frames.find((f) => f.type === "childCommandResult" && f.id === 7).error, undefined);
    assert.equal((await h.settled(busy.id)).state, "stopped");
    await assert.rejects(h.call("start", { agent: "reviewer", task: "LATE" }), /closed/);
  } finally {
    await h?.shutdown();
    socket?.destroy();
    await new Promise((r) => control.close(r));
    server.closeAllConnections();
    await new Promise((r) => server.close(r));
    for (const key of Object.keys(process.env)) if (!(key in saved)) delete process.env[key]; Object.assign(process.env, saved);
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("the global instructions copied into Shepherd's pi home reach a child that keeps project context, and never one that doesn't", { timeout: 90000 }, async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "shepherd-your-pi-child-"));
  const { server, requests } = fixtureServer();
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  const sockets = new Set();
  const control = net.createServer((socket) => {
    sockets.add(socket); socket.on("error", () => {});
    socket.resume();
  });
  const saved = { ...process.env };
  let h;
  try {
    process.env.HOME = dir;
    process.env.PI_CODING_AGENT_DIR = path.join(dir, "config");
    delete process.env.SHEPHERD_CLIPROXYAPI_CONFIG;
    process.env.PI_OFFLINE = "1";
    process.env.SHEPHERD_NATIVE_CHILDREN = "1"; process.env.SHEPHERD_AGENT_ID = "fixture";
    process.env.SHEPHERD_SOCKET = path.join(dir, "shepherd.sock"); process.env.SHEPHERD_EXT_CHILDREN = source;
    // Copied from your pi at the first launch: pi reads it from its own home, as a child does.
    const yours = process.env.PI_CODING_AGENT_DIR;
    fs.mkdirSync(yours, { recursive: true });
    fs.writeFileSync(path.join(yours, "AGENTS.md"), "- Say FIXTURE-GLOBAL-INSTRUCTIONS when asked.\n");
    fs.mkdirSync(path.join(process.env.PI_CODING_AGENT_DIR, "agents"), { recursive: true });
    fs.writeFileSync(path.join(process.env.PI_CODING_AGENT_DIR, "models.json"), JSON.stringify({ providers: { fixture: {
      baseUrl: `http://127.0.0.1:${server.address().port}/v1`, api: "openai-completions", apiKey: "local-fixture-not-secret",
      models: [{ id: "fixture", name: "fixture", reasoning: false, input: ["text"], contextWindow: 64000, maxTokens: 1024, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 } }],
    } } }));
    fs.writeFileSync(path.join(process.env.PI_CODING_AGENT_DIR, "agents", "isolated.md"),
      "---\nname: isolated\ndescription: Works without project context.\ninheritProjectContext: false\ntools: read\n---\nDo the task.\n");
    await new Promise((r) => control.listen(process.env.SHEPHERD_SOCKET, r));
    h = await harness(dir, []);
    const requestFor = (task) => requests.find((r) => JSON.stringify(r.messages).includes(task));

    const kept = await h.call("start", { task: "KEEPS-CONTEXT task", role: "scout" });
    assert.equal((await h.settled(kept.id)).state, "complete");
    const withContext = JSON.stringify(requestFor("KEEPS-CONTEXT task"));
    assert.match(withContext, /FIXTURE-GLOBAL-INSTRUCTIONS/, "the child's system prompt has the copied instructions");
    assert(withContext.includes(path.join(yours, "AGENTS.md")), "with their real path");

    const isolated = await h.call("start", { task: "NO-CONTEXT task", role: "isolated" });
    assert.equal((await h.settled(isolated.id)).state, "complete");
    assert.doesNotMatch(JSON.stringify(requestFor("NO-CONTEXT task")), /FIXTURE-GLOBAL-INSTRUCTIONS/);
  } finally {
    await h?.shutdown();
    for (const socket of sockets) socket.destroy();
    await new Promise((r) => control.close(r));
    server.closeAllConnections();
    await new Promise((r) => server.close(r));
    for (const key of Object.keys(process.env)) if (!(key in saved)) delete process.env[key]; Object.assign(process.env, saved);
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("a helper launch keeps only the parent's thread marker, with a fresh attempt scope", () => {
  const run = { attempt: "attempt-2", tools: ["read"], cwd: os.tmpdir(), dir: os.tmpdir(), sessionFile: path.join(os.tmpdir(), "s.jsonl"), model: "fixture/fixture", thinking: "low" };
  const parentEnv = {
    PATH: "/usr/bin", CALLER: "kept",
    SHEPHERD_AGENT_ID: "parent-agent", SHEPHERD_SOCKET: "/tmp/parent.sock", SHEPHERD_OWNED_THREAD: "thread-marker", SHEPHERD_OWNED_BASH: "old-scope",
    PI_SESSION_ID: "parent-session", PI_MODEL: "parent-model",
  };
  const { env } = mod.childLaunch({ run, bridge: source, parentEnv });
  assert.deepEqual(env, {
    PATH: "/usr/bin", CALLER: "kept",
    SHEPHERD_OWNED_THREAD: "thread-marker", SHEPHERD_OWNED_BASH: "attempt-2",
    SHEPHERD_CHILD: "1", PI_OFFLINE: "1", SHEPHERD_CHILD_TOOLS: JSON.stringify(["read", "shepherd_parent_message"]),
  });
});

test("a Pi helper keeps its parent's command time limit", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "limit-child-"));
  try {
    const run = { model: "fixture/model", tools: ["read"], cwd: dir, dir, thinking: "off", sessionFile: path.join(dir, "session.jsonl") };
    const env = (parentEnv) => mod.childLaunch({ run, bridge: source, parentEnv }).env;
    assert.equal(env({ PATH: "/usr/bin" }).SHEPHERD_COMMAND_LIMIT_SECONDS, undefined);
    assert.equal(env({ PATH: "/usr/bin", SHEPHERD_COMMAND_LIMIT_SECONDS: "3600" }).SHEPHERD_COMMAND_LIMIT_SECONDS, "3600");
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test("a Muse helper gets an isolated session, only its profile's permissions and no parent credentials or MCP", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "muse-child-"));
  try {
    fs.writeFileSync(path.join(dir, "prompt.md"), "Find evidence.");
    const setup = { command: "/fixture/Shepherd", binary: "/fixture/Helpers/muse", home: "/fixture/muse" };
    const parentEnv = { PATH: "/usr/bin", SHEPHERD_MUSE_CHILD: JSON.stringify(setup), SHEPHERD_SOCKET: "parent.sock",
      SHEPHERD_MUSE_MCP: "parent-only", META_API_KEY: "not-inherited", SHEPHERD_INSTRUCTIONS_DIR: dir };
    const run = { model: "muse:meta/example", engine: "muse", tools: ["read", "grep", "find", "ls"], cwd: dir, dir, thinking: "high", seed: path.join(dir, "fork.json") };
    const launch = (changes = {}) => mod.childLaunch({ run: { ...run, ...changes }, bridge: source, parentEnv });
    const { command, args, env } = launch();
    assert.equal(command, setup.command);
    assert.deepEqual(args, ["--muse-rpc"]);
    assert.equal(env.SHEPHERD_MUSE_BINARY, setup.binary);
    assert.equal(env.SHEPHERD_MUSE_CHILD_DIR, dir);
    assert.equal(env.SHEPHERD_MUSE_MODEL, "example");
    assert.equal(env.SHEPHERD_MUSE_SEED, run.seed);
    assert.equal(env.SHEPHERD_MUSE_READ_ONLY, "1");
    assert.equal(env.SHEPHERD_SOCKET, undefined);
    assert.equal(env.SHEPHERD_MUSE_MCP, undefined);
    assert.equal(env.META_API_KEY, undefined);
    assert.match(fs.readFileSync(env.SHEPHERD_MUSE_INSTRUCTIONS, "utf8"), /^Find evidence/);
    assert.equal(launch({ tools: [...run.tools, "bash", "edit", "write"] }).env.SHEPHERD_MUSE_READ_ONLY, undefined);
    assert.throws(() => launch({ tools: ["read"] }), /standard read-only or worker/);
    assert.throws(() => launch({ extensions: ["custom.ts"] }), /without Pi extensions/);
    assert.throws(() => launch({ model: "muse:fixture/example" }), /muse:meta/);
    // Settings ▸ Muse Code, as ChildLauncher.museSetup hands it: nothing of it unless something was chosen.
    assert.equal(env.SHEPHERD_MUSE_WEB_OFF, undefined);
    parentEnv.SHEPHERD_MUSE_CHILD = JSON.stringify({ ...setup, env: { SHEPHERD_MUSE_WEB_OFF: "1", SHEPHERD_MUSE_SHARE: "1" } });
    const chosen = launch().env;
    assert.equal(chosen.SHEPHERD_MUSE_WEB_OFF, "1");
    assert.equal(chosen.SHEPHERD_MUSE_SHARE, "1");
    // The file holds the page as it is now: what was turned off since the parent launched stays off.
    const current = path.join(dir, "helper-options.json");
    parentEnv.SHEPHERD_MUSE_CHILD = JSON.stringify({ ...setup, env: { SHEPHERD_MUSE_SHARE: "1" }, options: current });
    assert.equal(launch().env.SHEPHERD_MUSE_SHARE, "1", "no file yet");
    fs.writeFileSync(current, JSON.stringify({ muse: { SHEPHERD_MUSE_USAGE_OFF: "1" }, codex: {} }));
    const later = launch().env;
    assert.equal(later.SHEPHERD_MUSE_SHARE, undefined);
    assert.equal(later.SHEPHERD_MUSE_USAGE_OFF, "1");
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test("a Codex helper never gets full access, its parent's keys or its MCP, and never asks", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "codex-child-"));
  try {
    fs.writeFileSync(path.join(dir, "prompt.md"), "Find evidence.");
    const setup = { command: "/fixture/Shepherd", binary: "/fixture/bin/codex", home: "/fixture/codex" };
    const parentEnv = { PATH: "/usr/bin", SHEPHERD_CODEX_CHILD: JSON.stringify(setup), SHEPHERD_SOCKET: "parent.sock",
      SHEPHERD_CODEX_MCP: "parent-only", SHEPHERD_CODEX_ACCESS: "full", OPENAI_API_KEY: "not-inherited", CODEX_HOME: "/fixture/theirs",
      SHEPHERD_INSTRUCTIONS_DIR: dir, SSH_AUTH_SOCK: "/fixture/agent", HTTPS_PROXY: "http://proxy.fixture", no_proxy: "localhost" };
    const run = { model: "codex:openai/example", engine: "codex", tools: ["read", "grep", "find", "ls"], cwd: dir, dir, thinking: "high", seed: path.join(dir, "fork.json") };
    const launch = (changes = {}) => mod.childLaunch({ run: { ...run, ...changes }, bridge: source, parentEnv });
    const { command, args, env } = launch();
    assert.equal(command, setup.command);
    assert.deepEqual(args, ["--codex-rpc"]);
    assert.equal(env.SHEPHERD_CODEX_BINARY, setup.binary);
    assert.equal(env.SHEPHERD_CODEX_HOME, setup.home);
    assert.equal(env.SHEPHERD_CODEX_CHILD_DIR, dir);
    assert.equal(env.SHEPHERD_CODEX_MODEL, "example");
    parentEnv.SHEPHERD_CODEX_REQUIRE_FAST = "1";
    parentEnv.SHEPHERD_CODEX_SERVICE_TIER = "fast";
    for (const speed of ["fast", "standard", undefined]) {
      const actual = launch({ speed }).env;
      assert.equal(actual.SHEPHERD_CODEX_SERVICE_TIER, speed);
      assert.equal(actual.SHEPHERD_CODEX_REQUIRE_FAST, speed === "fast" ? "1" : undefined);
      assert.equal(actual.SHEPHERD_CODEX_ACCESS, "readOnly");
      assert.equal(actual.SHEPHERD_CODEX_THINKING, "high");
      assert.equal(actual.SHEPHERD_CODEX_MODEL, "example");
    }
    assert.equal(env.SHEPHERD_CODEX_SEED, run.seed);
    assert.equal(env.SHEPHERD_CODEX_ACCESS, "readOnly");
    assert.equal(launch({ tools: [...run.tools, "bash", "edit", "write"] }).env.SHEPHERD_CODEX_ACCESS, "restricted");
    for (const key of ["SHEPHERD_SOCKET", "SHEPHERD_CODEX_MCP", "SHEPHERD_CODEX_CHILD", "OPENAI_API_KEY", "CODEX_HOME", "SSH_AUTH_SOCK", "HTTP_PROXY"]) assert.equal(env[key], undefined, key);
    assert.equal(env.HTTPS_PROXY, "http://proxy.fixture");
    assert.equal(env.no_proxy, "localhost");
    const current = path.join(dir, "helper-options.json");
    fs.writeFileSync(current, JSON.stringify({ muse: {}, codex: { SHEPHERD_CODEX_OPTIONS: "{}" } }));
    parentEnv.SHEPHERD_CODEX_CHILD = JSON.stringify({ ...setup, options: current });
    assert.equal(launch().env.SHEPHERD_CODEX_OPTIONS, "{}");
    assert.match(fs.readFileSync(env.SHEPHERD_CODEX_INSTRUCTIONS, "utf8"), /^Find evidence/);
    assert.throws(() => launch({ tools: ["read"] }), /Codex requires the standard read-only or worker/);
    assert.throws(() => launch({ extensions: ["custom.ts"] }), /without Pi extensions/);
    assert.throws(() => launch({ model: "codex:fixture/example" }), /codex:openai/);
    assert.equal(env.SHEPHERD_CODEX_OPTIONS, undefined);
    parentEnv.SHEPHERD_CODEX_CHILD = JSON.stringify({ ...setup, env: { SHEPHERD_CODEX_OPTIONS: '{"webAccess":"disabled"}' } });
    assert.equal(launch().env.SHEPHERD_CODEX_OPTIONS, '{"webAccess":"disabled"}');
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test("a helper on Kestrel starts Kestrel's child mode with the profile's tools, its instructions and the parent's messages", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "kestrel-child-"));
  try {
    fs.writeFileSync(path.join(dir, "prompt.md"), "You are a Shepherd child.");
    const instructions = path.join(dir, "instructions");
    fs.mkdirSync(instructions);
    fs.writeFileSync(path.join(instructions, "AGENTS.md"), "Be brief.");
    const setup = { command: ["/bin/shepherd", "--kestrel-rpc"], providers: { anthropic: "anthropic", "openai-codex": "openai" }, endpointProviders: ["fixture"],
      environment: { HARNESS_BASE_URL: "http://127.0.0.1:1/v1" } };
    const run = { model: "kestrel:fixture/fixture", engine: "kestrel", tools: ["read", "bash"], cwd: dir, dir, thinking: "high", seed: path.join(dir, "fork.jsonl") };
    const parentEnv = { PATH: "/usr/bin", SHEPHERD_AGENT_ID: "parent", SHEPHERD_INSTRUCTIONS_DIR: instructions, PI_OFFLINE: "1",
      SHEPHERD_KESTREL_CHILD: JSON.stringify(setup) };
    const { command, args, env } = mod.childLaunch({ run, bridge: source, parentEnv });
    assert.equal(command, "/bin/shepherd");
    assert.throws(() => mod.childLaunch({ run: { ...run, speed: "fast" }, parentEnv }), /Fast isn't supported/);
    for (const speed of ["fast", "standard", undefined]) {
      const actual = mod.childLaunch({ run: { ...run, model: "kestrel:openai-codex/gpt-5", speed }, parentEnv }).args;
      assert.equal(actual.includes("--speed"), speed === "fast");
      if (speed === "fast") assert.equal(actual[actual.indexOf("--speed") + 1], "fast");
      assert.equal(actual[actual.indexOf("--model") + 1], "gpt-5");
      assert.equal(actual[actual.indexOf("--thinking") + 1], "high");
    }
    assert.deepEqual(args.slice(0, 7), ["--kestrel-rpc", "--provider", "fixture", "--provider-label", "fixture", "--model", "fixture"]);
    assert.ok(args.join(" ").includes("--child --tools read,bash,shepherd_parent_message,wait"));
    assert.deepEqual(args.slice(-4), ["--thinking", "high", "--seed-messages", run.seed]);
    assert.deepEqual(env, { PATH: "/usr/bin", HARNESS_BASE_URL: "http://127.0.0.1:1/v1", SHEPHERD_CHILD: "1" });
    const prompt = fs.readFileSync(path.join(dir, "kestrel-prompt.md"), "utf8");
    assert.ok(prompt.startsWith("You are a Shepherd child.\n\n# Project context") && prompt.includes("Be brief."), prompt);
    assert.deepEqual(mod.kestrelModel("openai-codex/gpt-5", setup), { provider: "openai", label: "openai-codex", id: "gpt-5" });
    assert.throws(() => mod.kestrelModel("github-copilot/x", setup), /Kestrel can't use github-copilot models yet/);
    assert.throws(() => mod.kestrelModel("fixture/fixture", undefined), /Kestrel is off/);
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test("a fork for a Kestrel helper is the parent's branch as wire messages, without the call in flight", () => {
  const branch = [
    { type: "message", message: { role: "user", content: [{ type: "text", text: "hi" }] } },
    { type: "custom_message", customType: "note", content: "a note", display: false },
    { type: "message", message: { role: "assistant", content: [{ type: "toolCall", id: "c1", name: "shepherd_child_start", arguments: {} }] } },
  ];
  const { messages, omittedInFlight } = mod.forkMessages({ getBranch: () => branch });
  assert.deepEqual(messages.map((m) => m.role), ["user", "custom"]);
  assert.equal(omittedInFlight, 1);
});

test("host stop frames sweep a live child attempt only with sweepChildren true", { timeout: 60000 }, async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "shepherd-child-stop-")), saved = { ...process.env };
  const { server } = fixtureServer(), frames = [];
  let h, socket, scope;
  const control = net.createServer((s) => {
    socket = s;
    s.on("error", () => {});
    s.on("data", mod.jsonLines((frame) => {
      frames.push(frame);
      if (frame.type === "childScope") send({ type: "childScope", id: frame.id, scope, deadline: Date.now() + 60000 });
    }, assert.fail));
  });
  const send = (frame) => socket.write(JSON.stringify(frame) + "\n");
  try {
    await new Promise((r) => server.listen(0, "127.0.0.1", r));
    Object.assign(process.env, { HOME: dir, PI_CODING_AGENT_DIR: path.join(dir, "config"), PI_OFFLINE: "1",
      SHEPHERD_NATIVE_CHILDREN: "1", SHEPHERD_AGENT_ID: "fixture", SHEPHERD_OWNED_THREAD: "thread-marker",
      SHEPHERD_SOCKET: path.join(dir, "s.sock"), SHEPHERD_EXT_CHILDREN: source });
    delete process.env.SHEPHERD_CLIPROXYAPI_CONFIG;
    delete process.env.SHEPHERD_PROJECT_CONTEXT;
    delete process.env.SHEPHERD_PROJECT_COORDINATOR;
    delete process.env.SHEPHERD_CHILD;
    fs.mkdirSync(process.env.PI_CODING_AGENT_DIR);
    fs.writeFileSync(path.join(process.env.PI_CODING_AGENT_DIR, "models.json"), JSON.stringify({ providers: { fixture: {
      baseUrl: `http://127.0.0.1:${server.address().port}/v1`, api: "openai-completions", apiKey: "local-fixture-not-secret",
      models: [{ id: "fixture", name: "fixture", reasoning: false, input: ["text"], contextWindow: 64000, maxTokens: 1024, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 } }],
    } } }));
    await new Promise((r) => control.listen(process.env.SHEPHERD_SOCKET, r));

    // A Project worker: each workflow asks the host for its activation's scope.
    process.env.SHEPHERD_PROJECT_CONTEXT = "{}";
    h = await harness(dir);
    await until(() => frames.some((f) => f.type === "helloChildren"));

    let id = 0;
    for (const type of ["stopManagedBash", "projectChildren"]) {
      for (const sweep of [false, true]) {
        scope = { key: { ownerID: "owner", projectID: "project", operationID: `op-${++id}` },
          workerAgentID: "fixture", sessionID: "parent-fixture", generation: 1 };
        const name = `child-${id}`, ready = path.join(dir, `${name}.ready`);
        const task = `SHELL:touch '${ready}'; sleep 30`;
        const done = h.tool("shepherd_workflow", { async: false, workflowScript:
          `return runs.run("child", ${JSON.stringify({ name, agent: "worker", task })})` });
        await until(() => fs.existsSync(ready));
        const child = h.projections.at(-1).children.find((c) => c.name === name);
        assert.equal(child.state, "running");
        assert.ok(child.attempt);
        const flag = sweep ? { sweepChildren: true } : {};
        const start = frames.length;
        if (type === "stopManagedBash") send({ type, ...flag });
        // The Project ACK follows all scoped cleanup and any sweep writes on this socket.
        // For stopManagedBash it also settles the workflow if the frame did not stop it.
        send({ type: "projectChildren", id, scope, action: "stop", ...(type === "projectChildren" ? flag : {}) });
        await until(() => frames.some((f) => f.type === "childCommandResult" && f.id === id));
        assert.equal(frames.find((f) => f.type === "childCommandResult" && f.id === id).error, undefined);
        assert.equal((await done).children[0].state, "stopped");
        assert.deepEqual(frames.slice(start).filter((f) => f.type === "stopBashProcesses"), sweep ? [
          { type: "stopBashProcesses", agentID: "fixture", bashScope: child.attempt },
        ] : [], `${type} ${sweep ? "with" : "without"} sweepChildren`);
      }
    }
  } finally {
    await h?.shutdown();
    socket?.destroy();
    await new Promise((r) => control.close(r));
    server.closeAllConnections();
    await new Promise((r) => server.close(r));
    for (const key of Object.keys(process.env)) if (!(key in saved)) delete process.env[key]; Object.assign(process.env, saved);
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("the parent's Bash asks its control socket to sweep only stopped, aborted or timed-out calls", { timeout: 60000 }, async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "shepherd-bash-sweep-"));
  const frames = [], sockets = new Set();
  const control = net.createServer((socket) => {
    sockets.add(socket); socket.on("error", () => {});
    socket.on("data", mod.jsonLines((frame) => frames.push(frame), () => {}));
  });
  const saved = { ...process.env };
  let h;
  try {
    process.env.HOME = dir;
    process.env.PI_CODING_AGENT_DIR = path.join(dir, "config");
    fs.mkdirSync(process.env.PI_CODING_AGENT_DIR, { recursive: true });
    process.env.PI_OFFLINE = "1";
    process.env.SHEPHERD_NATIVE_CHILDREN = "1"; process.env.SHEPHERD_AGENT_ID = "sweep-agent";
    process.env.SHEPHERD_OWNED_THREAD = "thread-marker";
    process.env.SHEPHERD_SOCKET = path.join(dir, "shepherd.sock"); process.env.SHEPHERD_EXT_CHILDREN = source;
    await new Promise((r) => control.listen(process.env.SHEPHERD_SOCKET, r));
    h = await harness(dir, []);
    await until(() => frames.some((f) => f.type === "helloChildren"));
    assert.equal(frames[0].type, "helloChildren", "the sweep request follows the agent's own hello");
    assert.equal(frames[0].agentID, "sweep-agent");

    const bash = h.tools.get("bash");
    const run = (name, params, signal) => {
      const file = path.join(dir, name);
      const done = bash.execute(name, { command: `printf '%s|%s' "$SHEPHERD_OWNED_THREAD" "$SHEPHERD_OWNED_BASH" > '${file}'; sleep 30`, ...params }, signal, undefined, h.ctx);
      return { done, scope: async () => { await until(() => fs.existsSync(file) && fs.readFileSync(file, "utf8").includes("|")); return fs.readFileSync(file, "utf8").split("|"); } };
    };
    // A normal return asks for nothing.
    const normal = await bash.execute("normal", { command: "exit 0" }, undefined, undefined, h.ctx);
    assert.ok(normal);
    const controller = new AbortController();
    const aborted = run("aborted", {}, controller.signal);
    const [abortedThread, abortedScope] = await aborted.scope();
    controller.abort();
    await assert.rejects(aborted.done);
    const timedOut = run("timed", { timeout: 1 });
    const [, timedScope] = await timedOut.scope();
    await assert.rejects(timedOut.done);
    const stopController = new AbortController();
    const stopped = run("stopped", { timeout: 5 }, stopController.signal);
    // A stop reads as pi's own does, with what the command printed kept above it.
    const stoppedResult = assert.rejects(stopped.done, /Command aborted/);
    const [, stoppedScope] = await stopped.scope();
    // The host sends this before clear_queue and abort. Bash can settle before the abort arrives.
    sockets.values().next().value.write('{"type":"stopManagedBash"}\n');
    await stoppedResult;
    stopController.abort();
    assert.equal(abortedThread, "thread-marker");
    assert.equal(new Set([abortedScope, timedScope, stoppedScope]).size, 3);
    await until(() => frames.some((f) => f.type === "stopBashProcesses" && f.bashScope === stoppedScope), 2000);
    assert.deepEqual(frames.filter((f) => f.type === "stopBashProcesses"), [
      { type: "stopBashProcesses", agentID: "sweep-agent", bashScope: abortedScope },
      { type: "stopBashProcesses", agentID: "sweep-agent", bashScope: timedScope },
      { type: "stopBashProcesses", agentID: "sweep-agent", bashScope: stoppedScope },
    ]);
  } finally {
    await h?.shutdown();
    for (const socket of sockets) socket.destroy();
    await new Promise((r) => control.close(r));
    for (const key of Object.keys(process.env)) if (!(key in saved)) delete process.env[key]; Object.assign(process.env, saved);
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
