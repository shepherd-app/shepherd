#!/usr/bin/env node
// An issue-tracker-like MCP server over Streamable HTTP for the loop tests, on a loopback port it prints
// as its first line ({"url"}). Issues live in a JSON file the test edits (LOOP_ISSUES_FILE:
// {"issues": [{ "key", "title", "state", "updated" }], "comments": []}). Read-only list and count tools
// answer structured content; a comment tool writes and says so. It stops when its stdin closes. Nothing
// here is any real service's API.
import * as fs from "node:fs";
import * as http from "node:http";

const file = process.env.LOOP_ISSUES_FILE;
const read = () => JSON.parse(fs.readFileSync(file, "utf8"));
const tools = [
  { name: "list_issues", description: "Issues in a state.", annotations: { readOnlyHint: true },
    inputSchema: { type: "object", properties: { state: { type: "string" }, updatedSince: { type: "string" } } } },
  { name: "count_issues", description: "How many issues are in a state.", annotations: { readOnlyHint: true },
    inputSchema: { type: "object", properties: { state: { type: "string" } } } },
  { name: "comment_on_issue", description: "Comment on an issue.", annotations: { readOnlyHint: false },
    inputSchema: { type: "object", properties: { key: { type: "string" }, body: { type: "string" } }, required: ["key", "body"] } },
];

function call(name, args) {
  if (process.env.LOOP_MCP_LOG) fs.appendFileSync(process.env.LOOP_MCP_LOG, JSON.stringify({ name, args }) + "\n");
  const state = read();
  const matching = state.issues.filter((issue) => !args.state || issue.state === args.state)
    .filter((issue) => !args.updatedSince || Date.parse(issue.updated) >= Date.parse(args.updatedSince));
  if (name === "list_issues") return { content: [{ type: "text", text: `${matching.length} issues` }], structuredContent: { data: { issues: matching } } };
  if (name === "count_issues") return { content: [{ type: "text", text: `There are ${matching.length} ${args.state ?? ""} issues.` }] };
  if (name === "comment_on_issue") {
    state.comments.push({ key: args.key, body: args.body });
    fs.writeFileSync(file, JSON.stringify(state));
    return { content: [{ type: "text", text: "commented" }] };
  }
  return { isError: true, content: [{ type: "text", text: `Unknown tool ${name}` }] };
}

const server = http.createServer(async (req, res) => {
  const chunks = [];
  for await (const chunk of req) chunks.push(chunk);
  let body;
  try { body = JSON.parse(Buffer.concat(chunks).toString("utf8")); } catch { body = undefined; }
  if (req.method !== "POST") return res.writeHead(405).end();
  if (body?.id === undefined) return res.writeHead(202).end();
  const reply = (result) => res.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify({ jsonrpc: "2.0", id: body.id, result }));
  switch (body.method) {
    case "initialize": return reply({ protocolVersion: body.params.protocolVersion, capabilities: { tools: {} }, serverInfo: { name: "loop-tracker", version: "1.0.0" } });
    case "ping": return reply({});
    case "tools/list": return reply({ tools });
    case "tools/call": return reply(call(body.params.name, body.params.arguments ?? {}));
    default: return res.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify({ jsonrpc: "2.0", id: body.id, error: { code: -32601, message: "Method not found" } }));
  }
});
server.listen(0, "127.0.0.1", () => process.stdout.write(JSON.stringify({ url: `http://127.0.0.1:${server.address().port}/mcp` }) + "\n"));
process.stdin.resume();
process.stdin.on("end", () => { server.closeAllConnections(); server.close(() => process.exit(0)); });
