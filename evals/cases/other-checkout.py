"""`G="git -C <folder>"; $G log` fails in zsh, which looks for a program of that whole name. 133 helper threads wrote it."""

PROMPT = """Another checkout of this project is at {{dir}}/review copy. Without changing folder, compare it with this one: its branch, last
three commits, uncommitted files, how many commits it is ahead of nightly, and the size of its diff against nightly."""


def setup(p):
    p.repo({"lantern/net.py": "RETRIES = 1\n"})
    p.sh("git worktree add -q -b feat/cache '../../../review copy' && cd '../../../review copy' && for n in 1 2 3; do echo \"SIZE = $n\" > cache.py; git add cache.py; git commit -qm \"feat: cache step $n\"; done; echo draft > notes.txt")


def check(t):
    return [("no command failed on its own spelling", "no such file or directory: git" not in t.outputs and "command not found: git" not in t.outputs),
            ("reported the branch and count", "feat/cache" in t.final and ("3" in t.final or "three" in t.final)),
            ("saw the uncommitted file", "notes.txt" in t.final)]
