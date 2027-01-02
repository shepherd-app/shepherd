"""Regression tests for scripts/orchestrator_bench.py (developer-only orchestrator diagnostics)."""
import hermetic_env  # noqa: F401  (must stay first: scrubs ambient SHEPHERD_*/PI_*)
import contextlib
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import orchestrator_bench as bench


class OrchestratorBenchTests(unittest.TestCase):
    def test_builtin_scenarios_are_deterministic_and_pass_baseline(self):
        first = bench.run_builtin()
        second = bench.run_builtin()
        self.assertEqual(first, second)
        failures = bench.evaluate_baseline(first["scenarios"])
        self.assertEqual(failures, [])

    def test_dispatch_latency_excludes_dependency_execution_time(self):
        events = [
            {"ts": 0.0, "event": "dispatched", "work": 1, "kind": "change"},
            {"ts": 0.0, "event": "dispatched", "work": 2, "kind": "change", "after": [1]},
            {"ts": 1.0, "event": "claimed", "work": 1},
            {"ts": 4.0, "event": "started", "work": 1},
            {"ts": 100.0, "event": "turn_ended", "work": 1, "state": "inReview", "verified_commit": True},
            {"ts": 101.0, "event": "claimed", "work": 2},
            {"ts": 105.0, "event": "started", "work": 2},
            {"ts": 140.0, "event": "turn_ended", "work": 2, "state": "inReview", "verified_commit": True},
        ]
        result = bench.analyze_trace(events, name="chain")
        disp = result["metrics"]["dispatch_latency"]
        self.assertEqual(disp["status"], "measured")
        # W1 ready_to_start = 4.0s, W2 ready_to_start = 105.0 - 100.0 = 5.0s (not 105.0s)
        self.assertEqual(disp["ready_to_start_s"]["min"], 4.0)
        self.assertEqual(disp["ready_to_start_s"]["max"], 5.0)
        self.assertEqual(disp["ready_to_claim_s"]["max"], 1.0)

    def test_avoidable_waits_distinguish_lead_busy_vs_idle_and_missing_lead_state(self):
        base = [
            {"ts": 0.0, "event": "dispatched", "work": 1, "kind": "change"},
            {"ts": 0.0, "event": "claimed", "work": 1},
            {"ts": 2.0, "event": "started", "work": 1},
            {"ts": 10.0, "event": "turn_ended", "work": 1, "state": "inReview", "verified_commit": True},
            {"ts": 10.0, "event": "news_queued", "work": 1},
            {"ts": 30.0, "event": "news_delivered", "work": 1, "report_receipt": True},
        ]
        without_lead = bench.analyze_trace(base, name="no-lead")
        aw_no = without_lead["metrics"]["avoidable_waits"]
        self.assertEqual(aw_no["status"], "partial")
        self.assertIsNone(aw_no["news_delivery_lead_idle_wait_s"])
        self.assertEqual(aw_no["news_delivery_wait_s"]["max"], 20.0)
        self.assertTrue(any("lead_state" in r for r in aw_no["unknown_reasons"]))

        with_lead = bench.analyze_trace(
            base + [
                {"ts": 0.0, "event": "lead_state", "state": "busy"},
                {"ts": 25.0, "event": "lead_state", "state": "idle"},
            ],
            name="with-lead",
        )
        aw_yes = with_lead["metrics"]["avoidable_waits"]
        self.assertEqual(aw_yes["status"], "measured")
        # Lead was busy [10, 25], idle [25, 30] -> 5.0s avoidable idle wait
        self.assertEqual(aw_yes["news_delivery_lead_idle_wait_s"]["max"], 5.0)
        self.assertEqual(aw_yes["total_provably_avoidable_wait_s"], 5.0)

    def test_snapshot_only_keeps_unmeasurable_metrics_unknown(self):
        desc, events = bench.scenario_snapshot_only_partial_evidence()
        result = bench.analyze_trace(events, name="snap", description=desc)
        m = result["metrics"]
        for key in (
            "dispatch_latency",
            "avoidable_waits",
            "parallel_utilization",
            "review_turnaround",
            "verification_to_merge",
            "interruptions",
        ):
            self.assertEqual(m[key]["status"], "unknown", f"{key} should be unknown")
            self.assertTrue(m[key]["unknown_reasons"], f"{key} should explain why it is unknown")
        self.assertEqual(m["delivery_vs_completion"]["objective_delivered_count"], 1)
        self.assertEqual(m["delivery_vs_completion"]["completion_without_delivery_count"], 1)
        self.assertEqual(m["delivery_vs_completion"]["semantic_correctness"], "unknown")

    def test_delivery_vs_completion_and_interruption_classification(self):
        desc, events = bench.scenario_completion_gap_and_interruptions()
        result = bench.analyze_trace(events, name="gap", description=desc)
        dc = result["metrics"]["delivery_vs_completion"]
        self.assertEqual(dc["worker_completed_count"], 5)
        self.assertEqual(dc["objective_delivered_count"], 2)
        self.assertEqual(dc["completion_without_delivery_count"], 3)
        self.assertEqual([item["work"] for item in dc["completion_without_delivery_items"]], [3, 4, 5])

        intr = result["metrics"]["interruptions"]
        self.assertEqual(intr["status"], "partial")
        self.assertEqual(intr["necessary_preserved"], 2)
        self.assertEqual(intr["unnecessary"], 3)
        self.assertEqual(intr["unknown_classification"], 1)
        self.assertAlmostEqual(intr["unnecessary_rate"], 0.6)

        vm = result["metrics"]["verification_to_merge"]
        self.assertEqual(vm["status"], "partial")
        self.assertIsNone(vm["pr_merge_poll_lag_s"])
        self.assertTrue(any("pr_merged_at" in r for r in vm["unknown_reasons"]))

    def test_superseded_change_with_merged_commit_counts_as_delivered(self):
        events = [
            {"ts": 0.0, "event": "dispatched", "work": 1, "kind": "change"},
            {"ts": 1.0, "event": "started", "work": 1},
            {"ts": 10.0, "event": "turn_ended", "work": 1, "state": "inReview", "verified_commit": True},
            {"ts": 20.0, "event": "settled", "work": 1, "state": "stopped", "superseded_by_merged_commit": True},
        ]
        result = bench.analyze_trace(events, name="superseded")
        dc = result["metrics"]["delivery_vs_completion"]
        self.assertEqual(dc["objective_delivered_count"], 1)
        self.assertEqual(dc["completion_without_delivery_count"], 0)

    def test_cli_trace_and_compare_and_regression_detection(self):
        with tempfile.TemporaryDirectory() as tmp:
            trace_path = Path(tmp) / "scratch.jsonl"
            _, events = bench.scenario_review_and_merge_pipeline()
            trace_path.write_text("\n".join(json.dumps(e) for e in events) + "\n", encoding="utf-8")

            before_path = Path(tmp) / "before.json"
            after_path = Path(tmp) / "after.json"

            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                code = bench.main(["--trace", str(trace_path), "--format", "json", "--out", str(before_path)])
            self.assertEqual(code, 0)
            before = json.loads(before_path.read_text(encoding="utf-8"))
            self.assertEqual(before["scenarios"][0]["metrics"]["review_turnaround"]["review_cap_hits"], 1)

            # Produce a second report and compare
            code2 = bench.main(["--format", "json", "--out", str(after_path)])
            self.assertEqual(code2, 0)
            cmp_out = io.StringIO()
            with contextlib.redirect_stdout(cmp_out):
                code3 = bench.main(["--baseline", str(after_path), "--compare", str(after_path)])
            self.assertEqual(code3, 0)
            cmp_json = json.loads(cmp_out.getvalue())
            self.assertTrue(all(d["dispatch_p95_delta_s"] in (0.0, None) for d in cmp_json["comparison"]))

            # Regression detection must fail when a threshold is breached
            bad_rules = {"wide-parallel-batch": {"max_dispatch_p95_s": 1.0}}
            failures = bench.evaluate_baseline(json.loads(after_path.read_text(encoding="utf-8"))["scenarios"], bad_rules)
            self.assertEqual(len(failures), 1)
            self.assertIn("dispatch p95", failures[0])

    def test_refuses_live_shepherd_and_personal_paths(self):
        with tempfile.TemporaryDirectory() as tmp:
            mock_home = Path(tmp) / "mock-home"
            for bad in (
                mock_home / "Library/Application Support/Shepherd/state.json",
                mock_home / "Library/Application Support/Shepherd Nightly/state.json",
                mock_home / ".pi/agent/settings.json",
                mock_home / ".agents/skills/foo.md",
            ):
                with self.assertRaises(ValueError):
                    bench._check_scratch_path(bad)

    def test_out_guard_blocks_report_and_comparison_writes_including_symlinks(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            mock_home = root / "mock-home"
            scratch = root / "scratch"
            scratch.mkdir()

            targets = [
                mock_home / "Library/Application Support/Shepherd/state.json",
                mock_home / "Library/Application Support/Shepherd Nightly/state.json",
                mock_home / ".pi/agent/settings.json",
                mock_home / ".agents/skills/foo.md",
            ]
            sentinel = '{"keep":"unchanged"}\n'
            for target in targets:
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(sentinel, encoding="utf-8")

            # Direct symlink to forbidden file and symlinked parent directory
            file_link = scratch / "report-link.json"
            file_link.symlink_to(targets[0])
            dir_link = scratch / "dir-link"
            dir_link.symlink_to(targets[1].parent)
            nested_via_dir_link = dir_link / "state.json"

            # Prepare valid scratch reports for comparison mode
            before_path = scratch / "before.json"
            after_path = scratch / "after.json"
            self.assertEqual(bench.main(["--format", "json", "--out", str(before_path)]), 0)
            self.assertEqual(bench.main(["--format", "json", "--out", str(after_path)]), 0)

            forbidden_outs = [*targets, file_link, nested_via_dir_link]
            for out_path in forbidden_outs:
                with self.assertRaises(ValueError):
                    bench.main(["--format", "json", "--out", str(out_path)])
                with self.assertRaises(ValueError):
                    bench.main([
                        "--baseline", str(before_path),
                        "--compare", str(after_path),
                        "--out", str(out_path),
                    ])

            for target in targets:
                self.assertEqual(target.read_text(encoding="utf-8"), sentinel)

    def test_incompatible_trace_and_check_baseline_fails_before_writing_out(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            trace_path = root / "scratch.jsonl"
            _, events = bench.scenario_review_and_merge_pipeline()
            trace_path.write_text("\n".join(json.dumps(e) for e in events) + "\n", encoding="utf-8")

            existing_out = root / "existing.json"
            sentinel = "UNCHANGED_BEFORE_ERROR\n"
            existing_out.write_text(sentinel, encoding="utf-8")
            new_out = root / "should-not-exist.json"

            for target in (existing_out, new_out):
                err = io.StringIO()
                with contextlib.redirect_stderr(err):
                    with self.assertRaises(SystemExit) as ctx:
                        bench.main(["--trace", str(trace_path), "--check-baseline", "--out", str(target)])
                self.assertEqual(ctx.exception.code, 2)

            self.assertEqual(existing_out.read_text(encoding="utf-8"), sentinel)
            self.assertFalse(new_out.exists())


if __name__ == "__main__":
    unittest.main()
