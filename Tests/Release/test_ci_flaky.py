"""A test that fails once and passes alone is reported as flaky; one that keeps flaking fails the run."""
import hermetic_env  # noqa: F401  (must stay first: scrubs ambient SHEPHERD_*/PI_*)
import contextlib
import io
import json
import re
from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import ci_flaky


def results(folder, passed=(), failed=(), skipped=()):
    """What a lane's runs write, one `swift test --xunit-output <folder>/<Module>.xml` per module: Swift Testing's
    file is `<Module>-swift-testing.xml`."""
    folder.mkdir(exist_ok=True)
    cases = {}
    for names, inner in ((passed, ""), (failed, '<failure message="x"/>'), (skipped, "<skipped/>")):
        for name in names:
            suite, test = name.split("/")
            cases.setdefault(suite.split(".")[0], []).append(f'<testcase classname="{suite}" name="{test}">{inner}</testcase>')
    for module, found in cases.items():
        (folder / f"{module}-swift-testing.xml").write_text(f"<testsuites><testsuite>{''.join(found)}</testsuite></testsuites>")


def crashed(folder, *modules):
    """A module whose run exited non-zero and wrote nothing."""
    folder.mkdir(exist_ok=True)
    with open(folder / "failed-modules", "a") as listed:
        listed.write("".join(f"{module}\n" for module in modules))


A, B, C = "App.Suite/a()", "App.Suite/b(_:)", "Core.Other/c()"


class SettleTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.dir = Path(directory.name)
        self.first, self.retry = self.dir / "first", self.dir / "retry"

    def test_a_failure_that_passes_alone_is_flaky_and_one_that_fails_again_is_a_failure(self):
        results(self.first, passed=[C], failed=[A, B])
        results(self.retry, passed=[A], failed=[B])
        verdict = ci_flaky.settle(self.first, self.retry, [])
        self.assertEqual(verdict, {"failed": [B], "flaky": [A], "repeated": []})

    def test_a_failure_the_retry_never_ran_has_not_passed(self):
        results(self.first, failed=[A])
        results(self.retry, passed=[C])
        self.assertEqual(ci_flaky.settle(self.first, self.retry, [])["failed"], [A])

    def test_a_skipped_test_is_neither_a_failure_nor_a_run(self):
        results(self.first, passed=[A], skipped=[B])
        self.assertEqual(ci_flaky.read_results(self.first), ({A}, set()))

    def test_a_test_that_flaked_in_two_of_the_last_five_runs_fails_the_run(self):
        results(self.first, failed=[A, B])
        results(self.retry, passed=[A, B])
        earlier = [[], [A], [], []]
        verdict = ci_flaky.settle(self.first, self.retry, earlier)
        self.assertEqual((verdict["flaky"], verdict["repeated"], verdict["failed"]), ([A, B], [A], []))
        # Five runs back is outside the window.
        self.assertEqual(ci_flaky.settle(self.first, self.retry, [[A], [], [], [], []])["repeated"], [])

    def test_the_retry_filter_names_exactly_the_failed_tests_with_their_parameters_escaped(self):
        results(self.first, passed=[C], failed=[A, B])
        pattern = ci_flaky.retry_filter(ci_flaky.read_results(self.first)[1])
        self.assertEqual(sorted(name for name in (A, B, C, "App.Suite/a()x") if re.search(pattern, name)), [A, B])
        # Swift Testing matches --filter against the ID with its source location after it.
        located = [A + "/SuiteTests.swift:12:5", B + "/SuiteTests.swift:20:5", C + "/OtherTests.swift:8:5"]
        self.assertEqual([name for name in located if re.search(pattern, name)], located[:2])

    def test_a_module_that_crashed_is_retried_whole_within_the_lane_and_reported(self):
        results(self.first, failed=[A])
        crashed(self.first, "Core")
        pattern = ci_flaky.retry_filter(*[ci_flaky.read_results(self.first)[1], ci_flaky.crashed(self.first)], r"^(?!Core\.Skip/)")
        self.assertEqual([name for name in (A, B, C, "Core.Skip/d()") if re.search(pattern, name)], [A, C])
        # The crash passes alone: flaky. A module whose run failed with failures recorded did not crash.
        results(self.retry, passed=[A, C])
        self.assertEqual(ci_flaky.settle(self.first, self.retry, []), {"failed": [], "flaky": [A, "Core (crashed)"], "repeated": []})
        crashed(self.first, "App")
        self.assertEqual(ci_flaky.crashed(self.first), {"Core"})

    def test_a_module_that_crashes_again_or_was_never_rerun_fails(self):
        crashed(self.first, "Core")
        crashed(self.retry, "Core")
        self.assertEqual(ci_flaky.settle(self.first, self.retry, [])["failed"], ["Core (crashed)"])
        self.assertEqual(ci_flaky.settle(self.first, self.dir / "missing", [])["failed"], ["Core (crashed)"])


class CommandTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.dir = Path(directory.name)

    def settle(self, *extra):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            status = ci_flaky.main(["settle", "--first", str(self.dir / "first"), "--retry", str(self.dir / "retry"),
                                    "--lane", "app", "--out", str(self.dir / "out"), *extra])
        return status, out.getvalue()

    def test_a_flaky_test_passes_the_run_but_is_listed_and_recorded_for_the_next_one(self):
        results(self.dir / "first", failed=[A])
        results(self.dir / "retry", passed=[A])
        history = self.dir / "history.json"
        status, text = self.settle("--history", str(history), "--record")
        self.assertEqual(status, 0)
        self.assertIn(f"FLAKY (passed on retry): `{A}`", text)
        self.assertEqual(json.loads(history.read_text()), {"runs": [[A]]})
        self.assertEqual(json.loads((self.dir / "out/flaky-app.json").read_text())["flaky"], [A])
        # The same flake again is one too many.
        status, text = self.settle("--history", str(history), "--record")
        self.assertEqual(status, 1)
        self.assertIn("flaky in an earlier run too", text)

    def test_a_failure_that_repeats_fails_the_run(self):
        results(self.dir / "first", failed=[A])
        results(self.dir / "retry", failed=[A])
        status, text = self.settle()
        self.assertEqual(status, 1)
        self.assertIn(f"FAILED (again on retry): `{A}`", text)

    def test_without_a_record_of_what_failed_there_is_nothing_to_retry(self):
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(ci_flaky.main(["retry-filter", str(self.dir / "missing"), "^App\\."]), 1)

    def test_a_run_that_crashed_mid_file_has_nothing_to_retry(self):
        (self.dir / "App-swift-testing.xml").write_text('<testsuites><testsuite><testcase classname="App.Suite" name="a()">')
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(ci_flaky.main(["retry-filter", str(self.dir), "^App\\."]), 1)

    def test_a_pull_request_reads_the_record_without_adding_to_it(self):
        history = self.dir / "history.json"
        history.write_text(json.dumps({"runs": [[A]]}))
        results(self.dir / "first", passed=[A])
        self.settle("--history", str(history))
        self.assertEqual(json.loads(history.read_text()), {"runs": [[A]]})

    def test_the_summary_counts_the_tests_skipped_or_cancelled_without_text_recognition(self):
        first = self.dir / "first"
        results(first, passed=[A], skipped=[C])
        reason = "Vision text recognition unavailable on this Mac (hosted CI); runs on dev Macs"
        (first / "Ocr-swift-testing.xml").write_text(
            f'<testsuites><testsuite><testcase classname="Ocr.Reads" name="d(_:)"><skipped>{reason}</skipped></testcase>'
            '</testsuite></testsuites>')
        log = self.dir / "swift-test.log"
        log.write_text(f'\u279c Test e() was cancelled after 1.2 seconds: "{reason}"\n'
                       '\u279c Test f() was cancelled after 0.1 seconds: "something else"\n')
        status, text = self.settle("--log", str(log))
        self.assertEqual(status, 0)
        self.assertIn("SKIPPED, no Vision text recognition on this runner: 2 tests\n  - `Ocr.Reads/d(_:)`\n  - `e()`\n", text)
        # A test skipped for another reason is not counted.
        self.assertNotIn(C, text)

    def test_the_nightly_digest_lists_every_lanes_flaky_tests_and_is_empty_when_none_flaked(self):
        out = self.dir / "flaky"
        (out / "flaky-app").mkdir(parents=True)
        (out / "flaky-app/flaky-app.json").write_text(json.dumps({"lane": "app", "flaky": [A]}))
        (out / "flaky-other.json").write_text(json.dumps({"lane": "other", "flaky": []}))
        self.assertEqual(ci_flaky.digest(out), f"- `{A}` (lane `app`)\n")
        (out / "flaky-app/flaky-app.json").write_text(json.dumps({"lane": "app", "flaky": []}))
        self.assertEqual(ci_flaky.digest(out), "")


if __name__ == "__main__":
    unittest.main()
