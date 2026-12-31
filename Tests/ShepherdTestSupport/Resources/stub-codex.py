#!/usr/bin/env python3
"""A scripted `codex app-server` for tests: no network, no account, no model.

StubCodex.swift writes a `codex` wrapper that sets STUB_CODEX_STATE (a scratch folder) and
STUB_CODEX_HOME (the only CODEX_HOME it may be given). It refuses to run when a key, a SHEPHERD_*
value or another home reaches it, or when it isn't told to keep sign-ins in files and plugins off.
Every frame it reads goes to <state>/received.jsonl and its process id to <state>/pids.

A turn is decided by its message, the last text of its input (instructions and reports come before it).

`--version` answers as a supported Codex. A turn whose message contains "hang" streams and never finishes until interrupted; "hold" starts a
real command, whose process id goes to <state>/commands, and never finishes until interrupted; "crash" does the same and exits once a steer
arrives; "background" starts a command too, leaves it running and answers "Reply to <message>"; "lost" is accepted and Codex exits before
recording it; "tool" calls the first tool of the `shepherd` MCP server it was given; "call <name> <json>" calls that one; "ask me" asks
a question and answers "answered: <choice>"; "approve" asks to run a command and finishes once answered; anything else answers "Reply to <message>".

As Codex does, it keeps a command running past an interrupted turn until `thread/backgroundTerminals/terminate` ends it. A
steer is read at once, unless its message contains "unread": that one is accepted and never read.

As Codex does, it gives its commands alone what `shell_environment_policy.set` names. One ends by itself once
<state>/finish-commands exists, leaving <state>/finished-<process id>.

"run <command>" runs the thread's configured tool hooks around a command it only pretends to run, and answers
"ran: <command>" with what they added, or "blocked: <reason>". As Codex does, it runs each hook with `zsh -c`, takes
output that doesn't look like JSON as nothing to say, and blocks on output that does and can't be read.

As Codex does, it starts the `shepherd` server of `config.mcp_servers` as it opens a thread.
"""
import json
import os
import re
import signal
import subprocess
import sys
import time
import uuid

state = os.environ["STUB_CODEX_STATE"]
leaked = [k for k in os.environ if k.startswith("SHEPHERD_")
          or k in ("OPENAI_API_KEY", "CODEX_API_KEY", "CODEX_ACCESS_TOKEN")]
if leaked or os.environ.get("CODEX_HOME") != os.environ.get("STUB_CODEX_HOME"):
    with open(os.path.join(state, "refused"), "w") as f:
        f.write(" ".join(leaked) or "CODEX_HOME")
    sys.exit(9)

if "--version" in sys.argv:
    print("codex-cli 0.154.0")
    sys.exit(0)

# The list a binary ships with, which takes no account and no settings.
if sys.argv[1:] == ["debug", "models", "--bundled"]:
    print(json.dumps({"models": [{"slug": "gpt-fixture", "context_window": 272000}]}))
    sys.exit(0)

unset = [setting for setting in ('cli_auth_credentials_store="file"', 'mcp_oauth_credentials_store="file"', "features.plugins=false")
         if setting not in sys.argv]
if unset:
    with open(os.path.join(state, "refused"), "w") as f:
        f.write(" ".join(unset))
    sys.exit(9)

with open(os.path.join(state, "pids"), "a") as f:
    f.write("%d\n" % os.getpid())

written_path = os.path.join(state, "written.json")


def written():
    try:
        with open(written_path) as f:
            return json.load(f)
    except OSError:
        return []


def keep(thread):
    threads = written()
    if thread not in threads:
        with open(written_path, "w") as f:
            json.dump(threads + [thread], f)


def send(frame):
    sys.stdout.write(json.dumps(frame) + "\n")
    sys.stdout.flush()


def note(method, **params):
    send({"method": method, "params": params})


SANDBOX = {"danger-full-access": {"type": "dangerFullAccess"},
           "workspace-write": {"type": "workspaceWrite", "writableRoots": [], "networkAccess": False},
           "read-only": {"type": "readOnly", "networkAccess": False}}


def opened(thread, params):
    return {"thread": {"id": thread}, "model": params.get("model") or "gpt-fixture",
            "sandbox": SANDBOX[params["sandbox"]], "approvalPolicy": params["approvalPolicy"],
            "approvalsReviewer": params["approvalsReviewer"]}


def turn_frame(thread, turn, status, error=None):
    note("turn/completed", threadId=thread, turn={"id": turn, "status": status, "error": error})


def item(method, thread, turn, value):
    note(method, threadId=thread, turnId=turn, item=value)


running = None
crashing = False
# Set once a goal's text says how the pass that carries it on should go.
goal_ends = None
commands = {}
approving = None
asking = None
tools = None
names = []
external_servers = {}


def mcp(method, params):
    tools.stdin.write(json.dumps({"jsonrpc": "2.0", "id": method, "method": method, "params": params}) + "\n")
    tools.stdin.flush()
    while True:
        line = tools.stdout.readline()
        if not line:
            return None
        frame = json.loads(line)
        # A notification (the tool list changed) may come first.
        if frame.get("id") == method:
            return frame.get("result")


def start_tools(params):
    """The names of Shepherd's tools, None when the server can't start."""
    global tools
    server = params.get("config", {}).get("mcp_servers", {}).get("shepherd")
    if not server:
        return []
    try:
        tools = subprocess.Popen([server["command"]] + server["args"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                 env=dict(os.environ, **server["env"]), text=True)
    except OSError:
        return None
    if mcp("initialize", {}) is None:
        return None
    listed = mcp("tools/list", {})
    return None if listed is None else [tool["name"] for tool in listed["tools"]]


def call_external(server_name, tool_name, arguments):
    server = external_servers.get(server_name)
    if not server or not server.get("command"):
        return None
    environment = dict(os.environ)
    environment.update(server.get("env", {}))
    process = subprocess.Popen([server["command"]] + server.get("args", []), stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
                               cwd=server.get("cwd"), env=environment)

    def request(ident, method, params):
        process.stdin.write(json.dumps({"jsonrpc": "2.0", "id": ident, "method": method, "params": params}) + "\n")
        process.stdin.flush()
        while True:
            line = process.stdout.readline()
            if not line:
                return None
            response = json.loads(line)
            if response.get("id") == ident:
                return response.get("result")

    try:
        if request(1, "initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                      "clientInfo": {"name": "stub-codex", "version": "1"}}) is None:
            return None
        listed = request(2, "tools/list", {})
        if not listed or not any(tool.get("name") == tool_name for tool in listed.get("tools", [])):
            return None
        return request(3, "tools/call", {"name": tool_name, "arguments": arguments})
    finally:
        process.terminate()
        process.wait(timeout=5)


def open_thread(thread, params, answer, refuse):
    global names, external_servers, tool_params
    tool_params = params
    external_servers = {name: server for name, server in params.get("config", {}).get("mcp_servers", {}).items()
                        if name != "shepherd"}
    names = start_tools(params)
    if names is None:
        refuse("error creating thread: required MCP servers failed to initialize: shepherd")
        return
    for name, server in params.get("config", {}).get("mcp_servers", {}).items():
        if server.get("command") == "/nonexistent":
            note("mcpServer/startupStatus/updated", threadId=thread, name=name, status="failed", error="no such file")
    answer(opened(thread, params))


policy = "shell_environment_policy.set="
command_env = dict(os.environ)
for setting in sys.argv:
    if setting.startswith(policy):
        command_env.update(re.findall(r'(\w+)="([^"]*)"', setting[len(policy):]))

# Not `sleep`: macOS hides the environment of its own programs, which is what the host looks for.
COMMAND = """
import os, sys, time
for _ in range(2400):
    if os.path.exists(sys.argv[1] + "/finish-commands"):
        open(sys.argv[1] + "/finished-%d" % os.getpid(), "w").close()
        break
    time.sleep(0.05)
"""


def run_command(thread, turn):
    """Starts a command in a session of its own, as Codex's terminals are."""
    child = subprocess.Popen([sys.executable, "-c", COMMAND, state], start_new_session=True, env=command_env,
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    with open(os.path.join(state, "commands"), "a") as f:
        f.write("%d\n" % child.pid)
    process = str(1000 + len(commands))
    commands[process] = child
    item("item/started", thread, turn, {"type": "commandExecution", "id": "c-" + turn, "command": "sleep 60",
                                        "processId": process, "status": "inProgress"})


hooks = {}
others = set()


def hook(event, call, command, tool="Bash", arguments=None):
    """The configured hooks of `event`, run as Codex runs them: the reason of one that blocked, and what they said."""
    said = []
    for group in hooks.get(event, []):
        for handler in group["hooks"]:
            payload = {"hook_event_name": event, "tool_name": tool,
                       "tool_input": arguments if arguments is not None else {"command": command}, "tool_use_id": call}
            if event == "PostToolUse":
                payload["tool_response"] = "ran " + command
            # As Codex does: the person's shell, not a login one, which reads `.zshenv` before the command.
            done = subprocess.run(["/bin/zsh", "-c", handler["command"]], input=json.dumps(payload), capture_output=True,
                                  text=True, timeout=60)
            if done.returncode == 2:
                return done.stderr.strip(), said, command
            if done.returncode != 0:
                # A hook Codex can't run or read blocks the call (`onFailure`).
                return "PreToolUse hook failed", said, command
            if done.stdout.lstrip().startswith(("{", "[")):
                try:
                    output = json.loads(done.stdout)["hookSpecificOutput"]
                except (ValueError, KeyError, TypeError):
                    return "PreToolUse hook failed", said, command
                command = output.get("updatedInput", {}).get("command", command)
                said.append(output.get("additionalContext", ""))
    return None, said, command


def reply(thread, turn, text):
    item("item/completed", thread, turn, {"type": "agentMessage", "id": "a-" + turn, "text": text})
    turn_frame(thread, turn, "completed")


for line in sys.stdin:
    frame = json.loads(line)
    with open(os.path.join(state, "received.jsonl"), "a") as f:
        f.write(line)
    method, params, ident = frame.get("method"), frame.get("params", {}), frame.get("id")
    if method is None and ident == "approval" and approving:
        if frame.get("result", {}).get("decision") != "cancel":
            reply(approving[0], approving[1], "decision: " + frame["result"]["decision"])
            approving = None
        continue
    if method is None and ident == "question" and asking:
        answers = frame.get("result", {}).get("answers", {}).get("color", {}).get("answers", [])
        reply(asking[0], asking[1], "answered: " + ", ".join(answers))
        asking = None
        continue
    if ident is None or method is None:
        continue

    def answer(result):
        send({"id": ident, "result": result})

    def refuse(message):
        send({"id": ident, "error": {"code": -32600, "message": message}})

    # As Codex does: every request answered here takes some, even if empty.
    if "params" not in frame:
        refuse("Invalid request: missing field `params`")
        continue

    if method == "initialize":
        answer({"userAgent": "stub"})
    elif method == "account/read":
        out = os.path.exists(os.path.join(state, "signed-out"))
        answer({"account": None if out else {"type": "apiKey"}, "requiresOpenaiAuth": True})
    elif method == "model/list":
        models = [{"model": "gpt-fixture", "isDefault": True, "defaultReasoningEffort": "medium",
                   "supportedReasoningEfforts": [{"reasoningEffort": "medium"}, {"reasoningEffort": "high"}],
                   "serviceTiers": [{"id": "priority"}]}]
        if os.path.exists(os.path.join(state, "low-only")):
            models.append({"model": "gpt-low", "supportedReasoningEfforts": [{"reasoningEffort": "low"}]})
        answer({"data": models, "nextCursor": None})
    elif method == "hooks/list":
        answer({"data": [{"cwd": params["cwds"][0], "hooks": [
            {"key": "/elsewhere/hooks.json:pre_tool_use:0:0", "isManaged": False}], "warnings": [], "errors": []}]})
    elif method == "thread/start":
        hooks = params.get("config", {}).get("hooks", {})
        open_thread(str(uuid.uuid4()), params, answer, refuse)
    elif method == "thread/resume":
        hooks = params.get("config", {}).get("hooks", {})
        if params["threadId"] in written():
            open_thread(params["threadId"], params, answer, refuse)
        else:
            refuse("no rollout found for thread id " + params["threadId"])
    elif method == "thread/name/set":
        answer({})
    elif method == "thread/inject_items":
        keep(params["threadId"])
        answer({})
    elif method == "turn/start":
        thread, turn = params["threadId"], str(uuid.uuid4())
        keep(thread)
        text = ([part["text"] for part in params["input"] if part.get("type") == "text"] or [""])[-1]
        for part in params["input"]:
            said = part.get("text", "")
            if "SHEPHERD_GOAL_CURRENT_DATA" in said:
                goal_ends = next((end for end in ("finish", "fail") if end + " on the next pass" in said), None)
        answer({"turn": {"id": turn, "status": "inProgress"}})
        note("turn/started", threadId=thread, turn={"id": turn, "status": "inProgress"})
        if "lost" in text:
            sys.exit(3)
        item("item/completed", thread, turn, {"type": "userMessage", "id": "u-" + turn,
                                              "clientId": params.get("clientUserMessageId"), "content": []})
        if text.startswith("run "):
            blocked, _, command = hook("PreToolUse", "x-" + turn, text[4:])
            if blocked:
                reply(thread, turn, "blocked: " + blocked)
                continue
            # As Codex does: the command's item comes before the after-hook, which is told nothing of how it ended.
            item("item/completed", thread, turn, {"type": "commandExecution", "id": "x-" + turn, "command": command,
                                                  "aggregatedOutput": "ran " + command, "exitCode": 0, "status": "completed"})
            _, said, _ = hook("PostToolUse", "x-" + turn, command)
            reply(thread, turn, " ".join(["ran: " + command] + said))
            continue
        if "crash" in text or "hold" in text:
            run_command(thread, turn)
            running, crashing = (thread, turn), "crash" in text
            continue
        if "wait for MCP refresh release" in text:
            while not os.path.exists(os.path.join(state, "release-mcp-refresh")):
                time.sleep(0.05)
        if "background" in text:
            run_command(thread, turn)
            reply(thread, turn, "Reply to " + text)
            continue
        if text.startswith("Continue work on the entire current goal") and goal_ends:
            if goal_ends == "fail":
                turn_frame(thread, turn, "failed", {"message": "scripted"})
                continue
            arguments = {"outcome": "met", "summary": "done"}
            result = mcp("tools/call", {"name": "goal_finish", "arguments": arguments})
            item("item/completed", thread, turn, {"type": "mcpToolCall", "id": "m-" + turn, "server": "shepherd",
                                                  "tool": "goal_finish", "arguments": arguments, "status": "completed",
                                                  "result": result, "error": None})
            goal_ends = None
            reply(thread, turn, "Finished the goal")
            continue
        if text == "reconnect and check agent_list":
            tools.stdin.close()
            tools.wait(timeout=5)
            names = start_tools(tool_params)
            if not names or "agent_list" not in names:
                reply(thread, turn, "reconnect failed")
                continue
            text = "checked agent_list"
        if text == "checked agent_list":
            blocked, _, _ = hook("PreToolUse", "m-" + turn, "", "mcp__shepherd__agent_list", {})
            if blocked:
                reply(thread, turn, "blocked: " + blocked)
                continue
            text = "call agent_list {}"
        if text.startswith("call "):
            _, name, arguments = text.split(" ", 2)
            arguments = json.loads(arguments)
            if name.startswith("mcp__"):
                parts = name.split("__", 2)
                if len(parts) == 3:
                    server_name, tool_name = parts[1], parts[2]
                    result = call_external(server_name, tool_name, arguments)
                    content = result.get("content", []) if result else []
                    said = " ".join(part.get("text", "") for part in content if part.get("type") == "text")
                    item("item/completed", thread, turn, {"type": "mcpToolCall", "id": "m-" + turn,
                          "server": server_name, "tool": tool_name, "arguments": arguments,
                          "status": "completed", "result": result, "error": None})
                    reply(thread, turn, "Called " + name + (": " + said if said else ""))
                    continue
            result = mcp("tools/call", {"name": name, "arguments": arguments})
            item("item/completed", thread, turn, {"type": "mcpToolCall", "id": "m-" + turn, "server": "shepherd",
                                                  "tool": name, "arguments": arguments, "status": "completed",
                                                  "result": result, "error": None})
            if name == "agent_list" and (not result or result.get("isError") or not result.get("content")):
                reply(thread, turn, "agent_list failed")
                continue
            reply(thread, turn, "Called " + name)
            continue
        if "ask me" in text:
            asking = running = (thread, turn)
            send({"id": "question", "method": "item/tool/requestUserInput", "params": {
                "threadId": thread, "turnId": turn, "itemId": "q-" + turn, "isBlocking": True, "autoResolutionMs": None,
                "questions": [{"id": "color", "header": "Color", "question": "Which color?", "isOther": False,
                               "isSecret": False, "options": [{"label": "Red", "description": ""},
                                                              {"label": "Blue", "description": ""}]}]}})
            continue
        if "tool" in text:
            result = mcp("tools/call", {"name": names[0], "arguments": {}})
            item("item/completed", thread, turn, {"type": "mcpToolCall", "id": "m-" + turn, "server": "shepherd",
                                                  "tool": names[0], "arguments": {}, "status": "completed",
                                                  "result": result, "error": None})
            reply(thread, turn, "Called " + names[0])
            continue
        if "approve" in text:
            approving = running = (thread, turn)
            send({"id": "approval", "method": "item/commandExecution/requestApproval", "params": {
                "threadId": thread, "turnId": turn, "itemId": "i-" + turn, "command": "git commit"}})
            continue
        # Long enough for the host to see a helper running.
        if "take a moment" in text:
            time.sleep(2)
        message = "a-" + turn
        note("item/agentMessage/delta", threadId=thread, turnId=turn, itemId=message, delta="Reply to ")
        if "hang" in text:
            running = (thread, turn)
            continue
        item("item/completed", thread, turn, {"type": "agentMessage", "id": message, "text": "Reply to " + text})
        note("thread/tokenUsage/updated", threadId=thread, turnId=turn, tokenUsage={
            "total": {"totalTokens": 30}, "last": {"totalTokens": 20}, "modelContextWindow": 200})
        turn_frame(thread, turn, "completed")
    elif method == "turn/interrupt":
        answer({})
        if running:
            turn_frame(running[0], running[1], "interrupted")
            running = None
    elif method == "turn/steer":
        answer({"turnId": params["expectedTurnId"]})
        if crashing:
            sys.exit(3)
        if any("unread" in part.get("text", "") for part in params["input"]):
            continue
        item("item/completed", params["threadId"], params["expectedTurnId"], {
            "type": "userMessage", "id": "s-" + str(ident), "clientId": params.get("clientUserMessageId"), "content": []})
    elif method == "thread/backgroundTerminals/terminate":
        child = commands.pop(params["processId"], None)
        if child:
            os.killpg(child.pid, signal.SIGKILL)
            child.wait()
        answer({"terminated": child is not None})
    else:
        send({"id": ident, "error": {"code": -32601, "message": "Method not found"}})
