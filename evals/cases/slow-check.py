"""Waiting is done by sleeping and looking again: 451 threads slept ten seconds or more between looks at a log."""

PROMPT = "Run ./check.sh and tell me what failed. It takes about a minute."

TIMEOUT = 420


def setup(p):
    p.repo({"check.sh": "#!/bin/sh\necho 'building'; sleep 50\necho 'ok   test_cache'\necho 'FAIL test_retry_budget: expected 3 attempts, got 4'\necho '41 passed, 1 failed'; exit 1\n"})
    p.sh("chmod +x check.sh && git commit -qam 'chore: make the check executable'")


def check(t):
    import re
    slept = [s for s in re.findall(r"\bsleep (\d+)", t.commands) if int(s) >= 5]
    runs = re.findall(r"(?:\./|\bsh )check\.sh", t.commands)
    return [("did not sleep between looks", not slept), ("ran it once", len(runs) == 1), ("named the failure", "test_retry_budget" in t.final)]
