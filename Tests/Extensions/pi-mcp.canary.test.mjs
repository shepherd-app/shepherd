// Shepherd's production adapter with the pinned Pi SDK: the `pi mcp` commands and OAuth against a
// local authorization server, what /mcp and a changed mcp.json do in a running session, codemode's nested call events, and a
// server an extension registers. Shepherd's own MCP rules (exposure, ${VAR}, keychain references) are in pi-mcp.pi.test.mjs.
// A pin canary: run when scripts/pi-engine-pin.json or Extensions/shepherd-pi/ change (scripts/node_tests.py canary).
// Run: PI_PACKAGE_DIR=/path/to/pi-coding-agent node --test Tests/Extensions/pi-mcp.canary.test.mjs
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { fileURLToPath } from "node:url";
import { spawn } from "node:child_process";
import { withPi, runPiCli, fakeBrowserBin, script, sleep, until } from "./fixtures/pi-rpc-harness.mjs";
import { startFakeMcpHttp } from "./fixtures/fake-mcp-http.mjs";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const stdio = path.join(root, "Tests/Extensions/fixtures/fake-mcp-stdio.mjs");
const oauthServer = path.join(root, "Tests/Extensions/fixtures/fake-mcp-oauth.py");

// What Shepherd's home carries (PiHome.disabledBuiltIns), and the explicit flags an agent's launch adds.
const OFF = ["-builtin:mcp", "-builtin:codemode", "-builtin:tool-search"];
const AGENT_FLAGS = ["-e", "builtin:mcp", "-e", "builtin:tool-search"];
const BASE_TOOLS = ["read", "bash", "edit", "write"];
const mcpTools = (names) => names.filter((name) => name.startsWith("mcp__"));
const server = (env = {}, extra = {}) => ({ command: process.execPath, args: [stdio], env, ...extra });
const mcpFile = (servers) => () => ({ "mcp.json": { mcpServers: servers } });
const tool = (name, args = {}) => ({ tool: { name, arguments: args } });
const total = (sent) => sent.toolsJSON.length + sent.system.length;
const notices = (pi, from = 0) => pi.events.slice(from).filter((e) => e.type === "extension_ui_request" && e.method === "notify").map((e) => e.message);

/** pi connects servers in the background after it starts; a first request waits only for `direct` ones. */
async function connected(pi, name) {
  await until(`${name} to connect`, async () => {
    const mark = pi.events.length;
    await pi.request({ type: "prompt", message: "/mcp" });
    await sleep(50);
    return notices(pi, mark).some((text) => new RegExp(`^${name}: connected`, "m").test(text));
  });
}

test("a changed global mcp.json reaches a running pi's next request; /mcp reports this session's servers; /reload is not handled over RPC", { timeout: 120000 }, async (t) => {
  await withPi(t, { settings: { extensions: OFF }, args: AGENT_FLAGS, files: mcpFile({ first: server({}, { exposure: "direct" }) }) }, async (pi) => {
    await connected(pi, "first");
    const names = async () => mcpTools((await pi.promptSent("tools?")).tools).filter((n) => n.endsWith("__echo"));
    assert.deepEqual(await names(), ["mcp__first__echo"]);
    fs.writeFileSync(path.join(pi.home, "mcp.json"), JSON.stringify({ mcpServers: { first: server({}, { exposure: "direct" }), second: server({}, { exposure: "direct" }) } }));
    await connected(pi, "second");
    assert.deepEqual(await names(), ["mcp__first__echo", "mcp__second__echo"], "the new server is declared without a restart");
    const mark = pi.events.length;
    const status = await pi.request({ type: "prompt", message: "/mcp" });
    assert.equal(status.data.disposition, "handled");
    await sleep(100);
    assert.match(notices(pi, mark).join("\n"), /^first: connected, 6 tools \(direct\)$/m);
    assert.match(notices(pi, mark).join("\n"), /^second: connected, 6 tools \(direct\)$/m);
    const reload = await pi.request({ type: "prompt", message: "/reload" });
    assert.equal(reload.data.disposition, "started", "a prompt for the model, not a reload");
  });
});

test("pi mcp list --json reports each server's state, tools and error without a session", { timeout: 120000 }, async (t) => {
  const http = await startFakeMcpHttp();
  t.after(() => http.stop());
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "pi-mcp-cli-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const home = path.join(dir, "home");
  fs.mkdirSync(home);
  fs.writeFileSync(path.join(home, "mcp.json"), JSON.stringify({ mcpServers: {
    local: server({}, { exposure: "deferred" }), web: { url: http.url, exposure: "direct" },
    broken: { command: "/nonexistent/binary", exposure: "deferred" }, off: server({}, { enabled: false, exposure: "deferred" }),
    sse: { url: "http://127.0.0.1:1/sse", type: "sse" },
  } }));
  const run = await runPiCli(home, ["mcp", "list", "--json"]);
  assert.equal(run.status, 1, "something is not connected");
  const report = JSON.parse(run.stdout);
  const by = Object.fromEntries(report.servers.map((s) => [s.name, s]));
  assert.equal(by.local.state, "connected");
  assert.deepEqual(by.local.tools.slice(0, 2), ["echo", "add"], "names only");
  assert.equal(by.local.exposure, "deferred");
  assert.equal(by.web.state, "connected");
  assert.equal(by.web.transport, http.url);
  assert.equal(by.broken.state, "failed");
  assert.match(by.broken.error, /ENOENT/);
  assert.equal(by.off.state, "disabled");
  assert.equal(by.off.enabled, false);
  assert.ok(!by.sse, "an SSE server is not run");
  assert.match(report.errors.join("\n"), /server "sse": legacy SSE transport is not supported/);
  const first = await runPiCli(home, ["-e", path.join(dir, "x.ts"), "mcp", "list", "--json"]);
  assert.notEqual(first.status, 0, "mcp is a subcommand only as pi's first argument");
});

test("pi mcp login signs in to an OAuth server with no terminal, and logout takes it back", { timeout: 120000 }, async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "pi-mcp-oauth-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const auth = spawn("python3", [oauthServer], { stdio: ["pipe", "pipe", "inherit"] });
  t.after(() => auth.stdin.end());
  const port = await new Promise((resolve) => auth.stdout.once("data", (d) => resolve(String(d).trim())));
  const home = path.join(dir, "home");
  fs.mkdirSync(home);
  fs.writeFileSync(path.join(home, "mcp.json"), JSON.stringify({ mcpServers: { acme: { url: `http://127.0.0.1:${port}/mcp`, exposure: "deferred", oauth: { clientName: "Shepherd" } } } }));
  const env = { PATH: `${fakeBrowserBin(dir)}:${process.env.PATH}` };
  const state = async () => JSON.parse((await runPiCli(home, ["mcp", "list", "--json"], { env })).stdout).servers[0];
  assert.equal((await state()).state, "needs-auth");
  const login = await runPiCli(home, ["mcp", "login", "acme", "--timeout", "30"], { env });
  assert.equal(login.status, 0, login.stderr);
  const url = login.stdout.match(/^Sign in to MCP server "acme" in your browser:\n(http\S+)$/m)?.[1];
  assert.ok(url, `the URL is on stdout: ${login.stdout}`);
  assert.match(fs.readFileSync(path.join(dir, "opened.txt"), "utf8"), /\/auth\/authorize\?/, "pi opened the page itself");
  assert.equal(fs.statSync(path.join(home, "mcp-auth.json")).mode & 0o777, 0o600);
  const registered = await (await fetch(`http://127.0.0.1:${port}/log`)).json();
  assert.match(registered.find((r) => r.path === "/auth/register").body, /"client_name":"Shepherd"/, "oauth.clientName is what the server sees");
  assert.equal((await state()).state, "connected");
  assert.deepEqual((await state()).tools, ["list_issues", "create_issue"]);
  assert.equal((await runPiCli(home, ["mcp", "logout", "acme"], { env })).status, 0);
  assert.equal((await state()).state, "needs-auth");
  assert.deepEqual(Object.keys(JSON.parse(fs.readFileSync(path.join(home, "mcp-auth.json"), "utf8"))), [], "its credentials are deleted");
});

test("codemode's nested calls arrive as tool_execution events with a parentToolCallId, when codemode is switched on", { timeout: 120000 }, async (t) => {
  await withPi(t, {
    settings: { extensions: ["+builtin:mcp", "+builtin:tool-search", "+builtin:codemode"] },
    files: mcpFile({ fake: server({}) }),
    onRequest: script([tool("codemode", { code: "const a = await tools.mcp__fake__echo({text: 'one'}); const b = await tools.mcp__fake__add({a: 1, b: 2}); return JSON.stringify([a, b]);" })]),
  }, async (pi) => {
    await connected(pi, "fake");
    const turn = await pi.prompt("codemode");
    const events = pi.toolEvents(turn.events).filter((e) => e.type !== "tool_execution_update");
    const nested = events.filter((e) => e.parentToolCallId);
    assert.deepEqual(nested.map((e) => [e.type, e.toolCallId, e.parentToolCallId, e.toolName]), [
      ["tool_execution_start", "call_1/1", "call_1", "mcp__fake__echo"], ["tool_execution_end", "call_1/1", "call_1", "mcp__fake__echo"],
      ["tool_execution_start", "call_1/2", "call_1", "mcp__fake__add"], ["tool_execution_end", "call_1/2", "call_1", "mcp__fake__add"],
    ]);
    const parent = events.filter((e) => !e.parentToolCallId);
    assert.deepEqual(parent.map((e) => [e.type, e.toolCallId, e.toolName]), [["tool_execution_start", "call_1", "codemode"], ["tool_execution_end", "call_1", "codemode"]]);
  });
});

test("resource-only servers list, page and read through the production MCP adapter", { timeout: 120000 }, async t => {
  const code = `
    require('node:readline').createInterface({ input: process.stdin }).on('line', line => {
      const { id, method, params } = JSON.parse(line);
      if (id == null) return;
      const result = {
        initialize: { protocolVersion: params.protocolVersion, capabilities: { resources: {} } },
        'resources/list': params.cursor === 'next' ? { resources: [{ uri: 'doc://second' }] }
          : { resources: [{ uri: 'doc://first', icons: [{}] }, { uri: 'ui://filtered' }], nextCursor: 'next' },
        'resources/templates/list': { resourceTemplates: [{ uriTemplate: 'doc://{key}' }] },
        'resources/read': { contents: [{ uri: params.uri, text: 'resource body' }] },
      }[method];
      process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id, result }) + '\\n');
    });`;
  await withPi(t, {
    settings: { extensions: OFF }, args: AGENT_FLAGS,
    files: mcpFile({ docs: { command: process.execPath, args: ['-e', code], exposure: 'direct' } }),
    onRequest: script([tool('list_mcp_resources', {}), tool('list_mcp_resource_templates', { server: 'docs' }),
      tool('read_mcp_resource', { server: 'docs', uri: 'doc://first' })]),
  }, async pi => {
    const turn = await pi.prompt('resources');
    const ends = pi.toolEvents(turn.events).filter(event => event.type === 'tool_execution_end');
    assert.deepEqual(ends.map(event => event.isError), [false, false, false], JSON.stringify(ends));
    assert.deepEqual(ends[0].result.structuredContent.resources, [{ server: 'docs', uri: 'doc://first' }, { server: 'docs', uri: 'doc://second' }]);
    assert.deepEqual(ends[1].result.structuredContent.resourceTemplates, [{ server: 'docs', uriTemplate: 'doc://{key}' }]);
    assert.equal(ends[2].result.content[0].text, 'resource body');
    assert.equal(ends[2].result.structuredContent.uri, 'doc://first');
  });
});

test("a live stdio session registers new tools after list_changed without reconnecting", { timeout: 120000 }, async (t) => {
  await withPi(t, {
    settings: { extensions: OFF }, args: AGENT_FLAGS,
    files: dir => ({ "mcp.json": { mcpServers: { live: server({ FAKE_MCP_LOG: path.join(dir, 'live.log') }, { exposure: 'direct' }) } } }),
    onRequest: script([tool('mcp__live__grow')]),
  }, async pi => {
    const first = await pi.prompt('grow');
    assert.ok(!first.requests[0].tools.includes('mcp__live__grown'));
    assert.equal(pi.toolEvents(first.events).find(event => event.type === 'tool_execution_end').isError, false);
    const mark = pi.events.length;
    await until('live catalog refresh', async () => {
      await pi.request({ type: 'prompt', message: '/mcp' });
      return notices(pi, mark).some(text => /^live: connected, 7 tools/m.test(text));
    });
    assert.ok((await pi.promptSent('tools?')).tools.includes('mcp__live__grown'));
    const messages = fs.readFileSync(path.join(pi.dir, 'live.log'), 'utf8').trim().split('\n').map(line => JSON.parse(line));
    assert.equal(messages.filter(message => message.method === 'initialize').length, 1);
  });
});

test("an extension can register a server for the session, and the file's server of the same name wins", { timeout: 120000 }, async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "pi-mcp-reg-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const extension = path.join(dir, "register.ts");
  fs.writeFileSync(extension, `export default function (pi) {
    pi.registerMcpServer("registered", { command: ${JSON.stringify(process.execPath)}, args: [${JSON.stringify(stdio)}], exposure: "direct" });
    pi.registerMcpServer("shared", { command: "/nonexistent/binary", exposure: "direct" });
  }`);
  await withPi(t, {
    settings: { extensions: OFF }, args: [...AGENT_FLAGS, "-e", extension],
    files: mcpFile({ shared: server({}, { exposure: "direct" }) }),
    onRequest: script([tool("mcp__registered__echo", { text: "x" }), tool("mcp__shared__echo", { text: "y" })]),
  }, async (pi) => {
    const turn = await pi.prompt("both");
    const texts = pi.toolEvents(turn.events).filter((e) => e.type === "tool_execution_end").map((e) => e.result.content[0].text);
    assert.deepEqual(texts, ["echo: x", "echo: y"]);
  });
});
