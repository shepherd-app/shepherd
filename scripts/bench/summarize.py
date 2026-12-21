#!/usr/bin/env python3
"""Summarize the harness benchmark's JSON lines (Tests/ShepherdSessionsIntegrationTests/HarnessBenchmarkTests.swift).

    scripts/bench/summarize.py <results.jsonl>... [--csv-dir DIR] [--markdown FILE]

For each mode, scenario, harness and metric: n, median, p90, mean, standard deviation, min and max, then Kestrel
against pi: the difference of medians (Kestrel minus pi, negative is Kestrel faster or smaller), as milliseconds and as a
percentage of pi's, with a 95% bootstrap interval. Warm-up rows (rep -1) are counted and left out of every statistic.
"""

import argparse
import csv
import json
import math
import random
import statistics
import sys
from collections import defaultdict
from pathlib import Path

METRICS = {
    "start": ["usable_ms", "state_ms", "spawn_ms", "raw_get_state_ms", "startup_cpu_ms", "idle_rss_mb", "idle_footprint_mb"],
    "resume": ["usable_ms", "spawn_ms", "rss_mb", "footprint_mb"],
    "turn": ["ttft_ms", "first_text_state_ms", "first_delta_ms", "total_ms", "settled_ms", "first_wait_ms", "wait_ms",
             "stream_ms", "tool_ms", "harness_gap_ms", "events", "host_ms", "host_max_ms", "snapshot_ms", "cpu_ms",
             "rss_mb", "footprint_mb", "requests", "tool_calls", "input_tokens", "output_tokens", "cache_read_tokens",
             "provider_pre_ms", "provider_to_first_delta_ms", "provider_to_end_ms", "provider_between_ms",
             "provider_model_ms", "provider_bytes_in_first", "provider_title_requests", "load1"],
}
SCENARIO_ORDER = ["start", "trivial", "long", "tools", "context-setup", "resume", "context", "eval"]


def load(paths):
    rows, runs = [], []
    for path in paths:
        for line in Path(path).read_text().splitlines():
            if not line.strip():
                continue
            row = json.loads(line)
            (runs if row.get("kind") == "run" else rows).append(row)
    return rows, runs


def mode_of(row, runs):
    for run in runs:
        if run.get("run") == row.get("run"):
            return run.get("mode")
    return "?"


def p90(values):
    ordered = sorted(values)
    return ordered[max(0, math.ceil(0.9 * len(ordered)) - 1)]


def stats(values):
    values = [v for v in values if isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v)]
    if not values:
        return None
    return {"n": len(values), "median": statistics.median(values), "p90": p90(values), "mean": statistics.fmean(values),
            "stdev": statistics.stdev(values) if len(values) > 1 else 0.0, "min": min(values), "max": max(values),
            "values": values}


def bootstrap(a, b, rounds=4000, seed=7):
    """95% interval of median(a) - median(b), resampling each side."""
    rng = random.Random(seed)
    diffs = sorted(statistics.median(rng.choices(a, k=len(a))) - statistics.median(rng.choices(b, k=len(b)))
                   for _ in range(rounds))
    return diffs[int(0.025 * rounds)], diffs[int(0.975 * rounds) - 1]


def fmt(value, digits=1):
    if value is None:
        return "–"
    if isinstance(value, float) and abs(value) >= 1000:
        return f"{value:,.0f}"
    return f"{value:.{digits}f}" if isinstance(value, float) else str(value)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("files", nargs="+")
    parser.add_argument("--csv-dir")
    parser.add_argument("--markdown")
    args = parser.parse_args()
    rows, runs = load(args.files)
    for row in rows:
        row["mode"] = mode_of(row, runs)

    warmups = [r for r in rows if r.get("rep", 0) < 0]
    measured = [r for r in rows if r.get("rep", 0) >= 0]
    groups = defaultdict(list)
    for row in measured:
        groups[(row["mode"], row.get("scenario"), row.get("harness"))].append(row)

    summary = []
    lines = []
    modes = sorted({key[0] for key in groups})
    for mode in modes:
        scenarios = sorted({key[1] for key in groups if key[0] == mode},
                           key=lambda s: SCENARIO_ORDER.index(s) if s in SCENARIO_ORDER else 99)
        lines.append(f"\n### {mode}\n")
        lines.append("| Scenario | Metric | pi median | pi p90 | Kestrel median | Kestrel p90 | Kestrel − pi (median) | 95% CI | n (pi/K) |")
        lines.append("|---|---|--:|--:|--:|--:|--:|--:|--:|")
        for scenario in scenarios:
            pi_rows, k_rows = groups.get((mode, scenario, "pi"), []), groups.get((mode, scenario, "kestrel"), [])
            kind = "start" if scenario == "start" else "resume" if scenario == "resume" else "turn"
            passes = {h: [r.get("pass") for r in rs if isinstance(r.get("pass"), bool)] for h, rs in (("pi", pi_rows), ("kestrel", k_rows))}
            for metric in METRICS[kind]:
                a, b = stats([r.get(metric) for r in k_rows]), stats([r.get(metric) for r in pi_rows])
                if not a and not b:
                    continue
                entry = {"mode": mode, "scenario": scenario, "metric": metric}
                for name, s in (("pi", b), ("kestrel", a)):
                    for key in ("n", "median", "p90", "mean", "stdev", "min", "max"):
                        entry[f"{name}_{key}"] = s[key] if s else None
                if a and b:
                    entry["diff_median"] = a["median"] - b["median"]
                    entry["diff_pct"] = 100 * entry["diff_median"] / b["median"] if b["median"] else None
                    low, high = bootstrap(a["values"], b["values"]) if min(a["n"], b["n"]) > 1 else (None, None)
                    entry["ci_low"], entry["ci_high"] = low, high
                summary.append(entry)
                if metric in ("load1",):
                    continue
                diff = entry.get("diff_median")
                pct = entry.get("diff_pct")
                change = "–" if diff is None else f"{diff:+,.1f}" + (f" ({pct:+.0f}%)" if pct is not None else "")
                ci = "–" if entry.get("ci_low") is None else f"[{entry['ci_low']:+,.1f}, {entry['ci_high']:+,.1f}]"
                lines.append(f"| {scenario} | {metric} | {fmt(entry['pi_median'])} | {fmt(entry['pi_p90'])} | "
                             f"{fmt(entry['kestrel_median'])} | {fmt(entry['kestrel_p90'])} | {change} | {ci} | "
                             f"{entry['pi_n'] or 0}/{entry['kestrel_n'] or 0} |")
            if passes["pi"] or passes["kestrel"]:
                lines.append(f"| {scenario} | pass | {sum(passes['pi'])}/{len(passes['pi'])} | | "
                             f"{sum(passes['kestrel'])}/{len(passes['kestrel'])} | | | | |")

    evals = [r for r in measured if r.get("scenario") == "eval"]
    if evals:
        lines.append("\n### Evals\n")
        lines.append("| Harness | Passed | Wall time total (s) | Median wall (s) | Input tokens | Cached input | Output tokens | Model requests | Tool calls |")
        lines.append("|---|--:|--:|--:|--:|--:|--:|--:|--:|")
        for harness in ("pi", "kestrel"):
            rs = [r for r in evals if r.get("harness") == harness]
            if not rs:
                continue
            walls = [r["total_ms"] / 1000 for r in rs if isinstance(r.get("total_ms"), (int, float))]
            total = lambda key: sum(r.get(key) or 0 for r in rs)
            lines.append(f"| {harness} | {sum(1 for r in rs if r.get('pass') is True)}/{len(rs)} | {sum(walls):.1f} | "
                         f"{statistics.median(walls) if walls else 0:.1f} | {total('input_tokens'):,.0f} | {total('cache_read_tokens'):,.0f} | "
                         f"{total('output_tokens'):,.0f} | {total('requests'):,.0f} | {total('tool_calls'):,.0f} |")
        lines.append("\n| Task | pi | Kestrel |")
        lines.append("|---|---|---|")
        for task in sorted({r.get("task") for r in evals}):
            cell = lambda h: ", ".join(("pass" if r.get("pass") else "fail") + (f" {r['total_ms'] / 1000:.1f}s" if isinstance(r.get("total_ms"), (int, float)) else "")
                                       for r in evals if r.get("task") == task and r.get("harness") == h)
            lines.append(f"| {task} | {cell('pi')} | {cell('kestrel')} |")

    errors = [r for r in rows if r.get("errors") or r.get("error")]
    lines.append(f"\nRows: {len(measured)} measured, {len(warmups)} warm-up (rep -1, left out), {len(errors)} with errors.")
    for r in errors:
        lines.append(f"- {r.get('mode')} {r.get('scenario')} {r.get('harness')} rep {r.get('rep')}: {r.get('errors') or r.get('error')}")
    text = "\n".join(lines)
    print(text)
    if args.markdown:
        Path(args.markdown).write_text(text + "\n")
    if args.csv_dir:
        out = Path(args.csv_dir)
        out.mkdir(parents=True, exist_ok=True)
        keys = sorted({k for r in rows for k in r})
        with open(out / "raw.csv", "w", newline="") as f:
            writer = csv.DictWriter(f, fieldnames=keys)
            writer.writeheader()
            for r in rows:
                writer.writerow({k: json.dumps(v) if isinstance(v, (list, dict)) else v for k, v in r.items()})
        keys = sorted({k for s in summary for k in s})
        with open(out / "summary.csv", "w", newline="") as f:
            writer = csv.DictWriter(f, fieldnames=keys)
            writer.writeheader()
            writer.writerows(summary)


if __name__ == "__main__":
    sys.exit(main())
