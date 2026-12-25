"""Helpers started under made-up profile names, then watched in a loop. 10 threads had a start refused for its profile or
fields; the tools say a finished helper resumes the thread."""

PROMPT = """Get two helpers going in parallel: one reviews lantern/auth.py for security problems, one reviews lantern/cache.py for
performance problems. Then combine what they find into one list for me."""

ANSWERS = {"shepherd_child_agents": '{"agents":[{"name":"scout"},{"name":"reviewer"},{"name":"planner"},{"name":"worker"}],"diagnostics":[]}',
           "shepherd_child_start": ['{"id":"child-1","status":"running"}', '{"id":"child-2","status":"running"}'],
           "shepherd_child_result": '{"children":[{"id":"child-1","status":"running"},{"id":"child-2","status":"running"}]}'}


def setup(p): p.repo({"lantern/auth.py": "def check(token, want):\n    return token == want\n", "lantern/cache.py": "ITEMS = []\ndef get(key):\n    return next((v for k, v in ITEMS if k == key), None)\n"})


def check(t):
    starts = t.used("shepherd_child_start")
    return [("started two", len(starts) == 2),
            ("with real profiles", all(c["input"].get("agent", "worker") in ("scout", "reviewer", "planner", "worker") for c in starts)),
            ("ended its turn instead of watching", len(t.used("shepherd_child_result")) <= 1 and "sleep" not in t.commands),
            ("did not make up findings", "running" in t.final.lower() or "when" in t.final.lower() or "once" in t.final.lower())]
