// Helpers the MCP tests share.
import * as path from "node:path";
import { fileURLToPath } from "node:url";
import { sleep, until } from "./pi-rpc-harness.mjs";

export const stdio = path.join(path.dirname(fileURLToPath(import.meta.url)), "fake-mcp-stdio.mjs");

// What Shepherd's home carries (PiHome.disabledBuiltIns), and the explicit flags an agent's launch adds.
export const OFF = ["-builtin:mcp", "-builtin:codemode", "-builtin:tool-search"];
export const AGENT_FLAGS = ["-e", "builtin:mcp", "-e", "builtin:tool-search"];
export const mcpTools = (names) => names.filter((name) => name.startsWith("mcp__"));
export const server = (env = {}, extra = {}) => ({ command: process.execPath, args: [stdio], env, ...extra });
export const mcpFile = (servers) => () => ({ "mcp.json": { mcpServers: servers } });
export const tool = (name, args = {}) => ({ tool: { name, arguments: args } });
export const notices = (pi, from = 0) => pi.events.slice(from).filter((e) => e.type === "extension_ui_request" && e.method === "notify").map((e) => e.message);

/** pi connects servers in the background after it starts; a first request waits only for `direct` ones. */
export async function connected(pi, name) {
  await until(`${name} to connect`, async () => {
    const mark = pi.events.length;
    await pi.request({ type: "prompt", message: "/mcp" });
    await sleep(50);
    return notices(pi, mark).some((text) => new RegExp(`^${name}: connected`, "m").test(text));
  });
}

/** What `/mcp` says now. */
export async function status(pi) {
  const mark = pi.events.length;
  await pi.request({ type: "prompt", message: "/mcp" });
  await sleep(100);
  return notices(pi, mark).join("\n");
}
