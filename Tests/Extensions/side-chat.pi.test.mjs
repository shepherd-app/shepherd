// A side chat (`/btw`) launches with the flags Shepherd gives it (`PiLaunch.agent(readOnly:)`): real pi with shepherd-status, against
// a loopback fake provider. It may read and search, and nothing else, even with codemode on, which shepherd-status turns on.
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as path from "node:path";
import { fileURLToPath } from "node:url";
import { withPi, script } from "./fixtures/pi-rpc-harness.mjs";

const status = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../Extensions/shepherd-status.ts");
const tools = ["read", "grep", "find", "ls"];
const sideChat = {
  args: ["--tools", tools.join(","), "--no-mcp", "-e", status],
  env: { SHEPHERD_AGENT_ID: "side-chat-test", SHEPHERD_SOCKET: "/tmp/shepherd-side-chat-test-missing.sock" },
  // Codemode on, which shepherd-status turns on for every other thread: a script could call any tool.
  settings: { extensions: ["-builtin:mcp", "-builtin:tool-search", "-builtin:codemode"], codemode: { enabled: true } },
};

test("a side chat is offered only the read-only tools and is refused any other", async (t) => {
  await withPi(t, {
    ...sideChat,
    project: (_dir, work) => fs.writeFileSync(path.join(work, "notes.md"), "retry with backoff\n"),
    onRequest: script([
      { tool: { name: "read", arguments: { path: "notes.md" } } },
      { tool: { name: "bash", arguments: { command: "touch written-by-side-chat" } } },
      { tool: { name: "codemode", arguments: { code: "return 1" } } },
    ]),
  }, async (pi) => {
    const turn = await pi.prompt("why retry there?");
    assert.deepEqual([...turn.requests[0].tools].sort(), [...tools].sort(), "the model is offered only the read-only tools");
    const ends = pi.toolEvents(turn.events).filter((e) => e.type === "tool_execution_end");
    assert.equal(ends.find((e) => e.toolName === "read")?.isError, false, JSON.stringify(ends));
    for (const name of ["bash", "codemode"]) {
      const end = ends.find((e) => e.toolName === name);
      assert.equal(end?.isError, true, `${name}: ${JSON.stringify(end)}`);
    }
    assert.ok(!fs.existsSync(path.join(pi.work, "written-by-side-chat")), "nothing ran");
  });
});
