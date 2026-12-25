# Context budget

> Read when adding/editing a tool, prompt line, or instruction file, or debugging frequent compaction.

Every request pays for the system prompt, instructions, skills list, and direct tool schemas; every tool result, written file, and screenshot rides in later turns until cleared or compacted.

## Budget guard

`scripts/context-budget.json` tracks token counts (`ceil(chars / 4)`) per section of a standard Pi thread's first request (not Kestrel or repo `AGENTS.md`). CI runs `--check` non-blocking; it fails when a row grows > 5% (≥ 60 tokens) or total grows > 2% (≥ 150 tokens). Either justify in the PR and `--update`, or trim/defer the addition.

```bash
export PI_PACKAGE_DIR="$(npm root -g)/@earendil-works/pi-coding-agent"   # or .build/pi-engine/Resources/pi-engine
python3 scripts/context_budget.py                            # all scenarios (SCENARIOS in Tests/Extensions/context-harness.mjs)
python3 scripts/context_budget.py --scenario thread --tools  # per-tool sizes
python3 scripts/context_budget.py --check                    # CI check
python3 scripts/context_budget.py --update                   # re-baseline approved growth
```

## Deferred tools

- Rarely used tools register `deferred` so Pi omits their schemas (browser, computer use, other-thread, automation, review, app, project, rarer helpers; verdicts in `Tests/Extensions/context-tools.json`).
- With codemode on (default), scripts call deferred tools directly via `describeNamespace`/`describeTool`; with codemode off, `tool_search` loads them. Toggle: Settings ▸ Pi ▸ Context and tools ▸ Load rarely used tools on demand.
- **Keep direct:** `ask_user` (deferred models ask in prose) and `codemode` (deferred models stop using it).
- **Kestrel:** always has codemode; `KestrelDeferred` lists deferred families (except design agents/coordinators) and scripts inspect args via `await tools.describe_tool({name})`. Update Kestrel mapping when changing shared tools (the Pi guard doesn't cover Kestrel). `hook_propose` stays direct on Kestrel (card waits on user beyond 30 s script timeout).

## Clearing and compaction

- With **Trim old tool output** on (`Extensions/shepherd-context.ts`), Pi clips large results (> ~6k tokens) and clears old content from later turns once past threshold; the session file keeps everything.
- **Compact at** writes Pi's `compaction.modelOverrides[…].reserveTokens` (floor: `16,384`). Kestrel receives `--trim-context`, `--compact-at`, and `--context-window`.

## Agent guidelines

- Fetch only what you need (`| head`, `--stat`, line ranges).
- Delegate broad searches or long logs to a helper (`shepherd_child_start`) so only the answer returns.
- Write files once; `write`/`edit` payloads stay in context until cleared.
- Prefer on-demand docs/skills and `deferred` tools over always-sent prompt lines or direct tools.
