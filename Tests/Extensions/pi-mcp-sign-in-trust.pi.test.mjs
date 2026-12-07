// Where an MCP sign-in's secrets may go, with real pi (`pi mcp login`, `pi mcp list`) in a temporary home against the local
// OAuth stand-in (fixtures/fake-mcp-oauth.py). Shepherd's own OAuth code once enforced both rules (ceac488eb: a token only for
// the server it was issued for; c06c149bb: sign-in only over https or to this Mac) and lost its tests when pi took sign-in
// over (2b7280c00). pi's credential store is keyed by Shepherd's engine patch (`storeKeys`, scripts/pi-engine-patches), so a
// change there or in pi that hands a token on fails here.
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
    // A space's server signs in for that space alone (SHEPHERD_MCP_SPACE): the patched key's other branch.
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

// c06c149bb: sign-in must not send its code to an authorization server off this Mac over plain http. The stand-in says its
// authorization server is http://acme.invalid (reached through the stand-in itself as pi's HTTP proxy, so pi could get there):
// pi may discover and open the page, but the code exchange is refused and nothing is saved.
test("an authorization code is never posted to a plain-http server off this Mac", { timeout: 120000 }, async (t) => {
  const server = await startOAuthServer(t, { FAKE_OAUTH_AUTH_BASE: "http://acme.invalid:%d" });
  const h = home(t, acme(server.url));
  const proxy = `http://127.0.0.1:${server.port}`;
  const env = { ...h.env, NODE_USE_ENV_PROXY: "1", HTTP_PROXY: proxy, http_proxy: proxy, NO_PROXY: "127.0.0.1,localhost", no_proxy: "127.0.0.1,localhost" };
  const login = await runPiCli(h.home, ["mcp", "login", "acme", "--timeout", "30"], { env });
  const log = await server.log();
  assert.ok(log.some((r) => r.method === "CONNECT" && r.path.startsWith("acme.invalid:")), "pi could reach the plain-http authorization server");
  assert.deepEqual(log.filter((r) => new URL(r.path, proxy).pathname === "/auth/token"), [], "the code was never posted");
  assert.notEqual(login.status, 0, "the sign-in fails");
  assert.equal((await state(h, env)).state, "needs-auth");
});
