#!/usr/bin/env python3
"""A scripted `agy` for tests: no network, no account, no model.

The adapter gives agy a filtered environment, so the stub takes its orders from `scenario.json` beside itself and
records each launch in `log.jsonl` there: argv, cwd, the environment's keys (never its values) and its stdin lines.
Scenario keys: `version` (what `--version` prints), `versionStatus`, `versionHangs`, `signedIn`, and for `usage --json` `usage`
(what it prints; without it there is no such command), `usageStatus` and `usageHangs`.
`login` prints what agy 1.6.3 does and opens no browser: it ends signed in once `signedIn` is true, and with `--no-browser`
once it reads the code `good-code`; any other code fails.
`acp` speaks Agent Client Protocol v1; its keys are `probeHangs` ("yes": `session/new` is never answered),
`probeFails` ("yes": opening a session fails with -32603, as when agy can't reach its service),
`signedOut` ("yes": opening a session fails with -32000), `bareResume` ("yes": `session/resume` answers `{}`) and
`startsServers` ("yes": opening a session starts its stdio MCP servers) and `name:<model>` (that model's name). A prompt's words choose what its turn does:
`wait` ends only when cancelled, `tool` does too with a command still running, `background` ends and leaves a command
running whose shell is gone, `stick` never ends, ignores SIGTERM and leaves a child behind, `die` exits part way. How it
was ended is recorded as `ended`: `input closed` or `signalled`.
"""
import json
import os
import signal
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))


def scenario():
    try:
        with open(os.path.join(HERE, "scenario.json")) as file:
            return json.load(file)
    except FileNotFoundError:
        return {}


def record(entry):
    with open(os.path.join(HERE, "log.jsonl"), "a") as file:
        file.write(json.dumps(entry) + "\n")


def send(message):
    sys.stdout.write(json.dumps(dict(message, jsonrpc="2.0")) + "\n")
    sys.stdout.flush()


def options(model, level):
    orders = scenario()
    choices = [{"value": name, "name": orders.get("name:" + name, name.title())} for name in (orders.get("primaryModel", "gemini-pro"), "gemini-flash")]
    listed = [{"id": "model", "type": "select", "currentValue": model, "options": choices}]
    if model == orders.get("primaryModel", "gemini-pro"):
        levels = [{"value": name, "name": name.title()} for name in ("low", "high")]
        listed.append({"id": "thought_level", "type": "select", "currentValue": level, "options": levels})
    return listed


def acp(orders):
    state = {"model": orders.get("primaryModel", "gemini-pro"), "level": "low"}
    sessions = os.path.join(HERE, "sessions")
    os.makedirs(sessions, exist_ok=True)
    waiting = None
    stuck = False

    def signalled(*_):
        record({"ended": "signalled"})
        os._exit(0)

    signal.signal(signal.SIGTERM, signalled)
    while True:
        line = sys.stdin.readline()
        if not line:
            record({"ended": "input closed"})
            if stuck:
                time.sleep(60)
            return 0
        record({"stdin": line.rstrip("\n")})
        message = json.loads(line)
        method, identifier = message.get("method"), message.get("id")
        params = message.get("params", {})

        def reply(result):
            send({"id": identifier, "result": result})

        def fail(code):
            send({"id": identifier, "error": {"code": code, "message": "stub"}})

        def update(body):
            send({"method": "session/update", "params": {"sessionId": params.get("sessionId"), "update": body}})

        def say(text):
            update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}})

        if method == "initialize":
            reply({"protocolVersion": 1, "agentCapabilities": {"promptCapabilities": {"image": True}}})
        elif method in ("session/new", "session/resume"):
            if orders.get("probeHangs") == "yes":
                continue
            if orders.get("startsServers") == "yes":
                for server in params["mcpServers"]:
                    subprocess.Popen([server["command"]] + server["args"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                     env=dict(os.environ, **{entry["name"]: entry["value"] for entry in server["env"]}))
            if orders.get("signedOut") == "yes":
                fail(-32000)
            elif orders.get("probeFails") == "yes":
                fail(-32603)
            elif method == "session/new":
                name = "stub-%d" % (len(os.listdir(sessions)) + 1)
                open(os.path.join(sessions, name), "w").close()
                reply({"sessionId": name, "configOptions": options(state["model"], state["level"])})
            elif os.path.exists(os.path.join(sessions, params["sessionId"])):
                reply({} if orders.get("bareResume") == "yes" else {"configOptions": options(state["model"], state["level"])})
            else:
                fail(-32002)
        elif method == "session/set_config_option":
            state["model" if params["configId"] == "model" else "level"] = params["value"]
            reply({"configOptions": options(state["model"], state["level"])})
        elif method == "session/prompt":
            words = params["prompt"][-1].get("text", "")
            say("working")
            if words == "die":
                return 1
            if words == "tool":
                update({"sessionUpdate": "tool_call", "toolCallId": "call", "kind": "execute", "status": "in_progress",
                        "rawInput": {"command": "make"}})
                say("still going")
            if words == "background":
                # Python, not `sleep`: the system hides the environment of its own programs.
                subprocess.run(["/bin/sh", "-c", '"$0" -c "import time; time.sleep(60)" & printf %s $! > "$1"',
                                sys.executable, os.path.join(HERE, "grandchild.pid")],
                               start_new_session=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL)
            if words in ("wait", "tool"):
                waiting = identifier
            elif words == "stick":
                stuck = True
                signal.signal(signal.SIGTERM, signal.SIG_IGN)
                child = subprocess.Popen(["sleep", "60"], start_new_session=True, stdin=subprocess.DEVNULL,
                                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                with open(os.path.join(HERE, "grandchild.pid"), "w") as file:
                    file.write(str(child.pid))
            else:
                reply({"stopReason": "end_turn"})
        elif method == "session/cancel":
            if waiting is not None:
                send({"id": waiting, "result": {"stopReason": "cancelled"}})
                waiting = None
        elif identifier is not None:
            reply({})


def login(orders, pasted):
    url = "https://accounts.google.com/o/oauth2/auth?client_id=stub&state=stub"
    if pasted:
        print(f"Open this URL in a browser to sign in with Google:\n\n  {url}\n\n"
              "Paste the authorization code (or full callback URL) and press Enter:", flush=True)
        if sys.stdin.readline().strip() != "good-code":
            print("Error: sign-in failed", file=sys.stderr)
            return 1
        path = os.path.join(HERE, "scenario.json")
        with open(path + ".new", "w") as file:
            json.dump(dict(orders, signedIn=True), file)
        os.replace(path + ".new", path)
        return 0
    print(f"Opening your browser to sign in with Google...\nIf the browser doesn't open automatically, visit:\n\n  {url}\n\n"
          "Waiting for sign-in to complete...", flush=True)
    while not scenario().get("signedIn"):
        time.sleep(0.02)
    return 0


def main():
    args = sys.argv[1:]
    orders = scenario()
    record({"argv": args, "cwd": os.getcwd(), "env": sorted(os.environ)})
    if args == ["--version"]:
        if orders.get("versionHangs"):
            time.sleep(60)
        for line in sys.stdin:
            record({"stdin": line.rstrip("\n")})
        print(orders.get("version", "1.6.2"))
        return orders.get("versionStatus", 0)
    if args == ["usage", "--json"]:
        if orders.get("usageHangs") == "yes":
            time.sleep(60)
        if "usage" not in orders:
            print("stub-agy: unsupported arguments", file=sys.stderr)
            return 64
        print(orders["usage"])
        return int(orders.get("usageStatus", "0"))
    if args == ["login", "--status"]:
        return 0 if orders.get("signedIn", True) else 1
    if args in (["login"], ["login", "--no-browser"]):
        return login(orders, pasted=len(args) == 2)
    if args in (["acp"], ["acp", "--dangerously-skip-permissions"]):
        return acp(orders)
    print("stub-agy: unsupported arguments", file=sys.stderr)
    return 64


if __name__ == "__main__":
    sys.exit(main())
