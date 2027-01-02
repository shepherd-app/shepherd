# Orchestrator Diagnostics & Synthetic Benchmark

> Developer-only reproducible benchmark and lifecycle analyzer for Orchestrators. No user-facing UI, dashboard, telemetry, background sampling, personal data, or persisted product state.

## Usage

```bash
# Run all built-in synthetic scenarios (Markdown summary + unknowns)
python3 scripts/orchestrator_bench.py

# Machine-readable JSON report
python3 scripts/orchestrator_bench.py --format json --out /tmp/before.json

# Run built-in regression checks (exits 1 on threshold breach)
python3 scripts/orchestrator_bench.py --check-baseline

# Analyze a single built-in scenario or a scratch JSONL lifecycle trace
python3 scripts/orchestrator_bench.py --scenario wide-parallel-batch
python3 scripts/orchestrator_bench.py --trace /tmp/scratch-trace.jsonl

# Compare before/after JSON reports
python3 scripts/orchestrator_bench.py --baseline /tmp/before.json --compare /tmp/after.json
```

`scripts/orchestrator_bench.py` is stdlib-only Python and refuses paths inside `~/Library/Application Support/Shepherd*`, `~/.pi/`, or `~/.agents/`.

## Metrics & Evidence Boundaries

Every metric reports `status` (`measured`, `partial`, or `unknown`) and explicit `unknown_reasons` so missing instrumentation is never mistaken for zero latency or zero gaps.

| Metric | Existing lifecycle events used | Explicitly `unknown` when |
| --- | --- | --- |
| **Dispatch latency** (`ready_to_claim_s`, `claim_to_start_s`, `ready_to_start_s`) | `dispatched`, `claimed`, `started` (measured from `ready_at`, excluding upstream dependency execution time) | Persisted `state.json` alone (`OrchestratorWork.updatedAt` is overwritten on each state transition; `started()` does not persist a separate timestamp) |
| **Avoidable idle / queue waits** | `dispatched` → `claimed` wave queue wait, parent `turn_ended` → `commit_verified`, `news_queued` → `news_delivered`, optional `lead_state` (`busy`/`idle`/`stopped`) | Without `lead_state` events, cannot separate genuine lead-busy wait from avoidable lead-idle/tick wait |
| **Parallel utilization** | Time-weighted integration of `[started, turn_ended]` vs `[ready_at, turn_ended]` intervals over makespan | Snapshot-only input without worker start/end intervals |
| **Review turnaround** | Parent `turn_ended` → reviewer `dispatched` → reviewer `turn_ended` → `review_marked`; tracks `review_rounds`, `reviewLimit` (2) hits, and `obsolete_review` | No reviewer or `review_marked` events recorded for change work |
| **Verification → merge delay** | `review_marked(readyToMerge)` → `pr_merged` → `retired`; optional external `pr_merged_at` | Without external `pr_merged_at`, cannot separate human merge wait from GitHub poll lag |
| **Objective delivery vs worker completion** | `turn_ended` (worker completed) vs verified delivery (`.merged` for `.change` with no `retirementIssue`, `.done` with `reportReceipt` for `.research`, or superseded `.stopped` with matching merged `verifiedCommit`) | `semantic_correctness` is always `unknown` (lifecycle events verify commits, checks/review marks, and GitHub merge, not semantic defect-freedom) |
| **Unnecessary interruptions** | `interruption` (`needs_you`, `quiet`, `consultation`, `reminder`) classified into preserved human-required (`human_approval`, `human_stop`, `project_decision`, `review_cap`, `provider_limit`) vs unnecessary (`internal_coordination`, `presentation_question`, `false_quiet`, `duplicate_reminder`, `transient_capture`, `unverified_commit_hold`, or auto-resolved `needs_you`) | Interruption lacks `reason_class` / resolution evidence, or snapshot-only input (resolved escalations are not retained in full) |

## Synthetic Baseline Results

Modeled against current host constants in `Sources/ShepherdCore/OrchestratorLead.swift` and `Sources/ShepherdSessions/OrchestratorDesk.swift`: `maxConcurrentStarts=4`, `tickInterval=60s`, `restartGrace=45s`, `pendingAfter=600s`, `quietAfter=1200s`, `deliver` retry `25s` (`50 × 500ms`), `reviewLimit=2`.

| Scenario | Dispatch p50/p95 (s) | Avoidable wait (s) | Parallel util | Review p50 (s) | Ready→Merge p50 (s) | Delivered / Completed | Unnecessary / Total int. |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `wide-parallel-batch` | 10.75 / 16.44 | 70.9 (`measured`) | 0.80 (peak 10) | mark 14.25 | 6.5 (`measured`) | 10 / 10 (of 10) | 0 / 0 (unk: 0) |
| `dependency-chain-unverified` | 5.0 / 5.0 | 65.8 (`measured`) | 0.86 (peak 1) | mark 63.5 | 5.0 (`measured`) | 4 / 4 (of 4) | 0 / 0 (unk: 0) |
| `review-and-merge-pipeline` | 4.0 / 4.875 | 6.0 (`measured`) | 0.78 (peak 3) | 24.0 | 28.0 (`measured`) | 3 / 3 (of 3) | 0 / 0 (unk: 0) |
| `completion-gap-and-interruptions` | 4.8 / 8.6 | 11.4 (`measured`) | 0.85 (peak 5) | mark 6.0 | 10.0 (`partial`) | 2 / 5 (of 5) | 3 / 6 (unk: 1) |
| `snapshot-only-partial-evidence` | `unknown` | `unknown` | `unknown` | `unknown` | `unknown` | 1 / 2 (of 2) | `unknown` |

## Current Code Bottlenecks (Verified Facts vs Unknowns)

Verified in current host code:
1. **Launch wave cap (`OrchestratorDesk.maxConcurrentStarts = 4`)**: `startWork(_:)` bounds concurrent worktree/thread launches to 4 per lead. A 10-item independent batch launches in 3 waves (`4 + 4 + 2`), adding wave-queue latency for items 5–10.
2. **Global serialized state save chain (`OrchestratorDesk.saving`)**: `change(_:)` chains every orchestrator state commit onto a single `saving` `Task`, serializing claims, completions, and news acknowledgements across all items and leads.
3. **60-second reconciliation cadence (`OrchestratorDesk.tickInterval = .seconds(60)`)**: Unverified commits (`reconcileUnverified`), missed news deliveries (`deliver` retry exhaustion), pending continuations (`pendingAfter = 600s`), and quiet detection (`quietAfter = 1200s`) fall back to the 60s tick loop.
4. **Serial `noting` chain for PR updates (`OrchestratorDesk.noting`)**: `pullRequestSeen` and `pullRequestLookupFailed` serialize GitHub PR observations and `branchContains`/`isAncestor` git checks behind a single `noting` `Task`, and `turnEnded` awaits `noting?.value` before committing completion.
5. **Single-timestamp persistence (`OrchestratorWork.updatedAt`)**: Persisted `state.json` stores `createdAt`, `updatedAt`, and `reportedAt` only — overwritten on later transitions — so post-hoc diagnosis of dispatch latency, queue waits, and parallel utilization is impossible from `state.json` alone.

Explicit unknowns (not measurable from static code or synthetic fixtures):
- Live model inference latency, provider rate limits, and real `gh` / GitHub API latency under production load.
- Human think/review/merge time after `readyToMerge`.
- Semantic correctness of merged code beyond verified commits, CI/local proof, and review verdicts.

## Regression Checks

- Python unit & CLI tests: `python3 -m unittest discover -s Tests/Release -p 'test_orchestrator_bench.py'`
- Swift lifecycle & evidence-boundary unit tests: `scripts/check.py ShepherdCoreUnitTests OrchestratorDiagnosticsTests`
- Doc link check: `python3 -m unittest discover -s Tests/Release -p 'test_doc_links.py'`
- Combined diff verification: `scripts/verify.py` (see [testing.md](testing.md#verify-a-change))
