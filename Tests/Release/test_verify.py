"""verify.py plans the right checks for a change, and machine_queue.py really keeps heavy work to one at a time."""
import hermetic_env  # noqa: F401  (must stay first: scrubs ambient SHEPHERD_*/PI_*)
import contextlib
import fcntl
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

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import machine_queue
import simulator_device
import verify

QUEUE = str(ROOT / "scripts/machine_queue.py")


def ids(paths, **options):
    return [check.id for check in verify.plan(paths, **options)[0]]


class PlanTests(unittest.TestCase):
    def test_docs_build_nothing(self):
        self.assertEqual(ids(["docs/testing.md"]), ["python/doc_links"])

    def test_touch_ui_renders_every_platform_from_one_build(self):
        checks, _ = verify.plan(["App/iOS/Settings/SettingsView.swift"])
        names = [check.id for check in checks]
        self.assertEqual([n for n in names if "/screens" in n],
                         ["iphone/screens", "ipad/screens", "duo/screens-closed", "duo/screens-open"])
        self.assertEqual(names.count("ios/build"), 1)
        self.assertLess(names.index("ios/fixture"), names.index("iphone/screens"))
        self.assertIn("settings", next(c for c in checks if c.id == "iphone/screens").command)

    def test_a_view_both_apps_draw_is_checked_on_the_mac_and_every_device(self):
        checks, notes = verify.plan(["Sources/ShepherdViews/HostAwayBar.swift"])
        names = [check.id for check in checks]
        for name in ("mac/ShepherdAppUnitTests", "iphone/screens", "ipad/screens", "duo/screens-open"):
            self.assertIn(name, names)
        self.assertFalse([note for note in notes if note.startswith("no check covers")])

    def test_one_flow_on_three_devices_is_one_run(self):
        checks, _ = verify.plan(["App/iOS/Settings/SettingsView.swift"], flows=["TapOpenThread"])
        self.assertEqual([c.id for c in checks if c.id.startswith("flows/")], ["flows/iphone,ipad-landscape,duo-open"])

    def test_an_ipad_only_view_stays_on_ipad_and_says_so(self):
        checks, notes = verify.plan(["App/iOS/DesignPad/DesignPadView.swift"])
        self.assertEqual({c.id.split("/")[0] for c in checks if "/screens" in c.id}, {"ipad"})
        self.assertTrue(any("not planned: iphone, duo" in note for note in notes), notes)

    def test_host_code_starts_no_simulator(self):
        names = ids(["Sources/ShepherdSessions/HarnessCatalog.swift"])
        self.assertIn("mac/ShepherdSessionsUnitTests", names)
        self.assertFalse([n for n in names if n.split("/")[0] in verify.PLATFORMS or n == "ios/build"])

    def test_a_changed_suite_runs_even_when_no_source_did(self):
        [check] = verify.plan(["Tests/ShepherdSessionsIntegrationTests/HarnessSwitchTests.swift"])[0]
        self.assertIn("HarnessSwitchTests", check.command[-1])

    def test_what_nothing_covers_is_reported(self):
        self.assertIn("Resources/unknown.bin", " ".join(verify.plan(["Resources/unknown.bin"])[1]))

    def test_every_mapped_screen_and_flow_exists(self):
        fixtures = "".join(p.read_text() for p in (ROOT / verify.IOS / "Fixtures").glob("*.swift"))
        known = set(verify.SCREEN.findall(fixtures))
        mapped = set(verify.CORE).union(*verify.SCREENS.values(), *verify.PLATFORM_SCREENS.values())
        self.assertEqual(mapped - known, set())
        flows = "".join(p.read_text() for p in (ROOT / verify.IOS / "UIFlows").glob("*.swift"))
        for config, flow in verify.FLOWS.values():
            self.assertIn(f"func test{flow}(", flows)
            self.assertIn(config, sum(verify.FULL_CONFIGS.values(), ()))
        self.assertEqual({a for a in verify.SCREENS if not (ROOT / "App/iOS" / a).is_dir()}, set())

    def test_an_unknown_screen_is_refused(self):
        with self.assertRaises(SystemExit):
            verify.plan(["App/iOS/Home/HomeView.swift"], screens=["nope"])


class RunTests(unittest.TestCase):
    def outcome(self, script, id="iphone/screens"):
        with tempfile.TemporaryDirectory() as scratch, contextlib.redirect_stdout(io.StringIO()):
            return verify.run(verify.Check(id, ["bash", "-c", script]), Path(scratch) / "log")[0]

    def test_a_skipped_platform_is_not_a_pass(self):
        self.assertEqual(self.outcome("echo 'not run: duo (no runtime)'"), "not run")
        self.assertEqual(self.outcome("echo 'not run: duo-open (no runtime)'", id="flows/duo-open"), "not run")
        self.assertEqual(self.outcome("echo fine"), "passed")
        self.assertEqual(self.outcome("exit 1"), "failed")

    def test_a_filter_that_matched_nothing_is_not_a_pass(self):
        self.assertEqual(self.outcome("echo 'Test run with 0 tests in 0 suites passed'", id="mac/X"), "failed")


class PickTests(unittest.TestCase):
    def runtime(self, version, *types, available=True):
        return {"identifier": "rt-" + version, "version": version, "isAvailable": available,
                "supportedDeviceTypes": [{"identifier": simulator_device.TYPE + t} for t in types]}

    def test_newest_available_runtime_that_has_the_device(self):
        runtimes = [self.runtime("27.0", "iPhone-18-Pro"), self.runtime("27.10", "iPhone-18-Pro"), self.runtime("27.2", "iPhone-Duo"),
                    self.runtime("28.0", "iPhone-18-Pro", "iPhone-Duo", available=False)]
        self.assertEqual(simulator_device.pick("iphone", runtimes)[1], "rt-27.10")
        self.assertEqual(simulator_device.pick("duo", runtimes)[1], "rt-27.2")
        self.assertIsNone(simulator_device.pick("ipad", runtimes))

    def test_a_missing_model_falls_back_within_its_family_but_never_to_the_duo(self):
        runtimes = [self.runtime("29.0", "iPhone-Duo", "iPhone-20")]
        self.assertEqual(simulator_device.pick("iphone", runtimes)[0], simulator_device.TYPE + "iPhone-20")


class QueueTests(unittest.TestCase):
    """On the suite lane: the same lock as the others, without waiting for a calm machine or listing simulators."""

    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.directory = Path(scratch.name)
        environment = patch.dict(os.environ, {"SHEPHERD_QUEUE_DIR": scratch.name})
        environment.start()
        self.addCleanup(environment.stop)
        calm = patch.object(machine_queue, "overloaded", return_value=False)
        calm.start()
        self.addCleanup(calm.stop)

    def child(self, script, **options):
        process = subprocess.Popen(script, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, **options)
        self.addCleanup(process.stdout.close)
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)
        return process

    def test_two_runs_never_overlap(self):
        log = self.directory / "log"
        body = f"import time; f = open({str(log)!r}, 'a', buffering=1); f.write('in\\n'); time.sleep(0.3); f.write('out\\n')"
        runs = [self.child([sys.executable, QUEUE, "run", "suite", "--", sys.executable, "-c", body]) for _ in range(3)]
        for run in runs:
            run.communicate(timeout=60)
            self.assertEqual(run.returncode, 0)
        self.assertEqual(log.read_text().split(), ["in", "out"] * 3)

    def test_a_shell_holds_the_lane_until_killed(self):
        queue = f"'{sys.executable}' '{QUEUE}'"
        script = f'exec 9>>"$({queue} path suite)"; {queue} hold 9 suite "a flow"; echo ready; read -r'
        shell = self.child(["bash", "-c", script], stdin=subprocess.PIPE)
        self.addCleanup(shell.stdin.close)
        self.assertEqual(shell.stdout.readline(), "ready\n")
        waiter = self.child([sys.executable, QUEUE, "run", "suite", "--", "echo", "ran"])
        self.assertIn("a flow", waiter.stdout.readline())
        shell.send_signal(signal.SIGKILL)
        self.assertIn("ran", waiter.communicate(timeout=60)[0])

    def test_waiters_run_in_the_order_they_came(self):
        log = self.directory / "order"
        with machine_queue.lock_path("suite").open("a") as holder:
            fcntl.flock(holder, fcntl.LOCK_EX)
            waiters = []
            for number in "1234":
                waiters.append(self.child([sys.executable, QUEUE, "run", "suite", "--", "bash", "-c", f"echo {number} >> '{log}'"]))
                self.assertIn("Waiting", waiters[-1].stdout.readline())
                time.sleep(0.3)  # from saying so to being in the kernel's line
        for waiter in waiters:
            waiter.communicate(timeout=60)
        self.assertEqual(log.read_text().split(), list("1234"))

    def test_a_nested_lane_does_not_wait_for_itself(self):
        with machine_queue.lane("suite", "outer"), machine_queue.lane("suite", "inner"):
            self.assertEqual(machine_queue.held(), {"suite"})
        self.assertEqual(machine_queue.held(), set())

    def test_the_build_lane_cannot_wait_for_the_simulator(self):
        with machine_queue.lane("build", "a build"), self.assertRaises(SystemExit):
            with machine_queue.lane("simulator", "a flow"):
                pass

    def test_only_our_booted_devices_are_shut_down(self):
        devices = [{"name": "Shepherd Verify ipad", "udid": "ours", "state": "Booted"},
                   {"name": "Shepherd Verify duo", "udid": "off", "state": "Shutdown"},
                   {"name": "iPhone 18 Pro", "udid": "theirs", "state": "Booted"}]
        with patch.object(machine_queue, "simulators", return_value=devices), patch.object(machine_queue.subprocess, "run") as run:
            machine_queue.shut_down_leftovers()
        self.assertEqual([call.args[0][-1] for call in run.call_args_list], ["ours"])


if __name__ == "__main__":
    unittest.main()
