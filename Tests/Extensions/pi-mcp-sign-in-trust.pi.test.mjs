// Exercise Shepherd's managed `pi mcp` launcher and native OAuth/transport together against loopback stand-ins.
// Run: PI_PACKAGE_DIR=/path/to/pi-coding-agent node --test Tests/Extensions/pi-mcp-sign-in-trust.pi.test.mjs
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { fileURLToPath } from "node:url";
import { spawn } from "node:child_process";
import { runPiCli, fakeBrowserBin } from "./fixtures/pi-rpc-harness.mjs";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const oauthServer = path.join(root, "Tests/Extensions/fixtures/fake-mcp-oauth.py");

/** One stand-in MCP server with its authorization server; `log()` is every request it saw. */
async function startOAuthServer(t, env = {}) {
  const auth = spawn("python3", [oauthServer], { stdio: ["pipe", "pipe", "inherit"], env: { ...process.env, ...env } });
  t.after(() => auth.stdin.end());
  const port = await new Promise((resolve) => auth.stdout.once("data", (d) => resolve(String(d).trim())));
  return { port, url: `http://127.0.0.1:${port}/mcp`, log: async () => (await fetch(`http://127.0.0.1:${port}/log`)).json() };
}

function home(t, servers) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "pi-mcp-trust-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const home = path.join(dir, "home");
  fs.mkdirSync(home);
  const write = (servers) => fs.writeFileSync(path.join(home, "mcp.json"), JSON.stringify({ mcpServers: servers }));
  write(servers);
  return { dir, home, write, env: { PATH: `${fakeBrowserBin(dir)}:${process.env.PATH}` } };
}

const acme = (url, oauth = {}) => ({ acme: { url, exposure: "deferred", oauth: { clientName: "Shepherd", ...oauth } } });
const state = async (h, env = h.env) => JSON.parse((await runPiCli(h.home, ["mcp", "list", "--json"], { env })).stdout).servers[0];

// ceac488eb: an entry whose URL moved to another origin kept its token and sent it to the new server.
for (const space of [undefined, "acme-web"]) {
  test(`a token is never handed to another server when the entry's URL moves${space ? ", in a space" : ""}`, { timeout: 120000 }, async (t) => {
    const first = await startOAuthServer(t), second = await startOAuthServer(t);
    const h = home(t, acme(first.url));
    // A space's server signs in for that space alone (SHEPHERD_MCP_SPACE).
    const env = space ? { ...h.env, SHEPHERD_MCP_SPACE: space } : h.env;
    const login = await runPiCli(h.home, ["mcp", "login", "acme", "--timeout", "30"], { env });
    assert.equal(login.status, 0, login.stderr);
    assert.equal((await state(h, env)).state, "connected");
    const token = (await first.log()).filter((r) => r.path === "/mcp" && r.authorization).at(-1)?.authorization;
    assert.match(token ?? "", /^Bearer \S+/, "the first server was called with its token");

    h.write(acme(second.url));
    assert.equal((await state(h, env)).state, "needs-auth", "the moved entry asks for a sign-in");
    const sent = (await second.log()).map((r) => r.authorization).filter(Boolean);
    assert.deepEqual(sent, [], "the second server never saw a credential");

    h.write(acme(first.url));
    assert.equal((await state(h, env)).state, "connected", "moved back, the entry's own sign-in still works");
  });
}

// The native host rejects the advertised issuer before contacting it (even to discover its endpoints).
test("an authorization code is never posted to a plain-http server off this Mac", { timeout: 120000 }, async (t) => {
  const server = await startOAuthServer(t, { FAKE_OAUTH_AUTH_BASE: "http://acme.invalid:%d" });
  const h = home(t, acme(server.url));
  // Never follow the advertised origin, even if the host regresses and asks to open it.
  fs.writeFileSync(path.join(h.dir, "bin/open"), `#!/bin/sh\necho "$1" >> "${h.dir}/opened.txt"\n`);
  const env = h.env;
  const login = await runPiCli(h.home, ["mcp", "login", "acme", "--timeout", "30"], { env });
  const log = await server.log();
  assert.deepEqual(log.map((r) => r.path), ["/.well-known/oauth-protected-resource/mcp", "/log"], "only resource discovery, no token exchange");
  assert.match(login.stderr, /acme\.invalid:\d+ uses an insecure http:\/\/ address\. Sign-in needs https:\/\/\./);
  assert.equal(fs.existsSync(path.join(h.dir, "opened.txt")), false);
  assert.equal(fs.existsSync(path.join(h.home, "mcp-auth.json")), false);
  assert.notEqual(login.status, 0, "the sign-in fails");
  assert.equal((await state(h, env)).state, "needs-auth");
});
