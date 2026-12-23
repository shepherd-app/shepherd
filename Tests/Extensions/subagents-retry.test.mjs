import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import install from "../../Extensions/shepherd-subagents.ts";

function fixture(t) {
  t.mock.timers.enable({ apis: ["setTimeout", "setInterval"] });
  const events = new EventEmitter(), pi = Object.assign(new EventEmitter(), { events });
  const sockets = [], writes = [], flags = [];
  const saved = process.env;
  process.env = { ...saved, SHEPHERD_AGENT_ID: "fixture", SHEPHERD_SOCKET: "fake" };
  delete process.env.SHEPHERD_CHILD;
  t.after(() => { process.env = saved; });
  install(pi, undefined, (_path, connected) => {
    const socket = Object.assign(new EventEmitter(), {
      connected, setTimeout() {}, unref() {},
      end(line) { const sent = JSON.parse(line); writes.push(sent.children); flags.push(sent.resultPending === true); this.writableFinished = true; },
      close() { this.emit("close", false); },
      fail() { this.emit("error", new Error("offline")); this.emit("close", true); },
    });
    sockets.push(socket);
    return socket;
  });
  pi.emit("session_start", {}, { sessionManager: { getSessionId: () => "parent" } });
  return { pi, sockets, writes, flags, emit: (children, noticePending) => {
    events.emit("shepherd:children:v1", { owner: "parent", children, noticePending });
    t.mock.timers.tick(400);
  } };
}
const terminal = [{ runID: "one", state: "complete", sessionFile: "transcript" }];

test("terminal snapshot retries a failed socket and then stays quiet", (t) => {
  const { emit, sockets, writes } = fixture(t);
  emit(terminal);
  sockets[0].fail();
  assert.equal(sockets.length, 1);
  t.mock.timers.tick(5000);
  sockets[1].connected(); sockets[1].close();
  t.mock.timers.tick(60000);
  assert.equal(sockets.length, 2);
  assert.deepEqual(writes, [terminal]);
});

test("newer snapshots supersede failed ones and shutdown cancels retries", (t) => {
  const { emit, pi, sockets, writes } = fixture(t);
  emit(terminal); emit([]);
  sockets[0].fail();
  sockets[1].connected(); sockets[1].fail();
  pi.emit("session_shutdown");
  sockets[2].connected(); sockets[2].close();
  t.mock.timers.tick(60000);
  assert.equal(sockets.length, 3);
  assert.deepEqual(writes, [[], []]);
});

test("a result the parent hasn't taken is said, and taking it is published on its own", (t) => {
  const { emit, sockets, flags } = fixture(t);
  emit(terminal, true);
  sockets[0].connected(); sockets[0].close();
  emit(terminal, false);
  sockets[1].connected(); sockets[1].close();
  assert.deepEqual(flags, [true, false]);
});
