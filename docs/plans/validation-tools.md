# Validation tools

The goal: an agent changes Shepherd, runs checks against real Shepherd code, and reads exactly what failed, without touching the user's running app or data. The named cases exist; selecting them automatically and driving a live app don't yet. How to run the existing checks is in [testing](../testing.md).

## Isolation limits

There is no disposable Mac app launch recipe. Until there is, cover Mac behavior with off-screen tests and report app operation as `not run`.

- A separate bundle ID or `SHEPHERD_SUPPORT_DIR` alone does not isolate a session. Preferences and Keychain items stay shared by every launch of that bundle ID.
- The `Shepherd (Dev)` scheme keeps `Shepherd-dev` data between runs. It is not disposable.
- An isolated launch must also keep hooks, shell and Git config, pi and MCP off the user's state, start no launchd job, send no notification, call no external service and post no input.
- Never relax `host.sock` peer checks or add a production API for driving the app.
- [`ShepherdTestIsolation`](../../Tests/ShepherdTestIsolation) isolates test processes only. `ScratchServer` relaxes extension peer checks unless a test opts back in.
- Leave [`LiveModelUseCaseTests`](../../Tests/ShepherdPreviewTests/LiveModelUseCaseTests.swift) (real model calls, the user's pi configuration) and [`scripts/perf/stress.sh`](../../scripts/perf/stress.sh) (kills by pattern, deletes a fixed scratch path, scripts a window) out of unattended runs.
- A localhost pair of servers is not evidence for two Macs, and a fake updater is not evidence of an install.

## Running a case

[Testing](../testing.md#local-validation) lists the cases and where their evidence goes. Without `--case`, `scripts/validate.py` prints `selection not implemented` and fails.

## Rules for adding to it

- A missing prerequisite, a flake or zero matched tests is not a pass. Report unmet platform or hardware checks as not run.
- Use fixture state, named readiness conditions and completion records, not a model's judgment or an exit code alone.
- A golden is captured twice on unchanged code, normalizes generated IDs and temp paths, and holds only wire fields, persisted fields and accessibility output. Never regenerate it to make a replacement pass.
- Don't add a second test runner, an all-screens visual gate, a live-model judge or a nightly CI service.
- Never share a writable `.build` or DerivedData between worktrees.

## Open work

| Item | Done when |
| --- | --- |
| Render matrix (`render` in `validate.py`, over the preview tests and `run-simulator.sh`) | A named screen renders on Mac, iPhone and iPad in light and dark, a missing runtime is reported as not run, and no new booted simulator survives success, failure or Ctrl-C |
| Selection (bare `validate.py`), reusing `scripts/ci_plan.py` | It picks checks from the `origin/nightly` merge base plus uncommitted files, widens on unknown paths, never selects zero tests for a new test and runs no Swift for docs |
| Edit to commit, with the stub pi and scratch Git | A turn edits a file, and Changes, Review and Commit agree with the bytes on disk and the committed tree |
| Reusable isolated Dev host | Repeat runs reset fixtures, a changed binary restarts the host, two sessions can't see each other, and it refuses to run if isolation can't be shown |
| Flaky-step triage (try it on [#684](https://github.com/shepherd-app/shepherd/issues/684) or [#678](https://github.com/shepherd-app/shepherd/issues/678)) | It repeats one test on one binary and reports stable or intermittent; a clean retry never erases a failure |
| Fleet smoke on two disposable lab Macs | The receiver shows the sent branch and setting, both sides agree on status, and a provider error reads as failed |

Owner defaults: one expensive build or boot at a time, and contention tests only when asked for. No lab Macs, signed update testing or CI changes until approved. Live-model tests stay off without approval, fixture credentials and a spend cap. Isolate the Dev host with the existing `Shepherd (Dev)` scheme, not a separate macOS login; if that can't be proved, leave the check not run and ask. Keep the current targets, dependencies and release signing. Don't build an interactive app driver unless a needed check has no safer proof. Set a disk cap and retention before sharing downloads or keeping renders between runs. Never use someone else's simulator, open Simulator or install a runtime automatically.

When this is all shipped or dropped, move the lasting rules to [testing](../testing.md) and delete this file.
