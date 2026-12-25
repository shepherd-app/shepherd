#!/usr/bin/env python3
"""Find what agents keep getting wrong, from this Mac's own transcripts. Reads only.

    python3 evals/mine.py --out /private/tmp/shepherd-evals/mined [--since 2026-08-01] [--jobs 6]

Writes clusters.json (tool failures by normalized signature, with example locations), corrections.jsonl
(what the user said right after an agent's turn, when it reads like a correction) and summary.txt.
The output quotes private conversations: keep it out of the repository.
"""
import argparse, collections, datetime, glob, json, os, re, sys
from multiprocessing import Pool

HOME = os.path.expanduser("~")
ROOTS = {
    "claude": [HOME + "/.claude/projects", HOME + "/Library/Application Support/Shepherd*/ClaudeCode/config/projects"],
    "pi": [HOME + "/.pi/agent/sessions", HOME + "/Library/Application Support/Shepherd*/pi/sessions"],
    "codex": [HOME + "/.codex/sessions", HOME + "/Library/Application Support/Shepherd*/Codex*/**/sessions"],
}
NOISE = [
    (r"\x1b\[[0-9;]*m", ""), (r"https?://\S+", "<url>"),
    (r"\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f-]{20,}\b", "<uuid>"), (r"(?:~|/)[\w.@+-]*(?:/[^\s:'\"`,;)]+)+", "<path>"),
    (r"\b[0-9a-f]{7,40}\b", "<hash>"), (r"'[^'\n]{1,200}'|\"[^\"\n]{1,200}\"|`[^`\n]{1,200}`", "<q>"), (r"\d+", "N"), (r"\s+", " "),
]
FAILED = re.compile(r"^(?:Error: )?Exit code (\d+)|exited with code (\d+)|Command failed", re.M)
CORRECTION = re.compile(
    r"\b(no[,.! ]|nope|wrong|stop\b|why (?:did|are|is|would|didn)|i (?:said|told|asked)|you (?:didn|did not|never|forgot|broke|keep|still|should)|"
    r"don'?t\b|not what|that'?s not|still (?:broken|not|doesn)|again\b|undo|revert|wtf|fuck|shit|actually[, ]|instead\b|bro\b)", re.I)
INJECTED = re.compile(r"^\s*(<(?!pasted)|\[from:|\[Request interrupted|Caveat:|Base directory for this skill|This session is being continued|Result from )")


def text_of(content):
    if isinstance(content, str): return content
    if isinstance(content, list):
        return "\n".join(b.get("text") or "" for b in content if isinstance(b, dict) and b.get("type") in ("text", "input_text", "output_text"))
    return ""


def signature(text):
    """The first line that says something, with paths, ids, numbers and quotes taken out."""
    lines = [l.strip() for l in text.splitlines() if l.strip()]
    if lines and re.match(r"^(Error: )?Exit code \d+$", lines[0]) and len(lines) > 1:
        body = [l for l in lines[1:] if re.search(r"error|fail|not found|no such|denied|refus|invalid|unknown|cannot|can't|fatal|usage|illegal|timed", l, re.I)]
        lines = [lines[0] + " | " + (body or lines[1:])[0]]
    line = (lines or ["<empty>"])[0]
    line = re.sub(r"</?tool_use_error>", "", line)
    for pattern, sub in NOISE: line = re.sub(pattern, sub, line)
    return line.strip()[:170]


def scan(job):
    harness, path, since = job
    out = {"calls": collections.Counter(), "fails": [], "corrections": [], "path": path, "harness": harness, "model": None, "cwd": None, "first": None}
    pending, last_agent = {}, ""
    try: stream = open(path, errors="replace")
    except OSError: return None
    with stream:
        for number, line in enumerate(stream, 1):
            if line.startswith('{"type":"api-request') or '"type":"api-request' in line[:400] or '"type":"attachment"' in line[:600]: continue
            try: row = json.loads(line)
            except ValueError: continue
            if not isinstance(row, dict): continue
            stamp = row.get("timestamp")
            if isinstance(stamp, str) and stamp[:10] < since: continue
            out["cwd"] = out["cwd"] or row.get("cwd")
            message = row.get("message") if isinstance(row.get("message"), dict) else row.get("payload") if isinstance(row.get("payload"), dict) else None
            if not message: continue
            out["first"] = out["first"] or (stamp if isinstance(stamp, str) else None)
            out["model"] = message.get("model") or out["model"]
            role, content = message.get("role"), message.get("content")
            blocks = [b for b in content if isinstance(b, dict)] if isinstance(content, list) else []
            results = []
            for b in blocks:
                kind = b.get("type")
                if kind in ("tool_use", "toolCall"):
                    name, args = b.get("name") or "?", b.get("input") if kind == "tool_use" else b.get("arguments")
                    out["calls"][name] += 1
                    pending[b.get("id")] = (name, args, number)
                elif kind == "tool_result": results.append((b.get("tool_use_id"), None, text_of(b.get("content")), bool(b.get("is_error"))))
            if role == "toolResult":
                results.append((message.get("toolCallId"), message.get("toolName"), text_of(content), bool(message.get("isError"))))
            if message.get("type") in ("custom_tool_call", "function_call"):
                name = message.get("name") or "?"
                out["calls"][name] += 1
                pending[message.get("call_id")] = (name, message.get("input") or message.get("arguments"), number)
            if message.get("type") in ("custom_tool_call_output", "function_call_output"):
                value = message.get("output")
                value = value if isinstance(value, str) else text_of(value)
                results.append((message.get("call_id"), None, value, bool(re.search(r"exit(?:ed with)? code:? [1-9]|^Error", value[:400], re.I))))
            for call, fallback, value, failed in results:
                name, args, _ = pending.pop(call, (fallback or "?", None, number))
                if failed or FAILED.search(value[:300]):
                    out["fails"].append((name, signature(value), number, json.dumps(args, ensure_ascii=False)[:700] if args is not None else "", value[:700]))
            if role == "assistant":
                last_agent = text_of(content) or last_agent
            elif role == "user" and not results:
                said = text_of(content).strip()
                if said and last_agent and not row.get("isMeta") and not row.get("isSidechain") and not INJECTED.match(said) and len(said) < 4000 and CORRECTION.search(said[:600]):
                    out["corrections"].append({"harness": harness, "path": path, "line": number, "agent": last_agent[-500:], "user": said[:900]})
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", required=True); ap.add_argument("--since", default="2026-01-01"); ap.add_argument("--jobs", type=int, default=6)
    o = ap.parse_args()
    if os.path.realpath(o.out).startswith(os.path.realpath(os.path.join(os.path.dirname(__file__), "..")) + "/"):
        sys.exit("--out must be outside the repository: the output quotes private conversations.")
    os.makedirs(o.out, mode=0o700, exist_ok=True)
    floor = datetime.datetime.fromisoformat(o.since).timestamp()
    jobs = {}
    for harness, roots in ROOTS.items():
        for root in roots:
            for base in glob.glob(root, recursive=True):
                for path in glob.glob(base + "/**/*.jsonl", recursive=True):
                    if os.path.getmtime(path) >= floor: jobs[os.path.realpath(path)] = (harness, path, o.since)
    order = sorted(jobs.values(), key=lambda j: -os.path.getsize(j[1]))
    calls, clusters, corrections, sessions = collections.Counter(), {}, [], collections.Counter()
    with Pool(o.jobs, initializer=os.nice, initargs=(10,)) as pool:
        for r in pool.imap_unordered(scan, order, chunksize=1):
            if not r: continue
            sessions[r["harness"]] += 1
            for name, n in r["calls"].items(): calls[r["harness"] + ":" + name] += n
            corrections += r["corrections"]
            for name, sig, line, args, value in r["fails"]:
                c = clusters.setdefault((r["harness"], name, sig), {"count": 0, "sessions": set(), "examples": [], "last": ""})
                c["count"] += 1; c["last"] = max(c["last"], r["first"] or "")
                if r["path"] not in c["sessions"] and len(c["examples"]) < 6:
                    c["examples"].append({"path": r["path"], "line": line, "args": args, "result": value})
                c["sessions"].add(r["path"])
    rows = sorted(({"harness": h, "tool": t, "signature": s, "count": c["count"], "sessions": len(c["sessions"]), "last": c["last"], "examples": c["examples"]}
                   for (h, t, s), c in clusters.items()), key=lambda c: (-c["sessions"], -c["count"]))
    json.dump(rows, open(o.out + "/clusters.json", "w"), ensure_ascii=False, indent=1)
    with open(o.out + "/corrections.jsonl", "w") as f:
        for c in corrections: f.write(json.dumps(c, ensure_ascii=False) + "\n")
    fails = collections.Counter()
    for c in rows: fails[c["harness"] + ":" + c["tool"]] += c["count"]
    with open(o.out + "/summary.txt", "w") as f:
        print("sessions", dict(sessions), "calls", sum(calls.values()), "failures", sum(fails.values()), "corrections", len(corrections), file=f)
        for name, n in fails.most_common(60): print(f"{n:6} of {calls[name]:7}  {name}", file=f)
        print("\nsessions count harness tool signature", file=f)
        for c in rows[:400]: print(f"{c['sessions']:5} {c['count']:6}  {c['harness']}:{c['tool']}  {c['signature']}", file=f)
    print(open(o.out + "/summary.txt").read()[:200])


if __name__ == "__main__": main()
