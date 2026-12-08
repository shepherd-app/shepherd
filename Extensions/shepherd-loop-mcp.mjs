// One MCP tool call for a loop, made by the host with no model: a metric's reading or a source's
// poll (`LoopMCP` in ShepherdSessions). pi's own MCP runtime does the work, as `pi mcp list` does,
// so the servers, their secrets and their sign-ins (refreshed when they expire) are the ones a
// thread in the same folder gets. Dependency-free.
// argv: <pi's package directory> <pi home>; stdin: {"server", "tool", "arguments", "cwd", "space", "timeoutMs"}
// stdout, one line: {"ok": true, "result": <the tool's result>} or {"ok": false, "code", "message"}.
import * as path from "node:path";
import { pathToFileURL } from "node:url";

const [pkg, home] = process.argv.slice(2);
const say = (message) => process.stdout.write(JSON.stringify(message) + "\n");
const fail = (code, message) => { say({ ok: false, code, message: String(message).slice(0, 300) }); process.exitCode = 0; };

let input = "";
for await (const chunk of process.stdin) input += chunk;

let connection;
try {
  const request = JSON.parse(input);
  const { server, tool, cwd, space } = request;
  const args = request.arguments ?? {};
  if (typeof server !== "string" || typeof tool !== "string" || typeof cwd !== "string" || typeof args !== "object" || Array.isArray(args)) {
    throw new Error("Invalid request");
  }
  // A space's own servers sign in per space (Shepherd's engine patch), as its threads do.
  if (typeof space === "string" && path.isAbsolute(space)) process.env.SHEPHERD_MCP_SPACE = space;
  const module = (name) => import(pathToFileURL(path.join(pkg, "dist", name)).href);
  const { loadMcpConfig } = await module("extensions/mcp/config.js");
  const { McpServerConnection, createDefaultTransport, McpOAuthCredentialStore, McpServerLog } = await module("extensions/mcp/runtime.js");
  // A space's configuration always loads for its threads (`--approve`), so it does here.
  const loaded = loadMcpConfig({ agentDir: home, cwd, projectTrusted: true });
  const key = (name) => name.replaceAll("-", "_");
  const entry = loaded.servers.find((candidate) => key(candidate.name) === key(server));
  if (!entry) {
    fail("not_configured", `No MCP server named ${server} is set up for this folder. Add it in Settings ▸ MCP servers.`);
  } else if (entry.config.enabled === false) {
    fail("disabled", `The MCP server ${entry.name} is turned off in Settings ▸ MCP servers.`);
  } else {
    let runtime;
    const providerToken = async (provider) => {
      try {
        const { ModelRuntime } = await module("core/model-runtime.js");
        runtime ??= ModelRuntime.create({ authPath: path.join(home, "auth.json"), modelsPath: path.join(home, "models.json"), refreshOnCreate: false });
        return (await (await runtime).getAuth(provider))?.auth.apiKey;
      } catch {
        return undefined;
      }
    };
    connection = new McpServerConnection({
      entry, cwd, createTransport: createDefaultTransport, credentials: new McpOAuthCredentialStore(), providerToken,
      log: new McpServerLog(path.join(home, "mcp.log")), onTools: () => {},
    });
    const timeout = Number(request.timeoutMs) > 0 ? Number(request.timeoutMs) : 60_000;
    const signal = AbortSignal.timeout(timeout);
    try {
      say({ ok: true, result: await connection.callTool(tool, args, { signal, timeoutMs: timeout }) });
    } catch (error) {
      if (connection.state === "needs-auth") {
        fail("needs_sign_in", `${entry.name} needs a sign-in: Settings ▸ MCP servers ▸ ${entry.name} ▸ Sign in.`);
      } else if (signal.aborted) {
        fail("timeout", `${entry.name} didn't answer ${tool} within ${Math.round(timeout / 1000)} seconds.`);
      } else {
        fail("failed", `${entry.name} ${tool} failed: ${error instanceof Error ? error.message : String(error)}`);
      }
    }
  }
} catch (error) {
  fail("failed", `The MCP call couldn't run: ${error instanceof Error ? error.message : String(error)}`);
} finally {
  await connection?.close().catch(() => {});
}
