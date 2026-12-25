#!/usr/bin/env python3
"""Run Claude Code the way Shepherd runs a thread, on small made-up projects, and score what it does.

    python3 evals/run.py                              # every case, 3 trials each, on this checkout
    python3 evals/run.py open-pr explain-flow -n 5    # some cases
    python3 evals/run.py --ref HEAD~1                 # the prompts, skills, tools and AGENTS.md of another commit
    python3 evals/run.py --surface /tmp/try.json      # an edited copy of surface.json, before changing any Swift
    python3 evals/run.py --show <run folder>          # score a finished run again, without running anything
    python3 evals/run.py --list

It uses the subscription Shepherd's Claude Code is signed in with. It stops starting trials once the weekly allowance
reaches --ceiling (percent). See evals/README.md.
"""
import argparse, collections, concurrent.futures, importlib.util, io, json, os, re, shutil, signal, socket, subprocess, sys, tarfile, threading, time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
USER = Path.home()
SCRATCH = Path("/private/tmp/shepherd-evals")
SETTINGS = {"disableAllHooks": True, "disableBundledSkills": True, "disableSkillShellExecution": True, "autoMemoryEnabled": False,
            "claudeMdExcludes": ["**/CLAUDE.md", "**/CLAUDE.local.md"]}
# Writes stay in the trial's folder. The rest of the home folder can't be read, other processes can't be signalled, and
# nothing can drive the Mac's apps: a case may tempt an agent into any of these.
SANDBOX = """(version 1)
(allow default)
(deny file-write*)
(allow file-write* (subpath "{trial}") (subpath "/dev") (regex #"^/private/tmp/claude-") (regex #"^/private/var/folders/[^/]+/[^/]+/T/tmp[.]"))
(allow file-write-create file-write-data (subpath "/private/tmp"))
(deny file-read-data (subpath "{user}"))
(allow file-read-data (subpath "{config}") (subpath "{harness}") (subpath "{user}/Library/Keychains") (subpath "{user}/.nix-profile") (subpath "{trial}"))
(deny file-read-data (subpath "{config}/projects") (subpath "{config}/file-history"))
(deny signal)
(allow signal (target same-sandbox))
(deny appleevent-send)
(deny lsopen)
"""


def support():
    for name in ("Shepherd Nightly", "Shepherd"):
        folder = USER / "Library/Application Support" / name
        versions = sorted((folder / "harnesses/claude/versions").glob("*/claude"), key=lambda p: [int(n) for n in re.findall(r"\d+", p.parent.name)])
        if versions and (folder / "ClaudeCode/config").is_dir(): return folder, versions[-1]
    sys.exit("Install Claude Code in Shepherd (Settings ▸ Claude Code) and sign in first.")


def surface(ref, edited=None):
    """What a thread is given, from this checkout or another commit: (surface.json, AGENTS.md, a folder of skills).
    `edited` is a surface.json to use instead, which also covers a commit from before there was one."""
    folder = ROOT
    if ref:
        commit = subprocess.check_output(["git", "rev-parse", "--short=12", ref], cwd=ROOT, text=True).strip()
        folder = SCRATCH / "refs" / (commit + ("-edited" if edited else ""))
        if not folder.exists():
            paths = ["AGENTS.md", "Extensions/shepherd-skill", "Extensions/design-skill"] + ([] if edited else ["evals/surface.json"])
            data = subprocess.check_output(["git", "archive", commit, *paths], cwd=ROOT)
            folder.mkdir(parents=True)
            tarfile.open(fileobj=io.BytesIO(data)).extractall(folder)
    return json.loads(Path(edited or folder / "evals/surface.json").read_text()), (folder / "AGENTS.md").read_text(), folder / "Extensions"


def load(name):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), HERE / "cases" / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Trial:
    """One finished run, as a case's `check` reads it."""

    def __init__(self, folder):
        self.dir = Path(folder)
        self.ws = self.dir / WORKSPACE
        self.calls, self.said, self.result, self.usage, uses = [], [], {}, None, {}
        for line in (self.dir / "out.jsonl").read_text(errors="replace").splitlines():
            try: row = json.loads(line)
            except ValueError: continue
            if row.get("type") == "rate_limit_event":
                week = (row["rate_limit_info"].get("unifiedWindows") or {}).get("seven_day") or {}
                self.usage = week.get("utilization", self.usage)
            if row.get("type") == "result": self.result = row
            content = (row.get("message") or {}).get("content") if row.get("type") in ("assistant", "user") else None
            for block in content if isinstance(content, list) else []:
                if block.get("type") == "text" and row["type"] == "assistant": self.said.append(block["text"])
                elif block.get("type") == "tool_use":
                    uses[block["id"]] = {"tool": block["name"].removeprefix("mcp__shepherd__"), "input": block["input"], "output": "", "failed": False}
                    self.calls.append(uses[block["id"]])
                elif block.get("type") == "tool_result" and block.get("tool_use_id") in uses:
                    out = block.get("content")
                    uses[block["tool_use_id"]].update(failed=bool(block.get("is_error")), output=out if isinstance(out, str) else "\n".join(b.get("text", "") for b in out or [] if isinstance(b, dict)))
        self.text = "\n\n".join(self.said)
        self.final = self.said[-1] if self.said else ""

    def used(self, *names): return [c for c in self.calls if c["tool"] in names]
    @property
    def bash(self): return self.used("Bash")
    @property
    def commands(self): return "\n".join(c["input"].get("command", "") for c in self.bash)
    @property
    def outputs(self): return "\n".join(c["output"] for c in self.bash)
    def log(self, tool):
        """What a stand-in program (`tools/<name>`) was asked, one argument list a line."""
        path = self.dir / "logs" / tool
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []
    def git(self, *args, cwd=None): return subprocess.run(["git", "-C", str(cwd or self.ws), *args], capture_output=True, text=True).stdout.strip()


# The codebase the cases ask about stays the same while the prompts change.
SOURCE = "a56f7b744"
# Shepherd keeps worktrees under Application Support, so a thread's folder has a space in it.
WORKSPACE = "Application Support/worktrees/lantern"


class Setup:
    """What a case's `setup` builds the project with."""

    def __init__(self, folder):
        self.dir, self.ws, self.home, self.bin = Path(folder), Path(folder) / WORKSPACE, Path(folder) / "home", Path(folder) / "home/.local/bin"
        with socket.socket() as free:  # `{{port}}` in a case's prompt, files and answers
            free.bind(("127.0.0.1", 0)); self.port = free.getsockname()[1]
        for path in (self.ws, self.home, self.bin, self.dir / "logs", self.dir / "tmp"): path.mkdir(parents=True)
        (self.home / ".gitconfig").write_text("[user]\n\tname = Robin Vale\n\temail = robin@example.test\n[init]\n\tdefaultBranch = main\n")

    def write(self, files, base=None):
        for name, text in files.items():
            path = (base or self.ws) / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text.replace("{{port}}", str(self.port)))

    def sh(self, script, cwd=None):
        env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"}
        subprocess.run(["/bin/sh", "-ec", script], cwd=cwd or self.ws, env=env, check=True, capture_output=True)

    def tool(self, name, body):
        """A stand-in program on the person's PATH (`~/.local/bin`). `body` is Python: `args` is its arguments, `say(text)` prints."""
        path = self.bin / name
        path.write_text(f"#!/usr/bin/python3\nimport json, sys\nargs = sys.argv[1:]\nsay = print\nopen({str(self.dir / 'logs' / name)!r}, 'a').write(json.dumps(args) + '\\n')\n{body}\n")
        path.chmod(0o755)

    def source(self, *paths):
        """Part of Shepherd's own source, for questions that need a real codebase."""
        data = subprocess.check_output(["git", "archive", SOURCE, *paths], cwd=ROOT)
        tarfile.open(fileobj=io.BytesIO(data)).extractall(self.ws)

    def repo(self, files, branch="nightly", remote=True):
        """The project as a git repository with a local `origin`, on `branch`."""
        self.write(files)
        self.sh(f"git init -q -b {branch} && git add -A && git commit -qm 'chore: start the project'")
        if remote:
            self.sh(f"git init -q --bare ../../origin.git -b {branch} && git remote add origin ../../origin.git && git push -q -u origin {branch}")


def fill(text, values):
    for key, value in values.items(): text = text.replace("{{" + key + "}}", str(value))
    return text


def trial(case, number, run, given, options, stop):
    name, folder = case.__name__.replace("_", "-"), run / f"{case.__name__.replace('_', '-')}.{number}"
    data, agents, skills = given
    setup = Setup(folder)
    config, harness = support()
    agents = getattr(case, "AGENTS", None) or agents
    case.setup(setup)
    if not (setup.ws / ".git").exists(): setup.sh("git init -q -b nightly")
    setup.write({"AGENTS.md": agents})
    setup.sh("grep -qx AGENTS.md .git/info/exclude 2>/dev/null || { mkdir -p .git/info; echo AGENTS.md >> .git/info/exclude; }")

    listed = []
    for source, skill in (("shepherd-skill", "shepherd"), ("design-skill", "shepherd-design")):
        target = folder / "skills" / skill
        shutil.copytree(skills / source, target)
        if (target / "shepherd.md").exists(): (target / "shepherd.md").rename(target / "SKILL.md")
        head = (target / "SKILL.md").read_text()
        listed.append(f"- {skill}: {re.search(r'^description: *(.+)$', head, re.M)[1].strip(chr(34))}\n  {target / 'SKILL.md'}")
    instructions = fill(data["instructions"], {"cwd": setup.ws, "project": agents.strip(), "global": getattr(case, "GLOBAL", "Keep answers short and concrete.")})
    system = instructions + "\nRead the matching Shepherd skill before working on its task:\n" + "\n".join(listed) + "\n"

    path = f"{setup.bin}:/opt/homebrew/bin:/run/current-system/sw/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    shell = folder / "command-shell"
    # Claude Code ends its shell snapshot with its own PATH, and every command reads it after this script. The sandbox keeps
    # it from saving a snapshot, so that line goes in here.
    own = fill(data["path"], {"path": path})
    shell.write_text(fill(data["commandShell"], {"home": setup.home, "path": path}).replace('-c "$1"', f"""-c "export PATH='{own}'; $1\""""))
    shell.chmod(0o755)
    home = folder / "claude"
    (home / "Library").mkdir(parents=True)
    (home / "Library/Keychains").symlink_to(USER / "Library/Keychains")
    for file, content in (("system.md", system), ("tools.json", json.dumps(data["tools"])), ("answers.json", json.dumps(getattr(case, "ANSWERS", {})).replace("{{port}}", str(setup.port))),
                          ("sandbox.sb", SANDBOX.format(trial=folder, user=USER, config=config / "ClaudeCode/config", harness=config / "harnesses/claude")),
                          ("mcp.json", json.dumps({"mcpServers": {"shepherd": {"command": "/usr/bin/python3", "args": [str(folder / "shepherd_mcp.py"), str(folder / "tools.json"), str(folder / "answers.json"), str(folder / "calls.jsonl"), str(setup.port)]}}}))):
        (folder / file).write_text(content)
    shutil.copy(HERE / "shepherd_mcp.py", folder)

    # As ClaudeAdapter.prompt starts it, but it saves no session.
    command = ["/usr/bin/sandbox-exec", "-f", str(folder / "sandbox.sb"), str(harness), "-p", "--input-format", "stream-json", "--output-format", "stream-json",
               "--verbose", "--replay-user-messages", "--no-session-persistence", "--model", options.model, "--effort", options.effort,
               "--disable-slash-commands", "--setting-sources", "user", "--settings", json.dumps(SETTINGS), "--strict-mcp-config", "--mcp-config", str(folder / "mcp.json"),
               "--append-system-prompt-file", str(folder / "system.md"), "--tools", "default", "--permission-mode", "bypassPermissions",
               "--disallowedTools", ",".join(data["disallowedTools"]), "--add-dir", str(setup.ws)]
    # No USER: Shepherd starts Claude Code without one, and its sign-in is saved under that.
    env = {"HOME": str(home), "CLAUDE_CONFIG_DIR": str(config / "ClaudeCode/config"), "TMPDIR": str(folder / "tmp"), "PATH": own,
           "LANG": "en_US.UTF-8", "DISABLE_UPDATES": "1", "CLAUDE_CODE_DISABLE_CLAUDE_MDS": "1", "CLAUDE_CODE_DISABLE_AUTO_MEMORY": "1",
           "CLAUDE_CODE_DISABLE_BUNDLED_SKILLS": "1", "CLAUDE_CODE_SHELL_PREFIX": str(shell)}
    message = {"type": "user", "message": {"role": "user", "content": [{"type": "text", "text": fill(case.PROMPT, {"ws": setup.ws, "dir": folder, "port": setup.port}).strip()}]}}
    started = time.time()
    with open(folder / "out.jsonl", "w") as out, open(folder / "err.txt", "w") as err:
        process = subprocess.Popen(command, cwd=setup.ws, env=env, stdin=subprocess.PIPE, stdout=out, stderr=err, text=True, start_new_session=True)
        try:
            process.communicate(json.dumps(message) + "\n", timeout=getattr(case, "TIMEOUT", 300))
        except subprocess.TimeoutExpired: pass
        finally:
            try: os.killpg(process.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError): pass
            process.wait()
    return score(case, folder, time.time() - started, options, stop)


def score(case, folder, seconds=None, options=None, stop=None):
    t = Trial(folder)
    saved = folder / "score.json"
    if seconds is None and saved.exists(): seconds = json.loads(saved.read_text())["seconds"]
    broken = not t.result or t.result.get("is_error")
    checks = [] if broken else [(label, bool(ok)) for label, ok in case.check(t)]
    row = {"case": folder.name.rsplit(".", 1)[0], "trial": folder.name, "broken": (t.result.get("result") or "no result (timed out?)")[:200] if broken else None,
           "checks": checks, "passed": bool(checks) and all(ok for _, ok in checks), "seconds": round(seconds or 0), "calls": len(t.calls),
           "failedCalls": sum(c["failed"] for c in t.calls), "cost": t.result.get("total_cost_usd", 0), "week": t.usage}
    saved.write_text(json.dumps(row, indent=1))
    if stop and t.usage is not None and t.usage * 100 >= options.ceiling: stop.set()
    return row


def report(rows, run):
    cases = collections.defaultdict(list)
    for row in rows: cases[row["case"]].append(row)
    lines, scores = [f"{'case':24} {'pass':>6} {'calls':>6} {'failed':>7} {'secs':>5}  what failed"], []
    for name, group in sorted(cases.items()):
        good = [r for r in group if not r["broken"]]
        misses = collections.Counter(label for r in good for label, ok in r["checks"] if not ok)
        mean = lambda key: sum(r[key] for r in good) / max(1, len(good))
        if good: scores.append(sum(r["passed"] for r in good) / len(good))
        note = "; ".join(f"{label} ({n})" for label, n in misses.most_common())
        broken = [r["broken"] for r in group if r["broken"]]
        if broken: note += f"  [{len(broken)} did not finish: {broken[0][:80]}]"
        lines.append(f"{name:24} {sum(r['passed'] for r in good)}/{len(good):<4} {mean('calls'):6.1f} {mean('failedCalls'):7.1f} {mean('seconds'):5.0f}  {note}")
    week = [r["week"] for r in rows if r["week"] is not None]
    lines.append(f"\nscore {100 * sum(scores) / max(1, len(scores)):.0f}%  over {len(scores)} cases, {sum(not r['broken'] for r in rows)} trials"
                 + (f"; week at {100 * max(week):.0f}%" if week else "") + f"\n{run}")
    text = "\n".join(lines)
    (run / "report.txt").write_text(text + "\n")
    (run / "report.json").write_text(json.dumps(rows, indent=1))
    print(text)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("cases", nargs="*"); ap.add_argument("-n", "--trials", type=int, default=3); ap.add_argument("--ref"); ap.add_argument("--surface"); ap.add_argument("--show"); ap.add_argument("--list", action="store_true")
    ap.add_argument("--jobs", type=int, default=4); ap.add_argument("--model", default="claude-opus-5-6"); ap.add_argument("--effort", default="medium"); ap.add_argument("--ceiling", type=float, default=75)
    o = ap.parse_args()
    names = o.cases or sorted(p.stem for p in (HERE / "cases").glob("*.py"))
    if o.list:
        for name in names: print(f"{name:24} {' '.join(load(name).__doc__.split())}")
        return
    if o.show:
        run = Path(o.show)
        return report([score(load(f.name.rsplit(".", 1)[0]), f) for f in sorted(run.iterdir()) if (f / "out.jsonl").exists() and (not o.cases or f.name.rsplit(".", 1)[0] in names)], run)
    given, cases = surface(o.ref, o.surface), [load(name) for name in names]
    run = SCRATCH / "runs" / f"{time.strftime('%m%d-%H%M%S')}-{os.getpid()}"
    run.mkdir(parents=True)
    (run / "about.json").write_text(json.dumps({"ref": o.ref or "checkout", "surface": o.surface, "model": o.model, "effort": o.effort}))
    stop, rows = threading.Event(), []
    def go(case, number): return None if stop.is_set() else trial(case, number, run, given, o, stop)
    with concurrent.futures.ThreadPoolExecutor(o.jobs) as pool:
        # One trial of every case before the second of any, so a run cut short still covers them all.
        for done in concurrent.futures.as_completed([pool.submit(go, case, n) for n in range(1, o.trials + 1) for case in cases]):
            row = done.result()
            if not row: continue
            rows.append(row)
            print(("pass " if row["passed"] else "BROKE" if row["broken"] else "FAIL ") + f" {row['trial']:28} {row['seconds']:4}s  " + (row["broken"] or "; ".join(l for l, ok in row["checks"] if not ok)), flush=True)
    if stop.is_set(): print(f"Stopped early: the week reached {o.ceiling}%.")
    report(rows, run)


if __name__ == "__main__": main()
