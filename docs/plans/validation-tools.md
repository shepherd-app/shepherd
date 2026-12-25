# Validation tools

> Goal: run real Shepherd checks with clear failure evidence without touching the user's app or data. Existing commands and cases are in [testing.md](../testing.md#local-validation).

## Isolation limits

No disposable Mac app launch recipe exists yet — cover Mac behavior with off-screen tests and report live app operation as `not run`.

- Bundle ID or `SHEPHERD_SUPPORT_DIR` alone does **not** isolate a session (`UserDefaults` and Keychain share per bundle ID); `Shepherd (Dev)` persists `Shepherd-dev`.
- A truly isolated launch must isolate hooks, shell/Git config, pi, and MCP; register no launchd job; send no notifications; make no external calls; and post no input.
- Never relax `host.sock` peer checks or add a production driving API. [`ShepherdTestIsolation`](../../Tests/ShepherdTestIsolation) isolates test processes only (`ScratchServer` relaxes peer checks unless opted in).
- Keep [`LiveModelUseCaseTests`](../../Tests/ShepherdPreviewTests/LiveModelUseCaseTests.swift) and [`scripts/perf/stress.sh`](../../scripts/perf/stress.sh) out of unattended runs. Localhost server pairs aren't two-Mac evidence; fake updaters aren't install evidence.

## Rules

- Missing prerequisites, flakes, or 0 matched tests are never a pass (report unmet platform/hardware checks as `not run`).
- Assert on fixture state, readiness conditions, and completion records — not exit codes alone or model judgment.
- Goldens must be captured twice on unchanged code, normalize IDs/temp paths, and cover only wire/persisted/accessibility output. Never regenerate to make a refactor pass.
- Don't add a second test runner, an all-screens visual gate, a live-model judge, or nightly CI. Never share writable `.build`/DerivedData across worktrees.

## Open work

| Item | Done when |
| --- | --- |
| Render matrix (`validate.py render`) | Renders a named screen on Mac/iPhone/iPad (light/dark), reports missing runtimes as `not run`, leaves no booted simulator behind |
| Auto-selection (bare `validate.py`) | Selects checks from `origin/nightly` diff + uncommitted edits via `ci_plan.py`, widens on unknown paths, skips Swift for docs |
| Edit-to-commit gate | Stub pi edits a file; Changes, Review, and Commit match disk and tree |
| Reusable isolated Dev host | Resets fixtures, restarts on binary change, isolates parallel sessions, refuses if isolation isn't proven |
| Flaky-step triage (`#684`, `#678`) | Repeats one test on one binary; clean retry never hides a failure |
| Two-Mac Fleet smoke (lab Macs) | Receiver shows branch/setting, statuses agree, provider error fails cleanly |

When shipped or dropped, move lasting rules into [testing.md](../testing.md) and delete this file.
