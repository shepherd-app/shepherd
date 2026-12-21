// An update without interrupting work (HostDrain): once the host says it drains, the status extension offers each point
// before a model request that the engine's restart recovery can continue from (`parkForUpdate`). A host that holds the
// agent there never answers; it stops pi, and the next process resumes the turn from the saved session with no new input
// and no tool run twice. Real pi in RPC mode with the status extension, a fake host on the extension socket, and a loopback
// FAKE provider. Run: PI_PACKAGE_DIR=$PWD/.build/pi-engine/Resources/pi-engine .build/pi-engine/Helpers/node --test Tests/Extensions/update-park.pi.test.mjs
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import * as fs from "node:fs";
import * as net from "node:net";
import * as os from "node:os";
import * as path from "node:path";
import { fileURLToPath } from "node:url";
import { withPi, until, sleep } from "./fixtures/pi-rpc-harness.mjs";

const status = fileURLToPath(new URL("../../Extensions/shepherd-status.ts", import.meta.url));
const options = { args: ["-ne", "-ns", "-np", "-nc", "--no-themes", "-e", status], settings: { retry: { enabled: false }, compaction: { enabled: false } } };

// Shepherd's extension socket, as a draining host speaks it: it tells each status connection it drains once that connection
// reports a status, answers every awaited frame at once, and keeps a park `hold(frame)` says to hold (it never answers it).
async function fakeHost(t, { draining = true, hold = () => true } = {}) {
  // A short path: a Unix socket's caps at 104 bytes.
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "sh-park-"));
  const socketPath = path.join(dir, "s.sock"), frames = [], sockets = new Set();
  const server = net.createServer((socket) => {
    sockets.add(socket);
    socket.on("close", () => sockets.delete(socket));
    socket.on("error", () => {});
    let buffer = "", told = false;
    socket.on("data", (chunk) => {
      buffer += chunk;
      for (let nl; (nl = buffer.indexOf("\n")) >= 0;) {
        const frame = JSON.parse(buffer.slice(0, nl));
        buffer = buffer.slice(nl + 1);
        frames.push(frame);
        if (frame.type === "setAgentStatus" && draining && !told) { told = true; socket.write(JSON.stringify({ type: "drainingForUpdate" }) + "\n"); host.told = true; }
        if (frame.type === "nativeQueueBoundary" || frame.type === "parkForUpdate" && !hold(frame)) socket.write(JSON.stringify({ type: "ok", id: frame.id }) + "\n");
      }
    });
  });
  const host = { socketPath, frames, told: false, parks: () => frames.filter((f) => f.type === "parkForUpdate") };
  await new Promise((resolve) => server.listen(socketPath, resolve));
  t.after(async () => {
    for (const socket of sockets) socket.destroy();
    await new Promise((resolve) => server.close(resolve));
    fs.rmSync(dir, { recursive: true, force: true });
  });
  return host;
}
// pi has heard the host drain: the frame is on a local socket, so a moment after it went is enough.
async function heard(host) {
  await until("the host to say it drains", () => host.told);
  await sleep(100);
}
const env = (host) => ({ SHEPHERD_SOCKET: host.socketPath, SHEPHERD_AGENT_ID: "park-fixture" });
const entries = async (pi) => (await pi.request({ type: "get_entries" })).data.entries;
const users = (list) => list.filter((e) => e.type === "message" && e.message.role === "user");

test("a draining host holds pi after a clean tool batch, and the next process finishes the turn with no new input", { timeout: 60000 }, async (t) => {
  let parks = 0, replaced = false;
  // The first offer comes before the first request (the prompt alone is a turn recovery can start): let it through, hold the next.
  // The pi that resumes the turn talks to the next build's host, which holds nothing.
  const host = await fakeHost(t, { hold: () => !replaced && ++parks > 1 });
  await withPi(t, { ...options, env: env(host), onRequest: ({ index }) => index === 0
    ? { tool: { name: "write", arguments: { path: "done.txt", content: "once" } } } : { outputText: "Finished." } }, async (pi) => {
    await heard(host);
    assert.equal((await pi.request({ type: "prompt", message: "Write done.txt, then say so." })).success, true);
    await until("the agent to park after its tool batch", () => host.parks().length === 2);
    await sleep(300);
    assert.equal(pi.provider.requests.length, 1, "held before its next model request");
    assert.equal(fs.readFileSync(path.join(pi.work, "done.txt"), "utf8"), "once");
    const state = (await pi.request({ type: "get_state" })).data;
    assert.equal(host.parks()[1].piSessionID, state.sessionId);
    const before = await entries(pi);

    // The host stops pi where it holds; the next build's pi reopens the session and continues it.
    replaced = true;
    await pi.reopen(state.sessionFile);
    const checkpoint = (await pi.request({ type: "get_restart_recovery" })).data.checkpoint;
    assert(checkpoint, "the engine accepts the parked point");
    const mark = pi.events.length;
    const resumed = await pi.request({ type: "resume_session", token: checkpoint.token, operationID: randomUUID() });
    assert.equal(resumed.success, true, JSON.stringify(resumed));
    await until("the resumed turn to settle", () => pi.events.slice(mark).some((e) => e.type === "agent_settled"));
    assert.equal(pi.provider.requests.length, 2);
    assert(JSON.stringify(pi.provider.requests[1].body).includes("done.txt"), "the tool's result is in the resumed request");
    assert.equal(pi.events.slice(mark).filter((e) => e.type === "tool_execution_start").length, 0, "no tool runs again");
    const after = await entries(pi);
    assert.deepEqual(users(after), users(before), "nothing is said to the model");
    assert.equal(after.filter((e) => e.type === "custom_message").length, 0);
  });
});

test("a failed tool batch is not offered: the agent carries on to its next boundary", { timeout: 60000 }, async (t) => {
  let parks = 0;
  const host = await fakeHost(t, { hold: () => ++parks > 1 });
  await withPi(t, { ...options, env: env(host), onRequest: ({ index }) => index === 0
    ? { tool: { name: "read", arguments: { path: "missing.txt" } } } : { outputText: "It isn't there." } }, async (pi) => {
    await heard(host);
    const turn = await pi.prompt("Read missing.txt.");
    assert.equal(turn.requests.length, 2, "the request after the failure went out");
    assert.equal(host.parks().length, 1, "only the prompt's point was offered");
  });
});

test("a host that isn't draining is never asked", { timeout: 60000 }, async (t) => {
  const host = await fakeHost(t, { draining: false });
  await withPi(t, { ...options, env: env(host), onRequest: ({ index }) => index === 0
    ? { tool: { name: "write", arguments: { path: "a.txt", content: "a" } } } : { outputText: "Done." } }, async (pi) => {
    const turn = await pi.prompt("Write a.txt.");
    assert.equal(turn.requests.length, 2);
    assert.equal(host.parks().length, 0);
  });
});

test("Stop releases a parked agent", { timeout: 60000 }, async (t) => {
  const host = await fakeHost(t);
  await withPi(t, { ...options, env: env(host), onRequest: () => ({ outputText: "never" }) }, async (pi) => {
    await heard(host);
    const mark = pi.events.length;
    await pi.request({ type: "prompt", message: "Start." });
    await until("the agent to park", () => host.parks().length === 1);
    await pi.request({ type: "abort" });
    await until("the run to settle", () => pi.events.slice(mark).some((e) => e.type === "agent_settled"));
    assert.equal(pi.provider.requests.length, 0);
  });
});

test("a hook's own row after a clean batch leaves it a boundary to hold at; another extension's message does not", async () => {
  const pkg = process.env.PI_PACKAGE_DIR;
  const { createRequire } = await import("node:module");
  const { createJiti } = createRequire(path.join(pkg, "package.json"))("jiti");
  const jiti = createJiti(import.meta.url, { alias: { "@earendil-works/pi-coding-agent": path.join(pkg, "dist/index.js") } });
  const { resumableAfterRestart } = await jiti.import(status);
  const message = (m) => ({ type: "message", message: m });
  const batch = [
    message({ role: "user", content: "go" }),
    message({ role: "assistant", stopReason: "toolUse", content: [{ type: "toolCall", id: "c1", name: "bash" }] }),
    message({ role: "toolResult", toolCallId: "c1", toolName: "bash", isError: false }),
  ];
  assert.equal(resumableAfterRestart(batch), true);
  assert.equal(resumableAfterRestart([...batch, { type: "custom_message", customType: "shepherd.hook", content: "Hook ran" }]), true);
  assert.equal(resumableAfterRestart([...batch, { type: "custom_message", customType: "other", content: "x" }]), false);
});
