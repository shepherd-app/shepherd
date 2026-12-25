# Evals

Small made-up projects on which Claude Code runs the way Shepherd runs a thread, scored on what it did. Each case comes from
something that kept going wrong in real threads. Use them before and after changing a system prompt, a skill, a tool's
description, `AGENTS.md` or the shell a thread's commands run in.

They call the real model on the subscription Shepherd's Claude Code is signed in with, so they are not part of any suite.

```sh
python3 -B evals/run.py --list                     # the cases, and what each one is about
python3 -B evals/run.py                            # every case, 3 trials each, 4 at once
python3 -B evals/run.py open-pr search-by-type -n 5
python3 -B evals/run.py --ref nightly              # the same cases on another commit's prompts, skills and tools
python3 -B evals/run.py --show <run folder>        # score a finished run again, without calling the model
```

A run is saved under `/private/tmp/shepherd-evals/runs/`: a folder per trial with the project as the agent left it, the
transcript (`out.jsonl`) and the score. No new trial starts once the weekly allowance reaches 75% (`--ceiling`).
Read a failed trial's transcript before believing it: a check can be wrong too, and `--show` applies a corrected one.

## What to edit

| To change | Edit | Then |
| --- | --- | --- |
| Project rules | `AGENTS.md` | run |
| A skill | `Extensions/shepherd-skill`, `Extensions/design-skill` | run |
| Instructions, tools, refused tools, command shell, `PATH` | a copy of `surface.json` | run with `--surface <copy>`; when it scores better, make the same change in Swift |

`surface.json` is what the app sends, written by `EvalSurfaceTests`. That test fails when the app and the file differ;
`python3 scripts/regenerate_golden.py eval-surface` writes it again. Don't edit the file itself. To try a copy on
another commit's `AGENTS.md` and skills, give both `--surface` and `--ref`.

## Add a case

A file in `cases/` is a case. Its docstring says what went wrong and how often.

- `PROMPT`: the message. `{{ws}}` is the project folder, `{{port}}` a free port.
- `setup(p)`: builds the project. `p.repo(files)` makes a Git repository with an `origin`, `p.tool(name, body)` a stand-in
  program on the person's `PATH`, `p.source(paths)` copies some of Shepherd's own source, fixed at one commit.
- `check(t)`: a list of `(label, passed)`. `t.calls`, `t.commands`, `t.final`, `t.log(tool)` and `t.git(...)` say what
  happened. A trial passes when every check does.
- Optional: `ANSWERS` (what a Shepherd tool returns), `AGENTS` and `GLOBAL` (other rules than this repository's), `TIMEOUT`.

`python3 -B evals/mine.py --out /private/tmp/shepherd-evals/mined` finds candidates in this Mac's own transcripts. Its
output quotes private conversations, so it refuses to write inside the repository. Cases use made-up names and projects.

## What a trial can touch

`sandbox-exec` lets a trial write only in its own folder and temporary files, and keeps it from the rest of the home
folder, other processes and the Mac's apps. It reads Shepherd's Claude sign-in and can't change it. Shepherd's tools are
stand-ins (`shepherd_mcp.py`) with the real names, descriptions and arguments: nothing reaches a running Shepherd.

So these don't measure Shepherd's tools themselves, only how a thread uses them. Trials have network access.
