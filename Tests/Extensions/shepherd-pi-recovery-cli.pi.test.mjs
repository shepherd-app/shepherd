import "./hermetic-env.mjs";
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";
import { pkg, until, withPi } from "./fixtures/pi-rpc-harness.mjs";


const options = {
  launcher: process.env.SHEPHERD_TEST_PI_LAUNCHER,
  env: { PI_PACKAGE_DIR: pkg }, args: ["-ne", "-ns", "-np", "-nc", "--no-themes"],
  settings: { retry: { enabled: false }, compaction: { enabled: false } },
};
const settlements = pi => pi.events.filter(e => e.type === "agent_settled").map(e => e.aborted);

for (const queued of [false, true]) test(`Stop an RPC prompt with queued input=${queued}, then continue its abort checkpoint without resending`, { timeout: 60000 }, async t => {
  const held = Promise.withResolvers();
  t.after(() => held.resolve({}));
  await withPi(t, {
    ...options, onRequest: ({ index }) => index === 0 ? held.promise : {},
  }, async pi => {
    try {
      const original = pi.prompt("one original input");
      await until("the first provider request", () => pi.provider.requests.length === 1);
      if (queued) {
        for (const [type, message] of [["steer", "first"], ["steer", "second"], ["follow_up", "later"]]) {
          assert.equal((await pi.request({ type, message })).data?.disposition, "queued");
        }
      }
      assert.equal((await pi.request({ type: "abort" })).success, true);
      await original;
      assert.deepEqual(settlements(pi), [true]);
      if (queued) {
        const afterStop = (await pi.request({ type: "get_state" })).data;
        assert.equal(afterStop.pendingMessageCount, 3);
        assert.equal(afterStop.checkpointRecovery.refusal, "recovery_busy");
        assert.deepEqual((await pi.request({ type: "clear_queue" })).data, { steering: ["first", "second"], followUp: ["later"] });
      }
      const state = (await pi.request({ type: "get_state" })).data.checkpointRecovery;
      assert(state.checkpoint, JSON.stringify(state));
      assert.equal(pi.provider.requests.length, 1, "Stop alone must not restart the request");
      const mark = pi.events.length;
      const operationID = randomUUID();
      const receipt = await pi.request({ type: "recover_checkpoint", token: state.checkpoint.token, operationID });
      assert.equal(receipt.data?.state, "accepted", JSON.stringify(receipt));
      await until("manual continuation settles", () => pi.events.slice(mark).some(e => e.type === "agent_settled"));
      assert.deepEqual(settlements(pi), [true, false]);
      assert.equal(pi.provider.requests.length, 2, "the continued request must not inherit the previous Stop");
      const entries = (await pi.request({ type: "get_entries" })).data.entries;
      assert.equal(entries.filter(e => e.message?.role === "user").length, 1);
      assert.equal(entries.filter(e => e.message?.stopReason === "aborted").length, 1);
      assert.equal(entries.findLast(e => e.message?.role === "assistant").message.stopReason, "stop");
      assert.equal((await pi.request({ type: "get_recovery_operation", operationID })).data.receipt.state, "settled");
      await pi.prompt("ordinary next input");
      assert.deepEqual(settlements(pi), [true, false, false]);
      assert.equal(pi.provider.requests.length, 3);
    } finally { held.resolve({}); }
  });
});

test("a follow-up queued in the same input chunk as Stop stays pending until the next ordinary prompt", { timeout: 60000 }, async t => {
  const held = Promise.withResolvers();
  await withPi(t, { ...options, onRequest: ({ index }) => index === 0 ? held.promise : {} }, async pi => {
    try {
      const original = pi.prompt("first");
      await until("first real request", () => pi.provider.requests.length === 1);
      const commands = [{ id: "stop", type: "abort" },
        { id: "late", type: "prompt", message: "late follow-up", streamingBehavior: "followUp" }];
      pi.child.stdin.write(commands.map(command => JSON.stringify(command) + "\n").join(""));
      const reply = id => pi.events.find(e => e.type === "response" && e.id === id);
      await until("both same-chunk replies", () => reply("stop") && reply("late"));
      assert.equal(reply("stop").success, true);
      assert.equal(reply("late").data?.disposition, "queued");
      await original;
      assert.equal(pi.provider.requests.length, 1);
      assert.deepEqual(settlements(pi), [true]);
      assert.equal((await pi.request({ type: "get_state" })).data.pendingMessageCount, 1);
      await pi.prompt("next");
      assert.deepEqual(settlements(pi), [true, false]);
      assert.equal(pi.provider.requests.length, 3, "the parked follow-up runs exactly once");
      assert.equal((await pi.request({ type: "get_state" })).data.pendingMessageCount, 0);
      const users = (await pi.request({ type: "get_entries" })).data.entries.filter(e => e.message?.role === "user");
      assert.deepEqual(users.map(e => e.message.content[0].text), ["first", "next", "late follow-up"]);
    } finally { held.resolve({}); }
  });
});

for (const hook of ["input", "before_agent_start"]) test(`Stop during ${hook} preflight never reaches the provider`, { timeout: 60000 }, async t => {
  await withPi(t, {
    ...options, args: [...options.args, "-e", "./gate.mjs"],
    project: (_, work) => writeFileSync(join(work, "gate.mjs"), `export default pi => {
      let once = true;
      pi.on("${hook}", async (_event, ctx) => {
        if (!once) return;
        once = false;
        await ctx.ui.confirm("Hold preflight", "Wait until Stop");
      });
    }`),
  }, async pi => {
    const original = pi.prompt("interrupted input");
    await until("fixture preflight UI", () => pi.events.some(e => e.type === "extension_ui_request" && e.title === "Hold preflight"));
    assert.equal((await pi.request({ type: "abort" })).success, true);
    await original;
    assert.deepEqual(settlements(pi), [true]);
    assert.equal(pi.provider.requests.length, 0);
    const state = (await pi.request({ type: "get_state" })).data.checkpointRecovery;
    assert(state.checkpoint, JSON.stringify(state));
    const receipt = await pi.request({ type: "recover_checkpoint", token: state.checkpoint.token, operationID: randomUUID() });
    assert.equal(receipt.data?.state, "accepted", JSON.stringify(receipt));
    await until("explicit manual continuation after preflight", () => settlements(pi).length === 2);
    assert.equal(pi.provider.requests.length, 1);
    assert.deepEqual(settlements(pi), [true, false]);
    await pi.prompt("next ordinary input");
    assert.equal(pi.provider.requests.length, 2);
    assert.deepEqual(settlements(pi), [true, false, false]);
    const entries = (await pi.request({ type: "get_entries" })).data.entries;
    assert.equal(entries.filter(e => e.message?.role === "user").length, 2);
    assert.equal(entries.filter(e => e.message?.stopReason === "aborted").length, 1);
  });
});
