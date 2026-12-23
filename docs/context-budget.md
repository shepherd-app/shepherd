# Context budget

> Read when you add or change a tool, a prompt line or an instruction file, or when a thread compacts too often.

Every request carries the harness's system prompt, instructions, skills list and direct tool
definitions before the user says anything. Each tool result, written file and screenshot then rides in
every later request until it is cleared or compacted.

## The guard

`scripts/context-budget.json` holds the token count of each section of an ordinary Pi thread's first
request. It does not measure Kestrel or the project's own `AGENTS.md`. CI runs
`python3 scripts/context_budget.py --check` without failing the run. The check fails when a row grows
past 5% (at least 60 tokens) or the total past 2% (at least 150). Then either say in the pull request
what the tokens buy and run `--update`, or shorten or defer the tool.

```bash
export PI_PACKAGE_DIR="$(npm root -g)/@earendil-works/pi-coding-agent"   # or the staged engine's package
python3 scripts/context_budget.py                              # every scenario, section by section
python3 scripts/context_budget.py --scenario thread --tools    # one scenario, every tool's size
python3 scripts/context_budget.py --check                      # what CI runs
python3 scripts/context_budget.py --update                     # after a growth someone decided is right
```

Tokens are characters divided by four, rounded up. `SCENARIOS` in `Tests/Extensions/context-harness.mjs`
lists the scenarios; `bare` is pi alone, which shows what Shepherd adds.

## Deferred tools

A rarely needed tool is registered `deferred`, so Pi does not send its definition. With codemode on (the
default) a script calls it without loading it: a rule line names each family and points at
`describeNamespace`/`describeTool`. With codemode off, `tool_search` finds and loads it. The browser,
computer use, other-thread, automation, review, app, project and rarer native-helper tools are deferred.
Keep `ask_user` direct (a model that must search for it asks in prose) and `codemode` direct (deferred,
agents stopped using it). Settings ▸ Pi ▸ Context and tools ▸ Load rarely used tools on demand turns
deferral off. `Tests/Extensions/context-tools.json` records each tool's verdict.

Kestrel always has codemode. With deferral on (not for design agents or Project coordinators),
`KestrelDeferred` lists families in one instruction line and a script reads arguments with
`await tools.describe_tool({name})`. Check this mapping when changing a shared tool; the Pi guard won't
catch a Kestrel tool becoming direct. `hook_propose` is direct on Kestrel although Pi defers it: its card
waits on the person, and a script runs for 30 seconds unless it asks for more.

## Clearing

With Trim old tool output on, Pi's large tool results (over about 6k tokens) are clipped and old content
is cleared from later requests once the window is past a share (`Extensions/shepherd-context.ts`). The
session file keeps everything, and compaction summaries use the same boundary. Settings ▸ Pi ▸ Context
and tools ▸ Compact at writes pi's per-model `compaction.modelOverrides[…].reserveTokens`, never below
16,384. Kestrel gets `--trim-context`, `--compact-at` (a percentage) and `--context-window` instead.

## For agents

- Ask for what you need: `| head`, `--stat`, a file by range, a command that prints a summary.
- Give a broad search, a long log or unknown code to a helper (`shepherd_child_start`): only its answer
  comes back.
- Write a file once; the contents of a `write` or `edit` ride in every later request until cleared.
- A new tool, prompt line or instruction is paid for in every thread. Prefer text read when needed (a
  skill, a doc) to text always sent, and a `deferred` tool to a direct one.
