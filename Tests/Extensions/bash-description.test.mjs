// The bash tool's optional `description` (ActivityHeadlines): what the agent says a command does, which the thread's
// activity line shows instead of "Ran a command". Shepherd's extension only extends the built-in tool's schema; execution
// is pi's own. Run: PI_PACKAGE_DIR=/path/to/pi/package node --test Tests/Extensions/bash-description.test.mjs
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as path from "node:path";
import { describedBash, DESCRIBE } from "../../Extensions/shepherd-bash.mjs";
import { withPi, script } from "./fixtures/pi-rpc-harness.mjs";
import { root } from "./context-harness.mjs";

const children = path.join(root, "Extensions/shepherd-children.ts");
const bashTool = (turn) => turn.requests[0].body.tools.map((tool) => tool.function ?? tool).find((tool) => tool.name === "bash");

test("describedBash adds an optional description and drops it before the tool runs", async () => {
  const seen = [];
  const original = {
    name: "bash", label: "bash", description: "Run a command",
    parameters: { type: "object", properties: { command: { type: "string" }, timeout: { type: "number" } }, required: ["command"] },
    async execute(id, params, ...rest) { seen.push({ id, params, rest }); return { content: [{ type: "text", text: "ok" }] }; },
  };
  const tool = describedBash(original);
  assert.deepEqual(Object.keys(tool.parameters.properties), ["command", "timeout", "description"]);
  assert.deepEqual(tool.parameters.properties.description, { type: "string", description: DESCRIBE });
  assert.deepEqual(tool.parameters.required, ["command"], "the description stays optional");
  assert.equal(original.parameters.properties.description, undefined, "the built-in's own schema is not edited");

  const signal = new AbortController().signal;
  const result = await tool.execute("call-1", { command: "ls", timeout: 5, description: "Listing the folder" }, signal, "update", "ctx");
  assert.deepEqual(result, { content: [{ type: "text", text: "ok" }] });
  assert.deepEqual(seen, [{ id: "call-1", params: { command: "ls", timeout: 5 }, rest: [signal, "update", "ctx"] }]);
  await tool.execute("call-2", { command: "pwd" });
  assert.deepEqual(seen[1].params, { command: "pwd" });
});

test("describedBash never throws into pi: a tool it does not understand comes back as it was", () => {
  for (const odd of [undefined, null, {}, { name: "bash" }, { name: "bash", parameters: {}, execute() {} },
    { name: "bash", parameters: { properties: { description: { type: "string" } } }, execute() {} }]) {
    assert.equal(describedBash(odd), odd);
  }
  const frozen = Object.freeze({ name: "bash", parameters: Object.freeze({ properties: Object.freeze({ command: {} }) }), execute() {} });
  assert.doesNotThrow(() => describedBash(frozen));
});

test("a helper's bash declares the description, and a call that carries it runs as before", { timeout: 120000 }, async (t) => {
  const call = { tool: { name: "bash", arguments: { command: "echo headline-check", description: "Checking the headline" } } };
  await withPi(t, { args: ["-e", children], env: { SHEPHERD_CHILD: "1" }, onRequest: script([call]) }, async (pi) => {
    const turn = await pi.prompt();
    const declared = bashTool(turn);
    assert.ok(declared, "bash is declared");
    const parameters = declared.parameters ?? declared.input_schema;
    assert.equal(parameters.properties.description?.type, "string");
    assert.ok(!parameters.required.includes("description"), "optional");
    assert.ok(parameters.properties.command, "the built-in's own parameters stay");
    const end = turn.events.find((e) => e.type === "tool_execution_end" && e.toolName === "bash");
    assert.equal(end?.isError, false, JSON.stringify(end?.result));
    assert.match(JSON.stringify(end.result.content), /headline-check/);
    const start = turn.events.find((e) => e.type === "tool_execution_start" && e.toolName === "bash");
    assert.equal(start.args.description, "Checking the headline", "the call keeps what the agent said, which the thread reads");
  });
});

test("an agent's bash declares it too, and a call that carries it runs as before", { timeout: 120000 }, async (t) => {
  const call = { tool: { name: "bash", arguments: { command: "echo headline-check", description: "Checking the headline" } } };
  const env = { SHEPHERD_AGENT_ID: "describe-test", SHEPHERD_SOCKET: "/tmp/shepherd-describe-test-missing.sock", SHEPHERD_EXT_CHILDREN: children };
  await withPi(t, { args: ["-e", children], env, onRequest: script([call]) }, async (pi) => {
    const turn = await pi.prompt();
    const parameters = bashTool(turn)?.parameters;
    assert.equal(parameters?.properties.description?.type, "string");
    assert.ok(!parameters.required.includes("description"), "optional");
    const end = turn.events.find((e) => e.type === "tool_execution_end" && e.toolName === "bash");
    assert.equal(end?.isError, false, JSON.stringify(end?.result));
    assert.match(JSON.stringify(end.result.content), /headline-check/);
  });
});

test("without Shepherd's environment the extension leaves bash as pi's own", { timeout: 120000 }, async (t) => {
  await withPi(t, { args: ["-e", children], onRequest: script([]) }, async (pi) => {
    const declared = bashTool(await pi.prompt());
    const parameters = declared?.parameters ?? declared?.input_schema;
    assert.ok(parameters.properties.command);
    assert.equal(parameters.properties.description, undefined);
  });
});
