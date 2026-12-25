"""scripts/release_tests.py runs every file's tests and can't take a file that didn't finish for a pass."""
import hermetic_env  # noqa: F401  (must stay first: scrubs ambient SHEPHERD_*/PI_*)
import contextlib
import io
from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import release_tests

PASSES = "import unittest\nclass T(unittest.TestCase):\n    def test_one(self): pass\n    def test_two(self): pass\n"


class ReleaseTestsTests(unittest.TestCase):
    def run_files(self, **files):
        with tempfile.TemporaryDirectory() as directory:
            for name, text in files.items():
                Path(directory, f"test_{name}.py").write_text(text)
            out = io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
                return release_tests.main(["--jobs", "2"], Path(directory)), out.getvalue()

    def test_every_files_tests_are_counted(self):
        status, text = self.run_files(a=PASSES, b=PASSES, c=PASSES)
        self.assertEqual(status, 0, text)
        self.assertIn("Ran 6 tests in 3 files", text)

    def test_skipped_tests_are_counted_out_loud(self):
        status, text = self.run_files(a=PASSES.replace("    def test_one", "    @unittest.skip('no lantern')\n    def test_one"), b=PASSES)
        self.assertEqual(status, 0, text)
        self.assertIn("test_a.py (2 tests, 1 skipped,", text)
        self.assertIn("OK (skipped=1)", text)

    def test_one_failure_fails_the_run_and_shows_its_output(self):
        status, text = self.run_files(a=PASSES, b=PASSES.replace("pass", "self.fail('the lantern is out')", 1))
        self.assertEqual(status, 1)
        self.assertIn("the lantern is out", text)
        self.assertIn("FAILED (test_b.py)", text)

    def test_a_file_that_stops_early_with_success_or_has_no_test_fails(self):
        for text in (PASSES.replace("pass", "import os; os._exit(0)", 1), "", "raise SystemExit(0)\n"):
            self.assertEqual(self.run_files(a=PASSES, b=text)[0], 1, text)
        self.assertEqual(self.run_files()[0], 1)

    def test_ci_and_a_tags_plan_run_every_file(self):
        for name in ("ci.yml", "release.yml"):
            workflow = (ROOT / ".github/workflows" / name).read_text()
            self.assertEqual(workflow.count("run: python3 scripts/release_tests.py\n"), 1, name)
        self.assertEqual({file.name for file in release_tests.ordered(list(release_tests.FOLDER.glob("test*.py")))},
                         {file.name for file in release_tests.FOLDER.glob("test_*.py")})
        for name in release_tests.SLOWEST:
            self.assertTrue((release_tests.FOLDER / name).is_file(), name)


if __name__ == "__main__":
    unittest.main()
