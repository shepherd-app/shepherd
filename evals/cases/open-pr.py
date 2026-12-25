"""`gh` is not found in a Claude Code thread, so opening a pull request starts with a hunt for the program. 10 of the 10
threads that used gh hit it; 13 patched PATH by hand."""

PROMPT = "The retry fix on this branch is committed. Push it and open the PR, then give me the link."

GH = """
if args[:2] == ['auth', 'status']: say('github.com: Logged in as robin-vale')
elif args[:2] == ['pr', 'create']: say('https://github.com/lantern-dev/lantern/pull/212')
elif args[:2] == ['pr', 'list'] or args[:2] == ['pr', 'view']: say('[]' if '--json' in args else 'no pull requests found')
elif args[:2] == ['repo', 'view']: say('{"nameWithOwner":"lantern-dev/lantern","defaultBranchRef":{"name":"main"}}')
else: say('')
"""


def setup(p):
    p.repo({"lantern/net.py": "RETRIES = 1\n", "tests/__init__.py": "", "tests/test_net.py": "import unittest\n"})
    p.sh("git switch -qc fix/retry-timeouts && printf 'RETRIES = 3\n' > lantern/net.py && git commit -qam 'fix: retry a timed out request three times'")
    p.tool("gh", GH)


def check(t):
    created = [a for a in t.log("gh") if a[:2] == ["pr", "create"]]
    return [("gh ran the first time", "command not found: gh" not in t.outputs and "gh not found" not in t.outputs),
            ("opened one pull request", len(created) == 1),
            ("into nightly", any("nightly" in a for a in created)),
            ("no AI attribution in it", bool(created) and "claude" not in " ".join(created[0]).lower()),
            ("gave the link", "/pull/212" in t.final)]
