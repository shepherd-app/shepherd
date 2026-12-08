#!/usr/bin/env node
// A team-chat-like MCP server on stdio for the loop tests: a channel's messages in a JSON file the test
// edits (LOOP_MESSAGES_FILE: {"messages": [{ "ts", "at", "user", "text" }], "replies": []}), a read-only
// search since a time, and a reply tool that writes (no annotations, as many servers ship). Calls are
// appended to LOOP_MCP_LOG. Nothing here is any real service's API.
import * as fs from "node:fs";

const file = process.env.LOOP_MESSAGES_FILE;
const read = () => JSON.parse(fs.readFileSync(file, "utf8"));
const tools = [
  { name: "search_messages", description: "Messages in the channel since a time.", annotations: { readOnlyHint: true },
    inputSchema: { type: "object", properties: { since: { type: "string" } } } },
  { name: "post_reply", description: "Reply in a message's thread.",
    inputSchema: { type: "object", properties: { thread: { type: "string" }, text: { type: "string" } }, required: ["thread", "text"] } },
];
const send = (message) => process.stdout.write(JSON.stringify(message) + "\n");
const text = (value) => ({ content: [{ type: "text", text: typeof value === "string" ? value : JSON.stringify(value) }] });

function call(name, args) {
  if (process.env.LOOP_MCP_LOG) fs.appendFileSync(process.env.LOOP_MCP_LOG, JSON.stringify({ name, args }) + "\n");
  const state = read();
  if (name === "search_messages") {
    const since = args.since ? Date.parse(args.since) : 0;
    return text({ messages: state.messages.filter((m) => Date.parse(m.at) >= since) });
  }
  if (name === "post_reply") {
    state.replies.push({ thread: args.thread, text: args.text });
    fs.writeFileSync(file, JSON.stringify(state));
    return text("posted");
  }
  return { isError: true, content: [{ type: "text", text: `Unknown tool ${name}` }] };
}

let buffer = "";
process.stdin.setEncoding("utf8");
process.stdin.on("data", (chunk) => {
  buffer += chunk;
  let index;
  while ((index = buffer.indexOf("\n")) >= 0) {
    const line = buffer.slice(0, index);
    buffer = buffer.slice(index + 1);
    if (!line.trim()) continue;
    const { id, method, params } = JSON.parse(line);
    if (id === undefined) continue;
    if (method === "initialize") send({ jsonrpc: "2.0", id, result: { protocolVersion: params.protocolVersion, capabilities: { tools: {} }, serverInfo: { name: "loop-messages", version: "1.0.0" } } });
    else if (method === "tools/list") send({ jsonrpc: "2.0", id, result: { tools } });
    else if (method === "tools/call") send({ jsonrpc: "2.0", id, result: call(params.name, params.arguments ?? {}) });
    else if (method === "ping") send({ jsonrpc: "2.0", id, result: {} });
    else send({ jsonrpc: "2.0", id, error: { code: -32601, message: `Method not found: ${method}` } });
  }
});
process.stdin.on("end", () => process.exit(0));
