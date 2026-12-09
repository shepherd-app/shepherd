"""CI planning: which tiers run for a change, and how the full Swift suite divides into lanes."""
import hermetic_env  # noqa: F401  (must stay first: scrubs ambient SHEPHERD_*/PI_*)
import contextlib
import io
import json
import re
import sys
import tempfile
import unittest
from unittest.mock import patch
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import ci_plan


def plan(paths, *options):
    with tempfile.TemporaryDirectory() as directory:
        changed = Path(directory) / "changed.txt"
        changed.write_text("\n".join(paths) + "\n")
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            status = ci_plan.main(["ci_plan.py", str(changed), *options])
    assert status == 0, status
    return {key: json.loads(value) if key in ("filters", "lanes") else value
            for key, value in (line.split("=", 1) for line in output.getvalue().splitlines())}


class AffectedTests(unittest.TestCase):
    def test_validator_only_changes_do_not_run_swift(self):
        paths = ["scripts/validate.py", "Tests/Release/test_validate.py"]
        self.assertFalse(ci_plan.affects_swift(paths))
        self.assertTrue(ci_plan.affects_swift(paths + ["Tests/ShepherdAppIntegrationTests/ReviewFlowTests.swift"]))

    def test_extension_markdown_runs_swift_because_it_is_bundled_but_regular_docs_do_not(self):
        for path in ("Extensions/design-skill/SKILL.md", "Extensions/design-skill/format.md"):
            self.assertTrue(ci_plan.affects_swift([path]), path)
        self.assertFalse(ci_plan.affects_swift(["docs/design-workflow.md"]))

    def test_the_engine_pin_and_its_patches_are_the_only_paths_that_run_the_canary_tier(self):
        self.assertTrue(ci_plan.runs_canary(["README.md", "scripts/pi-engine-pin.json"]))
        self.assertTrue(ci_plan.runs_canary(["scripts/pi-engine-patches/skills.patch"]))
        self.assertFalse(ci_plan.runs_canary(["scripts/pi_engine.py", "Tests/Extensions/pi-mcp.canary.test.mjs"]))


class PlanTests(unittest.TestCase):
    def test_the_fast_tier_runs_the_unit_targets_in_one_lane(self):
        result = plan(["Sources/ShepherdApp/Thread/ThreadView.swift"], "--tier", "fast")
        self.assertEqual((result["swift"], result["tier"], result["lanes"]), ("true", "fast", ["selected"]))
        unit = ["ShepherdCoreUnitTests.AgentTests/id()", "ShepherdRemoteUnitTests.ClientTests/identity()"]
        slow = ["ShepherdAppIntegrationTests.ThreadScrollingTests/scroll()", "ShepherdPreviewTests.ThreadPreviewTests/render()",
                "DesignSurfaceKitIntegrationTests.DesignBoardViewTests/render()"]
        pattern = ci_plan.validated_filter(unit + slow, result["filters"])
        self.assertEqual([name for name in unit + slow if re.search(pattern, name)], unit)

    def test_the_full_tier_runs_every_native_test_across_four_lanes(self):
        result = plan(["Sources/ShepherdApp/Thread/ThreadView.swift"])
        self.assertEqual((result["tier"], result["filters"], result["lanes"]),
                         ("full", [], ["thread", "features", "app", "other"]))

    def test_previews_render_light_and_dark_in_the_full_tier_and_only_a_manual_larger_text_run_adds_it(self):
        change = ["Sources/ShepherdApp/Thread/ThreadView.swift"]
        self.assertEqual(plan(change, "--tier", "fast")["previews"], "none")
        self.assertEqual(plan(change)["previews"], "light-dark")
        larger = plan(change, "--tier", "larger-text")
        self.assertEqual((larger["tier"], larger["previews"], larger["lanes"]), ("full", "larger-text", ["thread", "features", "app", "other"]))
        self.assertEqual(plan(change, "--ui-diagnostics")["previews"], "none")
        self.assertEqual(plan(["docs/testing.md"], "--tier", "larger-text")["previews"], "none")

    def test_a_change_no_swift_reads_runs_no_swift_in_either_tier(self):
        for options in ([], ["--tier", "fast"]):
            result = plan(["docs/testing.md", "Tests/Release/test_ci_plan.py"], *options)
            self.assertEqual((result["swift"], result["filters"]), ("false", []), options)

    def test_a_pin_change_asks_for_the_canary_tier_and_nothing_else_does(self):
        self.assertEqual(plan(["scripts/pi-engine-pin.json"], "--tier", "fast")["canary"], "true")
        self.assertEqual(plan(["Sources/ShepherdCore/Models.swift"], "--tier", "fast")["canary"], "false")

    def test_manual_ui_diagnostics_run_only_the_named_suites_in_one_lane(self):
        result = plan(["Package.swift"], "--ui-diagnostics")
        self.assertEqual((result["filters"], result["lanes"]), (ci_plan.UI_DIAGNOSTICS, ["selected"]))
        ids = [f"ShepherdAppIntegrationTests.{name}/case()" for name in (
            "ComposerMenuTests", "ThreadCodeBlockTests", "PaneControlTests", "ThreadScrollingTests", "IdleCostTests",
            "ThreadCompletionMatrixTests", "ThreadCompletionReproductionTests", "RemoteBrowserDriveTests",
            "ThreadJumpPressTests", "ThreadTailGuardTests", "ThreadTailFlowTests", "ThreadSendScrollTests",
            "ThreadBlankScreenTests", "DesignPerformanceTests")]
        ids.append("ShepherdAppIntegrationTests.UnrelatedTests/case()")
        pattern = ci_plan.validated_filter(ids, ci_plan.UI_DIAGNOSTICS)
        self.assertEqual([name for name in ids if re.search(pattern, name)], ids[:-1])

    def test_an_unknown_option_prints_the_usage_and_fails(self):
        with tempfile.TemporaryDirectory() as directory:
            changed = Path(directory) / "changed.txt"
            changed.write_text("Package.swift\n")
            with contextlib.redirect_stderr(io.StringIO()) as usage:
                self.assertEqual(ci_plan.main(["ci_plan.py", str(changed), "--full"]), 2)
            self.assertIn("ci_plan.py changed.txt", usage.getvalue())

    def test_a_stale_declared_suite_mapping_fails_listing_validation(self):
        with self.assertRaisesRegex(ValueError, "no native tests matched"):
            ci_plan.validated_filter(["ShepherdCoreUnitTests.AgentTests/id()"],
                                     [r"^ShepherdAppIntegrationTests\.RemovedTests[./]"])


class FullLaneTests(unittest.TestCase):
    def test_full_lanes_cover_each_native_id_once_and_keep_suites_and_sessions_together(self):
        expected = {
            "thread": ["ShepherdAppIntegrationTests.ThreadCompletionMatrixTests/run()",
                       "ShepherdAppIntegrationTests.ThreadCompletionMatrixTests.Nested/run()",
                       "ShepherdAppIntegrationTests.ThreadTailFlowTests/run()",
                       "ShepherdAppIntegrationTests.ThreadNewUnknownTests/run()"],
            "features": ["ShepherdAppIntegrationTests.ComposerMenuTests/run()",
                         "ShepherdAppIntegrationTests.WorktreeBaseOfflineTests/run()",
                         "ShepherdAppIntegrationTests.BrowserWebViewTests/run()"],
            "app": ["ShepherdAppIntegrationTests.ThreadCompletionReproductionTests/run()",
                    "ShepherdAppIntegrationTests.UnknownSuite/run()"],
            "other": ["ShepherdSessionsIntegrationTests.PiSignInBridgeTests/run()",
                      "ShepherdSessionsIntegrationTests.RPCSessionTests/run()",
                      "ShepherdSessionsIntegrationTests.FutureSuite.Nested/run()",
                      "ShepherdPreviewTests.ThreadPreviewTests/run()",
                      "ShepherdCoreUnitTests.StateTests/run()",
                      "NewModule.UnfamiliarSuite/run()", "NewModule/freeFunction()"],
        }
        ids = [name for names in expected.values() for name in names]
        for lane, names in expected.items():
            pattern = ci_plan.validated_lane(ids, lane)
            self.assertEqual([name for name in ids if re.search(pattern, name)], names)

    def test_bad_inventories_empty_lanes_and_overlap_fail_before_running_any_test(self):
        ids = ["ShepherdAppIntegrationTests.ThreadCompletionMatrixTests/run()",
               "ShepherdAppIntegrationTests.ThreadTailFlowTests/run()",
               "ShepherdAppIntegrationTests.ComposerMenuTests/run()",
               "UnknownModule.Suite/run()"]
        for inventory, lane in (([], "other"), (ids + ids, "other"),
                                (ids + ["unparseable output"], "other"),
                                (ids[:-1], "other"), (ids, "typo")):
            with self.subTest(inventory=inventory, lane=lane), self.assertRaises(ValueError):
                ci_plan.validated_lane(inventory, lane)
        free = "ShepherdAppUnitTests.scrollValidationCounts()"
        with self.assertRaisesRegex(ValueError, re.escape(free)):
            ci_plan.validated_lane(ids + [free], "other")
        with patch.dict(ci_plan.FULL_LANES, {"other": ".*"}):
            with self.assertRaisesRegex(ValueError, "exactly one lane"):
                ci_plan.validated_lane(ids, "other")


if __name__ == "__main__":
    unittest.main()
