// The loop tools (Extensions/shepherd-panes.ts): with Settings ▸ Experiments ▸ Loops on, a thread gets the loop_* tools
// beside automation_*, which say they are aliases; a loop's step thread (SHEPHERD_LOOP_STEP) gets only its own step's
// report tool; an automation's thread gets neither family. The extension only asks the host; the host checks who reports.
// Run: PI_PACKAGE_DIR=/path/to/pi-coding-agent node --test Tests/Extensions/loop-tools.test.mjs
import "./hermetic-env.mjs";
import assert from "node:assert/strict";
import { test } from "node:test";
import * as net from "node:net";
import * as path from "node:path";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const pkg = process.env.PI_PACKAGE_DIR;
if (!pkg) throw Error("Set PI_PACKAGE_DIR to the installed Pi package");
const require = createRequire(path.join(pkg, "package.json"));
const { createJiti } = require("jiti");
const jiti = createJiti(import.meta.url, { alias: {
  "@earendil-works/pi-coding-agent": path.join(pkg, "dist/index.js"),
  typebox: path.join(pkg, "node_modules/typebox/build/index.mjs"),
} });
const { default: install } = await jiti.import(path.join(root, "Extensions/shepherd-panes.ts"));

const AUTOMATIONS = ["automation_create", "automation_list", "automation_update", "automation_delete", "automation_start", "automation_stop"];
const LOOPS = ["loop_list", "loop_read", "loop_signal", "loop_create", "loop_update", "loop_delete", "loop_start", "loop_stop",
  "loop_pause", "loop_resume", "loop_pick"];
const STEP_REPORTS = { suggest: ["loop_suggest"], solutions: ["loop_options"], build: [], reflect: ["loop_reflect", "loop_metric"] };
const ALL_REPORTS = ["loop_suggest", "loop_options", "loop_reflect", "loop_metric", "loop_note"];
const ENV = ["SHEPHERD_AUTOMATION", "SHEPHERD_LOOPS", "SHEPHERD_LOOP_STEP", "SHEPHERD_DEFER_TOOLS"];

/// The extension installed with `env` against a local Shepherd socket that answers every loop request.
async function harness(env = {}) {
  const dir = await mkdtemp(`${tmpdir()}/sh-loops-`);
  process.env.SHEPHERD_SOCKET = `${dir}/s`;
  process.env.SHEPHERD_AGENT_ID = "agent-1";
  for (const key of ENV) delete process.env[key];
  Object.assign(process.env, env);
  const frames = [];
  const sockets = new Set();
  const server = net.createServer((s) => {
    sockets.add(s);
    let buffer = "";
    s.on("data", (chunk) => {
      buffer += chunk;
      let newline;
      while ((newline = buffer.indexOf("\n")) >= 0) {
        const frame = JSON.parse(buffer.slice(0, newline));
        buffer = buffer.slice(newline + 1);
        frames.push(frame);
        if (frame.id !== undefined && frame.type !== "helloAgent") s.write(JSON.stringify({ type: "loopResult", id: frame.id, text: `ok ${frame.type}` }) + "\n");
      }
    });
  });
  await new Promise((resolve) => server.listen(process.env.SHEPHERD_SOCKET, resolve));
  const tools = new Map();
  const events = new Map();
  install({ registerTool: (tool) => tools.set(tool.name, tool), on: (event, cb) => events.set(event, cb) });
  return {
    tools,
    frames,
    names: () => [...tools.keys()],
    async close() {
      events.get("session_shutdown")?.();
      for (const s of sockets) s.destroy();
      await new Promise((resolve) => server.close(resolve));
      for (const key of ENV) delete process.env[key];
      await rm(dir, { recursive: true, force: true });
    },
  };
}

test("with Loops on, a thread gets loop_* deferred beside automation_*, which say they are aliases", async () => {
  const h = await harness({ SHEPHERD_LOOPS: "1", SHEPHERD_DEFER_TOOLS: "1" });
  try {
    for (const name of [...AUTOMATIONS, ...LOOPS]) assert.ok(h.tools.has(name), `${name} is registered`);
    for (const name of LOOPS) {
      assert.equal(h.tools.get(name).exposure, "deferred", name);
      assert.equal(h.tools.get(name).namespace.name, "shepherd_loops", name);
    }
    assert.match(h.tools.get("automation_create").description, /^Alias of loop_create\. /);
    assert.match(h.tools.get("automation_stop").description, /^Alias of loop_stop\. /);
    for (const name of ALL_REPORTS) assert.ok(!h.tools.has(name), `${name} is only for step threads`);
  } finally {
    await h.close();
  }
});

test("with Loops off, automation_* are as they were and no loop tool registers", async () => {
  const h = await harness();
  try {
    for (const name of AUTOMATIONS) assert.ok(h.tools.has(name), `${name} is registered`);
    assert.ok(!/Alias of/.test(h.tools.get("automation_create").description));
    for (const name of [...LOOPS, ...ALL_REPORTS]) assert.ok(!h.tools.has(name), `${name} is not registered`);
  } finally {
    await h.close();
  }
});

test("a run loop's thread gets loop_signal alone, to wake a goal loop, and nothing that manages loops", async () => {
  const h = await harness({ SHEPHERD_LOOPS: "1", SHEPHERD_AUTOMATION: "1" });
  try {
    assert.ok(h.tools.has("loop_signal"));
    for (const name of [...AUTOMATIONS, ...LOOPS.filter((name) => name !== "loop_signal"), ...ALL_REPORTS]) assert.ok(!h.tools.has(name), `${name} is not registered`);
    await h.tools.get("loop_signal").execute("call-1", { loopID: "loop-1", name: "crash", text: "Checkout crashes on Safari" });
    assert.deepEqual(h.frames.find((f) => f.type === "loopSignal"),
      { type: "loopSignal", id: h.frames.find((f) => f.type === "loopSignal").id, agentID: "agent-1", automationID: "loop-1", name: "crash", text: "Checkout crashes on Safari" });
  } finally {
    await h.close();
  }
});

for (const [step, reports] of Object.entries(STEP_REPORTS)) {
  test(`a ${step} step thread gets its own report tool, loop_read and loop_note, and nothing that manages loops`, async () => {
    const h = await harness({ SHEPHERD_LOOPS: "1", SHEPHERD_AUTOMATION: "1", SHEPHERD_LOOP_STEP: `loop-1:cycle-7:${step}`, SHEPHERD_DEFER_TOOLS: "1" });
    try {
      for (const name of [...reports, "loop_read", "loop_note"]) {
        assert.ok(h.tools.has(name), `${name} is registered`);
        assert.notEqual(h.tools.get(name).exposure, "deferred", `${name} is sent from the start`);
      }
      for (const name of ALL_REPORTS.filter((name) => name !== "loop_note" && !reports.includes(name))) {
        assert.ok(!h.tools.has(name), `${name} is another step's`);
      }
      for (const name of [...AUTOMATIONS, ...LOOPS.filter((name) => name !== "loop_read")]) assert.ok(!h.tools.has(name), `${name} is not a step's`);
    } finally {
      await h.close();
    }
  });
}

test("a step's report names no loop or cycle (the host knows the sender's), and loop_read defaults to the step's own loop", async () => {
  const h = await harness({ SHEPHERD_AUTOMATION: "1", SHEPHERD_LOOP_STEP: "loop-1:cycle-7:suggest" });
  try {
    const result = await h.tools.get("loop_suggest").execute("call-1", {
      suggestions: [{ title: "Cache tax rates per region", evidence: ["trace 42"], impact: "p95 −80 ms", confidence: "high" }, { title: "Batch lookups" }],
    });
    assert.equal(result.content[0].text, "ok loopSuggest");
    const suggest = h.frames.find((f) => f.type === "loopSuggest");
    assert.deepEqual(Object.keys(suggest).sort(), ["agentID", "id", "suggestions", "type"]);
    assert.deepEqual(suggest.suggestions.map((s) => [s.id, s.title, s.confidence]),
      [["s1", "Cache tax rates per region", "high"], ["s2", "Batch lookups", "medium"]]);
    await h.tools.get("loop_read").execute("call-2", {});
    assert.equal(h.frames.find((f) => f.type === "loopRead").automationID, "loop-1");
  } finally {
    await h.close();
  }
});

test("loop_create sends a goal section; without one it is a run loop like automation_create", async () => {
  const h = await harness({ SHEPHERD_LOOPS: "1" });
  try {
    await h.tools.get("loop_create").execute("call-1", { name: "Support bugs", prompt: "Fix reported bugs.", cwd: "/tmp/acme",
      trigger: { type: "schedule", rrule: "FREQ=HOURLY" }, goal: "Bugs in #support get a fix", mcpServers: ["slack"] });
    await h.tools.get("loop_create").execute("call-2", { name: "Nightly triage", prompt: "Triage.", cwd: "/tmp/acme",
      trigger: { type: "schedule", rrule: "FREQ=DAILY" } });
    const [goal, run] = h.frames.filter((f) => f.type === "createLoop");
    assert.deepEqual(goal.settings.loop, { goal: "Bugs in #support get a fix", mcpServers: ["slack"], onSlip: false });
    assert.deepEqual(goal.settings.trigger, { type: "schedule", rrule: "FREQ=HOURLY" });
    assert.equal(run.settings.loop, undefined);
  } finally {
    await h.close();
  }
});

test("loop_create turns MCP sources, an MCP metric, step models and a write policy into the goal section, naming their servers", async () => {
  const h = await harness({ SHEPHERD_LOOPS: "1" });
  try {
    await h.tools.get("loop_create").execute("call-1", { name: "Chat bugs", prompt: "Fix reported bugs.", cwd: "/tmp/acme",
      goal: "Bugs reported in #bugs get a fix", onSignal: true,
      sources: [{ server: "team-chat", tool: "search_messages", arguments: { channel: "bugs", since: "{{since}}" }, items: "messages", id: "ts", intervalMinutes: 2 }],
      metric: { source: "mcp", server: "tracker", tool: "count_issues", arguments: { state: "open" }, path: "total", target: 0, unit: "bugs" },
      stepModels: { suggest: { model: "anthropic/claude-haiku-4-5", thinking: "low" } },
      writes: { tools: ["team-chat/post_*"] } });
    const loop = h.frames.find((f) => f.type === "createLoop").settings.loop;
    assert.deepEqual(loop.mcpServers, ["tracker", "team-chat"], "every server a source or metric calls is the loop's");
    assert.deepEqual(loop.signals, [{ type: "github", github: {} }, { type: "mcp", mcp: {
      call: { server: "team-chat", tool: "search_messages", arguments: '{"channel":"bugs","since":"{{since}}"}' }, items: "messages", id: "ts", intervalSeconds: 120 } }]);
    assert.deepEqual(loop.metric.source, { type: "mcp", call: { server: "tracker", tool: "count_issues", arguments: '{"state":"open"}' }, path: "total" });
    assert.equal(loop.onSignal, true);
    assert.deepEqual(loop.stepModels, { suggest: { model: "anthropic/claude-haiku-4-5", thinking: "low" } });
    assert.deepEqual(loop.writes, { steps: ["build", "reflect"], tools: ["team-chat/post_*"] });
  } finally {
    await h.close();
  }
});
