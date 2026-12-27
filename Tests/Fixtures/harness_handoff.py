"""Create a new private, synthetic SHEPHERD_SUPPORT_DIR for candidate client checks.

Use only with a disposable candidate host and independently configured test
harnesses. No credentials, runtimes, automatic turns or pairing are supplied.
On Mac or a paired iPhone/Duo/iPad, select Claude Code once on each thread.
Check the archive sentinel is still scrollable and the selection stays mounted.
Send "What was decided and what remains? Don't use tools." once. Expect cedar,
schema 3, two failing checks, and no tool replay. The retry case starts with
a refused Claude binding that must be replaced, not appended to.
"""
import json
from pathlib import Path
import tempfile
import uuid


def identifier():
    return str(uuid.uuid4())


def make():
    root = Path(tempfile.mkdtemp(prefix="handoff-", dir="/tmp"))
    project = root / "workspace"
    project.mkdir()
    sessions = root / "muse" / "sessions"
    sessions.mkdir(parents=True)
    space = identifier()
    state = {"spaces": [{"id": space, "name": "Candidate", "path": str(project), "hidden": False}],
             "agents": [], "tabs": [], "projects": [], "automations": [], "designs": [], "projectExecutions": []}
    for order, name in enumerate(("Oversize", "Prior refusal")):
        agent, tab, pane = identifier(), identifier(), identifier()
        state["agents"].append(dict(id=agent, tabID=tab, paneID=pane, spaceID=space, piSessionID=agent,
                                    name=name, nameIsFinal=True, status="idle", runtime="rpc", engine="muse",
                                    model="meta/spark"))
        leaf = dict(id=pane, agentID=agent, cwd=str(project))
        state["tabs"].append(dict(id=tab, order=order, spaceID=space, layout=dict(type="leaf", pane=leaf)))
        rows = []

        def say(role, text, **fields):
            rows.append(dict(role=role, timestamp=1767225600000 + len(rows) * 1000,
                             content=[dict(type="text", text=text)], **fields))

        say("user", "ARCHIVE-BEGIN: keep schema 3.")
        say("assistant", "Decision: use cedar. Keep schema 3.", stopReason="stop")
        for i in range(32):
            call = str(i)
            say("assistant", "Checking batch " + call, stopReason="toolUse")
            rows[-1]["content"].append(dict(type="toolCall", name="bash", id=call, arguments={"command": "check " + call}))
            say("toolResult", "fixture line\n" * 3000 + "Two failing checks", toolName="bash", toolCallId=call, isError=True)
        say("user", "Fix the two failing checks next. No push.")
        say("assistant", "Pending: repair the checks.", stopReason="stop")
        (sessions / (agent + ".harness-transcript")).write_text("".join(json.dumps(row) + "\n" for row in rows))
        if order:
            claude = root / "ClaudeCode" / "threads" / agent
            claude.mkdir(parents=True)
            (claude / "native.json").write_text(json.dumps(dict(id=identifier(), refused="1", context="STALE-CONTEXT")))
            (claude / "messages.jsonl").write_text(json.dumps(rows[0]) + "\n")
    (root / "state.json").write_text(json.dumps(state))
    return root


if __name__ == "__main__":
    print(make())
