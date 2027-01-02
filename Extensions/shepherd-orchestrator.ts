// @ts-nocheck -- loaded by pi/jiti.
//
// An Orchestrator's own thread (SHEPHERD_ORCHESTRATOR=1): an ordinary thread, with every tool it has anyway, plus the tools here
// and the way of working below. The threads it dispatches to are ordinary too and never load this.
// A lead gets the orchestration tools. Assigned workers get only consult_lead.
//
// Wire (ShepherdProtocol/OrchestratorCall.swift): one JSON line to SHEPHERD_SOCKET,
//   {"type":"orchestrator","id":<Int>,"agentID":"<SHEPHERD_AGENT_ID>","request":<OrchestratorCall>}
// answered by {"type":"orchestrator","id","text"} or {"type":"error","id","code","message"}. The host binds the caller to the
// connection, so nothing here names an Orchestrator.
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { readFileSync } from "node:fs";
import net from "node:net";
import { fileURLToPath } from "node:url";
import { textLines } from "./shepherd-lines.mjs";

const FRAME_LIMIT = 1048576, TIMEOUT = 30000;
// One source for pi and Kestrel: the tools' names, words and schemas, and the lead's way of working.
const spec = JSON.parse(readFileSync(fileURLToPath(new URL("./shepherd-orchestrator.json", import.meta.url)), "utf8"));

export default function orchestrator(pi: ExtensionAPI) {
  const agentID = process.env.SHEPHERD_AGENT_ID, socketPath = process.env.SHEPHERD_SOCKET;
  const worker = process.env.SHEPHERD_ORCHESTRATOR === "worker";
  if ((!worker && process.env.SHEPHERD_ORCHESTRATOR !== "1") || !agentID || !socketPath || process.env.SHEPHERD_CHILD === "1") return;
  let sequence = 0;

  const request = (call, signal) => new Promise((resolve, reject) => {
    if (signal?.aborted) return reject(new Error("Cancelled"));
    const id = ++sequence, socket = net.createConnection(socketPath);
    socket.setEncoding("utf8");
    let bytes = 0, settled = false, sent = false;
    const finish = (error, text) => {
      if (settled) return;
      settled = true; clearTimeout(timer); signal?.removeEventListener("abort", abort); socket.destroy();
      error ? reject(error) : resolve(text);
    };
    const unknown = why => new Error(why + (worker
      ? sent ? " Consultation outcome unknown. Do not repeat it or infer permission. Report internal coordination blockers to the lead in your result. Use your judgment on presentation. Only ask the person for genuine decisions." : " Consultation not sent."
      : " It may still have been done: read orchestrator_status before you repeat it."));
    const abort = () => finish(unknown("Cancelled."));
    const fast = call.dispatch?.work?.filter(item => item.speed === "fast").length ?? 0;
    const timer = setTimeout(() => finish(unknown("Shepherd did not answer in time.")), worker ? 3605000 : call.models ? 60000 : Math.min(2147483647, TIMEOUT + fast * 90000));
    timer.unref();
    signal?.addEventListener("abort", abort, { once: true });
    socket.on("error", () => finish(unknown("Shepherd disconnected.")));
    socket.on("end", () => finish(unknown("Shepherd disconnected.")));
    socket.on("connect", () => {
      if (settled) return;
      sent = true;
      socket.write(JSON.stringify({ type: "orchestrator", id, agentID, request: call }) + "\n");
    });
    const read = textLines(line => {
      try {
        const reply = JSON.parse(line);
        if (reply.id !== id) finish(unknown("Unexpected host reply."));
        else if (reply.type === "orchestrator" && typeof reply.text === "string") finish(null, reply.text);
        else if (reply.type === "error") finish(new Error(reply.message ?? "Request refused"));
        else finish(unknown("Unexpected host reply."));
      } catch { finish(unknown("Unexpected host reply.")); }
      return false;
    });
    socket.on("data", text => {
      bytes += Buffer.byteLength(text);
      if (bytes > FRAME_LIMIT) return finish(unknown("Host reply is too long."));
      read(text);
    });
  });

  for (const tool of worker ? [spec.worker] : spec.tools) {
    pi.registerTool({
      name: tool.name, label: tool.name, description: tool.description, parameters: tool.parameters,
      async execute(_id, parameters, signal) {
        const args = (tool.call === "dispatch" || tool.call === "objective") && _id ? { ...parameters, callID: _id } : parameters;
        return { content: [{ type: "text", text: await request({ [tool.call]: args }, signal) }] };
      },
    });
  }
  if (!worker) pi.on("before_agent_start", event => ({ systemPrompt: event.systemPrompt + "\n\n" + spec.instructions.join("\n") }));
}
