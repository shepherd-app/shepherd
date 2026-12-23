"""scripts/check.py skips a build only when nothing it could read has changed, and limits parallel tests.

A wrong skip tests old code and calls it passing.
"""
import hermetic_env  # noqa: F401  (must stay first: scrubs ambient SHEPHERD_*/PI_*)
import contextlib
import io
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import check

TARGET = "AtlasUnitTests"


class SkipTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        self.git("init", "-q")
        self.write("Sources/Atlas.swift", "let one = 1")
        self.write(".gitignore", ".build/")
        self.git("add", ".")
        self.git("-c", "user.name=Atlas", "-c", "user.email=atlas@example.com", "-c", "commit.gpgsign=false", "commit", "-qm", "first")
        self.builds, self.status, self.during, self.cleanups = 0, 0, lambda: None, []
        real = patch.object(check.build_storage, "make_room", lambda: self.cleanups.append(self.builds) or [])  # never this Mac's worktrees
        real.start()
        self.addCleanup(real.stop)
        queue = tempfile.TemporaryDirectory()  # its own queue, on a machine that is never busy
        self.addCleanup(queue.cleanup)
        for patcher in (patch.object(check, "ROOT", self.root), patch.object(check, "BUILD", self.root / ".build"),
                        patch.object(check, "build", self.build), patch.dict(os.environ, SHEPHERD_QUEUE_DIR=queue.name),
                        patch.object(check.shared_packages, "share"),
                        patch.object(check.machine_queue, "short_of_memory", lambda: False)):
            patcher.start()
            self.addCleanup(patcher.stop)

    def git(self, *arguments):
        subprocess.run(["git", "-C", str(self.root), *arguments], check=True, capture_output=True)

    def write(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def build(self, target, verbose):
        self.builds += 1
        self.during()
        if not self.status:
            check.bundle(target).parent.mkdir(parents=True, exist_ok=True)
            check.bundle(target).write_text("built")
        return self.status

    def run_builds(self, rebuild=False):
        """How many builds one request makes."""
        before = self.builds
        with contextlib.redirect_stdout(io.StringIO()):
            check.build_if_changed(TARGET, False, rebuild)
        return self.builds - before

    def test_an_unchanged_checkout_builds_once(self):
        self.assertEqual([self.run_builds(), self.run_builds(), self.run_builds(rebuild=True)], [1, 0, 1])
        self.assertEqual(self.cleanups, [0, 1], "disk space is checked before each real build, and only then")

    def test_every_kind_of_change_builds_again(self):
        source = self.root / "Sources/Atlas.swift"
        changes = {
            "edit": lambda: self.write("Sources/Atlas.swift", "let one = 11"),
            "same size edit": lambda: self.write("Sources/Atlas.swift", "let one = 12"),
            "new untracked file": lambda: self.write("Sources/New.swift", "let two = 2"),
            "deleted file": source.unlink,
            "restored by git": lambda: self.git("checkout", "--", "Sources/Atlas.swift"),
            "missing test bundle": lambda: check.bundle(TARGET).unlink(),
            "another toolchain": lambda: os.environ.update(DEVELOPER_DIR="/Atlas.app/Contents/Developer"),
        }
        with patch.dict(os.environ):
            self.run_builds()
            for name, change in changes.items():
                with self.subTest(name):
                    change()
                    self.assertEqual([self.run_builds(), self.run_builds()], [1, 0])

    def test_a_framework_another_build_deleted_builds_again(self):
        framework = self.root / ".build/debug/Lantern.framework"
        self.during = lambda: framework.mkdir(parents=True, exist_ok=True)
        self.assertEqual([self.run_builds(), self.run_builds()], [1, 0])
        framework.rmdir()
        self.assertEqual([self.run_builds(), self.run_builds()], [1, 0])

    def test_a_failed_build_is_never_skipped(self):
        self.run_builds()
        self.write("Sources/Atlas.swift", "let one =")
        self.status = 1
        self.assertEqual([self.run_builds(), self.run_builds()], [1, 1])

    def test_an_edit_during_the_build_builds_again(self):
        self.during = lambda: self.write("Sources/Atlas.swift", f"let one = {self.builds}")
        self.assertEqual(self.run_builds(), 1)
        self.during = lambda: None
        self.assertEqual([self.run_builds(), self.run_builds()], [1, 0])

    def test_no_cleanup_can_claim_the_output_until_the_run_ends(self):
        claimable = []

        def claim(*_):
            with check.build_storage.claim(self.root) as unused:
                claimable.append(unused)

        with contextlib.redirect_stdout(io.StringIO()), patch.object(check, "run", claim):
            check.check(TARGET, None, [], False, False)
            check.check(TARGET, None, [], False, False)
        claim()
        self.assertEqual((self.builds, claimable), (1, [False, False, True]))

    def test_nothing_is_skipped_outside_git(self):
        with patch.object(check, "fingerprint", lambda: None):
            self.assertEqual([self.run_builds(), self.run_builds()], [1, 1])


class WidthTests(unittest.TestCase):
    def width(self, target, **environment):
        seen = {}

        class Process:
            stdout = ()

            def __init__(self, command, env, **_):
                seen.update(env)

            def wait(self):
                return 0

        with patch.dict(os.environ, environment), patch.object(check.subprocess, "Popen", Process), \
                patch.object(check.subprocess, "run", lambda *_, **__: subprocess.CompletedProcess([], 0, "/usr/bin/swift\n", "")):
            check.run(target, None, [], False)
        return seen[check.WIDTH]

    def test_heavy_targets_run_few_tests_at_once_and_a_caller_can_choose(self):
        self.assertEqual(self.width("AtlasIntegrationTests"), "4")
        self.assertEqual(self.width("AtlasPreviewTests"), "4")
        self.assertEqual(self.width("AtlasUnitTests"), str(os.cpu_count()))
        self.assertEqual(self.width("AtlasIntegrationTests", **{check.WIDTH: "1"}), "1")


if __name__ == "__main__":
    unittest.main()
