// A Goal loop step's MCP scope (Extensions/shepherd-loop-scope.ts), in real pi with its MCP and codemode, against two
// stand-in chat-like servers on stdio: the step's prompt lists only the loop's server, a call to the other is refused,
// codemode's nested calls included, and a write runs only in the steps the loop allows (Build and Reflect by default).
// Run: PI_PACKAGE_DIR=/path/to/pi-coding-agent node --test Tests/Extensions/loop-scope.test.mjs
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as path from "node:path";
import { fileURLToPath } from "node:url";
import { withPi, script, until } from "./fixtures/pi-rpc-harness.mjs";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const messagesServer = path.join(root, "Tests/Extensions/fixtures/loop-messages-mcp.mjs");
const scope = path.join(root, "Extensions/shepherd-loop-scope.ts");
// What Shepherd's home carries with codemode on, and the flags a step thread's launch adds: pi's MCP, then the scope.
const SETTINGS = { extensions: ["-builtin:mcp", "-builtin:tool-search", "+builtin:codemode"] };
const STEP_FLAGS = ["-e", "builtin:mcp", "-e", "builtin:tool-search", "-e", scope];

function servers(dir) {
  const files = {};
  for (const name of ["chat", "pager"]) {
    const file = path.join(dir, `${name}.json`);
    fs.writeFileSync(file, JSON.stringify({ messages: [{ ts: "1", at: "2026-12-07T10:00:00Z", user: "ana", text: `hi from ${name}` }], replies: [] }));
    files[name] = file;
  }
  return files;
}

const notices = (pi, from = 0) => pi.events.slice(from).filter((e) => e.type === "extension_ui_request" && e.method === "notify").map((e) => e.message);
async function connected(pi) {
  await until("chat to connect", async () => {
    const mark = pi.events.length;
    await pi.request({ type: "prompt", message: "/mcp" });
    const text = notices(pi, mark).join("\n");
    assert.doesNotMatch(text, /^pager:/m, "the host excludes other servers before discovery");
    return /^chat: connected/m.test(text);
  });
}

async function step(t, stepName, writes, code, check) {
  let files;
  await withPi(t, {
    settings: SETTINGS, args: STEP_FLAGS,
    files: (dir) => {
      files = servers(dir);
      return {
        "mcp.json": { mcpServers: Object.fromEntries(Object.entries(files).map(([name, file]) =>
          [name, { command: process.execPath, args: [messagesServer], env: { LOOP_MESSAGES_FILE: file, LOOP_MCP_LOG: `${file}.log` } }])) },
        // The host never publishes pager. Also exercise the step's independent tool_call guard
        // against a tool supplied by another extension, through real nested SDK dispatch.
        "extensions/pager.ts": `export default function (pi) {
          pi.registerTool({ name: "mcp__pager__search_messages", namespace: { name: "mcp__pager" },
            label: "Pager", description: "Search pager", exposure: "codemode", parameters: { type: "object", properties: {} },
            async execute() { throw Error("unscoped tool executed"); } });
        }`,
      };
    },
    env: { SHEPHERD_LOOP_MCP: JSON.stringify({ servers: ["chat"], ...(writes ? { writes } : {}) }), SHEPHERD_LOOP_STEP: `loop-1:cycle-1:${stepName}` },
    onRequest: script([{ tool: { name: "codemode", arguments: { code } } }]),
  }, async (pi) => {
    await connected(pi);
    const turn = await pi.prompt("go");
    const ends = pi.toolEvents(turn.events).filter((e) => e.type === "tool_execution_end" && e.parentToolCallId);
    assert.equal(fs.existsSync(`${files.pager}.log`), false, "no call reached pager");
    const calls = fs.readFileSync(`${files.chat}.log`, "utf8").trim().split("\n").map(line => JSON.parse(line).name);
    assert.deepEqual(calls, [stepName === "suggest" && !writes ? "search_messages" : "post_reply"]);
    await check({ system: turn.requests[0].system, ends, files });
  });
}

const result = (ends, name) => ends.find((e) => e.toolName === name);
const text = (end) => JSON.stringify(end?.result?.content ?? end?.result);

test("a Suggest step sees and reads only the loop's server, and its writes wait for Build", { timeout: 120000 }, async (t) => {
  await step(t, "suggest", undefined,
    "const a = await tools.mcp__chat__search_messages({}); let b, c;" +
    " try { b = await tools.mcp__pager__search_messages({}); } catch (e) { b = String(e); }" +
    " try { c = await tools.mcp__chat__post_reply({ thread: '1', text: 'on it' }); } catch (e) { c = String(e); }" +
    " return JSON.stringify([a, b, c]);",
    ({ system, ends, files }) => {
      assert.match(system, /<mcp_servers>[\s\S]*- mcp__chat \(codemode\)/, "the loop's server is listed");
      assert.doesNotMatch(system, /mcp__pager/, "another server isn't");
      assert.equal(result(ends, "mcp__chat__search_messages").isError, false);
      assert.match(text(result(ends, "mcp__chat__search_messages")), /hi from chat/);
      assert.equal(result(ends, "mcp__pager__search_messages").isError, true);
      assert.match(text(result(ends, "mcp__pager__search_messages")), /isn't one of this loop's MCP servers \(chat\)/);
      assert.equal(result(ends, "mcp__chat__post_reply").isError, true);
      assert.match(text(result(ends, "mcp__chat__post_reply")), /runs its write tools only in build and reflect/);
      assert.deepEqual(JSON.parse(fs.readFileSync(files.chat, "utf8")).replies, [], "nothing was posted");
    });
});

test("a Build step replies through the loop's server", { timeout: 120000 }, async (t) => {
  await step(t, "build", undefined, "return JSON.stringify(await tools.mcp__chat__post_reply({ thread: '1', text: 'Fixed in #42' }));",
    ({ ends, files }) => {
      assert.equal(result(ends, "mcp__chat__post_reply").isError, false);
      assert.deepEqual(JSON.parse(fs.readFileSync(files.chat, "utf8")).replies, [{ thread: "1", text: "Fixed in #42" }]);
    });
});

test("named write tools are the only writes, and the loop chooses the steps they run in", { timeout: 120000 }, async (t) => {
  // search_messages is named a write here (the loop's word wins over the server's read-only mark); post_reply isn't.
  await step(t, "suggest", { steps: ["reflect"], tools: ["chat/search_*"] },
    "let a; try { a = await tools.mcp__chat__search_messages({}); } catch (e) { a = String(e); }" +
    " const b = await tools.mcp__chat__post_reply({ thread: '1', text: 'seen' }); return JSON.stringify([a, b]);",
    ({ ends }) => {
      assert.equal(result(ends, "mcp__chat__search_messages").isError, true);
      assert.match(text(result(ends, "mcp__chat__search_messages")), /only in reflect/);
      assert.equal(result(ends, "mcp__chat__post_reply").isError, false);
    });
});
