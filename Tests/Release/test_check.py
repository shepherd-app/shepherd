"""scripts/check.py skips a build only when nothing it could read has changed, and limits parallel tests.

A wrong skip tests old code and calls it passing.
"""
import hermetic_env  # noqa: F401  (must stay first: scrubs ambient SHEPHERD_*/PI_*)
import contextlib
import io
import json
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
import ci_flaky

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

    def test_a_file_no_swift_build_reads_does_not_build_again(self):
        self.run_builds()
        for name in ("docs/notes.md", "README.md", ".github/workflows/release.yml", "App/iOS/Home/HomeView.swift",
                     "Tests/Release/test_atlas.py", "Tests/Extensions/atlas.test.mjs", "scripts/release.py"):
            with self.subTest(name):
                self.write(name, "new")
                self.assertEqual(self.run_builds(), 0)

    def test_every_file_in_a_folder_the_build_reads_builds_again(self):
        self.run_builds()
        for name in ("Sources/Atlas/NOTES.md", "Packages/Lantern/README.md", "Vendor/lantern/README.md", "Extensions/skill/SKILL.md",
                     "Package.swift", "Package.resolved", "Tests/AtlasUnitTests/Fixtures/a.json", "Tests/AtlasUnitTests/Fixtures/a.md", "scripts/pi_engine.py", "unplaced.txt"):
            with self.subTest(name):
                self.write(name, "new")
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

    def test_a_real_build_shares_packages_first_and_a_skip_shares_nothing(self):
        """A fresh worktree clones its build-rooted packages from a donor instead of refetching;
        a skipped build touches no other worktree at all."""
        self.assertEqual(check.shared_packages.share.call_count, 0)
        self.run_builds()
        self.assertEqual(check.shared_packages.share.call_count, 1)
        self.run_builds()
        self.assertEqual(check.shared_packages.share.call_count, 1)


class CacheSharingTests(unittest.TestCase):
    """Sibling worktrees share one SwiftPM cache directory (the manifest database and whatever
    else SwiftPM deems shareable), while each worktree's .build keeps its products: compiled
    modules embed absolute worktree paths, so sharing those would corrupt parallel builds."""

    def derive(self, common_dir=None, **environment):
        """shared_cache_dir() with git answering common_dir (or failing when None)."""
        def git(command, **options):
            if common_dir is None:
                raise subprocess.CalledProcessError(128, command)
            return subprocess.CompletedProcess(command, 0, common_dir + "\n", "")

        with patch.dict(os.environ, environment), patch.object(check.subprocess, "run", git):
            if "SHEPHERD_SHARED_CACHE_DIR" not in environment:
                os.environ.pop("SHEPHERD_SHARED_CACHE_DIR", None)
            return check.shared_cache_dir()

    def test_the_shared_dir_is_stable_per_repo_family_and_never_prohibited(self):
        first = self.derive("/main/.git")
        self.assertEqual(first, self.derive("/main/.git"))
        self.assertNotEqual(first, self.derive("/other/.git"))
        self.assertTrue(first.match(f"shepherd-build-cache-{os.getuid()}-????????????"))
        self.assertEqual(first.parent, Path("/tmp"))
        forbidden = [Path.home() / "Library/Application Support/Shepherd", Path.home() / "Library/Application Support/Shepherd Nightly",
                     Path.home() / ".pi", Path.home() / ".agents", Path("/Applications")]
        for common in ("/main/.git", ".git", "/private/tmp/x/.git"):
            derived = self.derive(common)
            for root in forbidden:
                self.assertFalse(derived.is_relative_to(root), (derived, root))

    def test_a_relative_common_dir_resolves_against_the_worktree(self):
        with patch.object(check, "ROOT", Path("/w/sib")), patch("os.path.realpath", lambda p: p):
            derived = self.derive(".git")
        self.assertEqual(derived, self.derive("/w/sib/.git"))

    def test_an_override_wins_and_git_trouble_means_no_sharing(self):
        self.assertEqual(self.derive("/main/.git", SHEPHERD_SHARED_CACHE_DIR="/tmp/mine"), Path("/tmp/mine"))
        self.assertIsNone(self.derive(None))
        self.assertIsNone(self.derive(""))

    def build_command(self, shared):
        seen = {}

        def run(command, **options):
            seen["command"] = command
            return subprocess.CompletedProcess(command, 0, "", "")

        with contextlib.redirect_stdout(io.StringIO()), patch.object(check, "shared_cache_dir", lambda: shared), \
                patch.object(check.subprocess, "run", run):
            check.build(TARGET, False)
        return seen["command"]

    def test_the_build_shares_the_cache_but_relocates_no_products_and_disables_nothing(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        shared = Path(folder.name) / "cache"
        command = self.build_command(shared)
        self.assertIn("--cache-path", command)
        self.assertEqual(command[command.index("--cache-path") + 1], str(shared / "swiftpm-cache"))
        self.assertTrue((shared / "swiftpm-cache").is_dir())
        for flag in ("--build-path", "--config-path", "--disable-dependency-cache"):
            self.assertNotIn(flag, command)
        if "--manifest-cache" in command:
            self.assertEqual(command[command.index("--manifest-cache") + 1], "shared")

    def test_without_a_shared_dir_the_build_uses_swiftpms_defaults(self):
        self.assertNotIn("--cache-path", self.build_command(None))

    def test_a_planted_shared_path_falls_back_to_swiftpms_defaults(self):
        real_uid = os.getuid()
        for case in ("symlink at shared", "symlink at leaf", "file at shared", "foreign owner"):
            with self.subTest(case):
                folder = tempfile.TemporaryDirectory()
                self.addCleanup(folder.cleanup)
                root = Path(folder.name)
                shared = root / "shared"
                if case == "symlink at shared":
                    (root / "target").mkdir()
                    shared.symlink_to(root / "target")
                elif case == "symlink at leaf":
                    (shared / "swiftpm-cache").parent.mkdir(parents=True)
                    (shared / "swiftpm-cache").symlink_to(root)
                    os.chmod(shared, 0o700)
                elif case == "file at shared":
                    shared.write_text("planted")
                else:
                    shared.mkdir()
                extra = [patch.object(check.os, "getuid", lambda: real_uid + 999999)] if case == "foreign owner" else []
                with contextlib.ExitStack() as patches:
                    for patcher in extra:
                        patches.enter_context(patcher)
                    command = self.build_command(shared)
                self.assertNotIn("--cache-path", command, case)
                self.assertFalse((root / "target" / "swiftpm-cache").exists(), "nothing is made through the link")

    def test_a_loose_preexisting_dir_is_declined_unchanged(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        shared = Path(folder.name) / "shared"
        shared.mkdir()
        os.chmod(shared, 0o777)
        (shared / "marker.txt").write_text("mine")
        command = self.build_command(shared)
        self.assertNotIn("--cache-path", command)
        self.assertEqual(oct(shared.stat().st_mode & 0o777), "0o777")
        self.assertEqual((shared / "marker.txt").read_text(), "mine")

    def test_symlinks_at_either_level_leave_their_targets_untouched(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = Path(folder.name)
        targets = {"shared": root / "shared-target", "leaf": root / "leaf-target"}
        for name, target in targets.items():
            target.mkdir()
            (target / "marker.txt").write_text(f"contents of {name}")
            os.chmod(target, 0o755)
        for case in ("shared", "leaf"):
            with self.subTest(case):
                shared = root / f"link-{case}"
                if case == "shared":
                    shared.symlink_to(targets["shared"])
                else:
                    shared.mkdir(mode=0o700)
                    (shared / "swiftpm-cache").symlink_to(targets["leaf"])
                self.assertNotIn("--cache-path", self.build_command(shared))
        for name, target in targets.items():
            self.assertEqual(oct(target.stat().st_mode & 0o777), "0o755", name)
            self.assertEqual((target / "marker.txt").read_text(), f"contents of {name}", name)
        self.assertFalse((targets["shared"] / "swiftpm-cache").exists())

    def test_safe_dir_rejects_anything_but_an_owned_private_directory(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = Path(folder.name)
        (root / "dir").mkdir(mode=0o700)
        (root / "file").write_text("x")
        (root / "link").symlink_to(root / "dir")
        self.assertTrue(check.safe_dir(root / "dir"))
        for path in (root / "missing", root / "file", root / "link"):
            self.assertFalse(check.safe_dir(path), path)


class WidthTests(unittest.TestCase):
    def width(self, target, **environment):
        seen = {}

        class Process:
            stdout = ()
            pid = returncode = 0

            def __init__(self, command, env, **_):
                seen.update(env)

            def poll(self):
                return 0

            def wait(self, timeout=None):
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


# Stands in for swiftpm-testing-helper: each suite has one test, which "renders" a picture and notes where it ran.
FAKE_HELPER = r"""
import json, os, re, sys, time
from pathlib import Path
arguments = sys.argv[1:]
value = lambda flag: [arguments[i + 1] for i, word in enumerate(arguments) if word == flag]
tests = [f"AtlasPreviewTests.Suite{number}/draws()" for number in range(10)]
if "--list-tests" in arguments:
    print("\n".join(tests))
    sys.exit()
chosen = [test for test in tests if all(re.search(x, test) for x in value("--filter"))
          and not any(re.search(x, test) for x in value("--skip"))]
root = Path(os.environ["ATLAS_ROOT"])
(root / f"pid-{os.getpid()}").write_text("")
with open(value("--event-stream-output-path")[0], "w") as events:
    def event(kind, test, at):
        print(json.dumps({"kind": "event", "payload": {"kind": kind, "testID": test + "/Atlas.swift:1:1",
                                                       "instant": {"absolute": at}}}), file=events, flush=True)
    for test in chosen:
        event("testStarted", test, 1)
        name = test.split(".")[1].split("/")[0]
        if name == os.environ.get("ATLAS_HANG"):
            time.sleep(60)
        if name == os.environ.get("ATLAS_EXIT"):
            sys.exit(0)
        Path(os.environ["SHEPHERD_PREVIEW_DIR"], name + ".png").write_text(name)
        with (root / "ran").open("a") as ran:
            where = [os.getpid(), os.environ.get("CFFIXED_USER_HOME"), os.environ["SHEPHERD_PREVIEW_DIR"]]
            print(json.dumps([name, *where]), file=ran)
        event("testEnded", test, 3)
failed = os.environ.get("ATLAS_FAIL") in [test.split(".")[1].split("/")[0] for test in chosen]
outcome = "failed" if failed else "passed"
if os.environ.get("ATLAS_MUTE") in [test.split(".")[1].split("/")[0] for test in chosen]:
    sys.exit(0)
for xunit in value("--xunit-output"):
    failure = lambda test: '<failure message="x"/>' if test.split(".")[1].split("/")[0] == os.environ.get("ATLAS_FAIL") else ""
    cases = "".join(f'<testcase classname="{test.split("/")[0]}" name="{test.split("/")[1]}">{failure(test)}</testcase>' for test in chosen)
    Path(xunit).write_text(f"<testsuites><testsuite>{cases}</testsuite></testsuites>")
print(f"* Test run with {len(chosen)} tests in {len(chosen)} suites {outcome} after 0.1 seconds.", flush=True)
if os.environ.get("ATLAS_CRASH") in [test.split(".")[1].split("/")[0] for test in chosen]:
    os.kill(os.getpid(), 11)  # after its summary and its results
sys.exit(int(failed))
"""


class SplitTests(unittest.TestCase):
    """Real processes running the stand-in helper."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        helper = self.root / "libexec/swift/pm/swiftpm-testing-helper"
        helper.parent.mkdir(parents=True)
        helper.write_text(f"#!{sys.executable}\n{FAKE_HELPER}")
        helper.chmod(0o755)
        real = subprocess.run

        def run(command, *arguments, **options):
            if command[0] == "xcrun":
                return subprocess.CompletedProcess(command, 0, f"{self.root}/bin/swift\n", "")
            return real(command, *arguments, **options)

        for patcher in (patch.object(check, "ROOT", self.root), patch.object(check, "BUILD", self.root / ".build"),
                        patch.object(check.subprocess, "run", run), patch.object(check, "process_count", lambda: 3),
                        patch.object(check, "DRAWS_WINDOWS", set()), patch.object(check, "SAMPLE", "/usr/bin/true"),
                        patch.dict(os.environ, ATLAS_ROOT=str(self.root), SHEPHERD_PREVIEW_DIR=str(self.root / "pictures"))):
            patcher.start()
            self.addCleanup(patcher.stop)
        os.environ.pop("SHEPHERD_LIVE_MODEL", None)
        (self.root / "pictures").mkdir()

    def run_previews(self, test_filter=None):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            shards = check.split("AtlasPreviewTests", test_filter, [])
            status = check.run_split("AtlasPreviewTests", test_filter, *shards, False)
        return status, output.getvalue()

    def ran(self):
        return [json.loads(line) for line in (self.root / "ran").read_text().splitlines()]

    def test_every_suite_runs_once_apart_from_the_others_and_the_results_are_merged(self):
        status, output = self.run_previews()
        self.assertEqual(status, 0)
        ran = self.ran()
        self.assertEqual(sorted(entry[0] for entry in ran), [f"Suite{number}" for number in range(10)])
        processes = {entry[1] for entry in ran}
        self.assertEqual(len(processes), 3)
        for column in (2, 3):  # home and preview folder
            self.assertEqual(len({entry[column] for entry in ran}), 3)
        self.assertEqual(sorted(path.name for path in (self.root / "pictures").iterdir()),
                         [f"Suite{number}.png" for number in range(10)])
        self.assertIn("Test run with 10 tests in 10 suites passed after", output.splitlines()[-1])
        self.assertEqual(check.recorded_durations("AtlasPreviewTests")["AtlasPreviewTests.Suite0/draws()"], {"own": 2, "seconds": 2})

    def test_one_failing_process_fails_the_run(self):
        with patch.dict(os.environ, ATLAS_FAIL="Suite4"):
            status, output = self.run_previews()
        self.assertEqual(status, 1)
        self.assertEqual(len(self.ran()), 10)
        self.assertIn("Test run with 10 tests in 10 suites failed after", output.splitlines()[-1])

    def test_a_filter_narrows_every_process(self):
        status, output = self.run_previews("Suite[0-8]/")
        self.assertEqual((status, sorted(entry[0] for entry in self.ran())), (0, [f"Suite{number}" for number in range(9)]))
        self.assertIn("Running 9 suites of AtlasPreviewTests in 3 processes", output)

    def test_a_process_that_exits_0_partway_fails_a_filtered_run(self):
        with patch.dict(os.environ, ATLAS_EXIT="Suite4"):
            status, output = self.run_previews("Suite[0-8]/")
        self.assertEqual(status, 1)
        self.assertIn("AtlasPreviewTests.Suite4/draws() did not finish", output)
        self.assertIn("1 of 3 processes ended without Swift Testing's summary", output)
        self.assertIn(" failed after", output.splitlines()[-1])

    def test_a_process_with_no_summary_fails_a_filtered_run(self):
        with patch.dict(os.environ, ATLAS_MUTE="Suite4"):
            status, output = self.run_previews("Suite[0-8]/")
        self.assertEqual(status, 1)
        self.assertIn("1 of 3 processes ended without Swift Testing's summary", output)

    def run_for_ci(self, test_filter="Suite", **environment):
        """What ci.yml runs: an already built target, with results for ci_flaky.py."""
        folder, output = self.root / "results", io.StringIO()
        arguments = ["check.py", "--results", str(folder), "--verbose", "AtlasPreviewTests", test_filter]
        with contextlib.redirect_stdout(output), patch.dict(os.environ, environment), patch.object(sys, "argv", arguments), \
                patch.object(check, "select_xcode", lambda: None), patch.object(check, "build", self.fail), \
                patch.object(check.machine_queue, "lane", lambda *_: contextlib.nullcontext()):
            status = check.main()
        return status, ci_flaky.read_results(folder, "AtlasPreviewTests"), output.getvalue()

    def test_ci_gets_every_processs_results_without_a_build(self):
        status, (ran, failed), output = self.run_for_ci()
        self.assertEqual((status, len(ran), failed), (0, 10, set()), output)
        self.assertEqual(len(list((self.root / "results").iterdir())), 3)
        status, (ran, failed), _ = self.run_for_ci(ATLAS_FAIL="Suite4")
        self.assertEqual((status, len(ran), failed), (1, 10, {"AtlasPreviewTests.Suite4/draws()"}))

    def test_an_earlier_runs_results_are_never_read_as_this_ones(self):
        self.run_for_ci(ATLAS_FAIL="Suite5")
        status, (ran, failed), output = self.run_for_ci("Suite4/")
        self.assertEqual((status, ran, failed), (0, {"AtlasPreviewTests.Suite4/draws()"}, set()), output)

    def test_a_retry_too_small_to_split_reports_its_result_too(self):
        status, (ran, _), output = self.run_for_ci("Suite4/")
        self.assertEqual((status, ran), (0, {"AtlasPreviewTests.Suite4/draws()"}), output)

    def test_a_crash_leaves_ci_no_results_even_beside_another_processs_failure(self):
        # With the failure alone on record, CI would run only that test again and never what the crash cut off.
        for test_filter in ("Suite", "Suite[45]/"):
            for how in ("ATLAS_EXIT", "ATLAS_MUTE", "ATLAS_CRASH"):
                with self.subTest(test_filter, how=how):
                    status, (ran, failed), output = self.run_for_ci(test_filter, ATLAS_FAIL="Suite5", **{how: "Suite4"})
                    self.assertNotEqual(status, 0, output)
                    self.assertEqual((ran, failed), (set(), set()), output)

    def test_a_run_that_breaks_while_cleaning_up_leaves_ci_no_results(self):
        with patch.object(check, "record_durations", side_effect=OSError("disk full")), self.assertRaises(OSError):
            self.run_for_ci(ATLAS_FAIL="Suite5")
        self.assertEqual(list((self.root / "results").iterdir()), [])

    def test_memory_is_judged_once_the_suite_lane_is_held(self):
        for test_filter in (None, "Suite"):
            with self.subTest(test_filter):
                short, ran = [], []

                @contextlib.contextmanager
                def lane(*_):
                    short.append(True)  # it ran short while this run waited
                    yield

                with patch.object(check, "build_if_changed", lambda *_: 0), patch.object(check, "stage_engine", lambda: 0), \
                        patch.object(check.machine_queue, "lane", lane), \
                        patch.object(check, "process_count", lambda: 1 if short else 3), \
                        patch.object(check, "run", lambda *_: ran.append("one") or 0), \
                        patch.object(check, "run_split", lambda *_: ran.append("split") or 0):
                    check.build_and_run("AtlasPreviewTests", test_filter, [], False, False, False)
                self.assertEqual(ran, ["one"])

    def test_only_a_large_preview_run_is_split(self):
        def split(target="AtlasPreviewTests", test_filter=None, extra=()):
            return check.split(target, test_filter, list(extra))

        self.assertIsNotNone(split())
        self.assertIsNone(split(test_filter="Suite[0-6]/"))
        self.assertIsNone(split(target="AtlasIntegrationTests"))
        self.assertIsNone(split(extra=["--no-parallel"]))
        with patch.dict(os.environ):
            del os.environ["SHEPHERD_PREVIEW_DIR"]
            self.assertIsNone(split())
        with patch.object(check, "process_count", lambda: 1):
            self.assertIsNone(split())

    def test_a_silent_process_alone_is_stopped_and_its_tests_named(self):
        with patch.object(check, "SILENCE_LIMIT", 1), patch.dict(os.environ, ATLAS_HANG="Suite4"):
            status, output = self.run_previews()
        self.assertEqual(status, 1)
        self.assertIn("still running: AtlasPreviewTests.Suite4/draws()", output)
        self.assertEqual(output.count("stopping it"), 1)
        others = {entry[0] for entry in self.ran()}
        self.assertGreaterEqual(len(others), 6, "the other two processes finished")
        self.assertNotIn("Suite4", others)

    def test_an_interrupt_stops_every_process(self):
        program = ("import os, sys; sys.path.insert(0, sys.argv[1]); import check; from pathlib import Path\n"
                   "check.ROOT = Path(sys.argv[2]); check.BUILD = check.ROOT / '.build'; check.DRAWS_WINDOWS = set()\n"
                   "check.helper = lambda target: ([str(check.ROOT / 'libexec/swift/pm/swiftpm-testing-helper')], dict(os.environ))\n"
                   "shards = [[f'AtlasPreviewTests.Suite{n}' for n in range(10) if n % 3 == i] for i in range(3)]\n"
                   "check.run_split('AtlasPreviewTests', 'Suite[012]/', shards, [], False)")
        environment = dict(os.environ, ATLAS_HANG="Suite0")
        for number in (signal.SIGINT, signal.SIGTERM):
            with self.subTest(number):
                for old in self.root.glob("pid-*"):
                    old.unlink()
                script = subprocess.Popen([sys.executable, "-c", program, str(Path(check.__file__).parent), str(self.root)],
                                          env=environment, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                self.addCleanup(script.kill)
                deadline = time.monotonic() + 20
                while len(list(self.root.glob("pid-*"))) < 3:
                    self.assertLess(time.monotonic(), deadline)
                    time.sleep(0.05)
                script.send_signal(number)
                script.wait(20)
                for path in self.root.glob("pid-*"):
                    with self.assertRaises(ProcessLookupError):
                        os.kill(int(path.name.removeprefix("pid-")), 0)


class ProcessCountTests(unittest.TestCase):
    def count(self, cores, gigabytes, short=False, ci=False):
        pages = {"SC_PAGE_SIZE": 1, "SC_PHYS_PAGES": gigabytes * 2**30}
        with patch.object(check.os, "cpu_count", lambda: cores), patch.object(check.os, "sysconf", pages.get), \
                patch.object(check.machine_queue, "short_of_memory", lambda: short), \
                patch.dict(os.environ, CI="true" if ci else ""), contextlib.redirect_stdout(io.StringIO()) as output:
            count = check.process_count()
        self.assertEqual("Preview processes" in output.getvalue(), ci)
        return count

    def test_a_small_or_short_of_memory_mac_uses_fewer(self):
        self.assertEqual([self.count(16, 48), self.count(12, 64), self.count(10, 24), self.count(8, 16), self.count(16, 8),
                          self.count(16, 48, short=True)], [3, 3, 2, 1, 1, 1])

    def test_a_ci_runner_has_the_mac_to_itself(self):
        self.assertEqual([self.count(10, 16, ci=True), self.count(8, 16, ci=True), self.count(3, 7, ci=True),
                          self.count(10, 16, short=True, ci=True)], [3, 2, 1, 1])


if __name__ == "__main__":
    unittest.main()
