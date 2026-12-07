// The optional `description` of bash, read, grep, find, ls, edit and write (ActivityHeadlines): what the agent says a call does,
// which the thread's activity line shows instead of "Ran a command". Shepherd's extension only extends the built-in tool's
// schema; execution is pi's own. Run: PI_PACKAGE_DIR=/path/to/pi/package node --test Tests/Extensions/bash-description.pi.test.mjs
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as path from "node:path";
import { described, DESCRIBE, registerDescribed } from "../../Extensions/shepherd-bash.mjs";
import { withPi, script } from "./fixtures/pi-rpc-harness.mjs";
import { root } from "./context-harness.mjs";

const children = path.join(root, "Extensions/shepherd-children.ts");
const declaredTool = (turn, name) => turn.requests[0].body.tools.map((tool) => tool.function ?? tool).find((tool) => tool.name === name);
const bashTool = (turn) => declaredTool(turn, "bash");
// What pi offers by default; grep, find and ls are offered only when its settings or `--tools` say so.
const DESCRIBED = ["bash", "read", "edit", "write"];
const OPTIONAL = ["grep", "find", "ls"];
function assertDescribed(turn, name) {
  const declared = declaredTool(turn, name);
  assert.ok(declared, `${name} is declared`);
  const parameters = declared.parameters ?? declared.input_schema;
  assert.deepEqual(parameters.properties.description, { type: "string", description: DESCRIBE }, `${name} declares the description`);
  assert.ok(!(parameters.required ?? []).includes("description"), `${name}: optional`);
  assert.ok(Object.keys(parameters.properties).length > 1, `${name} keeps its own parameters`);
}

test("described adds an optional description and drops it before the tool runs", async () => {
  const seen = [];
  const original = {
    name: "bash", label: "bash", description: "Run a command",
    parameters: { type: "object", properties: { command: { type: "string" }, timeout: { type: "number" } }, required: ["command"] },
    async execute(id, params, ...rest) { seen.push({ id, params, rest }); return { content: [{ type: "text", text: "ok" }] }; },
  };
  const tool = described(original);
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

test("described never throws into pi: a tool it does not understand comes back as it was", () => {
  for (const odd of [undefined, null, {}, { name: "bash" }, { name: "bash", parameters: {}, execute() {} },
    { name: "bash", parameters: { properties: { description: { type: "string" } } }, execute() {} }]) {
    assert.equal(described(odd), odd);
  }
  const frozen = Object.freeze({ name: "bash", parameters: Object.freeze({ properties: Object.freeze({ command: {} }) }), execute() {} });
  assert.doesNotThrow(() => described(frozen));
});

test("registerDescribed registers every tool with the description and skips what it cannot extend", () => {
  const registered = [];
  const tool = (name) => ({ name, parameters: { properties: { path: { type: "string" } } }, execute() {} });
  registerDescribed({ registerTool(value) { if (value.name === "boom") throw Error("no"); registered.push(value); } },
    [tool("read"), tool("boom"), undefined, tool("ls")]);
  assert.deepEqual(registered.map((value) => value.name), ["read", "ls"]);
  assert.ok(registered.every((value) => value.parameters.properties.description));

});

test("grep, find and ls stay off until pi's settings offer them, and then they carry the description too", { timeout: 120000 }, async (t) => {
  const agent = { SHEPHERD_AGENT_ID: "describe-test", SHEPHERD_SOCKET: "/tmp/shepherd-describe-test-missing.sock", SHEPHERD_EXT_CHILDREN: children };
  for (const env of [{ SHEPHERD_CHILD: "1" }, agent]) {
    await withPi(t, { args: ["-e", children], env, onRequest: script([]) }, async (pi) => {
      const turn = await pi.prompt();
      for (const name of OPTIONAL) assert.equal(declaredTool(turn, name), undefined, `${name} is not declared by default`);
    });
    await withPi(t, { args: ["-e", children, "--tools", "read,grep,find,ls"], env, onRequest: script([]) }, async (pi) => {
      const turn = await pi.prompt();
      for (const name of ["read", ...OPTIONAL]) assertDescribed(turn, name);
    });
  }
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
    for (const name of DESCRIBED) assertDescribed(turn, name);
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
    for (const name of DESCRIBED) assertDescribed(turn, name);
    const end = turn.events.find((e) => e.type === "tool_execution_end" && e.toolName === "bash");
    assert.equal(end?.isError, false, JSON.stringify(end?.result));
    assert.match(JSON.stringify(end.result.content), /headline-check/);
  });
});

test("without Shepherd's environment the extension leaves bash as pi's own", { timeout: 120000 }, async (t) => {
  await withPi(t, { args: ["-e", children], onRequest: script([]) }, async (pi) => {
    const turn = await pi.prompt();
    const declared = bashTool(turn);
    const parameters = declared?.parameters ?? declared?.input_schema;
    assert.ok(parameters.properties.command);
    assert.equal(parameters.properties.description, undefined);
    for (const name of DESCRIBED.slice(1)) assert.equal((declaredTool(turn, name)?.parameters ?? declaredTool(turn, name)?.input_schema).properties.description, undefined, name);
  });
});

test("a read, a grep and an edit that carry a description run as before", { timeout: 120000 }, async (t) => {
  const calls = [
    { tool: { name: "read", arguments: { path: "note.txt", description: "Reading the note" } } },
    { tool: { name: "grep", arguments: { pattern: "alpha", path: ".", description: "Finding the word" } } },
    { tool: { name: "edit", arguments: { path: "note.txt", edits: [{ oldText: "alpha", newText: "beta" }], description: "Renaming alpha" } } },
    { tool: { name: "write", arguments: { path: "made.txt", content: "new", description: "Writing a file" } } },
  ];
  const env = { SHEPHERD_CHILD: "1" };
  await withPi(t, { args: ["-e", children, "--tools", "read,grep,edit,write"], env, project: (dir, work) => fs.writeFileSync(path.join(work, "note.txt"), "alpha\n"), onRequest: script(calls) }, async (pi) => {
    const turn = await pi.prompt();
    for (const name of ["read", "grep", "edit", "write"]) {
      const end = turn.events.find((e) => e.type === "tool_execution_end" && e.toolName === name);
      assert.equal(end?.isError, false, `${name}: ${JSON.stringify(end?.result)}`);
      const start = turn.events.find((e) => e.type === "tool_execution_start" && e.toolName === name);
      assert.ok(start.args.description, `${name} keeps what the agent said, which the thread reads`);
    }
  });
});
