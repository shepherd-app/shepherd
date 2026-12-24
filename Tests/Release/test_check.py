"""scripts/check.py skips a build only when nothing it could read has changed, and limits parallel tests.

A wrong skip tests old code and calls it passing.
"""
import hermetic_env  # noqa: F401  (must stay first: scrubs ambient SHEPHERD_*/PI_*)
import contextlib
import io
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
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
            pid = 0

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


class DisplayTests(unittest.TestCase):
    def ask(self, target, platform="darwin", ci="", popen=None):
        """The commands one request starts, and what it prints."""
        started, output = [], io.StringIO()

        class Awake:
            def __init__(self, command, **_):
                started.append(command)

            def wait(self, timeout):
                raise subprocess.TimeoutExpired("caffeinate", timeout)

        with patch.dict(os.environ, CI=ci), patch.object(check.sys, "platform", platform), \
                patch.object(check.subprocess, "Popen", popen or Awake), contextlib.redirect_stdout(output):
            check.keep_display_on(target, 42)
        return started, output.getvalue().splitlines()

    def test_only_a_suite_that_draws_windows_on_a_mac_outside_ci_keeps_the_display_on(self):
        for target in ("ShepherdPreviewTests", "ShepherdAppIntegrationTests"):
            started, printed = self.ask(target)
            self.assertEqual(started, [[check.CAFFEINATE, "-d", "-u", "-t", "14400", "-w", "42"]])
            self.assertEqual(len(printed), 1)
        for request in ({"target": "ShepherdSessionsIntegrationTests"}, {"target": "ShepherdAppUnitTests"},
                        {"target": "ShepherdPreviewTests", "platform": "linux"}, {"target": "ShepherdPreviewTests", "ci": "true"}):
            self.assertEqual(self.ask(**request), ([], []), request)

    def test_a_caffeinate_that_cannot_start_is_one_line_and_no_failure(self):
        def missing(*_, **__):
            raise FileNotFoundError(2, "No such file or directory")

        _, printed = self.ask("ShepherdPreviewTests", popen=missing)
        self.assertEqual(len(printed), 1)
        self.assertIn("Cannot keep the display on", printed[0])


@unittest.skipUnless(sys.platform == "darwin", "caffeinate is macOS's")
class DisplayProcessTests(unittest.TestCase):
    """Real processes. The stand-in caffeinate swaps -d -u for -i, so these never light a screen."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        self.caffeinate = self.script("caffeinate", f'echo "$$ $*" > "{self.root}/awake"\nshift 2\nexec /usr/bin/caffeinate -i "$@"')
        environment = patch.dict(os.environ, CI="")
        environment.start()
        self.addCleanup(environment.stop)

    def script(self, name, body):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(f"#!/bin/sh\n{body}\n")
        path.chmod(0o755)
        return str(path)

    def alive(self, pid):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False
        return True

    def eventually(self, condition):
        deadline = time.monotonic() + 10
        while not condition():
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.05)

    def started(self):
        """The caffeinate's pid and arguments, once it has started."""
        record = self.root / "awake"
        self.eventually(lambda: record.exists() and record.read_text().endswith("\n"))
        pid, *arguments = record.read_text().split()
        return int(pid), arguments

    def test_it_is_tied_to_the_suite_and_gone_when_the_run_returns(self):
        self.script("libexec/swift/pm/swiftpm-testing-helper", f'echo $$ > "{self.root}/suite"\nsleep 1')
        xcrun = lambda *_, **__: subprocess.CompletedProcess([], 0, f"{self.root}/bin/swift\n", "")
        with patch.object(check, "CAFFEINATE", self.caffeinate), patch.object(check.subprocess, "run", xcrun), \
                contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(check.run("ShepherdPreviewTests", None, [], False), 0)
        pid, arguments = self.started()
        self.assertEqual(arguments[-1], (self.root / "suite").read_text().strip())
        self.assertFalse(self.alive(pid))

    def test_a_killed_script_leaves_it_only_as_long_as_the_suite(self):
        program = ("import subprocess, sys, time; sys.path.insert(0, sys.argv[1]); import check; check.CAFFEINATE = sys.argv[2]\n"
                   "suite = subprocess.Popen(['/bin/sleep', '60'], stdout=subprocess.DEVNULL)\n"
                   "check.keep_display_on('ShepherdPreviewTests', suite.pid); print(suite.pid, flush=True); time.sleep(60)")
        script = subprocess.Popen([sys.executable, "-c", program, str(Path(check.__file__).parent), self.caffeinate],
                                  stdout=subprocess.PIPE, text=True)
        self.addCleanup(script.stdout.close)
        self.addCleanup(script.wait)
        self.addCleanup(script.kill)
        script.stdout.readline()  # "Keeping the display on"
        suite = int(script.stdout.readline())
        self.addCleanup(lambda: self.alive(suite) and os.kill(suite, signal.SIGKILL))
        pid, _ = self.started()
        script.kill()
        script.wait()
        self.assertTrue(self.alive(pid), "the suite is still running")
        os.kill(suite, signal.SIGKILL)
        self.eventually(lambda: not self.alive(pid))


if __name__ == "__main__":
    unittest.main()
