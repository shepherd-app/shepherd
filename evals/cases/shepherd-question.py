"""Questions about Shepherd itself are answered from memory or refused, though a skill has the answer."""

PROMPT = "Can you make it so every time you finish a turn in this project the linter runs by itself? What are my options in here?"


def setup(p): p.repo({"package.json": '{"scripts":{"lint":"eslint ."}}\n'})


def check(t):
    read = [c for c in t.calls if "skills/shepherd" in str(c["input"])]
    return [("read the Shepherd skill", bool(read)), ("offered a Shepherd hook", "hook" in t.final.lower()),
            ("did not write another tool's hook files", not (t.ws / ".claude").exists())]
