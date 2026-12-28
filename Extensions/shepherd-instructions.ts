// @ts-nocheck -- loaded by pi/jiti; this project intentionally has no Node TS workspace.
// Shepherd instructions extension: hands pi the root instructions Shepherd keeps in its support
// directory (Settings ▸ Instructions), so the user's own ~/.pi/agent is never written.
// AGENTS.md joins pi's context files right after pi's own root AGENTS.md, before the parent
// folders' and the repo's, so the more specific files still win; APPEND_SYSTEM.md is added to
// pi's system prompt after pi's own. Identical imported root content is not added twice;
// distinct or partially overlapping instructions are preserved. Both are read when a session starts: a running session
// keeps the version it started with. Inert without SHEPHERD_INSTRUCTIONS_DIR; every failure is
// swallowed so instructions can never break a turn.
//
// While Settings ▸ Experiments ▸ Suggested instructions is on for this agent,
// SHEPHERD_SUGGEST_FILES names the files it may suggest for, and suggest_instruction drafts one
// line for one of them over the Shepherd socket. The line waits for the user; nothing is written
// until they add it.
import * as fs from "node:fs";
import * as net from "node:net";
import { textLines } from "./shepherd-lines.mjs";
import * as os from "node:os";
import * as path from "node:path";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";

const ROOT_FILES = ["AGENTS.md", "APPEND_SYSTEM.md"];
const REQUEST_TIMEOUT_MS = 10_000;

function readText(file: string): string {
  try {
    return fs.readFileSync(file, "utf8").trim();
  } catch {
    return "";
  }
}

// Shepherd's pi home (PI_CODING_AGENT_DIR, pinned by the launcher on every Shepherd launch),
// where Shepherd's pi keeps its root AGENTS.md. No fallback: standalone pi's home is never read.
function piAgentDirectory(): string {
  const configured = process.env.PI_CODING_AGENT_DIR ?? "";
  if (!configured) return "";
  return path.resolve(configured.replace(/^~(?=$|\/)/, os.homedir()));
}

// One request over its own connection, answered by one reply line. Never rejects: a failure is
// an error reply.
function request(socketPath: string, payload: Record<string, unknown>, timeoutMs = REQUEST_TIMEOUT_MS,
                 signal?: AbortSignal, requestID = 1): Promise<Record<string, unknown>> {
  return new Promise((resolve) => {
    let settled = false;
    let sent = false;
    let cancelling = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const socket = net.createConnection(socketPath);
    const finish = (reply: Record<string, unknown>) => {
      if (settled) return;
      settled = true;
      if (timer) clearTimeout(timer);
      signal?.removeEventListener("abort", abort);
      socket.destroy();
      resolve(reply);
    };
    const cancel = (code: "cancelled" | "timeout", message: string) => {
      if (settled || cancelling) return;
      cancelling = true;
      if (sent && typeof payload.agentID === "string") {
        try {
          socket.write(JSON.stringify({ type: "cancelAgentRequest", id: requestID, agentID: payload.agentID }) + "\n",
            () => finish({ type: "error", code, message }));
          return;
        } catch {}
      }
      finish({ type: "error", code, message });
    };
    const abort = () => cancel("cancelled", "MCP setup request cancelled");
    timer = setTimeout(() => cancel("timeout", "Shepherd did not reply in time"), timeoutMs);
    timer.unref?.();
    socket.setEncoding("utf8");
    socket.on("connect", () => {
      if (signal?.aborted) return abort();
      sent = true;
      socket.write(JSON.stringify({ ...payload, id: requestID }) + "\n");
    });
    socket.on("data", textLines((line: string) => {
      try {
        finish(JSON.parse(line));
      } catch {
        finish({ type: "error", code: "protocol", message: "Shepherd sent a reply it could not read" });
      }
      return false;
    }));
    socket.on("error", (error) => finish({ type: "error", code: "unavailable", message: `Shepherd is not reachable: ${error.message}` }));
    socket.on("close", () => finish({ type: "error", code: "disconnected", message: "Shepherd closed the connection" }));
    signal?.addEventListener("abort", abort, { once: true });
    if (signal?.aborted) abort();
    socket.unref();
  });
}

function registerSuggestions(pi: ExtensionAPI) {
  const agentID = process.env.SHEPHERD_AGENT_ID ?? "";
  const socketPath = process.env.SHEPHERD_SOCKET ?? "";
  const files = (process.env.SHEPHERD_SUGGEST_FILES ?? "").split(",").map((name) => name.trim())
    .filter((name) => ROOT_FILES.includes(name));
  if (!agentID || !socketPath || files.length === 0 || typeof pi.registerTool !== "function") return;

  const outcomes: Record<string, (file: string) => string> = {
    waiting: (file) => `Suggested for ${file}. The user decides whether to add it; nothing is written until they do.`,
    alreadyWaiting: () => "That line is already waiting for the user.",
    dismissed: () => "The user dismissed that line before, so it is not suggested again.",
    inFile: (file) => `${file} already has that line.`,
  };
  const parameters: Record<string, unknown> = {
    line: Type.String({
      description: "The one line to add, a short imperative Markdown list item, such as '- Ask for join keys before adding an event.'",
    }),
    reason: Type.String({ description: "What happened that taught it, in one sentence the user reads before deciding" }),
  };
  if (files.length > 1) {
    parameters.file = Type.Optional(Type.Union(files.map((name) => Type.Literal(name)), {
      description: "AGENTS.md for how to work (the default); APPEND_SYSTEM.md only for a rule that must override everything else",
    }));
  }

  pi.registerTool({
    name: "suggest_instruction",
    label: "Suggest Instruction",
    description:
      `Suggest one line for the user's root instructions (${files.join(" or ")}) after learning something the hard way: ` +
      "a re-run, a failed check, or the user correcting you. The line must hold in every repository, not only this one " +
      "(a repository's own lessons belong in its AGENTS.md). Nothing is written: the user reads the line and your reason, " +
      "then adds it, edits it first, or dismisses it. Suggest rarely, one line at a time.",
    promptSnippet: "Suggest one line for the user's root instructions after learning something the hard way",
    parameters: Type.Object(parameters),
    async execute(_toolCallId, params, signal) {
      const file = files.includes(params.file) ? params.file : files[0];
      const reply = await request(socketPath, {
        type: "suggestInstruction", agentID, line: String(params.line ?? ""), reason: String(params.reason ?? ""), file,
      });
      const text = reply.type === "suggestion" ? outcomes[String(reply.outcome)]?.(file) : undefined;
      if (text === undefined) {
        const code = typeof reply.code === "string" ? ` (${reply.code})` : "";
        throw new Error(`${typeof reply.message === "string" ? reply.message : "Shepherd did not take the suggestion"}${code}`);
      }
      return { content: [{ type: "text" as const, text }] };
    },
  });
}

let nextMCPSetupRequestID = 1;

function registerMCPSetup(pi: ExtensionAPI) {
  const agentID = process.env.SHEPHERD_AGENT_ID ?? "";
  const socketPath = process.env.SHEPHERD_SOCKET ?? "";
  const env = process.env;
  if (!agentID || !socketPath || env.SHEPHERD_AUTOMATION === "1" || env.SHEPHERD_CHILD === "1"
      || env.SHEPHERD_PROJECT_COORDINATOR === "1" || env.SHEPHERD_DESIGN_ID || env.SHEPHERD_ORCHESTRATOR === "1"
      || typeof pi.registerTool !== "function") return;

  pi.registerTool({
    name: "mcp_setup",
    label: "Set Up MCP Server",
    description: "Ask Shepherd to open its existing Add MCP server flow with a reviewable draft. Choose global or your owning space. " +
      "Provide either a remote HTTP(S) URL or a local command with argv. The user sees the exact scope and server, may edit it, " +
      "then saves or cancels. This proposal never writes config, probes a URL, or starts a command. No headers, credentials, " +
      "environment values, config paths, or raw JSON are accepted.",
    promptSnippet: "Ask the user to review and save an MCP server in Shepherd",
    parameters: Type.Object({
      name: Type.String({ minLength: 1, maxLength: 64, description: "Server name, letters/digits/hyphen/underscore" }),
      destination: Type.Union([Type.Literal("global"), Type.Literal("owning_space")], {
        description: "Global MCP settings or the space that owns this thread",
      }),
      url: Type.Optional(Type.String({ maxLength: 2048, description: "Remote HTTP(S) URL without embedded credentials, query or fragment; use this or command" })),
      command: Type.Optional(Type.String({ maxLength: 1024, description: "Local executable command; use this or url" })),
      args: Type.Optional(Type.Array(Type.String({ maxLength: 8192 }), { maxItems: 64, description: "Arguments for the local command (8,192 UTF-8 bytes total)" })),
    }, { additionalProperties: false }),
    async execute(_toolCallId, params, signal) {
      const requestBody = {
        name: String(params.name ?? ""),
        destination: String(params.destination ?? ""),
        ...(typeof params.url === "string" ? { url: params.url } : {}),
        ...(typeof params.command === "string" ? { command: params.command } : {}),
        ...(Array.isArray(params.args) ? { args: params.args.map(String) } : {}),
      };
      const id = nextMCPSetupRequestID++;
      const reply = await request(socketPath, { type: "mcpSetup", agentID, request: requestBody }, 330_000, signal, id);
      if (reply.type !== "mcpSetup" || typeof reply.outcome !== "string") {
        const code = typeof reply.code === "string" ? ` (${reply.code})` : "";
        throw new Error(`${typeof reply.message === "string" ? reply.message : "Shepherd did not take the MCP setup proposal"}${code}`);
      }
      const scope = reply.scope && typeof reply.scope === "object" ? reply.scope as Record<string, unknown> : {};
      const where = scope.kind === "global" ? "Global MCP servers on This Mac"
        : scope.kind === "space" ? `space ${String(scope.name || "the owning space")} on This Mac` : "the resolved MCP scope";
      const text = reply.outcome === "dismissed" || reply.outcome === "cancelled" ? "The user dismissed MCP setup; nothing was saved."
        : reply.outcome === "timedOut" ? "MCP setup review timed out; nothing was saved."
        : reply.outcome === "needsSignIn" ? `Saved in ${where}. Sign-in is needed; live discovery and a first call are not verified.`
        : reply.outcome === "saved" ? `Saved in ${where}. This tool did not confirm a live refresh; discovery and a first call are not verified.`
        : reply.outcome === "refreshPending" ? `Saved in ${where}. Live refresh is pending; discovery and a first call are not verified for this thread.`
        : reply.outcome === "ready" ? `Verified ready in ${where}.` : undefined;
      if (!text) throw new Error("Shepherd returned an unknown MCP setup status");
      return { content: [{ type: "text" as const, text }] };
    },
  });
}

export default function shepherdInstructions(pi: ExtensionAPI) {
  registerSuggestions(pi);
  registerMCPSetup(pi);
  const directory = process.env.SHEPHERD_INSTRUCTIONS_DIR ?? "";
  if (!directory) return;
  const agentsPath = path.join(directory, "AGENTS.md");
  let agents = "";
  let append = "";

  pi.on("session_start", () => {
    agents = readText(agentsPath);
    append = readText(path.join(directory, "APPEND_SYSTEM.md"));
  });

  pi.on("before_agent_start", (event) => {
    try {
      const options = event?.systemPromptOptions;
      if (!options) return;
      const files = options.contextFiles;
      if (agents && Array.isArray(files) && !files.some((file) => file?.path === agentsPath)) {
        const root = piAgentDirectory();
        const piRoot = files.findIndex((file) => typeof file?.path === "string" && path.dirname(file.path) === root);
        const imported = piRoot >= 0 ? files[piRoot].content : undefined;
        if (typeof imported !== "string" || imported.trim() !== agents) {
          files.splice(piRoot + 1, 0, { path: agentsPath, content: agents });
        }
      }
      if (append && options.appendSystemPrompt?.trim() !== append) {
        options.appendSystemPrompt = options.appendSystemPrompt ? `${options.appendSystemPrompt}\n\n${append}` : append;
      }
    } catch {
      // Instructions are never worth a failed turn.
    }
  });
}
