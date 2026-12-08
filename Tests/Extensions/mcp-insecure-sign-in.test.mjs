// MCP sign-in refuses plain http before it sends anything (Shepherd's engine patch to pi-mcp's OAuth flow).
// `pi mcp login` (what Settings ▸ MCP servers ▸ Sign in runs) against stand-in servers answered by a fake
// `fetch`, so any host name works and every request is recorded. Loopback addresses stay allowed over http.
// Run: PI_PACKAGE_DIR=/path/to/pi-coding-agent node --test Tests/Extensions/mcp-insecure-sign-in.test.mjs
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const pkg = process.env.PI_PACKAGE_DIR ?? path.join(root, ".build/pi-engine/Resources/pi-engine");
const { runMcpCommand } = await import(pathToFileURL(path.join(pkg, "dist/extensions/mcp/cli.js")).href);
const realFetch = globalThis.fetch;

/**
 * `pi mcp login acme` for a server at `url` whose authorization server lives at `<origin>/auth`.
 * `metadata` overrides fields of the authorization server's metadata. A page pi opens is declined at once
 * through its loopback callback, so a sign-in that reaches the browser ends without waiting.
 */
async function login(t, url, metadata = {}) {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "shepherd-mcp-insecure-"));
  t.after(() => fs.rmSync(home, { recursive: true, force: true }));
  process.env.PI_CODING_AGENT_DIR = home;
  fs.writeFileSync(path.join(home, "mcp.json"), JSON.stringify({ mcpServers: { acme: { url } } }));
  const server = new URL(url);
  const auth = `${server.origin}/auth`;
  const requests = [];
  globalThis.fetch = async (input, init = {}) => {
    const request = new Request(input, init);
    const target = new URL(request.url);
    requests.push({ method: request.method, url: target.href, authorization: request.headers.get("authorization") });
    const json = (status, body, headers = {}) => new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json", ...headers } });
    if (target.pathname === server.pathname && request.method === "POST") {
      return json(401, { error: "unauthorized" }, { "www-authenticate": `Bearer resource_metadata="${server.origin}/.well-known/oauth-protected-resource${server.pathname}"` });
    }
    if (target.pathname.startsWith("/.well-known/oauth-protected-resource")) {
      return json(200, { resource: server.href, authorization_servers: [auth] });
    }
    if (target.pathname.startsWith("/.well-known/oauth-authorization-server") || target.pathname.startsWith("/.well-known/openid-configuration")) {
      return json(200, {
        issuer: auth, authorization_endpoint: `${auth}/authorize`, token_endpoint: `${auth}/token`, registration_endpoint: `${auth}/register`,
        response_types_supported: ["code"], code_challenge_methods_supported: ["S256"], ...metadata,
      });
    }
    if (target.pathname.endsWith("/register")) {
      const body = await request.json();
      return json(201, { client_id: "client-1", redirect_uris: body.redirect_uris, token_endpoint_auth_method: "none" });
    }
    return json(404, { error: "not_found" });
  };
  t.after(() => { globalThis.fetch = realFetch; });
  const errors = [];
  const opened = [];
  const status = await runMcpCommand(["login", "acme", "--timeout", "30"], {
    cwd: home, agentDir: home, log: () => {}, error: (line) => errors.push(line),
    openUrl: (page) => {
      opened.push(page);
      // Decline in the browser: the loopback callback ends the sign-in at once.
      const authorize = new URL(page);
      const callback = new URL(authorize.searchParams.get("redirect_uri"));
      callback.searchParams.set("error", "access_denied");
      callback.searchParams.set("state", authorize.searchParams.get("state"));
      realFetch(callback).catch(() => {});
    },
  });
  globalThis.fetch = realFetch;
  return { status, errors: errors.join("\n"), opened, requests };
}

const signInRequests = (requests) => requests.filter((request) => request.method !== "POST" || !request.url.endsWith("/mcp"));

test("a plain http server elsewhere is refused before any sign-in request, with a message saying why", async (t) => {
  const result = await login(t, "http://mcp.example.test/mcp");
  assert.equal(result.status, 1);
  assert.match(result.errors, /^Sign-in to MCP server "acme" failed: mcp\.example\.test uses an insecure http:\/\/ address\. Sign-in needs https:\/\/\.$/m);
  assert.deepEqual(result.opened, [], "no sign-in page opened");
  assert.deepEqual(signInRequests(result.requests), [], "no discovery, registration or token request");
  assert.ok(result.requests.every((request) => request.authorization === null), "no request carried credentials");
});

test("an https server proceeds to the sign-in page", async (t) => {
  const result = await login(t, "https://mcp.example.test/mcp");
  assert.equal(result.opened.length, 1, result.errors);
  assert.equal(new URL(result.opened[0]).origin + new URL(result.opened[0]).pathname, "https://mcp.example.test/auth/authorize");
  assert.ok(result.requests.some((request) => request.url === "https://mcp.example.test/auth/register"), "it registered");
  assert.doesNotMatch(result.errors, /insecure/);
});

for (const url of ["http://localhost:8123/mcp", "http://127.8.9.10:8123/mcp", "http://[::1]:8123/mcp"]) {
  test(`a loopback server over http proceeds to the sign-in page: ${url}`, async (t) => {
    const result = await login(t, url);
    assert.equal(result.opened.length, 1, result.errors);
    assert.equal(new URL(result.opened[0]).origin, new URL(url).origin);
    assert.doesNotMatch(result.errors, /insecure/);
  });
}

test("an https server that advertises an http token endpoint is refused before registering or opening a page", async (t) => {
  const result = await login(t, "https://mcp.example.test/mcp", { token_endpoint: "http://auth.example.test/token" });
  assert.equal(result.status, 1);
  assert.match(result.errors, /^Sign-in to MCP server "acme" failed: auth\.example\.test uses an insecure http:\/\/ address\. Sign-in needs https:\/\/\.$/m);
  assert.deepEqual(result.opened, [], "no sign-in page opened");
  assert.ok(!result.requests.some((request) => request.url.endsWith("/register")), "no client registration was sent");
});

for (const field of ["authorization_endpoint", "registration_endpoint"]) {
  test(`an https server that advertises an http ${field} is refused`, async (t) => {
    const result = await login(t, "https://mcp.example.test/mcp", { [field]: `http://auth.example.test/${field}` });
    assert.equal(result.status, 1);
    assert.match(result.errors, /auth\.example\.test uses an insecure http:\/\/ address\. Sign-in needs https:\/\/\./);
    assert.deepEqual(result.opened, []);
    assert.ok(!result.requests.some((request) => request.url.includes("auth.example.test")), "nothing was sent to it");
  });
}
