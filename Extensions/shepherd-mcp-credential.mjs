// A Kestrel thread's sign-in to a remote MCP server, renewed by the host (`KestrelMCPCredentials` in ShepherdSessions):
// pi's own OAuth provider for the server against pi's own credential store, so a refresh is the one a pi thread makes
// (its refresh lock, client, metadata discovery and token request) and lands where pi threads and Settings read it.
// Runs only when the store's token has to be renewed; the host answers everything else itself. Dependency-free.
// argv: <pi's package directory> <pi home>
// stdin: {"name", "url", "oauth", "space", "mode": "token"|"refresh", "rejected", "challenge"}
// stdout, one line: {"ok": true, "token", "expiresAt"} or {"ok": false, "code": "needs_sign_in"|"failed", "message"}.
// A token goes nowhere but that line; no provider's words are passed on.
import { createHash } from "node:crypto";
import * as path from "node:path";
import { pathToFileURL } from "node:url";

const [pkg, home] = process.argv.slice(2);
const say = (message) => process.stdout.write(JSON.stringify(message) + "\n");

let input = "";
for await (const chunk of process.stdin) input += chunk;

try {
  const { name, url, oauth, space, mode, rejected, challenge } = JSON.parse(input);
  if (typeof name !== "string" || !/^[A-Za-z0-9_-]+$/.test(name) || typeof url !== "string" || !["token", "refresh"].includes(mode)) {
    throw new Error("Invalid request");
  }
  if (oauth !== undefined && oauth !== null && (typeof oauth !== "object" || Array.isArray(oauth))) throw new Error("Invalid OAuth");
  // A space's own servers sign in per space (Shepherd's engine patch), as its threads do.
  if (typeof space === "string" && path.isAbsolute(space)) process.env.SHEPHERD_MCP_SPACE = space;
  else delete process.env.SHEPHERD_MCP_SPACE;
  const { McpServerConnection, McpOAuthCredentialStore } = await import(pathToFileURL(path.join(pkg, "dist", "extensions/mcp/runtime.js")).href);
  const store = new McpOAuthCredentialStore();
  // A connection is never opened: it is how pi builds a server's OAuth provider from its configuration.
  const connection = new McpServerConnection({
    entry: { name, config: { url, ...(oauth ? { oauth } : {}) }, source: "<shepherd-kestrel>", scope: "extension" },
    cwd: home, credentials: store, createTransport: () => { throw new Error("No transport"); }, onTools() {}, onChange() {},
  });
  const provider = connection.authProvider;
  if (!provider?.onUnauthorized) throw new Error("Not an OAuth server");
  if (mode === "refresh") {
    // The token the server refused, when it is still the stored one; otherwise one renewed since is used as it is.
    const stored = store.tokens(name, url)?.access_token;
    const fingerprint = (token) => createHash("sha256").update(token).digest("hex").slice(0, 32);
    const stale = typeof stored === "string" && fingerprint(stored) === rejected ? stored : undefined;
    const headers = new Headers();
    if (typeof challenge === "string" && challenge) headers.set("www-authenticate", challenge);
    await provider.onUnauthorized({ response: new Response(null, { status: 401, headers }), serverUrl: new URL(url), fetch: globalThis.fetch, token: stale });
  }
  const token = await provider.token();
  const state = await store.forServer(name, url).load();
  if (typeof token === "string" && token) say({ ok: true, token, expiresAt: state?.tokensExpireAt });
  else say({ ok: false, code: "needs_sign_in" });
} catch (error) {
  if (error?.name === "McpOAuthAuthorizationRequiredError") say({ ok: false, code: "needs_sign_in" });
  // pi's refusal of a plain http address names only that address, so it can be shown.
  else if (error?.name === "OAuthInsecureEndpointError") say({ ok: false, code: "failed", message: String(error.message).slice(0, 300) });
  else say({ ok: false, code: "failed", message: "Renewing the sign-in failed." });
}
