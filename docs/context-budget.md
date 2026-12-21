# Context budget

> Read when you add or change a tool, a prompt line or an instruction file, or when a thread compacts too often.

A request carries the harness's system prompt, instructions, skills list and directly exposed tool
definitions before the user says anything. The checked-in ordinary Pi thread baseline is 7,963
estimated tokens. It measures Pi's extensions, not Kestrel's prompt or host tools. What fills a window is the run: each tool result, each file written
and each screenshot rides in every later request until a compaction.

## The guard

`scripts/context-budget.json` holds the token count of each section of a thread's first request,
measured when someone last decided the numbers were right. The extension CI job runs
`python3 scripts/context_budget.py --check` against a real pi as a non-blocking step (it reports and
never fails the run): a row may grow by 5% or 60 tokens and the total by 2% or 150 tokens; past that
the check names the row and fails until `--update` rewrites the file. That is the moment to say in the pull request what the
tokens buy, or to shorten or defer the tool instead. The project's own `AGENTS.md` is not in the
guard.

```bash
export PI_PACKAGE_DIR="$(npm root -g)/@earendil-works/pi-coding-agent"   # or the staged engine's package
python3 scripts/context_budget.py                              # every scenario, section by section
python3 scripts/context_budget.py --scenario thread --tools    # one scenario, every tool's size
python3 scripts/context_budget.py --check                      # what CI runs
python3 scripts/context_budget.py --update                     # after a growth someone decided is right
```

Tokens are characters divided by four, rounded up (pi's own estimate and the Context card's).
The scenarios are `thread`, `thread-defer-off`, `thread-without-mcp-or-skills`,
`thread-with-design-reference`, `automation`, `design`, `subagent` and `bare` (pi alone, which
tells what pi owns from what Shepherd adds).

## Deferred tools

In Pi, a tool the model rarely needs is registered `deferred`, so its definition is not sent. With codemode
on (the default) a script calls it without loading it, and there is no `tool_search`: the rule line
names each family and points at `describeNamespace`/`describeTool` for its rules and arguments, and
images from nested calls reach the model with the script's result (at most 8). With codemode off, pi's
`tool_search` finds it by name or description and loads it for the rest of the thread. The
browser, computer use (Settings ▸ Experiments ▸ Computer use), other-thread, automation, review, project and app tools (`app_list`, `app_run`, `app_stop`,
`app_logs`, `app_save`, `app_remove`), the rarer native-helper tools
(`shepherd_child_agents`, `shepherd_child_cancel`, `shepherd_workflow`) are deferred this way.
`ask_user` stays direct, since a model that has to search for it asks in prose instead. `codemode`
stays direct too: deferred, it saved about 1,080 tokens a request, but agents stopped using it, and a
script can call any deferred tool without loading it.
Settings ▸ Pi ▸ Context and tools ▸ Load rarely used tools on demand turns this off (every tool direct). The
Pi registry and each tool's verdict are in `Tests/Extensions/context-tools.json`.

Kestrel always has Codemode. With deferral on (except for design agents and Project
coordinators), `KestrelDeferred` lists available families in
one instruction line. A script reads arguments with `await tools.describe_tool({name})` and
calls the tool directly. Check that mapping separately when changing a shared tool; the Pi
budget guard won't catch a Kestrel tool becoming direct.

## Clearing

In Pi, old tool results are cleared from later requests once they are far enough behind the newest turn
and the window is past a share; the session file keeps everything. Compaction summary requests
use the same clipping and recorded clearing boundary, so they do not resend cleared tool contents. The Context card on a thread shows the split (system prompt and tools, instructions,
messages, tool results) and where Compact at sits. Settings ▸ Pi ▸ Context and tools ▸ Compact at
writes pi's per-model `compaction.modelOverrides[…].reserveTokens`, never below pi's 16,384.
`KestrelLaunch` passes trimming and compaction settings to Kestrel as `--trim-context` and
`--compact-at` (a percentage), with `--context-window` when known. Pi's reserve isn't a
Kestrel token limit.

## For agents

- Ask for what you need: `| head`, `--stat`, a file by range, a command that prints a summary. A
  tool result over about 6k tokens is clipped on its way to Pi's model anyway.
- A broad search, a long log or an exploration of unknown code belongs to a helper
  (`shepherd_child_start`): only its answer comes back.
- Write a file once; the contents of a `write` or `edit` ride in every later request until cleared.
- A new tool, prompt line or instruction is paid for in every thread. Prefer text that is read when
  needed (a skill, a doc) to text that is always sent, and a `deferred` tool to one always declared.
