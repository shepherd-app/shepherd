// A credential saved for an MCP server is never sent over plain http (Shepherd's engine patch to pi-mcp's
// Streamable HTTP transport). Sign-in already refuses plain http (mcp-insecure-sign-in.test.mjs), but a token
// saved before that, or a pi provider's token, would still go out with every request, and so would a credential header
// written into `mcp.json` (Authorization, an API key, a cookie). Stand-in servers are
// answered by a fake `fetch`, so any host name works and every request is recorded. Loopback stays allowed.
// Run: PI_PACKAGE_DIR=/path/to/pi-coding-agent node --test Tests/Extensions/mcp-insecure-credentials.test.mjs
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const pkg = process.env.PI_PACKAGE_DIR ?? path.join(root, ".build/pi-engine/Resources/pi-engine");
const mcp = path.join(pkg, "dist/extensions/mcp");
const { runMcpCommand } = await import(pathToFileURL(path.join(mcp, "cli.js")).href);
const { McpServerConnection, McpOAuthCredentialStore, createDefaultTransport } = await import(pathToFileURL(path.join(mcp, "runtime.js")).href);
const realFetch = globalThis.fetch;

/** An agent directory whose `mcp.json` names `acme` at `url`, with a saved OAuth token for it when `token` is set. */
function home(t, url, token) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "shepherd-mcp-insecure-token-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  process.env.PI_CODING_AGENT_DIR = dir;
  fs.writeFileSync(path.join(dir, "mcp.json"), JSON.stringify({ mcpServers: { acme: { url } } }));
  if (token) {
    fs.writeFileSync(path.join(dir, "mcp-auth.json"), JSON.stringify({
      [`mcp__acme|${new URL(url)}`]: { tokens: { access_token: token, token_type: "Bearer" } },
    }));
  }
  return dir;
}

/** A Streamable HTTP MCP server with one tool, `echo`, that needs no sign-in. Returns the requests it saw. */
function serve(t) {
  const requests = [];
  globalThis.fetch = async (input, init = {}) => {
    const request = new Request(input, init);
    requests.push({ method: request.method, url: request.url, authorization: request.headers.get("authorization"), headers: Object.fromEntries(request.headers) });
    if (request.method !== "POST") return new Response(null, { status: request.method === "GET" ? 405 : 200 });
    const message = await request.json();
    if (message.id === undefined) return new Response(null, { status: 202 });
    const result = {
      initialize: { protocolVersion: message.params?.protocolVersion, capabilities: { tools: {} }, serverInfo: { name: "acme", version: "1" } },
      "tools/list": { tools: [{ name: "echo", inputSchema: { type: "object" } }] },
      "tools/call": { content: [{ type: "text", text: "echoed" }] },
    }[message.method];
    return new Response(JSON.stringify(result ? { jsonrpc: "2.0", id: message.id, result } : { jsonrpc: "2.0", id: message.id, error: { code: -32601, message: "not found" } }),
      { headers: { "content-type": "application/json" } });
  };
  t.after(() => { globalThis.fetch = realFetch; });
  return requests;
}

/** `pi mcp list --json`, what Settings ▸ MCP servers shows each row from. */
async function list(dir) {
  const out = [];
  await runMcpCommand(["list", "--json"], { cwd: dir, agentDir: dir, log: (line) => out.push(line), error: () => {} });
  return JSON.parse(out.join("\n")).servers.find((server) => server.name === "acme");
}

/** Call `echo` the way a thread's tool call does. `auth` is the server's `auth` config, `providerToken` its pi login. */
async function call(t, dir, url, { auth, providerToken, headers } = {}) {
  const connection = new McpServerConnection({
    entry: { name: "acme", config: { url, ...(auth ? { auth } : {}), ...(headers ? { headers } : {}) } },
    cwd: dir, createTransport: createDefaultTransport, credentials: new McpOAuthCredentialStore(),
    providerToken, onTools: () => {},
  });
  t.after(() => connection.close());
  return connection.callTool("echo", {});
}

const refusal = /^mcp\.example\.test uses an insecure http:\/\/ address\. Sign-in needs https:\/\/\. Change the server's address to https:\/\/, or sign out of it\.$/;

test("a token saved for a plain http server is never sent, and the server's row says why", async (t) => {
  const dir = home(t, "http://mcp.example.test/mcp", "saved-before-the-fix");
  const requests = serve(t);
  const server = await list(dir);
  assert.equal(server.state, "failed");
  assert.match(server.error, refusal);
  assert.ok(requests.every((request) => request.authorization === null), JSON.stringify(requests));
});

test("a tool call to a plain http server with a saved token fails with the reason, sending nothing", async (t) => {
  const dir = home(t, "http://mcp.example.test/mcp", "saved-before-the-fix");
  const requests = serve(t);
  await assert.rejects(call(t, dir, "http://mcp.example.test/mcp"), (error) => {
    assert.match(error.message, /^MCP server "acme" failed to connect: mcp\.example\.test uses an insecure http:\/\/ address\./);
    return true;
  });
  assert.deepEqual(requests, []);
});

test("a pi provider's token is not sent to a plain http server either", async (t) => {
  const dir = home(t, "http://mcp.example.test/mcp");
  const requests = serve(t);
  await assert.rejects(call(t, dir, "http://mcp.example.test/mcp", { auth: { provider: "acme-login" }, providerToken: async () => "provider-token" }),
    /mcp\.example\.test uses an insecure http:\/\/ address\./);
  assert.deepEqual(requests, []);
});

test("an https server with a saved token gets it", async (t) => {
  const dir = home(t, "https://mcp.example.test/mcp", "saved-token");
  const requests = serve(t);
  assert.deepEqual(await call(t, dir, "https://mcp.example.test/mcp"), { content: [{ type: "text", text: "echoed" }] });
  assert.ok(requests.length > 0 && requests.every((request) => request.authorization === "Bearer saved-token"), JSON.stringify(requests));
});

for (const url of ["http://localhost:8123/mcp", "http://127.8.9.10:8123/mcp", "http://[::1]:8123/mcp"]) {
  test(`a loopback server over http with a saved token gets it: ${url}`, async (t) => {
    const dir = home(t, url, "saved-token");
    const requests = serve(t);
    assert.deepEqual(await call(t, dir, url), { content: [{ type: "text", text: "echoed" }] });
    assert.ok(requests.length > 0 && requests.every((request) => request.authorization === "Bearer saved-token"), JSON.stringify(requests));
  });
}

test("a plain http server without saved credentials still connects", async (t) => {
  const dir = home(t, "http://mcp.example.test/mcp");
  const requests = serve(t);
  // A server that answers without a sign-in; with no token there is nothing to keep off the wire.
  assert.deepEqual(await call(t, dir, "http://mcp.example.test/mcp"), { content: [{ type: "text", text: "echoed" }] });
  assert.ok(requests.every((request) => request.authorization === null));
});

/** The refusal for a credential header written into `mcp.json`. */
const headerRefusal = (name) => new RegExp(`^MCP server "acme" failed to connect: mcp\\.example\\.test uses an insecure http:\\/\\/ address\\. Sign-in needs https:\\/\\/\\. Change the server's address to https:\\/\\/, or remove its ${name} header\\.$`);

test("an Authorization header written into mcp.json is never sent to a plain http server", async (t) => {
  const dir = home(t, "http://mcp.example.test/mcp");
  const requests = serve(t);
  await assert.rejects(call(t, dir, "http://mcp.example.test/mcp", { headers: { Authorization: "Bearer hand-written" } }), (error) => {
    assert.match(error.message, headerRefusal("Authorization"));
    return true;
  });
  assert.deepEqual(requests, []);
});

for (const name of ["X-API-Key", "Api-Key", "Proxy-Authorization", "Cookie", "x-auth-token", "X-Client-Secret"]) {
  test(`the ${name} header, its value read from the environment, is never sent to a plain http server`, async (t) => {
    process.env.SHEPHERD_TEST_MCP_SECRET = "from-the-environment";
    t.after(() => { delete process.env.SHEPHERD_TEST_MCP_SECRET; });
    const dir = home(t, "http://mcp.example.test/mcp");
    const requests = serve(t);
    await assert.rejects(call(t, dir, "http://mcp.example.test/mcp", { headers: { [name]: "${SHEPHERD_TEST_MCP_SECRET}" } }), (error) => {
      assert.match(error.message, headerRefusal(name));
      return true;
    });
    assert.deepEqual(requests, []);
  });
}

test("a plain http server with an ordinary custom header still connects and gets it", async (t) => {
  const dir = home(t, "http://mcp.example.test/mcp");
  const requests = serve(t);
  assert.deepEqual(await call(t, dir, "http://mcp.example.test/mcp", { headers: { "X-Request-Source": "shepherd" } }), { content: [{ type: "text", text: "echoed" }] });
  assert.ok(requests.length > 0 && requests.every((request) => request.headers["x-request-source"] === "shepherd"), JSON.stringify(requests));
});

const credentialHeaders = { Authorization: "Bearer hand-written", "X-API-Key": "key-123" };
for (const url of ["https://mcp.example.test/mcp", "http://localhost:8123/mcp", "http://127.8.9.10:8123/mcp", "http://[::1]:8123/mcp"]) {
  test(`credential headers go to ${url}`, async (t) => {
    const dir = home(t, url);
    const requests = serve(t);
    assert.deepEqual(await call(t, dir, url, { headers: credentialHeaders }), { content: [{ type: "text", text: "echoed" }] });
    assert.ok(requests.length > 0 && requests.every((request) => request.authorization === "Bearer hand-written" && request.headers["x-api-key"] === "key-123"), JSON.stringify(requests));
  });
}
