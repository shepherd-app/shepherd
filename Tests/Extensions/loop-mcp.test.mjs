// The custom-engine Goal loop bridge (Extensions/shepherd-loop-mcp.mjs): pi's own MCP runtime with the home's
// mcp.json and a space's .shepherd/mcp.json, against stand-in servers on stdio and loopback HTTP that are like no
// service in particular. It answers the tool's result as one JSON line, or a code and a message a person can act on.
// Run: PI_PACKAGE_DIR=/path/to/pi-coding-agent node --test Tests/Extensions/loop-mcp.test.mjs
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { spawn } from "node:child_process";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const pkg = process.env.PI_PACKAGE_DIR ?? path.join(root, ".build/pi-engine/Resources/pi-engine");
const bridge = path.join(root, "Extensions/shepherd-loop-mcp.mjs");
const messagesServer = path.join(root, "Tests/Extensions/fixtures/loop-messages-mcp.mjs");
const trackerServer = path.join(root, "Tests/Extensions/fixtures/loop-tracker-mcp.mjs");

function scratch(t, name) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), `shepherd-${name}-`));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

async function tracker(t, issues) {
  const dir = scratch(t, "tracker");
  const file = path.join(dir, "issues.json");
  fs.writeFileSync(file, JSON.stringify({ issues, comments: [] }));
  const proc = spawn(process.execPath, [trackerServer], { env: { ...process.env, LOOP_ISSUES_FILE: file }, stdio: ["pipe", "pipe", "inherit"] });
  t.after(() => proc.stdin.end());
  const { url } = JSON.parse(await new Promise((resolve) => createInterface({ input: proc.stdout }).once("line", resolve)));
  return { url, file };
}

/** One call through the bridge, as the host makes it. */
async function call(home, request, env = {}) {
  const proc = spawn(process.execPath, [bridge, pkg, home], {
    env: { ...process.env, PI_CODING_AGENT_DIR: home, PI_OFFLINE: "1", ...env }, stdio: ["pipe", "pipe", "inherit"], cwd: home,
  });
  const exited = new Promise((resolve, reject) => proc.once("exit", resolve).once("error", reject));
  proc.stdin.end(JSON.stringify(request));
  let out = "";
  for await (const chunk of proc.stdout) out += chunk;
  assert.equal(await exited, 0);
  const lines = out.trim().split("\n");
  assert.equal(lines.length, 1, `one line: ${out}`);
  return JSON.parse(lines[0]);
}

test("a chat-like server on stdio: a read-only search and a reply, through the home's mcp.json", { timeout: 60000 }, async (t) => {
  const home = scratch(t, "loop-mcp-home");
  const messages = path.join(home, "messages.json");
  fs.writeFileSync(messages, JSON.stringify({ messages: [
    { ts: "1001.1", at: "2026-12-07T10:00:00Z", user: "ana", text: "Checkout crashes on Safari when the cart is empty" },
    { ts: "1002.1", at: "2026-12-07T08:00:00Z", user: "ben", text: "lunch?" },
  ], replies: [] }));
  fs.writeFileSync(path.join(home, "mcp.json"), JSON.stringify({ mcpServers: {
    "team-chat": { command: process.execPath, args: [messagesServer], env: { LOOP_MESSAGES_FILE: messages } },
  } }));
  const found = await call(home, { server: "team_chat", tool: "search_messages", arguments: { since: "2026-12-07T09:00:00Z" }, cwd: home });
  assert.equal(found.ok, true, JSON.stringify(found));
  assert.deepEqual(JSON.parse(found.result.content[0].text).messages.map((m) => m.ts), ["1001.1"], "pi treats - and _ in a name alike");
  const posted = await call(home, { server: "team-chat", tool: "post_reply", arguments: { thread: "1001.1", text: "Fixed in #42" }, cwd: home });
  assert.equal(posted.ok, true);
  assert.deepEqual(JSON.parse(fs.readFileSync(messages, "utf8")).replies, [{ thread: "1001.1", text: "Fixed in #42" }]);
});

test("an issue-tracker-like server over HTTP, named in a space's .shepherd/mcp.json", { timeout: 60000 }, async (t) => {
  const home = scratch(t, "loop-mcp-home");
  const space = scratch(t, "loop-mcp-space");
  const { url } = await tracker(t, [
    { key: "ACME-1", title: "Login loops", state: "open", updated: "2026-12-07T10:00:00Z" },
    { key: "ACME-2", title: "Typo", state: "closed", updated: "2026-12-06T10:00:00Z" },
    { key: "ACME-3", title: "Slow search", state: "open", updated: "2026-12-07T11:00:00Z" },
  ]);
  // Standalone Pi's project config must never become a source for an unattended loop.
  fs.mkdirSync(path.join(space, ".pi"));
  fs.writeFileSync(path.join(space, ".pi/mcp.json"), JSON.stringify({ mcpServers: { standalone: { url } } }));
  const excluded = await call(home, { server: "standalone", tool: "count_issues", arguments: {}, cwd: space, space });
  assert.equal(excluded.code, "not_configured");
  fs.mkdirSync(path.join(space, ".shepherd"));
  fs.writeFileSync(path.join(space, ".shepherd/mcp.json"), JSON.stringify({ mcpServers: { tracker: { url } } }));
  const count = await call(home, { server: "tracker", tool: "count_issues", arguments: { state: "open" }, cwd: space, space });
  assert.equal(count.ok, true, JSON.stringify(count));
  assert.equal(count.result.content[0].text, "There are 2 open issues.");
  const list = await call(home, { server: "tracker", tool: "list_issues", arguments: { state: "open" }, cwd: space, space });
  assert.deepEqual(list.result.structuredContent.data.issues.map((i) => i.key), ["ACME-1", "ACME-3"]);
  // Another folder doesn't have the space's server.
  const elsewhere = await call(home, { server: "tracker", tool: "count_issues", arguments: {}, cwd: home });
  assert.equal(elsewhere.code, "not_configured");
});

test("a server that isn't set up, one switched off, and a tool that fails say so", { timeout: 60000 }, async (t) => {
  const home = scratch(t, "loop-mcp-home");
  const messages = path.join(home, "messages.json");
  fs.writeFileSync(messages, JSON.stringify({ messages: [], replies: [] }));
  fs.writeFileSync(path.join(home, "mcp.json"), JSON.stringify({ mcpServers: {
    chat: { command: process.execPath, args: [messagesServer], env: { LOOP_MESSAGES_FILE: messages } },
    off: { command: process.execPath, args: [messagesServer], enabled: false },
  } }));
  const missing = await call(home, { server: "pager", tool: "list", arguments: {}, cwd: home });
  assert.equal(missing.ok, false);
  assert.equal(missing.code, "not_configured");
  assert.match(missing.message, /No MCP server named pager/);
  assert.equal((await call(home, { server: "off", tool: "search_messages", arguments: {}, cwd: home })).code, "disabled");
  const unknown = await call(home, { server: "chat", tool: "no_such_tool", arguments: {}, cwd: home });
  assert.equal(unknown.ok, true, "a tool's own error is its result, which the host reads as a failure");
  assert.equal(unknown.result.isError, true);
});
