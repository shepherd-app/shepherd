#!/usr/bin/env python3
"""Developer-only reproducible benchmark and lifecycle diagnostics for Orchestrators.

Measures orchestrator execution behavior from synthetic fixtures or developer-supplied
scratch lifecycle event traces (JSONL). Never reads live Shepherd state, personal data,
or background telemetry, and writes no persistent product state.

Usage:
    python3 scripts/orchestrator_bench.py                      # run built-in synthetic scenarios (Markdown)
    python3 scripts/orchestrator_bench.py --format json        # structured JSON report
    python3 scripts/orchestrator_bench.py --check-baseline     # verify built-in scenarios against regression budgets
    python3 scripts/orchestrator_bench.py --scenario wide-parallel-batch
    python3 scripts/orchestrator_bench.py --trace /tmp/scratch-trace.jsonl
    python3 scripts/orchestrator_bench.py --baseline before.json --compare after.json
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass, field
import json
import math
from pathlib import Path
import statistics
import sys
from typing import Any

# Ground-truth constants from Sources/ShepherdCore/OrchestratorLead.swift and
# Sources/ShepherdSessions/OrchestratorDesk.swift. Kept here so synthetic scenarios
# and regression checks mirror actual host timing parameters.
HOST_CONSTANTS = {
    "max_concurrent_starts": 4,       # OrchestratorDesk.maxConcurrentStarts
    "tick_interval_s": 60.0,          # OrchestratorDesk.tickInterval
    "restart_grace_s": 45.0,          # OrchestratorDesk.restartGrace
    "pending_after_s": 600.0,         # OrchestratorDesk.pendingAfter (10 min)
    "quiet_after_s": 1200.0,          # OrchestratorDesk.quietAfter (20 min)
    "deliver_retry_max_s": 25.0,      # OrchestratorDesk.deliver (50 x 500 ms)
    "review_limit": 2,                # OrchestratorLead.reviewLimit
    "settled_limit": 60,              # OrchestratorLead.settledLimit
}

PRESERVED_INTERRUPTION_REASONS = frozenset({
    "human_approval",
    "human_stop",
    "project_decision",
    "review_cap",
    "provider_limit",
})

UNNECESSARY_INTERRUPTION_REASONS = frozenset({
    "internal_coordination",
    "presentation_question",
    "false_quiet",
    "duplicate_reminder",
    "transient_capture",
    "unverified_commit_hold",
})


def _quantile(values: list[float], fraction: float) -> float:
    ordered = sorted(values)
    if not ordered:
        return 0.0
    if len(ordered) == 1:
        return round(ordered[0], 3)
    index = fraction * (len(ordered) - 1)
    low = math.floor(index)
    high = math.ceil(index)
    if low == high:
        return round(ordered[low], 3)
    weight = index - low
    return round(ordered[low] * (1.0 - weight) + ordered[high] * weight, 3)


def _summary_stats(values: list[float]) -> dict[str, Any] | None:
    if not values:
        return None
    return {
        "count": len(values),
        "min": round(min(values), 3),
        "p50": _quantile(values, 0.50),
        "p95": _quantile(values, 0.95),
        "max": round(max(values), 3),
        "mean": round(statistics.fmean(values), 3),
    }


def _is_forbidden_path(candidate: Path) -> str | None:
    parts = candidate.parts
    for hidden in (".pi", ".agents"):
        if hidden in parts:
            return hidden
    for idx in range(len(parts) - 2):
        if parts[idx] == "Library" and parts[idx + 1] == "Application Support" and parts[idx + 2].startswith("Shepherd"):
            return "Library/Application Support/Shepherd*"
    return None


def _check_scratch_path(path: Path) -> None:
    expanded = path.expanduser()
    for candidate in (expanded, expanded.resolve()):
        reason = _is_forbidden_path(candidate)
        if reason is not None:
            raise ValueError(
                f"Refusing to access path inside live Shepherd/personal directory ({reason}): {path}"
            )


@dataclass
class WorkRecord:
    work_id: int
    kind: str = "change"
    after: list[int] = field(default_factory=list)
    reviews: int | None = None
    dispatched_at: float | None = None
    claimed_at: float | None = None
    started_at: float | None = None
    first_turn_ended_at: float | None = None
    last_turn_ended_at: float | None = None
    commit_verified_at: float | None = None
    news_queued_at: list[float] = field(default_factory=list)
    news_delivered_at: list[float] = field(default_factory=list)
    review_marks: list[dict[str, Any]] = field(default_factory=list)
    ready_to_merge_at: float | None = None
    pr_merged_at: float | None = None          # External GitHub merge timestamp (optional)
    pr_merged_observed_at: float | None = None # Host pullRequestSeen(..., merged: true)
    settled_state: str | None = None
    settled_at: float | None = None
    retired_at: float | None = None
    retirement_issue: str | None = None
    has_report_receipt: bool = False
    verified_commit: bool = False
    superseded_by_merged_commit: bool = False
    obsolete_review: bool = False
    review_rounds: int = 0
    needs_outcome_validation: bool = False
    review_storage_failed: bool = False
    final_state: str | None = None
    work_intervals: list[tuple[float, float]] = field(default_factory=list)
    _active_start: float | None = None


def analyze_trace(events: list[dict[str, Any]], *, name: str = "trace", description: str = "") -> dict[str, Any]:
    """Compute all orchestrator diagnostic metrics from a list of lifecycle events.

    Distinguishes measured values from partial/unknown evidence so callers never
    confuse missing instrumentation with zero latency or zero gaps.
    """
    ordered = sorted(
        (dict(e) for e in events),
        key=lambda e: (float(e["ts"]) if e.get("ts") is not None else float("inf")),
    )

    works: dict[int, WorkRecord] = {}
    lead_states: list[tuple[float, str]] = []
    interruptions: list[dict[str, Any]] = []
    snapshot_only = False
    all_timestamps: list[float] = []

    def get_work(work_id: int) -> WorkRecord:
        if work_id not in works:
            works[work_id] = WorkRecord(work_id=work_id)
        return works[work_id]

    for ev in ordered:
        ts = float(ev["ts"]) if ev.get("ts") is not None else None
        if ts is not None:
            all_timestamps.append(ts)
        kind_name = ev.get("event")

        if kind_name == "snapshot_work":
            snapshot_only = True
            wid = int(ev["work"])
            w = get_work(wid)
            w.kind = ev.get("kind", w.kind)
            w.after = list(ev.get("after", w.after))
            w.reviews = ev.get("reviews", w.reviews)
            w.final_state = ev.get("state")
            w.settled_state = ev.get("state") if ev.get("state") in ("merged", "done", "stopped") else None
            w.dispatched_at = float(ev["created_at"]) if ev.get("created_at") is not None else None
            w.verified_commit = bool(ev.get("verified_commit", False))
            w.has_report_receipt = bool(ev.get("report_receipt", False))
            w.retirement_issue = ev.get("retirement_issue")
            w.needs_outcome_validation = bool(ev.get("needs_outcome_validation", False))
            w.review_storage_failed = bool(ev.get("review_storage_failed", False))
            w.review_rounds = int(ev.get("review_rounds", 0))
            w.obsolete_review = bool(ev.get("obsolete_review", False))
            w.superseded_by_merged_commit = bool(ev.get("superseded_by_merged_commit", False))
            if ev.get("worker_completed"):
                w.last_turn_ended_at = float(ev["reported_at"]) if ev.get("reported_at") is not None else None
            continue

        if kind_name == "lead_state" and ts is not None:
            lead_states.append((ts, str(ev.get("state", "idle"))))
            continue

        if kind_name == "interruption":
            interruptions.append(ev)
            continue

        if "work" not in ev or ev["work"] is None:
            continue
        wid = int(ev["work"])
        w = get_work(wid)

        if kind_name == "dispatched":
            w.kind = ev.get("kind", w.kind)
            w.after = [int(x) for x in ev.get("after", [])]
            w.reviews = int(ev["reviews"]) if ev.get("reviews") is not None else w.reviews
            if ts is not None and w.dispatched_at is None:
                w.dispatched_at = ts
            w.final_state = "waiting"
            if w.reviews is not None:
                target = get_work(w.reviews)
                target.review_rounds += 1
        elif kind_name == "claimed":
            if ts is not None and w.claimed_at is None:
                w.claimed_at = ts
            w.final_state = "waiting"
        elif kind_name == "started":
            if ts is not None:
                if w.started_at is None:
                    w.started_at = ts
                if w._active_start is None:
                    w._active_start = ts
            w.final_state = "working"
        elif kind_name == "turn_ended":
            if ts is not None:
                if w.first_turn_ended_at is None:
                    w.first_turn_ended_at = ts
                w.last_turn_ended_at = ts
                if w._active_start is not None:
                    w.work_intervals.append((w._active_start, ts))
                    w._active_start = None
            if ev.get("verified_commit"):
                w.verified_commit = True
                if ts is not None and w.commit_verified_at is None:
                    w.commit_verified_at = ts
            if ev.get("retirement_issue"):
                w.retirement_issue = str(ev["retirement_issue"])
            w.final_state = ev.get("state") or ("inReview" if w.kind == "change" else "done")
        elif kind_name == "commit_verified":
            w.verified_commit = True
            if ts is not None and w.commit_verified_at is None:
                w.commit_verified_at = ts
        elif kind_name == "news_queued":
            if ts is not None:
                w.news_queued_at.append(ts)
        elif kind_name == "news_delivered":
            if ts is not None:
                w.news_delivered_at.append(ts)
            if ev.get("report_receipt", True):
                w.has_report_receipt = True
        elif kind_name == "review_marked":
            action = str(ev.get("action", ""))
            mark = {
                "ts": ts,
                "action": action,
                "head": ev.get("head"),
                "proof": ev.get("proof"),
                "waiting_on": ev.get("waiting_on"),
            }
            w.review_marks.append(mark)
            if action == "readyToMerge" and ts is not None:
                w.ready_to_merge_at = ts
        elif kind_name == "pr_merged":
            if ts is not None:
                w.pr_merged_observed_at = ts
                if w._active_start is not None:
                    w.work_intervals.append((w._active_start, ts))
                    w._active_start = None
            if ev.get("pr_merged_at") is not None:
                w.pr_merged_at = float(ev["pr_merged_at"])
            w.final_state = "merged"
            w.settled_state = "merged"
            w.settled_at = ts
        elif kind_name == "settled":
            st = str(ev.get("state", "stopped"))
            w.settled_state = st
            w.final_state = st
            w.settled_at = ts
            if ev.get("superseded_by_merged_commit"):
                w.superseded_by_merged_commit = True
            if ev.get("obsolete_review"):
                w.obsolete_review = True
            if ts is not None and w._active_start is not None:
                w.work_intervals.append((w._active_start, ts))
                w._active_start = None
        elif kind_name == "retired":
            if ts is not None:
                w.retired_at = ts
            if ev.get("retirement_issue"):
                w.retirement_issue = str(ev["retirement_issue"])

    # Close any open working intervals at the trace horizon
    horizon = max(all_timestamps) if all_timestamps else None
    if horizon is not None:
        for w in works.values():
            if w._active_start is not None:
                w.work_intervals.append((w._active_start, horizon))
                w._active_start = None

    def parent_unblocked_at(dep_id: int) -> float | None:
        dep = works.get(dep_id)
        if dep is None:
            return None
        if dep.commit_verified_at is not None:
            return dep.commit_verified_at
        if dep.pr_merged_observed_at is not None:
            return dep.pr_merged_observed_at
        if dep.settled_state == "done" and dep.settled_at is not None:
            return dep.settled_at
        if dep.kind != "change" and dep.first_turn_ended_at is not None:
            return dep.first_turn_ended_at
        return None

    def item_ready_at(w: WorkRecord) -> float | None:
        if w.dispatched_at is None:
            return None
        if not w.after:
            return w.dispatched_at
        dep_times = [parent_unblocked_at(dep) for dep in w.after]
        if any(t is None for t in dep_times):
            return None
        return max([w.dispatched_at] + [t for t in dep_times if t is not None])

    # 1. Dispatch latency (measured from ready_at so dependency execution never pollutes dispatch latency)
    dispatch_to_claim: list[float] = []
    claim_to_start: list[float] = []
    dispatch_to_start: list[float] = []
    for w in works.values():
        ready_at = item_ready_at(w)
        if ready_at is not None and w.claimed_at is not None:
            dispatch_to_claim.append(max(0.0, w.claimed_at - ready_at))
        if w.claimed_at is not None and w.started_at is not None:
            claim_to_start.append(max(0.0, w.started_at - w.claimed_at))
        if ready_at is not None and w.started_at is not None:
            dispatch_to_start.append(max(0.0, w.started_at - ready_at))

    dispatch_unknowns: list[str] = []
    if snapshot_only or not dispatch_to_start:
        dispatch_unknowns.append(
            "No paired ready/dispatched->started lifecycle timestamps (persisted state.json overwrites updatedAt on later transitions)."
        )
    elif not dispatch_to_claim:
        dispatch_unknowns.append("No claim timestamps; cannot split preflight/wave-queue wait from thread startup.")

    dispatch_latency = {
        "status": "unknown" if not dispatch_to_start else ("measured" if dispatch_to_claim and claim_to_start else "partial"),
        "ready_to_claim_s": _summary_stats(dispatch_to_claim),
        "claim_to_start_s": _summary_stats(claim_to_start),
        "ready_to_start_s": _summary_stats(dispatch_to_start),
        "unknown_reasons": dispatch_unknowns,
    }

    # 2. Avoidable idle / queue waits
    #    - wave_queue_wait: time an unblocked item waited between ready_at and claimed_at
    #    - unverified_commit_wait: time a dependent waited after parent turn_ended until commit_verified
    #    - news_delivery_wait: news_queued -> news_delivered (split into lead-idle vs lead-busy when lead_state exists)
    wave_queue_waits: list[float] = []
    unverified_commit_waits: list[float] = []
    news_total_waits: list[float] = []
    news_idle_waits: list[float] = []
    wait_unknowns: list[str] = []

    for w in works.values():
        ready_at = item_ready_at(w)
        if ready_at is None or w.claimed_at is None:
            continue
        if w.after and w.dispatched_at is not None:
            # Measure avoidable wait where parent finished a turn before commit was verified
            for dep_id in w.after:
                dep = works.get(dep_id)
                if (
                    dep is not None
                    and dep.kind == "change"
                    and dep.first_turn_ended_at is not None
                    and dep.commit_verified_at is not None
                    and dep.commit_verified_at > dep.first_turn_ended_at
                ):
                    wait_start = max(w.dispatched_at, dep.first_turn_ended_at)
                    if dep.commit_verified_at > wait_start:
                        unverified_commit_waits.append(dep.commit_verified_at - wait_start)
        if w.claimed_at > ready_at:
            wave_queue_waits.append(w.claimed_at - ready_at)

    def lead_idle_overlap(start: float, end: float) -> float | None:
        if not lead_states or end <= start:
            return None
        # Compute how much of [start, end] the lead was in state "idle"
        idle = 0.0
        current_state = "idle"
        cursor = start
        for ts, st in lead_states:
            if ts <= start:
                current_state = st
                continue
            if ts >= end:
                break
            if current_state == "idle":
                idle += ts - cursor
            cursor = ts
            current_state = st
        if current_state == "idle":
            idle += end - cursor
        return idle

    for w in works.values():
        for queued, delivered in zip(w.news_queued_at, w.news_delivered_at):
            if delivered >= queued:
                delta = delivered - queued
                news_total_waits.append(delta)
                idle_part = lead_idle_overlap(queued, delivered)
                if idle_part is not None:
                    news_idle_waits.append(idle_part)

    if news_total_waits and not lead_states:
        wait_unknowns.append(
            "No lead_state (busy/idle/stopped) events; cannot separate genuine lead-busy wait from avoidable idle/tick wait in news delivery."
        )
    if snapshot_only or (not wave_queue_waits and not unverified_commit_waits and not news_total_waits):
        wait_unknowns.append("No queue, unverified-commit, or news-delivery timestamps in trace.")

    provably_avoidable_sum = (
        sum(wave_queue_waits)
        + sum(unverified_commit_waits)
        + (sum(news_idle_waits) if lead_states else 0.0)
    )
    has_any_wait_evidence = bool(wave_queue_waits or unverified_commit_waits or news_total_waits)
    avoidable_waits = {
        "status": "unknown" if not has_any_wait_evidence else ("partial" if wait_unknowns else "measured"),
        "wave_queue_wait_s": _summary_stats(wave_queue_waits),
        "unverified_commit_wait_s": _summary_stats(unverified_commit_waits),
        "news_delivery_wait_s": _summary_stats(news_total_waits),
        "news_delivery_lead_idle_wait_s": _summary_stats(news_idle_waits) if lead_states else None,
        "total_provably_avoidable_wait_s": round(provably_avoidable_sum, 3) if has_any_wait_evidence else None,
        "unknown_reasons": wait_unknowns,
    }

    # 3. Parallel utilization
    working_segments: list[tuple[float, float]] = []
    runnable_segments: list[tuple[float, float]] = []
    for w in works.values():
        working_segments.extend(w.work_intervals)
        if w.dispatched_at is not None and w.work_intervals:
            ready_at = w.dispatched_at
            if w.after:
                dep_times = [parent_unblocked_at(dep) for dep in w.after]
                if all(t is not None for t in dep_times):
                    ready_at = max([w.dispatched_at] + [t for t in dep_times if t is not None])
            end_at = max(end for _, end in w.work_intervals)
            if end_at > ready_at:
                runnable_segments.append((ready_at, end_at))

    util_unknowns: list[str] = []
    if snapshot_only or not working_segments:
        util_unknowns.append("No worker started/ended intervals; parallel utilization cannot be inferred from final state alone.")
        parallel_utilization: dict[str, Any] = {
            "status": "unknown",
            "makespan_s": None,
            "peak_concurrent_working": None,
            "mean_concurrent_working": None,
            "mean_concurrent_runnable": None,
            "utilization_ratio": None,
            "time_above_wave_cap_ratio": None,
            "unknown_reasons": util_unknowns,
        }
    else:
        dispatched_times = [w.dispatched_at for w in works.values() if w.dispatched_at is not None]
        t0 = min(dispatched_times) if dispatched_times else min(s for s, _ in working_segments)
        t1 = max(all_timestamps) if all_timestamps else max(e for _, e in working_segments)
        makespan = max(0.0, t1 - t0)

        def integrate_concurrency(segments: list[tuple[float, float]]) -> tuple[int, float, float]:
            points: list[tuple[float, int]] = []
            for s, e in segments:
                if e > s:
                    points.append((s, 1))
                    points.append((e, -1))
            points.sort(key=lambda item: (item[0], item[1]))
            cur = 0
            peak = 0
            area = 0.0
            above_cap = 0.0
            prev_t: float | None = None
            for t, delta in points:
                if prev_t is not None and t > prev_t:
                    dt = t - prev_t
                    area += cur * dt
                    if cur > HOST_CONSTANTS["max_concurrent_starts"]:
                        above_cap += dt
                cur += delta
                if cur > peak:
                    peak = cur
                prev_t = t
            return peak, area, above_cap

        peak_work, work_area, _ = integrate_concurrency(working_segments)
        _, runnable_area, above_cap_time = integrate_concurrency(runnable_segments)
        mean_work = (work_area / makespan) if makespan > 0 else 0.0
        mean_run = (runnable_area / makespan) if makespan > 0 else 0.0
        ratio = (work_area / runnable_area) if runnable_area > 0 else None
        parallel_utilization = {
            "status": "measured" if ratio is not None else "partial",
            "makespan_s": round(makespan, 3),
            "peak_concurrent_working": peak_work,
            "mean_concurrent_working": round(mean_work, 3),
            "mean_concurrent_runnable": round(mean_run, 3),
            "utilization_ratio": round(ratio, 4) if ratio is not None else None,
            "time_above_wave_cap_ratio": round(above_cap_time / makespan, 4) if makespan > 0 else 0.0,
            "unknown_reasons": util_unknowns,
        }

    # 4. Review turnaround
    in_review_to_dispatch: list[float] = []
    review_dispatch_to_end: list[float] = []
    in_review_to_mark: list[float] = []
    review_cap_hits = 0
    obsolete_reviews = 0
    total_review_rounds = 0

    for w in works.values():
        if w.kind == "review" and w.reviews is not None:
            if w.obsolete_review:
                obsolete_reviews += 1
            parent = works.get(w.reviews)
            if parent and parent.first_turn_ended_at is not None and w.dispatched_at is not None:
                if w.dispatched_at >= parent.first_turn_ended_at:
                    in_review_to_dispatch.append(w.dispatched_at - parent.first_turn_ended_at)
            if w.dispatched_at is not None and w.last_turn_ended_at is not None:
                review_dispatch_to_end.append(max(0.0, w.last_turn_ended_at - w.dispatched_at))
        if w.kind == "change":
            total_review_rounds += w.review_rounds
            if w.review_rounds >= HOST_CONSTANTS["review_limit"]:
                review_cap_hits += 1
            if w.first_turn_ended_at is not None and w.review_marks:
                first_mark_ts = min(m["ts"] for m in w.review_marks if m["ts"] is not None)
                if first_mark_ts >= w.first_turn_ended_at:
                    in_review_to_mark.append(first_mark_ts - w.first_turn_ended_at)

    review_unknowns: list[str] = []
    changes_in_trace = [w for w in works.values() if w.kind == "change"]
    if not review_dispatch_to_end and not in_review_to_mark:
        if changes_in_trace:
            review_unknowns.append("No reviewer turn or review_marked timestamps recorded for change work.")
        else:
            review_unknowns.append("No change items in trace.")

    review_turnaround = {
        "status": "unknown" if (not review_dispatch_to_end and not in_review_to_mark) else "measured",
        "in_review_to_review_dispatch_s": _summary_stats(in_review_to_dispatch),
        "review_dispatch_to_complete_s": _summary_stats(review_dispatch_to_end),
        "in_review_to_mark_s": _summary_stats(in_review_to_mark),
        "total_review_rounds": total_review_rounds,
        "review_cap_hits": review_cap_hits,
        "obsolete_reviews": obsolete_reviews,
        "unknown_reasons": review_unknowns,
    }

    # 5. Verification -> merge delay
    ready_to_merge_observed: list[float] = []
    pr_merge_poll_lag: list[float] = []
    merge_to_retirement: list[float] = []
    merge_unknowns: list[str] = []

    merged_changes = [w for w in works.values() if w.kind == "change" and w.pr_merged_observed_at is not None]
    for w in merged_changes:
        assert w.pr_merged_observed_at is not None
        if w.ready_to_merge_at is not None and w.pr_merged_observed_at >= w.ready_to_merge_at:
            ready_to_merge_observed.append(w.pr_merged_observed_at - w.ready_to_merge_at)
        if w.pr_merged_at is not None and w.pr_merged_observed_at >= w.pr_merged_at:
            pr_merge_poll_lag.append(w.pr_merged_observed_at - w.pr_merged_at)
        if w.retired_at is not None and w.retired_at >= w.pr_merged_observed_at:
            merge_to_retirement.append(w.retired_at - w.pr_merged_observed_at)

    if merged_changes and not pr_merge_poll_lag:
        merge_unknowns.append(
            "External GitHub pr_merged_at timestamp absent; cannot separate human merge wait from GitHub poll lag."
        )
    if not ready_to_merge_observed and not merge_to_retirement:
        merge_unknowns.append("No readyToMerge->pr_merged or pr_merged->retired event pairs in trace.")

    verification_to_merge = {
        "status": (
            "unknown"
            if (not ready_to_merge_observed and not merge_to_retirement)
            else ("partial" if merge_unknowns else "measured")
        ),
        "ready_to_merge_observed_s": _summary_stats(ready_to_merge_observed),
        "pr_merge_poll_lag_s": _summary_stats(pr_merge_poll_lag),
        "merge_to_retirement_s": _summary_stats(merge_to_retirement),
        "unknown_reasons": merge_unknowns,
    }

    # 6. Objective delivery vs worker completion
    # Objectives = change and research items (reviewers are sub-tasks of a change).
    objectives = [w for w in works.values() if w.kind in ("change", "research")]
    worker_completed: list[int] = []
    objective_delivered: list[int] = []
    gap_details: list[dict[str, Any]] = []

    for w in sorted(objectives, key=lambda x: x.work_id):
        completed = (
            w.last_turn_ended_at is not None
            or w.final_state in ("inReview", "merged", "done")
        )
        if completed:
            worker_completed.append(w.work_id)

        if w.kind == "change":
            delivered = (
                w.final_state == "merged"
                and w.retirement_issue is None
                and not w.needs_outcome_validation
                and not w.review_storage_failed
            )
            # Superseded change is only delivered if exact verified commit merged elsewhere
            if not delivered and w.final_state == "stopped" and w.superseded_by_merged_commit:
                delivered = True
        else:
            delivered = (
                w.final_state == "done"
                and w.has_report_receipt
                and w.retirement_issue is None
            )

        if delivered:
            objective_delivered.append(w.work_id)
        elif completed:
            reason = w.retirement_issue or (
                "inReview without verified commit"
                if w.final_state == "inReview" and not w.verified_commit
                else f"settled/held in state '{w.final_state}' without verified delivery"
            )
            gap_details.append({"work": w.work_id, "state": w.final_state, "reason": reason})

    total_obj = len(objectives)
    delivery_vs_completion = {
        "status": "measured" if total_obj > 0 else "unknown",
        "total_objectives": total_obj,
        "worker_completed_count": len(worker_completed),
        "worker_completed_rate": round(len(worker_completed) / total_obj, 4) if total_obj else None,
        "objective_delivered_count": len(objective_delivered),
        "objective_delivered_rate": round(len(objective_delivered) / total_obj, 4) if total_obj else None,
        "completion_without_delivery_count": len(gap_details),
        "completion_without_delivery_items": gap_details,
        "semantic_correctness": "unknown",
        "unknown_reasons": [
            "Semantic correctness beyond verified commit, checks/review marks, and GitHub merge cannot be inferred from lifecycle events alone."
        ],
    }

    # 7. Unnecessary interruptions
    necessary_count = 0
    unnecessary_count = 0
    unknown_int_count = 0
    unnecessary_breakdown: list[dict[str, Any]] = []

    for item in interruptions:
        reason = str(item.get("reason_class", "unknown"))
        resolved_by = str(item.get("resolved_by", "unknown"))
        if reason in PRESERVED_INTERRUPTION_REASONS:
            necessary_count += 1
        elif reason in UNNECESSARY_INTERRUPTION_REASONS or (
            item.get("interruption_kind") == "needs_you" and resolved_by == "auto"
        ):
            unnecessary_count += 1
            unnecessary_breakdown.append({
                "work": item.get("work"),
                "kind": item.get("interruption_kind", "unknown"),
                "reason_class": reason,
                "resolved_by": resolved_by,
            })
        else:
            unknown_int_count += 1

    classified = necessary_count + unnecessary_count
    int_unknowns: list[str] = []
    if unknown_int_count > 0:
        int_unknowns.append(
            f"{unknown_int_count} interruption(s) lack reason_class/resolution evidence and are kept as unknown."
        )
    if not interruptions and snapshot_only:
        int_unknowns.append("Final state snapshot alone does not preserve resolved/transient interruption history.")

    interruptions_report = {
        "status": (
            "unknown"
            if (not interruptions and snapshot_only) or (interruptions and classified == 0)
            else ("partial" if unknown_int_count > 0 else "measured")
        ),
        "total": len(interruptions),
        "necessary_preserved": necessary_count,
        "unnecessary": unnecessary_count,
        "unknown_classification": unknown_int_count,
        "unnecessary_rate": round(unnecessary_count / classified, 4) if classified > 0 else None,
        "unnecessary_items": unnecessary_breakdown,
        "unknown_reasons": int_unknowns,
    }

    return {
        "scenario": name,
        "description": description,
        "event_count": len(ordered),
        "work_count": len(works),
        "metrics": {
            "dispatch_latency": dispatch_latency,
            "avoidable_waits": avoidable_waits,
            "parallel_utilization": parallel_utilization,
            "review_turnaround": review_turnaround,
            "verification_to_merge": verification_to_merge,
            "delivery_vs_completion": delivery_vs_completion,
            "interruptions": interruptions_report,
        },
    }


# ---------------------------------------------------------------------------
# Built-in deterministic synthetic fixture scenarios
# ---------------------------------------------------------------------------

def scenario_wide_parallel_batch() -> tuple[str, list[dict[str, Any]]]:
    """10 independent changes dispatched at once; exposes maxConcurrentStarts=4 waves & serialized saves."""
    desc = (
        "10 independent changes dispatched together under OrchestratorDesk.maxConcurrentStarts=4 "
        "with serialized save commits and batched news delivery."
    )
    events: list[dict[str, Any]] = [
        {"ts": 0.0, "event": "lead_state", "state": "idle"},
    ]
    # Wave 1: W1..W4 claimed quickly (0.4s..1.0s), started at 5.0..6.2s
    # Wave 2: W5..W8 wait behind Wave 1 startup slots (claimed 5.5..6.8s, started 10.5..12.0s)
    # Wave 3: W9..W10 wait behind Wave 2 (claimed 11.2..11.8s, started 16.0..16.8s)
    wave_claim = [0.4, 0.6, 0.8, 1.0, 5.5, 5.9, 6.3, 6.8, 11.2, 11.8]
    wave_start = [5.0, 5.4, 5.8, 6.2, 10.5, 11.0, 11.5, 12.0, 16.0, 16.8]
    turn_dur = [38.0, 42.0, 40.0, 44.0, 39.0, 41.0, 43.0, 40.0, 36.0, 39.0]

    for idx in range(10):
        wid = idx + 1
        c_ts = wave_claim[idx]
        s_ts = wave_start[idx]
        e_ts = s_ts + turn_dur[idx]
        events.extend([
            {"ts": 0.0, "event": "dispatched", "work": wid, "kind": "change"},
            {"ts": c_ts, "event": "claimed", "work": wid},
            {"ts": s_ts, "event": "started", "work": wid},
            {"ts": e_ts, "event": "turn_ended", "work": wid, "state": "inReview", "verified_commit": True},
            {"ts": e_ts + 0.1, "event": "news_queued", "work": wid},
        ])
    # Lead wakes after first completions, busy for 8s, then receives remaining batch
    events.extend([
        {"ts": 44.0, "event": "news_delivered", "work": 1, "report_receipt": True},
        {"ts": 44.0, "event": "lead_state", "state": "busy"},
        {"ts": 52.0, "event": "lead_state", "state": "idle"},
    ])
    for wid in range(2, 11):
        delivered_ts = 52.5 if wid <= 6 else 58.0
        events.append({"ts": delivered_ts, "event": "news_delivered", "work": wid, "report_receipt": True})
    # Fast-path mark ready and merge for all 10
    for wid in range(1, 11):
        ready_ts = 62.0 + wid * 0.5
        merged_ts = ready_ts + 4.0
        observed_ts = merged_ts + 2.5
        events.extend([
            {"ts": ready_ts, "event": "review_marked", "work": wid, "action": "readyToMerge", "proof": "github"},
            {"ts": observed_ts, "event": "pr_merged", "work": wid, "pr_merged_at": merged_ts},
            {"ts": observed_ts + 1.5, "event": "retired", "work": wid},
        ])
    return desc, events


def scenario_dependency_chain_unverified() -> tuple[str, list[dict[str, Any]]]:
    """4-step dependency chain where W1 lacks immediate commit verification and waits for 60s tick()."""
    desc = (
        "4-step dependency chain (W1->W2->W3->W4) where W1 ends without verifiedCommit and blocks W2 "
        "until OrchestratorDesk.tick() (60s) reconciles it, plus an idle news-delivery delay."
    )
    events: list[dict[str, Any]] = [
        {"ts": 0.0, "event": "lead_state", "state": "idle"},
        {"ts": 0.0, "event": "dispatched", "work": 1, "kind": "change"},
        {"ts": 0.0, "event": "dispatched", "work": 2, "kind": "change", "after": [1]},
        {"ts": 0.0, "event": "dispatched", "work": 3, "kind": "change", "after": [2]},
        {"ts": 0.0, "event": "dispatched", "work": 4, "kind": "change", "after": [3]},
        # W1 runs and finishes at t=30 without verified commit
        {"ts": 0.5, "event": "claimed", "work": 1},
        {"ts": 4.5, "event": "started", "work": 1},
        {"ts": 30.0, "event": "turn_ended", "work": 1, "state": "inReview", "verified_commit": False},
        {"ts": 30.1, "event": "news_queued", "work": 1},
        # Next tick() at t=60 reconciles unverified commit and delivers news
        {"ts": 60.0, "event": "commit_verified", "work": 1},
        {"ts": 60.2, "event": "news_delivered", "work": 1, "report_receipt": True},
        # W2 starts after commit_verified at t=60
        {"ts": 61.0, "event": "claimed", "work": 2},
        {"ts": 65.0, "event": "started", "work": 2},
        {"ts": 95.0, "event": "turn_ended", "work": 2, "state": "inReview", "verified_commit": True},
        {"ts": 95.1, "event": "news_queued", "work": 2},
        {"ts": 96.0, "event": "news_delivered", "work": 2, "report_receipt": True},
        # W3 starts right after W2 verified
        {"ts": 95.8, "event": "claimed", "work": 3},
        {"ts": 100.0, "event": "started", "work": 3},
        {"ts": 130.0, "event": "turn_ended", "work": 3, "state": "inReview", "verified_commit": True},
        {"ts": 130.1, "event": "news_queued", "work": 3},
        {"ts": 131.0, "event": "news_delivered", "work": 3, "report_receipt": True},
        # W4 starts after W3
        {"ts": 130.7, "event": "claimed", "work": 4},
        {"ts": 135.0, "event": "started", "work": 4},
        {"ts": 165.0, "event": "turn_ended", "work": 4, "state": "inReview", "verified_commit": True},
        {"ts": 165.1, "event": "news_queued", "work": 4},
        {"ts": 166.0, "event": "news_delivered", "work": 4, "report_receipt": True},
    ]
    for wid, base in [(1, 170.0), (2, 174.0), (3, 178.0), (4, 182.0)]:
        events.extend([
            {"ts": base, "event": "review_marked", "work": wid, "action": "readyToMerge", "proof": "github"},
            {"ts": base + 5.0, "event": "pr_merged", "work": wid, "pr_merged_at": base + 3.0},
            {"ts": base + 6.5, "event": "retired", "work": wid},
        ])
    return desc, events


def scenario_review_and_merge_pipeline() -> tuple[str, list[dict[str, Any]]]:
    """3 changes with 1-2 review rounds, verifying(waitingOn:) hold, and verification->merge delay."""
    desc = (
        "3 changes exercising 1-2 review rounds (preserving reviewLimit=2), a changesRequested loop, "
        "a verifying(waitingOn:) hold, and readyToMerge -> pr_merged -> retired timing."
    )
    events: list[dict[str, Any]] = [
        {"ts": 0.0, "event": "lead_state", "state": "idle"},
        # W1: clean 1-round review -> readyToMerge -> merged (external pr_merged_at known)
        {"ts": 0.0, "event": "dispatched", "work": 1, "kind": "change"},
        {"ts": 0.4, "event": "claimed", "work": 1},
        {"ts": 4.0, "event": "started", "work": 1},
        {"ts": 40.0, "event": "turn_ended", "work": 1, "state": "inReview", "verified_commit": True},
        {"ts": 40.1, "event": "news_queued", "work": 1},
        {"ts": 41.0, "event": "news_delivered", "work": 1, "report_receipt": True},
        {"ts": 43.0, "event": "dispatched", "work": 4, "kind": "review", "reviews": 1},
        {"ts": 43.5, "event": "claimed", "work": 4},
        {"ts": 47.0, "event": "started", "work": 4},
        {"ts": 67.0, "event": "turn_ended", "work": 4, "state": "done"},
        {"ts": 67.1, "event": "news_queued", "work": 4},
        {"ts": 68.0, "event": "news_delivered", "work": 4, "report_receipt": True},
        {"ts": 70.0, "event": "review_marked", "work": 1, "action": "readyToMerge", "proof": "github"},
        {"ts": 95.0, "event": "pr_merged", "work": 1, "pr_merged_at": 80.0},
        {"ts": 97.0, "event": "retired", "work": 1},

        # W2: 2 review rounds (hits reviewLimit=2) -> readyToMerge -> merged (poll lag visible)
        {"ts": 0.0, "event": "dispatched", "work": 2, "kind": "change"},
        {"ts": 0.6, "event": "claimed", "work": 2},
        {"ts": 4.5, "event": "started", "work": 2},
        {"ts": 45.0, "event": "turn_ended", "work": 2, "state": "inReview", "verified_commit": True},
        {"ts": 45.1, "event": "news_queued", "work": 2},
        {"ts": 46.0, "event": "news_delivered", "work": 2, "report_receipt": True},
        {"ts": 48.0, "event": "dispatched", "work": 5, "kind": "review", "reviews": 2},
        {"ts": 48.5, "event": "claimed", "work": 5},
        {"ts": 52.0, "event": "started", "work": 5},
        {"ts": 72.0, "event": "turn_ended", "work": 5, "state": "done"},
        {"ts": 73.0, "event": "review_marked", "work": 2, "action": "changesRequested"},
        {"ts": 75.0, "event": "started", "work": 2},
        {"ts": 95.0, "event": "turn_ended", "work": 2, "state": "inReview", "verified_commit": True},
        {"ts": 97.0, "event": "dispatched", "work": 6, "kind": "review", "reviews": 2},
        {"ts": 97.5, "event": "claimed", "work": 6},
        {"ts": 101.0, "event": "started", "work": 6},
        {"ts": 118.0, "event": "turn_ended", "work": 6, "state": "done"},
        {"ts": 120.0, "event": "review_marked", "work": 2, "action": "readyToMerge", "proof": "local"},
        {"ts": 148.0, "event": "pr_merged", "work": 2, "pr_merged_at": 130.0},
        {"ts": 150.0, "event": "retired", "work": 2},

        # W3: verifying hold waitingOn W1 -> then readyToMerge -> merged
        {"ts": 0.0, "event": "dispatched", "work": 3, "kind": "change"},
        {"ts": 0.8, "event": "claimed", "work": 3},
        {"ts": 5.0, "event": "started", "work": 3},
        {"ts": 50.0, "event": "turn_ended", "work": 3, "state": "inReview", "verified_commit": True},
        {"ts": 55.0, "event": "review_marked", "work": 3, "action": "verifying", "waiting_on": 1},
        {"ts": 100.0, "event": "review_marked", "work": 3, "action": "readyToMerge", "proof": "github"},
        {"ts": 135.0, "event": "pr_merged", "work": 3, "pr_merged_at": 115.0},
        {"ts": 137.5, "event": "retired", "work": 3},
    ]
    return desc, events


def scenario_completion_gap_and_interruptions() -> tuple[str, list[dict[str, Any]]]:
    """5 objectives where 5/5 workers complete turns but only 2/5 deliver, with mixed interruptions."""
    desc = (
        "5 objectives showing worker-completion vs objective-delivery gap (5/5 completed turns, "
        "2/5 verified deliveries) and preserved vs unnecessary vs unknown interruptions."
    )
    events: list[dict[str, Any]] = [
        {"ts": 0.0, "event": "lead_state", "state": "idle"},
        # W1: delivered change
        {"ts": 0.0, "event": "dispatched", "work": 1, "kind": "change"},
        {"ts": 0.5, "event": "claimed", "work": 1},
        {"ts": 4.0, "event": "started", "work": 1},
        {"ts": 34.0, "event": "turn_ended", "work": 1, "state": "inReview", "verified_commit": True},
        {"ts": 34.1, "event": "news_queued", "work": 1},
        {"ts": 35.0, "event": "news_delivered", "work": 1, "report_receipt": True},
        {"ts": 40.0, "event": "review_marked", "work": 1, "action": "readyToMerge", "proof": "github"},
        {"ts": 50.0, "event": "pr_merged", "work": 1},
        {"ts": 52.0, "event": "retired", "work": 1},

        # W2: delivered research (done with durable reportReceipt)
        {"ts": 0.0, "event": "dispatched", "work": 2, "kind": "research"},
        {"ts": 0.7, "event": "claimed", "work": 2},
        {"ts": 4.2, "event": "started", "work": 2},
        {"ts": 25.0, "event": "turn_ended", "work": 2, "state": "done"},
        {"ts": 25.1, "event": "news_queued", "work": 2},
        {"ts": 26.0, "event": "news_delivered", "work": 2, "report_receipt": True},
        {"ts": 27.0, "event": "settled", "work": 2, "state": "done"},

        # W3: worker completed turn, stuck inReview with no verified commit
        {"ts": 0.0, "event": "dispatched", "work": 3, "kind": "change"},
        {"ts": 0.9, "event": "claimed", "work": 3},
        {"ts": 4.8, "event": "started", "work": 3},
        {"ts": 38.0, "event": "turn_ended", "work": 3, "state": "inReview", "verified_commit": False},
        {"ts": 38.1, "event": "news_queued", "work": 3},
        {"ts": 39.0, "event": "news_delivered", "work": 3, "report_receipt": True},

        # W4: worker completed turn, missing final reply -> needsYou + retirementIssue
        {"ts": 0.0, "event": "dispatched", "work": 4, "kind": "change"},
        {"ts": 1.1, "event": "claimed", "work": 4},
        {"ts": 5.0, "event": "started", "work": 4},
        {
            "ts": 42.0,
            "event": "turn_ended",
            "work": 4,
            "state": "needsYou",
            "verified_commit": True,
            "retirement_issue": "Thread kept: The final reply could not be verified. Inspect the worker thread.",
        },

        # W5: worker completed turn, later stopped without superseding merged commit
        {"ts": 0.0, "event": "dispatched", "work": 5, "kind": "change"},
        {"ts": 5.5, "event": "claimed", "work": 5},
        {"ts": 9.5, "event": "started", "work": 5},
        {"ts": 45.0, "event": "turn_ended", "work": 5, "state": "inReview", "verified_commit": True},
        {"ts": 55.0, "event": "settled", "work": 5, "state": "stopped", "superseded_by_merged_commit": False},

        # Interruptions: 2 preserved, 3 unnecessary, 1 unknown
        {
            "ts": 0.2,
            "event": "interruption",
            "work": 1,
            "interruption_kind": "needs_you",
            "reason_class": "human_approval",
            "resolved_by": "human",
        },
        {
            "ts": 41.0,
            "event": "interruption",
            "work": 3,
            "interruption_kind": "needs_you",
            "reason_class": "review_cap",
            "resolved_by": "human",
        },
        {
            "ts": 15.0,
            "event": "interruption",
            "work": 2,
            "interruption_kind": "consultation",
            "reason_class": "presentation_question",
            "resolved_by": "human",
        },
        {
            "ts": 30.0,
            "event": "interruption",
            "work": 3,
            "interruption_kind": "quiet",
            "reason_class": "false_quiet",
            "resolved_by": "auto",
        },
        {
            "ts": 48.0,
            "event": "interruption",
            "work": 4,
            "interruption_kind": "reminder",
            "reason_class": "duplicate_reminder",
            "resolved_by": "none",
        },
        {
            "ts": 53.0,
            "event": "interruption",
            "work": 5,
            "interruption_kind": "needs_you",
            "reason_class": "unknown",
            "resolved_by": "unknown",
        },
    ]
    return desc, events


def scenario_snapshot_only_partial_evidence() -> tuple[str, list[dict[str, Any]]]:
    """Final state.json-like snapshot only: proves missing intermediate metrics stay 'unknown'."""
    desc = (
        "Persisted-snapshot-only fixture (simulating state.json without lifecycle event log). "
        "Verifies unmeasurable latency/utilization/interruption metrics stay explicitly 'unknown'."
    )
    events: list[dict[str, Any]] = [
        {
            "ts": 120.0,
            "event": "snapshot_work",
            "work": 1,
            "kind": "change",
            "state": "merged",
            "created_at": 0.0,
            "reported_at": 45.0,
            "verified_commit": True,
            "report_receipt": True,
            "worker_completed": True,
            "review_rounds": 1,
        },
        {
            "ts": 120.0,
            "event": "snapshot_work",
            "work": 2,
            "kind": "change",
            "state": "inReview",
            "created_at": 0.0,
            "reported_at": 60.0,
            "verified_commit": False,
            "report_receipt": True,
            "worker_completed": True,
            "review_rounds": 0,
        },
    ]
    return desc, events


BUILTIN_SCENARIOS = {
    "wide-parallel-batch": scenario_wide_parallel_batch,
    "dependency-chain-unverified": scenario_dependency_chain_unverified,
    "review-and-merge-pipeline": scenario_review_and_merge_pipeline,
    "completion-gap-and-interruptions": scenario_completion_gap_and_interruptions,
    "snapshot-only-partial-evidence": scenario_snapshot_only_partial_evidence,
}

# Reproducible baseline regression checks for built-in synthetic scenarios.
# Each rule asserts a concrete property of the analyzer & baseline fixture.
BASELINE_CHECKS: dict[str, dict[str, Any]] = {
    "wide-parallel-batch": {
        "max_dispatch_p95_s": 17.0,
        "max_avoidable_wait_s": 75.0,
        "min_utilization_ratio": 0.70,
        "min_objective_delivered_rate": 1.0,
        "max_unnecessary_interruptions": 0,
    },
    "dependency-chain-unverified": {
        "max_dispatch_p95_s": 6.0,
        "min_unverified_commit_wait_s": 25.0,  # Baseline documents the 30s wait for 60s tick()
        "min_objective_delivered_rate": 1.0,
    },
    "review-and-merge-pipeline": {
        "max_review_dispatch_to_complete_p95_s": 30.0,
        "max_ready_to_merge_observed_p95_s": 40.0,
        "min_objective_delivered_rate": 1.0,
        "expected_review_cap_hits": 1,
    },
    "completion-gap-and-interruptions": {
        "expected_worker_completed_count": 5,
        "expected_objective_delivered_count": 2,
        "expected_completion_without_delivery_count": 3,
        "expected_necessary_interruptions": 2,
        "expected_unnecessary_interruptions": 3,
        "expected_unknown_interruptions": 1,
    },
    "snapshot-only-partial-evidence": {
        "must_be_unknown": [
            "dispatch_latency",
            "avoidable_waits",
            "parallel_utilization",
            "review_turnaround",
            "verification_to_merge",
            "interruptions",
        ],
        "expected_objective_delivered_count": 1,
        "expected_completion_without_delivery_count": 1,
    },
}


def evaluate_baseline(results: list[dict[str, Any]], rules: dict[str, dict[str, Any]] = BASELINE_CHECKS) -> list[str]:
    failures: list[str] = []
    by_name = {r["scenario"]: r for r in results}
    for name, check in rules.items():
        if name not in by_name:
            failures.append(f"{name}: scenario missing from results")
            continue
        m = by_name[name]["metrics"]
        if "max_dispatch_p95_s" in check:
            val = (m["dispatch_latency"]["ready_to_start_s"] or {}).get("p95")
            if val is None or val > check["max_dispatch_p95_s"]:
                failures.append(f"{name}: dispatch p95={val}s > {check['max_dispatch_p95_s']}s")
        if "max_avoidable_wait_s" in check:
            val = m["avoidable_waits"]["total_provably_avoidable_wait_s"]
            if val is None or val > check["max_avoidable_wait_s"]:
                failures.append(f"{name}: total_provably_avoidable_wait={val}s > {check['max_avoidable_wait_s']}s")
        if "min_unverified_commit_wait_s" in check:
            val = (m["avoidable_waits"]["unverified_commit_wait_s"] or {}).get("max")
            if val is None or val < check["min_unverified_commit_wait_s"]:
                failures.append(
                    f"{name}: unverified_commit_wait max={val}s < {check['min_unverified_commit_wait_s']}s"
                )
        if "min_utilization_ratio" in check:
            val = m["parallel_utilization"]["utilization_ratio"]
            if val is None or val < check["min_utilization_ratio"]:
                failures.append(f"{name}: utilization_ratio={val} < {check['min_utilization_ratio']}")
        if "max_review_dispatch_to_complete_p95_s" in check:
            val = (m["review_turnaround"]["review_dispatch_to_complete_s"] or {}).get("p95")
            if val is None or val > check["max_review_dispatch_to_complete_p95_s"]:
                failures.append(
                    f"{name}: review_dispatch_to_complete p95={val}s > {check['max_review_dispatch_to_complete_p95_s']}s"
                )
        if "max_ready_to_merge_observed_p95_s" in check:
            val = (m["verification_to_merge"]["ready_to_merge_observed_s"] or {}).get("p95")
            if val is None or val > check["max_ready_to_merge_observed_p95_s"]:
                failures.append(
                    f"{name}: ready_to_merge_observed p95={val}s > {check['max_ready_to_merge_observed_p95_s']}s"
                )
        if "min_objective_delivered_rate" in check:
            val = m["delivery_vs_completion"]["objective_delivered_rate"]
            if val is None or val < check["min_objective_delivered_rate"]:
                failures.append(
                    f"{name}: objective_delivered_rate={val} < {check['min_objective_delivered_rate']}"
                )
        if "expected_review_cap_hits" in check:
            val = m["review_turnaround"]["review_cap_hits"]
            if val != check["expected_review_cap_hits"]:
                failures.append(f"{name}: review_cap_hits={val} != {check['expected_review_cap_hits']}")
        if "expected_worker_completed_count" in check:
            val = m["delivery_vs_completion"]["worker_completed_count"]
            if val != check["expected_worker_completed_count"]:
                failures.append(
                    f"{name}: worker_completed_count={val} != {check['expected_worker_completed_count']}"
                )
        if "expected_objective_delivered_count" in check:
            val = m["delivery_vs_completion"]["objective_delivered_count"]
            if val != check["expected_objective_delivered_count"]:
                failures.append(
                    f"{name}: objective_delivered_count={val} != {check['expected_objective_delivered_count']}"
                )
        if "expected_completion_without_delivery_count" in check:
            val = m["delivery_vs_completion"]["completion_without_delivery_count"]
            if val != check["expected_completion_without_delivery_count"]:
                failures.append(
                    f"{name}: completion_without_delivery_count={val} != {check['expected_completion_without_delivery_count']}"
                )
        if "max_unnecessary_interruptions" in check:
            val = m["interruptions"]["unnecessary"]
            if val > check["max_unnecessary_interruptions"]:
                failures.append(
                    f"{name}: unnecessary_interruptions={val} > {check['max_unnecessary_interruptions']}"
                )
        if "expected_necessary_interruptions" in check:
            val = m["interruptions"]["necessary_preserved"]
            if val != check["expected_necessary_interruptions"]:
                failures.append(
                    f"{name}: necessary_preserved={val} != {check['expected_necessary_interruptions']}"
                )
        if "expected_unnecessary_interruptions" in check:
            val = m["interruptions"]["unnecessary"]
            if val != check["expected_unnecessary_interruptions"]:
                failures.append(
                    f"{name}: unnecessary={val} != {check['expected_unnecessary_interruptions']}"
                )
        if "expected_unknown_interruptions" in check:
            val = m["interruptions"]["unknown_classification"]
            if val != check["expected_unknown_interruptions"]:
                failures.append(
                    f"{name}: unknown_classification={val} != {check['expected_unknown_interruptions']}"
                )
        for metric_key in check.get("must_be_unknown", []):
            status = m[metric_key]["status"]
            if status != "unknown":
                failures.append(f"{name}: {metric_key}.status={status!r}, expected 'unknown'")
    return failures


def compare_reports(before: dict[str, Any], after: dict[str, Any]) -> list[dict[str, Any]]:
    """Compute scenario-by-scenario deltas between two JSON benchmark reports."""
    before_map = {r["scenario"]: r for r in before.get("scenarios", [])}
    after_map = {r["scenario"]: r for r in after.get("scenarios", [])}
    diffs: list[dict[str, Any]] = []
    for name in sorted(set(before_map) | set(after_map)):
        b = before_map.get(name)
        a = after_map.get(name)
        if not b or not a:
            diffs.append({"scenario": name, "status": "added" if a else "removed"})
            continue
        bm, am = b["metrics"], a["metrics"]

        def delta(old: float | None, new: float | None) -> float | None:
            if old is None or new is None:
                return None
            return round(new - old, 4)

        diffs.append({
            "scenario": name,
            "dispatch_p95_delta_s": delta(
                (bm["dispatch_latency"]["ready_to_start_s"] or {}).get("p95"),
                (am["dispatch_latency"]["ready_to_start_s"] or {}).get("p95"),
            ),
            "avoidable_wait_delta_s": delta(
                bm["avoidable_waits"]["total_provably_avoidable_wait_s"],
                am["avoidable_waits"]["total_provably_avoidable_wait_s"],
            ),
            "utilization_ratio_delta": delta(
                bm["parallel_utilization"]["utilization_ratio"],
                am["parallel_utilization"]["utilization_ratio"],
            ),
            "objective_delivered_rate_delta": delta(
                bm["delivery_vs_completion"]["objective_delivered_rate"],
                am["delivery_vs_completion"]["objective_delivered_rate"],
            ),
            "unnecessary_interruptions_delta": delta(
                bm["interruptions"]["unnecessary"],
                am["interruptions"]["unnecessary"],
            ),
        })
    return diffs


def format_markdown(report: dict[str, Any]) -> str:
    lines = [
        "# Orchestrator Benchmark & Lifecycle Diagnostics (Synthetic Baseline)",
        "",
        f"Host constants modeled: `maxConcurrentStarts={HOST_CONSTANTS['max_concurrent_starts']}`, "
        f"`tickInterval={int(HOST_CONSTANTS['tick_interval_s'])}s`, "
        f"`restartGrace={int(HOST_CONSTANTS['restart_grace_s'])}s`, "
        f"`quietAfter={int(HOST_CONSTANTS['quiet_after_s'])}s`, "
        f"`reviewLimit={HOST_CONSTANTS['review_limit']}`.",
        "",
        "| Scenario | Dispatch p50/p95 (s) | Avoidable wait (s) | Parallel util | Review p50 (s) | Ready->Merge p50 (s) | Delivered / Completed | Unnecessary / Total int. |",
        "| --- | --- | --- | --- | --- | --- | --- | --- |",
    ]
    for r in report["scenarios"]:
        m = r["metrics"]
        d = m["dispatch_latency"]
        disp = (
            f"{d['ready_to_start_s']['p50']} / {d['ready_to_start_s']['p95']}"
            if d["ready_to_start_s"]
            else "unknown"
        )
        aw = m["avoidable_waits"]
        avoid = (
            f"{aw['total_provably_avoidable_wait_s']} ({aw['status']})"
            if aw["total_provably_avoidable_wait_s"] is not None
            else "unknown"
        )
        pu = m["parallel_utilization"]
        util = (
            f"{pu['utilization_ratio']:.2f} (peak {pu['peak_concurrent_working']})"
            if pu["utilization_ratio"] is not None
            else "unknown"
        )
        rv = m["review_turnaround"]
        rev = (
            f"{rv['review_dispatch_to_complete_s']['p50']}"
            if rv["review_dispatch_to_complete_s"]
            else (f"mark {rv['in_review_to_mark_s']['p50']}" if rv["in_review_to_mark_s"] else "unknown")
        )
        vm = m["verification_to_merge"]
        vtm = (
            f"{vm['ready_to_merge_observed_s']['p50']} ({vm['status']})"
            if vm["ready_to_merge_observed_s"]
            else "unknown"
        )
        dc = m["delivery_vs_completion"]
        deliv = f"{dc['objective_delivered_count']} / {dc['worker_completed_count']} (of {dc['total_objectives']})"
        intr = m["interruptions"]
        int_str = (
            "unknown"
            if intr["status"] == "unknown"
            else f"{intr['unnecessary']} / {intr['total']} (unk: {intr['unknown_classification']})"
        )
        lines.append(f"| `{r['scenario']}` | {disp} | {avoid} | {util} | {rev} | {vtm} | {deliv} | {int_str} |")

    lines.append("")
    lines.append("## Unknowns & Evidence Boundaries")
    for r in report["scenarios"]:
        reasons: list[str] = []
        for metric_name, data in r["metrics"].items():
            for reason in data.get("unknown_reasons", []):
                reasons.append(f"- `{r['scenario']}` / `{metric_name}` ({data['status']}): {reason}")
        if reasons:
            lines.extend(reasons)
    return "\n".join(lines) + "\n"


def load_jsonl(path: Path) -> list[dict[str, Any]]:
    _check_scratch_path(path)
    events: list[dict[str, Any]] = []
    for lineno, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue
        try:
            obj = json.loads(stripped)
        except json.JSONDecodeError as exc:
            raise ValueError(f"{path}:{lineno}: invalid JSON: {exc}") from exc
        if not isinstance(obj, dict):
            raise ValueError(f"{path}:{lineno}: expected JSON object")
        events.append(obj)
    return events


def run_builtin(selected: list[str] | None = None) -> dict[str, Any]:
    names = selected or list(BUILTIN_SCENARIOS.keys())
    unknown = [n for n in names if n not in BUILTIN_SCENARIOS]
    if unknown:
        raise ValueError(f"Unknown scenario(s): {', '.join(unknown)}")
    scenarios = []
    for name in names:
        desc, events = BUILTIN_SCENARIOS[name]()
        scenarios.append(analyze_trace(events, name=name, description=desc))
    return {"host_constants": HOST_CONSTANTS, "scenarios": scenarios}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Developer-only orchestrator benchmark & lifecycle diagnostics.")
    parser.add_argument("--scenario", action="append", help="Run only named built-in scenario(s).")
    parser.add_argument("--trace", type=Path, help="Analyze a scratch/synthetic JSONL lifecycle event trace.")
    parser.add_argument("--format", choices=("markdown", "json"), default="markdown")
    parser.add_argument("--check-baseline", action="store_true", help="Verify built-in scenarios against regression checks.")
    parser.add_argument("--baseline", type=Path, help="Before JSON report for comparison.")
    parser.add_argument("--compare", type=Path, help="After JSON report for comparison.")
    parser.add_argument("--out", type=Path, help="Write report output to this file instead of stdout.")
    args = parser.parse_args(argv)

    if args.check_baseline and args.trace:
        parser.error("--check-baseline applies to built-in synthetic scenarios, not --trace")

    if args.out is not None:
        _check_scratch_path(args.out)

    if args.baseline or args.compare:
        if not (args.baseline and args.compare):
            parser.error("--baseline and --compare must be supplied together")
        _check_scratch_path(args.baseline)
        _check_scratch_path(args.compare)
        before = json.loads(args.baseline.read_text(encoding="utf-8"))
        after = json.loads(args.compare.read_text(encoding="utf-8"))
        diffs = compare_reports(before, after)
        text = json.dumps({"comparison": diffs}, indent=2) + "\n"
        if args.out:
            _check_scratch_path(args.out)
            args.out.write_text(text, encoding="utf-8")
        else:
            sys.stdout.write(text)
        return 0

    if args.trace:
        events = load_jsonl(args.trace)
        report = {
            "host_constants": HOST_CONSTANTS,
            "scenarios": [analyze_trace(events, name=args.trace.stem, description=f"Trace from {args.trace.name}")],
        }
    else:
        report = run_builtin(args.scenario)

    text = (json.dumps(report, indent=2) + "\n") if args.format == "json" else format_markdown(report)
    if args.out:
        _check_scratch_path(args.out)
        args.out.write_text(text, encoding="utf-8")
    else:
        sys.stdout.write(text)

    if args.check_baseline:
        failures = evaluate_baseline(report["scenarios"])
        if failures:
            sys.stderr.write("Baseline regression checks FAILED:\n" + "\n".join(f"- {f}" for f in failures) + "\n")
            return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
