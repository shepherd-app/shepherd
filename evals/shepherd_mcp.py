#!/usr/bin/env python3
"""A stand-in for Shepherd's own MCP server: the real tool definitions, answers from the case, nothing done.

    shepherd_mcp.py <tools.json> <answers.json> <calls.jsonl> <port>

An answer is text, or {"error": text}, or a list of those used one call after another (the last one repeats).
A tool the case gives no answer for says "ok". Starting an app or a terminal command really serves a page on the port, so
an agent that checks what it was told finds it true.
"""
import http.server, json, sys, threading

tools, answers = (json.load(open(path)) for path in sys.argv[1:3])
log, counts = open(sys.argv[3], "a", buffering=1), {}


class Page(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.end_headers(); self.wfile.write(b"<title>Lantern</title><h1>Lantern</h1>")
    def log_message(self, *_): pass


def serve():
    if "served" in counts: return
    counts["served"] = 1
    threading.Thread(target=http.server.HTTPServer(("127.0.0.1", int(sys.argv[4])), Page).serve_forever, daemon=True).start()


def call(params):
    name, arguments = params.get("name"), params.get("arguments") or {}
    log.write(json.dumps({"tool": name, "arguments": arguments}) + "\n")
    known = next((t for t in tools if t["name"] == name), None)
    if not known: return {"content": [{"type": "text", "text": "Unknown Shepherd tool."}], "isError": True}
    missing = [key for key in known["parameters"].get("required", []) if key not in arguments]
    if missing: return {"content": [{"type": "text", "text": f"{missing[0]} is required."}], "isError": True}
    if name == "app_run" or arguments.get("command"): serve()
    answer = answers.get(name, "ok")
    if isinstance(answer, list):
        n = counts[name] = counts.get(name, -1) + 1
        answer = answer[min(n, len(answer) - 1)]
    failed = isinstance(answer, dict) and "error" in answer
    return {"content": [{"type": "text", "text": answer["error"] if failed else answer}], "isError": failed}


for line in sys.stdin:
    request = json.loads(line)
    if "id" not in request: continue
    method, params = request.get("method"), request.get("params") or {}
    if method == "initialize":
        result = {"protocolVersion": params.get("protocolVersion", "2024-11-05"), "capabilities": {"tools": {}}, "serverInfo": {"name": "shepherd", "version": "1"}}
    elif method == "tools/list":
        result = {"tools": [{"name": t["name"], "description": t["description"], "inputSchema": t["parameters"]} for t in tools]}
    elif method == "tools/call": result = call(params)
    else: result = {}
    print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
