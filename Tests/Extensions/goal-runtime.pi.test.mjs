// The goal controller on the real pinned pi RPC runtime with a loopback fake model only.
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { realPi, until, finish } from "./goal-runtime-provider.mjs";

const read = { call: { name: "read", arguments: { path: "acceptance.txt" } } };
const widgetGoals = (pi) => pi.events.filter((e) => e.type === "extension_ui_request" && e.method === "setWidget" && e.widgetKey === "shepherd.goal")
  .filter((e) => e.widgetLines).map((e) => JSON.parse(e.widgetLines[0].slice("SHEPHERD_GOAL:".length))).filter(Boolean);
async function withPi(options, body) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "sh-goal-"));
  const pi = await realPi(dir, options);
  try {
    await until("goal controller", () => pi.events.some((e) => e.type === "extension_ui_request" && e.widgetKey === "shepherd.goal"));
    await body(pi);
    if (!options.allowErrors) assert.equal(pi.events.filter((e) => e.type === "extension_error").length, 0, "extension errors");
  }
  catch (error) { error.message += `\npi stderr:\n${pi.stderr}\nevents: ${pi.events.map((e) => e.type).join(", ")}`; throw error; }
  finally { await pi.stop(); fs.rmSync(dir, { recursive: true, force: true }); }
}
const entries = async (pi) => (await pi.request({ type: "get_entries" })).data.entries;

test("the worker finishes the goal itself; goal_finish is offered only while the goal is active", { timeout: 60000 }, async () => {
  const seen = [];
  const script = (_body, { workerNumber, tools }) => {
    seen.push(tools);
    return workerNumber === 1 ? read : workerNumber === 2 ? { call: finish() } : { text: "All done." };
  };
  await withPi({ script }, async (pi) => {
    await pi.request({ type: "prompt", message: "/goal Verify acceptance result" });
    await until("met", () => pi.goal()?.state === "met" && pi.settled() === 1);
    assert.equal(pi.goal().summary, "12 acceptance tests passed");
    assert(seen.slice(0, 2).every((tools) => tools.includes("goal_finish")));
    assert(!seen[2].includes("goal_finish"), "the closing reply after Met no longer sees the tool");
    // With Goal turned off, an ordinary turn no longer sees the tool and nothing continues it.
    await pi.request({ type: "prompt", message: "/goal off" });
    await until("off", () => pi.goal() === null);
    await pi.request({ type: "prompt", message: "Say hi" });
    await until("ordinary turn", () => pi.settled() === 2);
    assert(!seen.at(-1).includes("goal_finish"));
    assert.equal(pi.goal(), null);
    assert(!widgetGoals(pi).some((g) => g.state === "checking"));
  });
});

for (const inline of [true, false]) {
  test(`goal titles use only the objective (${inline ? "inline" : "ready"}), once across rest and wake`, { timeout: 60000 }, async () => {
    const titles = [];
    const worker = [{ call: { name: "goal_rest", arguments: { minutes: 30, waitingFor: "CI" } } },
      { text: "Waiting." }, { call: finish() }, { text: "Done." }];
    const script = (body, { tools }) => {
      if (!tools.includes("propose_title")) return worker.shift() ?? { text: "Done." };
      titles.push(body.messages.at(-1).content[0].text);
      return { call: { name: "propose_title", arguments: { title: "Verify sidebar fix" } } };
    };
    const env = { SHEPHERD_AGENT_ID: "fixture", SHEPHERD_SOCKET: "unused.sock", SHEPHERD_NEEDS_NAME: "1",
      SHEPHERD_TEXT_GENERATION_MODELS: "fixture/small" };
    await withPi({ script, env, extensions: [path.resolve("Extensions/shepherd-namer.ts")] }, async (pi) => {
      const objective = "Verify the sidebar fix on CI";
      if (!inline) {
        await pi.request({ type: "prompt", message: "/goal" });
        await until("ready", () => pi.goal()?.state === "ready");
        assert.equal(pi.requests.length, 0);
      }
      await pi.request({ type: "prompt", message: inline ? "/goal " + objective : objective });
      await until("rest and both title passes", () => pi.goal()?.restingUntil && pi.settled() === 1 && titles.length >= 2);
      await pi.action({ action: "resume" });
      await until("finished after waking", () => pi.goal()?.state === "met" && pi.settled() === 2);
      assert.equal(titles.length, 2);
      for (const title of titles) assert.match(title, /<task>\nVerify the sidebar fix on CI\n<\/task>/);
    });
  });
}

test("an active goal keeps continuing across settles until the worker finishes it", { timeout: 60000 }, async () => {
  const script = (_body, { workerNumber }) => [read, { text: "Read it." }, read, { text: "Read again." }, { call: finish() }][workerNumber - 1] ?? { text: "Done." };
  await withPi({ script }, async (pi) => {
    await pi.action({ action: "set", text: "Verify acceptance result" });
    await until("met", () => pi.goal()?.state === "met");
    await until("settled", () => pi.settled() === 1);
    const continues = (await entries(pi)).filter((e) => e.customType === "shepherd.goal.continue");
    assert.equal(continues.length, 2);
    // Continuations never repeat the objective in the durable transcript.
    assert(continues.every((e) => !JSON.stringify(e).includes("Verify acceptance result")));
  });
});

test("blocked stops on the user with the worker's reason", { timeout: 60000 }, async () => {
  const script = (_body, { workerNumber }) => workerNumber === 1 ? { call: finish("blocked", "Need the staging API key") } : { text: "I need the key." };
  await withPi({ script }, async (pi) => {
    await pi.action({ action: "set", text: "Deploy to staging" });
    await until("needs you", () => pi.goal()?.state === "needsYou" && pi.settled() === 1);
    assert.equal(pi.goal().reason, "need the staging api key");
  });
});

test("a worker that only talks stops after three turns instead of looping", { timeout: 60000 }, async () => {
  await withPi({ script: () => ({ text: "I think it is done." }) }, async (pi) => {
    await pi.action({ action: "set", text: "Verify acceptance result" });
    await until("stalled", () => pi.goal()?.state === "needsYou" && pi.settled() === 1);
    assert.equal(pi.goal().reason, "no progress in 3 turns");
    assert.equal(pi.requests.length, 3);
  });
});

test("pause during work stops continuation, and a later message carries the goal on", { timeout: 60000 }, async () => {
  const script = (_body, { workerNumber }) => workerNumber === 1 ? read : workerNumber === 2 ? { gate: "turn", text: "Read it." }
    : workerNumber === 3 ? { call: finish() } : { text: "Done." };
  await withPi({ script }, async (pi) => {
    await pi.action({ action: "set", text: "Verify acceptance result" });
    await until("second request in flight", () => pi.requests.length === 2);
    await pi.action({ action: "pause" });
    pi.release("turn");
    await until("settled", () => pi.settled() === 1);
    assert.equal(pi.goal().state, "paused"); assert.equal(pi.goal().runningSince, undefined);
    await pi.request({ type: "prompt", message: "Also check the lint output" });
    await until("met", () => pi.goal()?.state === "met" && pi.settled() === 2);
    assert.equal(pi.goal().text, "Verify acceptance result");
    assert(pi.requests[2].tools.some((t) => t.function?.name === "goal_finish"));
  });
});

test("with Goal on, the user's next message becomes the goal and runs until finished", { timeout: 60000 }, async () => {
  const script = (_body, { workerNumber }) => [read, { text: "Read it." }, { call: finish() }][workerNumber - 1] ?? { text: "Done." };
  await withPi({ script }, async (pi) => {
    await pi.request({ type: "prompt", message: "/goal" });
    await until("ready", () => pi.goal()?.state === "ready");
    assert.equal(pi.requests.length, 0);
    await pi.request({ type: "prompt", message: "Verify acceptance result" });
    await until("met", () => pi.goal()?.state === "met" && pi.settled() === 1);
    assert.equal(pi.goal().text, "Verify acceptance result");
    assert.equal(pi.requests.length, 4, "it continued past the reply without tools");
  });
});

test("a goal that rests stops spending requests until Wake now", { timeout: 60000 }, async () => {
  const rest = { call: { name: "goal_rest", arguments: { minutes: 30, waitingFor: "CI on #482" } } };
  const script = (_body, { workerNumber }) => [rest, { text: "Waiting for CI." }, { call: finish() }][workerNumber - 1] ?? { text: "Done." };
  await withPi({ script }, async (pi) => {
    await pi.action({ action: "set", text: "CI is green" });
    await until("resting", () => pi.goal()?.restingUntil && pi.settled() === 1);
    assert.equal(pi.goal().state, "working"); assert.equal(pi.goal().waitingFor, "CI on #482");
    await new Promise((r) => setTimeout(r, 300));
    assert.equal(pi.requests.length, 2, "no requests while resting");
    await pi.action({ action: "resume" });
    await until("met", () => pi.goal()?.state === "met" && pi.settled() === 2);
    assert.equal(pi.goal().restingUntil, undefined);
  });
});

test("goals default off: commands reject with Settings guidance and live enable only publishes availability", { timeout: 60000 }, async () => {
  await withPi({ env: { SHEPHERD_GOALS_ENABLED: "0" }, allowErrors: true }, async (pi) => {
    assert.equal(pi.goal(), undefined);
    const rejected = await pi.request({ type: "prompt", message: "/goal Verify acceptance result" });
    assert.match(JSON.stringify(rejected) + pi.stderr + JSON.stringify(pi.events.slice(-3)), /Settings > Experiments > Goals/);
    await pi.action({ action: "configure", enabled: true });
    await until("availability", () => pi.goal() === null);
    assert.equal(pi.requests.length, 0);
  });
});
