"""verify.py plans the right checks for a change, and machine_queue.py really limits how much heavy work runs at once."""
import hermetic_env  # noqa: F401  (must stay first: scrubs ambient SHEPHERD_*/PI_*)
import contextlib
import fcntl
import io
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import threading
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


def suite_names(test_filter):
    return re.fullmatch(r"\[\./\]\(\?:([\w|]+)\)\(\?:/\|\$\)", test_filter)[1].split("|")


class PlanTests(unittest.TestCase):
    def test_docs_build_nothing(self):
        self.assertEqual(ids(["docs/testing.md"]), ["python/doc_links"])

    def test_touch_ui_stays_fast_by_default_and_opts_into_simulators(self):
        fast_checks, fast_notes = verify.plan(["App/iOS/Settings/SettingsView.swift"])
        fast_names = [check.id for check in fast_checks]
        self.assertEqual(fast_names, ["ios/logic", "ios/build"])
        self.assertTrue(any("fast default" in note for note in fast_notes), fast_notes)

        checks, _ = verify.plan(["App/iOS/Settings/SettingsView.swift"], simulator=True)
        names = [check.id for check in checks]
        self.assertEqual([n for n in names if "/screens" in n],
                         ["iphone/screens", "ipad/screens", "duo/screens-closed", "duo/screens-open"])
        self.assertEqual(names.count("ios/build"), 1)
        self.assertLess(names.index("ios/fixture"), names.index("iphone/screens"))
        self.assertIn("settings", next(c for c in checks if c.id == "iphone/screens").command)

    def test_a_view_both_apps_draw_is_checked_on_the_mac_and_every_device(self):
        fast_names = ids(["Sources/ShepherdViews/HostAwayBar.swift"])
        self.assertIn("mac/ShepherdAppUnitTests", fast_names)
        self.assertIn("ios/build", fast_names)
        self.assertFalse([n for n in fast_names if "/screens" in n or n == "ios/fixture"])

        checks, notes = verify.plan(["Sources/ShepherdViews/HostAwayBar.swift"], simulator=True)
        names = [check.id for check in checks]
        for name in ("mac/ShepherdAppUnitTests", "iphone/screens", "ipad/screens", "duo/screens-open"):
            self.assertIn(name, names)
        self.assertFalse([note for note in notes if note.startswith("no check covers")])

    def test_one_flow_on_three_devices_is_one_run(self):
        checks, _ = verify.plan(["App/iOS/Settings/SettingsView.swift"], flows=["TapOpenThread"])
        self.assertEqual([c.id for c in checks if c.id.startswith("flows/")], ["flows/iphone,ipad-landscape,duo-open"])

    def test_an_ipad_only_view_stays_on_ipad_and_says_so(self):
        checks, notes = verify.plan(["App/iOS/DesignPad/DesignPadView.swift"], simulator=True)
        self.assertEqual({c.id.split("/")[0] for c in checks if "/screens" in c.id}, {"ipad"})
        self.assertTrue(any("not planned: iphone, duo" in note for note in notes), notes)

    def test_host_code_starts_no_simulator(self):
        names = ids(["Sources/ShepherdSessions/HarnessCatalog.swift"])
        self.assertIn("mac/ShepherdSessionsUnitTests", names)
        self.assertFalse([n for n in names if n.split("/")[0] in verify.PLATFORMS or n == "ios/build"])

    def test_everything_the_ios_target_compiles_from_sources_builds_it(self):
        project = (ROOT / "Shepherd.xcodeproj/project.pbxproj").read_text()
        target = re.search(r"/\* Shepherd iOS \*/ = \{\n\t\t\tisa = PBXNativeTarget;(.*?)\n\t\t\};", project, re.S)[1]
        products = re.search(r"packageProductDependencies = \((.*?)\);", target, re.S)[1]
        paths = []
        for module in re.findall(r"/\* ([\w-]+) \*/", products):
            if (ROOT / "Sources" / module).is_dir():
                paths.append(str(next((ROOT / "Sources" / module).rglob("*.swift")).relative_to(ROOT)))
        paths += re.findall(r'path = "?(Sources/[^;"]+\.swift)"?; sourceTree = SOURCE_ROOT', project)
        self.assertTrue({"DesignSurfaceKit", "ShepherdSpeech"} <= {path.split("/")[1] for path in paths}, paths)
        for path in paths:
            with self.subTest(path=path):
                self.assertIn("ios/build", ids([path]))

    def test_each_app_file_builds_the_app_that_uses_it(self):
        for path, apps in (("App/ShepherdLauncher.swift", {"mac/app"}), ("App/Info.plist", {"mac/app"}),
                           ("App/Shepherd.entitlements", {"mac/app"}), ("App/AppIconNightly.icon/icon.json", {"mac/app"}),
                           ("App/AppIcon.icon/icon.json", {"mac/app", "ios/build"}),
                           ("Shepherd.xcodeproj/project.pbxproj", {"mac/app", "ios/build"}),
                           ("App/Widgets/Info.plist", {"ios/build"}), ("App/FilesShared/FilesShared.swift", {"ios/build"})):
            with self.subTest(path=path):
                checks, notes = verify.plan([path])
                names = [check.id for check in checks]
                self.assertEqual({"mac/app", "ios/build"} & set(names), apps)
                if "mac/app" in apps:
                    self.assertLess(names.index("node/stage"), names.index("mac/app"))
                    self.assertTrue(any("unsigned" in note for note in notes), notes)

    def test_extensions_and_the_mac_app_share_one_engine_stage(self):
        names = ids(["Extensions/x.ts", "App/ShepherdLauncher.swift"])
        self.assertEqual(names.count("node/stage"), 1)

    def test_an_extension_file_runs_only_unit_tests_by_default_and_matches_integration_on_opt_in(self):
        fast_names = ids(["Sources/ShepherdSessions/SessionServer+Loops.swift"])
        self.assertEqual(fast_names, ["mac/ShepherdSessionsUnitTests"])

        checks, notes = verify.plan(["Sources/ShepherdSessions/SessionServer+Loops.swift"], integration=True)
        chosen = suite_names(next(c for c in checks if c.id == "mac/ShepherdSessionsIntegrationTests").command[-1])
        self.assertIn("LoopCycleServerTests", chosen)
        self.assertEqual(len(chosen), verify.MATCHED_SUITES)
        self.assertTrue(any(note.startswith("ShepherdSessionsIntegrationTests:") for note in notes), notes)

    def test_a_changed_suite_runs_even_when_no_source_did(self):
        [check] = verify.plan(["Tests/ShepherdSessionsIntegrationTests/HarnessSwitchTests.swift"])[0]
        self.assertIn("HarnessSwitchTests", check.command[-1])

    def test_a_suite_filter_matches_that_suite_and_not_a_name_that_ends_in_it(self):
        with tempfile.TemporaryDirectory() as root:
            tests = Path(root) / "Tests/ShepherdPreviewTests"
            tests.mkdir(parents=True)
            (tests / "PreviewTests.swift").write_text("struct PreviewTests {}\nstruct RowTests {}\n")
            [check] = verify.plan(["Tests/ShepherdPreviewTests/PreviewTests.swift"], root=Path(root))[0]
        test_filter = check.command[-1]
        for test_id in ("ShepherdPreviewTests.PreviewTests",
                        "ShepherdPreviewTests.PreviewTests/draws()/PreviewTests.swift:1:2",
                        "ShepherdPreviewTests.PreviewTests/draws(dark:)/PreviewTests+Surfaces.swift:1:2",
                        "ShepherdPreviewTests.PreviewTests/Nested/draws()/PreviewTests.swift:1:2",
                        "ShepherdPreviewTests.Outer/RowTests/draws()/Outer.swift:1:2"):
            with self.subTest(runs=test_id):
                self.assertRegex(test_id, test_filter)
        for test_id in ("ShepherdPreviewTests.AgentsPreviewTests/draws()/PreviewTests.swift:1:2",
                        "ShepherdPreviewTests.ThreadRowTests/draws()/RowTests.swift:1:2",
                        "ShepherdPreviewTests.PreviewTestsMore/draws()/PreviewTests.swift:1:2"):
            with self.subTest(skips=test_id):
                self.assertNotRegex(test_id, test_filter)

    def test_a_mention_picks_the_suite_it_is_in_and_a_shared_helper_picks_them_all(self):
        with tempfile.TemporaryDirectory() as root:
            tests = Path(root) / "Tests/ShepherdSessionsIntegrationTests"
            tests.mkdir(parents=True)
            (tests / "SwitchTests.swift").write_text(
                "struct SwitchTests {\n    let a = Other()\n}\n\n"
                "@MainActor struct SwitchEngineTests {}\n\n"
                "@Suite(\"With a goal\")\nstruct SwitchGoalTests {\n    func f() {\n        _ = Widget()\n    }\n}\n\n"
                "private func helper() -> Gadget {\n    Gadget()\n}\n")

            def matched(name):
                return verify.matching_suites(Path(root), "ShepherdSessionsIntegrationTests", {name})

            self.assertEqual(matched("Widget"), ["SwitchGoalTests"])
            self.assertEqual(matched("Gadget"), ["SwitchTests", "SwitchEngineTests", "SwitchGoalTests"])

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

    def test_screens_that_need_a_second_window_get_their_own_duo_check(self):
        for options in ({"simulator": True}, {"screens": ["windows-fold"]}):
            with self.subTest(options=options):
                checks, _ = verify.plan([f"{verify.IOS}/Fixtures/WindowsFixtures.swift"], **options)
                renders = [c for c in checks if "/screens" in c.id]
                for check in renders:
                    self.assertFalse("-a" in check.command and set(verify.WINDOW_SCREENS) & set(check.command), check.command)
                    self.assertNotEqual(check.command[-1], str(verify.FIXTURE))
                [windows] = [c for c in renders if c.id == "duo/screens-windows"]
                self.assertIn("windows-fold", windows.command)
                self.assertEqual(windows.command[windows.command.index("-w"):][:5], ["-w", "-f", "open", "-r", "portrait"])
                self.assertEqual(len(renders) == 1, "screens" in options)

    def test_window_screens_without_a_duo_are_noted(self):
        checks, notes = verify.plan([f"{verify.IOS}/Fixtures/WindowsFixtures.swift"], platforms=("iphone",))
        self.assertFalse([c for c in checks if "windows-fold" in c.command])
        self.assertTrue(any("windows-fold" in note for note in notes), notes)

    def test_screens_that_read_the_sidebar_render_only_where_there_is_one(self):
        screens = ["home", *verify.SIDEBAR_SCREENS]
        checks, notes = verify.plan(["App/iOS/Home/HomeView.swift"], screens=screens, full=True)
        renders = {c.id: set(c.command) & set(screens) for c in checks if "/screens" in c.id}
        for check in ("ipad/screens", "ipad/screens-landscape", "duo/screens-open", "duo/screens-book"):
            self.assertEqual(renders[check], set(screens), check)
        for check in ("iphone/screens", "duo/screens-closed"):
            self.assertEqual(renders[check], {"home"}, check)
        for where in ("iPhone", "a closed Duo"):
            self.assertTrue(any(f"not rendered on {where}: sidebar-run-groups" in note for note in notes), notes)

    def test_a_sidebar_screen_alone_plans_no_render_on_a_phone(self):
        checks, notes = verify.plan([], screens=["sidebar-run-groups"], platforms=("iphone",))
        self.assertFalse([c for c in checks if "/screens" in c.id])
        self.assertTrue(any("sidebar-run-groups" in note for note in notes), notes)

    def test_an_unknown_screen_is_refused(self):
        with self.assertRaises(SystemExit):
            verify.plan(["App/iOS/Home/HomeView.swift"], screens=["nope"])


# From a ShepherdRemoteUnitTests log: arguments of parameterized tests, one spanning lines, then the runner's summary.
PRINTED_ARGUMENTS = '''\U001007c8  Test case passing 3 arguments output → "✔ Test run with 17 tests in 4 suites passed after 3.1 seconds.", passed → 17, failed → nil to testCountsComeFromTheRunnersSummary(output:passed:failed:) started.
\U001007c8  Test case passing 3 arguments output → "Executed 30 tests, with 2 failures (0 unexpected) in 1.0 seconds
✔ Test run with 0 tests in 0 suites passed after 0.001 seconds.", passed → 28, failed → 2 to testCountsComeFromTheRunnersSummary(output:passed:failed:) started.
'''
RUNNERS_SUMMARY = "\U0010105b  Test run with 2304 tests in 205 suites passed after 9.450 seconds.\n"


class RunTests(unittest.TestCase):
    def outcome(self, script, id="iphone/screens"):
        with tempfile.TemporaryDirectory() as scratch, contextlib.redirect_stdout(io.StringIO()):
            return verify.run(verify.Check(id, ["bash", "-c", script]), Path(scratch) / "log")[0]

    def test_a_skipped_platform_is_not_a_pass(self):
        self.assertEqual(self.outcome("echo 'not run: duo (no runtime)'"), "not run")
        self.assertEqual(self.outcome("echo 'not run: duo-open (no runtime)'", id="flows/duo-open"), "not run")
        self.assertEqual(self.outcome("echo fine"), "passed")
        self.assertEqual(self.outcome("exit 1"), "failed")

    def test_a_skipped_device_does_not_hide_a_failure_on_another(self):
        flows = "flows/iphone,duo-open"
        for failure in ("FAIL: no flow ran on iphone", "FINDINGS: 2", "NOT ANALYZED: the analyzer gave no verdict"):
            with self.subTest(failure=failure):
                self.assertEqual(self.outcome(f"echo '{failure}'; echo 'not run: duo-open (no runtime)'; echo 'Results in x'; exit 1", id=flows), "failed")
        # The script stopped before its results.
        self.assertEqual(self.outcome("echo 'not run: duo-open (no runtime)'; exit 1", id=flows), "failed")
        # A simulator that would not boot also exits 1.
        self.assertEqual(self.outcome("echo 'not run: duo-open (the simulator would not boot)'; echo 'Results in x'; exit 1", id=flows), "not run")

    def test_a_filter_that_matched_nothing_is_not_a_pass(self):
        self.assertEqual(self.outcome("echo 'Test run with 0 tests in 0 suites passed'", id="mac/X"), "failed")

    def mac_outcome(self, log):
        return self.outcome(f"cat <<'LOG'\n{log}LOG", id="mac/X")

    def test_a_summary_a_test_printed_is_not_the_runners(self):
        self.assertEqual(self.mac_outcome(PRINTED_ARGUMENTS + RUNNERS_SUMMARY), "passed")

    def test_the_runners_own_empty_summary_is_not_a_pass(self):
        for symbol in ("✔", "\U0010105b"):
            with self.subTest(symbol=symbol):
                empty = f"{symbol}  Test run with 0 tests in 0 suites passed after 0.001 seconds.\n"
                self.assertEqual(self.mac_outcome(empty), "failed")

    def test_without_the_runners_summary_printed_text_still_counts(self):
        self.assertEqual(self.mac_outcome(PRINTED_ARGUMENTS), "failed")
        # A printed argument can hold a line shaped exactly like a summary that ran tests.
        printed = "\U001007c8  Test case passing 3 arguments output → \"✘ Test a() failed after 0.1 seconds with 1 issue.\n"
        printed += "✘ Test run with 5 tests failed after 1 seconds with 1 issue.\nCommand exited with code 1\", error → true\n"
        self.assertEqual(self.mac_outcome(PRINTED_ARGUMENTS + printed), "failed")


def make_check(id, script="true", **options):
    return verify.Check(id, ["bash", "-c", script], **options)


@unittest.skipUnless(sys.platform == "darwin", "reads the package with swift and Xcode")
class InputsTests(unittest.TestCase):
    """One file of each kind changes: exactly the checks that can read it lose their pass."""

    MAC = ("ShepherdCoreUnitTests", "ShepherdSpeechUnitTests", "ShepherdUIUnitTests", "ShepherdAppUnitTests")
    IOS = {"ios/logic", "ios/build", "ios/fixture", "iphone/screens", "flows/iphone"}
    DEVICES = {"ios/build", "ios/fixture", "iphone/screens", "flows/iphone"}
    PYTHON = {"python/doc_links", "node/fast"}  # their tests can read any file

    @classmethod
    def setUpClass(cls):
        planned = verify.plan(["App/iOS/Home/HomeView.swift", "Shepherd.xcodeproj/project.pbxproj", "Extensions/shepherd-ask.ts", "docs/testing.md"],
                              platforms=("iphone",), flows=["TapOpenThread"])[0]
        planned += verify.plan(["Sources/ShepherdCore/Space.swift"])[0]
        planned += [verify.Check("mac/" + name, [sys.executable, "scripts/check.py", name]) for name in cls.MAC]
        cls.checks = list({check.id: check for check in planned}.values())
        cls.graph = verify.graph()
        cls.entries = verify.tree_entries(verify.tree())
        names = {"ios/logic", "ios/build", "ios/fixture", "iphone/screens", "flows/iphone", "mac/app", "node/fast", "python/doc_links"}
        cls.watched = names | {"mac/" + name for name in cls.MAC}
        cls.everything = cls.watched
        cls.before = cls.digests(cls.entries)

    @classmethod
    def digests(cls, entries, environment="toolchain", runtimes="27.0"):
        inputs = verify.Inputs(cls.checks, entries, cls.graph, environment, runtimes=runtimes)
        return {id: inputs.digest(id) for id in cls.watched}

    def rerun(self, path, **options):
        after = self.digests(dict(self.entries, **{path: "100644 changed"}), **options)
        return {id for id in self.watched if after[id] != self.before[id]}

    def mac(self, *names):
        return {"mac/" + name for name in names}

    def check_kinds(self, kinds):
        for path, expected in kinds.items():
            with self.subTest(path=path):
                self.assertEqual(self.rerun(path), expected)

    def test_prose_reruns_only_what_reads_it(self):
        self.check_kinds({
            "docs/testing.md": self.PYTHON,
            "docs/new-note.md": self.PYTHON,
            "CONTRIBUTING.md": self.PYTHON,
            ".github/CODEOWNERS": self.PYTHON,
            "Tests/Release/test_release.py": self.PYTHON,
        })

    def test_a_module_reruns_what_depends_on_it(self):
        ios = self.DEVICES
        self.check_kinds({
            "Sources/ShepherdCore/Space.swift": self.everything - self.mac("ShepherdUIUnitTests"),
            "Sources/ShepherdSpeech/New.swift": self.PYTHON | ios | {"mac/app"} | self.mac("ShepherdSpeechUnitTests", "ShepherdAppUnitTests"),
            # The design rules read the views' sources.
            "Sources/ShepherdViews/New.swift": self.PYTHON | ios | {"mac/app"} | self.mac("ShepherdUIUnitTests", "ShepherdAppUnitTests"),
            "Sources/ShepherdApp/New.swift": self.PYTHON | {"mac/app"} | self.mac("ShepherdUIUnitTests", "ShepherdAppUnitTests"),
            "Packages/ShepherdUI/Sources/ShepherdUI/New.swift": self.PYTHON | ios | {"mac/app"} | self.mac("ShepherdUIUnitTests", "ShepherdAppUnitTests"),
        })

    def test_the_ios_app_and_its_checks_leave_unrelated_mac_tests_alone(self):
        readers = self.mac("ShepherdUIUnitTests")  # the design rules scan App/iOS
        self.check_kinds({
            "App/iOS/Home/New.swift": self.PYTHON | self.DEVICES | {"mac/app"} | readers,
            "Shepherd.xcodeproj/project.pbxproj": self.PYTHON | self.DEVICES | {"mac/app"},
            f"{verify.IOS}/Fixtures/New.swift": self.PYTHON | {"ios/fixture", "iphone/screens", "flows/iphone"},
            f"{verify.IOS}/UIFlows/ThreadFlows.swift": self.PYTHON | {"flows/iphone"},
            # The fixture app and the flows compile the files they name, not the whole folder.
            f"{verify.IOS}/MobileHostsCheck.swift": self.PYTHON | {"ios/logic"},
        })

    def test_tests_and_their_helpers(self):
        self.check_kinds({
            "Tests/ShepherdCoreUnitTests/New.swift": self.PYTHON | self.mac("ShepherdCoreUnitTests"),
            "Tests/ShepherdTestKit/Locked.swift": self.PYTHON | self.mac("ShepherdSpeechUnitTests", "ShepherdAppUnitTests"),
            "Tests/ShepherdPreviewTests/New.swift": self.PYTHON,
        })

    def test_what_many_checks_share_or_nobody_placed_reruns_everything(self):
        for path in ("Package.swift", "Package.resolved", "scripts/check.py", "Vendor/Sentry/Package.swift",
                     "Resources/unknown.bin", "unknown-file", "Tests/Fixtures/new.json", "Tests/Designs/canvas.json"):
            with self.subTest(path=path):
                self.assertEqual(self.rerun(path), self.everything)

    def test_a_bundled_extension_is_read_through_the_modules_link(self):
        self.assertIn("mac/ShepherdAppUnitTests", self.rerun("Extensions/shepherd-ask.ts"))

    def test_a_deleted_or_added_file_counts(self):
        entries = dict(self.entries)
        del entries["Sources/ShepherdCore/" + next(p.name for p in (ROOT / "Sources/ShepherdCore").glob("*.swift"))]
        self.assertNotEqual(self.digests(entries)["mac/ShepherdCoreUnitTests"], self.before["mac/ShepherdCoreUnitTests"])

    def test_the_toolchain_and_the_simulator_runtimes_count(self):
        newer = self.digests(self.entries, environment="another Xcode")
        self.assertEqual({id for id in self.watched if newer[id] != self.before[id]}, self.everything)
        runtimes = self.digests(self.entries, runtimes="27.1")
        self.assertEqual({id for id in self.watched if runtimes[id] != self.before[id]}, {"iphone/screens", "flows/iphone"})

    def test_without_the_package_graph_every_file_counts(self):
        inputs = verify.Inputs(self.checks, self.entries, None, "toolchain")
        self.assertEqual(inputs.files("mac/ShepherdCoreUnitTests"), set(self.entries))

    def test_the_environment_that_changes_a_result_is_part_of_it(self):
        before = verify.toolchain_environment()
        for name, counts in (("SHEPHERD_MANAGED_ENGINES", True), ("SHEPHERD_QUEUE_DIR", False), ("EDITOR", False)):
            with self.subTest(name=name), patch.dict(os.environ, {name: "x"}):
                self.assertEqual(verify.toolchain_environment() != before, counts)


class ReuseTests(unittest.TestCase):
    CHECKS = [make_check("ios/build", lane="build"), make_check("ios/fixture", needs=("ios/build",)),
              make_check("iphone/screens", needs=("ios/fixture",)), make_check("mac/X")]

    def reused(self, **changes):
        results = {c.id: {"status": "passed", "key": verify.command_key(c), "root": str(ROOT), "inputs": "same"} for c in self.CHECKS}
        for id, change in changes.items():
            results[id.replace("_", "/")].update(change)
        return verify.to_reuse(self.CHECKS, results, {c.id: "same" for c in self.CHECKS})

    def test_a_step_is_rebuilt_when_anything_that_needs_it_runs(self):
        self.assertEqual(self.reused(), {c.id for c in self.CHECKS})
        self.assertEqual(self.reused(iphone_screens={"status": "failed"}), {"mac/X"})

    def test_only_a_pass_of_this_command_on_these_files_in_this_checkout_counts(self):
        for change in ({"status": "failed"}, {"inputs": "other"}, {"inputs": None}, {"root": "/elsewhere"}, {"key": "other"}):
            with self.subTest(change=change):
                self.assertNotIn("mac/X", self.reused(mac_X=change))


class ExecuteTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.directory = Path(scratch.name)
        for stub in (patch.object(verify, "OUT", self.directory), patch.object(verify, "parallel_capable", return_value=True)):
            stub.start()
            self.addCleanup(stub.stop)

    def execute(self, checks, room=True, serial=False, finished=None):
        outcome = {}
        output = io.StringIO()
        with patch.object(verify, "room_for_two", return_value=room), contextlib.redirect_stdout(output):
            verify.execute(verify.tracks(checks, serial), outcome, finished or (lambda *_: None))
        return outcome

    def meet(self, id, mine, theirs):
        """Passes only when the other check runs while this one does."""
        return make_check(id, f"cd '{self.directory}'; touch {mine}; for i in $(seq 200); do [ -f {theirs} ] && exit 0; sleep 0.05; done; exit 1")

    def turns(self, id):
        return make_check(id, f"cd '{self.directory}'; echo in >> log; sleep 0.2; echo out >> log")

    def test_the_ios_checks_run_beside_the_others(self):
        checks = [self.meet("python/a", "a", "b"), self.meet("iphone/screens", "b", "a")]
        self.assertEqual(self.execute(checks), {"python/a": "passed", "iphone/screens": "passed"})

    def test_an_overloaded_machine_or_serial_runs_one_at_a_time(self):
        for options in ({"room": False}, {"serial": True}):
            with self.subTest(options=options):
                (self.directory / "log").unlink(missing_ok=True)
                self.execute([self.turns("python/a"), self.turns("iphone/screens")], **options)
                self.assertEqual((self.directory / "log").read_text().split(), ["in", "out"] * 2)

    @contextlib.contextmanager
    def build_lane(self):
        """A build lane of the test's own, listing each time verify.py takes it."""
        taken, lane = [], machine_queue.lane

        def counted(spec, what):
            taken.append(spec)
            return lane(spec, what)

        with patch.dict(os.environ, {"SHEPHERD_QUEUE_DIR": str(self.directory)}), patch.object(machine_queue, "lane", counted), \
                patch.object(machine_queue, "short_of_memory", return_value=False):
            yield taken

    def holding(self, id, lane="build", then="true"):
        """Notes what it was started holding."""
        command = f"cd '{self.directory}'; echo {id}:$SHEPHERD_QUEUE_HELD >> held; {then}"
        return verify.Check(id, ["bash", "-c", command], lane=lane)

    def test_build_steps_one_at_a_time_queue_once_across_both_sides(self):
        checks = [self.holding("mac/app"), self.holding("ios/logic"), self.holding("ios/build")]
        with self.build_lane() as taken:
            self.execute(checks, room=False)
        self.assertEqual(taken, ["build"])
        self.assertEqual((self.directory / "held").read_text().split(), ["mac/app:build", "ios/logic:build", "ios/build:build"])

    def test_the_held_lane_is_given_up_before_the_other_side_starts(self):
        def meet(mine, theirs):
            return f"touch {mine}; for i in $(seq 200); do [ -f {theirs} ] && exit 0; sleep 0.05; done; exit 1"

        checks = [self.holding("python/first", then="sleep 0.3; touch first"), self.holding("python/second", then=meet("a", "b")),
                  self.holding("iphone/screens", lane=None, then="[ -f first ] || exit 1; " + meet("b", "a"))]
        outcome, rooms = {}, iter([False])  # no room for the first check, room from then on
        with self.build_lane(), patch.object(verify, "room_for_two", lambda: next(rooms, True)), \
                contextlib.redirect_stdout(io.StringIO()):
            verify.execute(verify.tracks(checks, False), outcome, lambda *_: None)
        self.assertEqual(outcome, {check.id: "passed" for check in checks})
        self.assertEqual(sorted((self.directory / "held").read_text().split()),
                         ["iphone/screens:", "python/first:build", "python/second:build"])

    def test_a_package_build_waits_for_the_other_sides_build_not_its_tests(self):
        mac = make_check("mac/X", f"cd '{self.directory}'; sleep 0.3; touch built; echo 'Build complete: X (1s)'; "
                                  "for i in $(seq 200); do [ -f ios ] && break; sleep 0.05; done; [ -f ios ] && echo 'Test run with 1 test passed'")
        ios = make_check("ios/build", f"cd '{self.directory}'; [ -f built ] && touch ios")
        self.assertEqual(self.execute([mac, ios]), {"mac/X": "passed", "ios/build": "passed"})

    def test_a_failure_stays_on_its_own_side(self):
        checks = [make_check("python/a", "exit 1"), make_check("ios/build", "exit 1"),
                  make_check("iphone/screens", needs=("ios/build",)), make_check("python/b")]
        self.assertEqual(self.execute(checks), {"python/a": "failed", "ios/build": "failed", "iphone/screens": "not run", "python/b": "passed"})

    def test_an_interrupt_stops_every_running_check(self):
        long = make_check("python/long", f"cd '{self.directory}'; trap 'touch stopped; exit 130' TERM; touch up; sleep 60 & wait")
        quick = make_check("iphone/screens", f"cd '{self.directory}'; for i in $(seq 200); do [ -f up ] && exit 0; sleep 0.05; done; exit 1")

        def interrupt(*_):
            raise KeyboardInterrupt

        with self.assertRaises(KeyboardInterrupt):
            self.execute([long, quick], finished=interrupt)
        self.assertTrue((self.directory / "stopped").exists())


@unittest.skipUnless(sys.platform == "darwin", "reads the package with swift and Xcode")
class MainTests(unittest.TestCase):
    """verify.py end to end on stand-in checks: a pass is reused until --again, and a failure is not."""

    def test_a_pass_is_reused_and_again_reruns_it(self):
        (ROOT / ".build").mkdir(exist_ok=True)  # a fresh checkout has none
        with tempfile.TemporaryDirectory(dir=ROOT / ".build") as scratch:
            ran = Path(scratch) / "ran"
            checks = [make_check("python/fake", f"echo run >> '{ran}'"), make_check("python/bad", "exit 1")]

            def main(*arguments):
                output = io.StringIO()
                with patch.object(verify, "OUT", Path(scratch)), patch.object(verify, "plan", return_value=(checks, [])), \
                        patch.object(verify, "changed_paths", return_value=[]), patch.object(sys, "argv", ["verify.py", *arguments]), \
                        contextlib.redirect_stdout(output):
                    return verify.main(), output.getvalue()

            self.assertEqual(main()[0], 1)
            status, output = main()
            self.assertEqual(status, 1)
            self.assertRegex(output, r"reused +python/fake \(passed \d{4}-\d\d-\d\d \d\d:\d\d, nothing it reads has changed\)")
            self.assertIn("running  python/bad", output)
            self.assertIn("1 reused, 1 failed", output.replace("1 failed, 1 reused", "1 reused, 1 failed"))
            self.assertEqual(ran.read_text().split(), ["run"])
            main("--again")
            self.assertEqual(ran.read_text().split(), ["run", "run"])


class FlowScriptTests(unittest.TestCase):
    def test_a_queued_build_says_so_on_the_scripts_own_output(self):
        script = (ROOT / verify.IOS / "run-ui-flows.sh").read_text()
        builds = re.findall(r"^ *python3 scripts/machine_queue\.py run build -- (?:.*\\\n)*?.*\|\| .*$", script, re.M)
        [build] = [b for b in builds if "build-for-testing" in b]
        with tempfile.TemporaryDirectory() as scratch:
            for name, body in (("python3", 'echo "Waiting for the build lane"; shift 4; exec "$@"'),
                               ("xcodebuild", 'echo "error: compiler output"; exit 65')):
                tool = Path(scratch) / name
                tool.write_text(f"#!/bin/bash\n{body}\n")
                tool.chmod(0o755)
            result = subprocess.run(["bash", "-c", build], capture_output=True, text=True, timeout=30,
                                    env=dict(os.environ, PATH=f"{scratch}:{os.environ['PATH']}", work=scratch, derived=scratch))
            self.assertEqual(result.stdout.splitlines(), ["Waiting for the build lane", "error: compiler output"])
            self.assertEqual((Path(scratch) / "flows-build.log").read_text(), "error: compiler output\n")
            self.assertEqual(result.returncode, 1)


@unittest.skipUnless(sys.platform == "darwin", "it reads file times with macOS's stat")
class FixtureAppTests(unittest.TestCase):
    """build-fixture-app.sh in a scratch checkout, with stand-ins for the compiler and signing."""

    XCRUN = """#!/bin/bash
case "$*" in
    *--version*) cat "$TOOLCHAIN" ;;
    *--show-sdk-path*) echo /sdk ;;
    *actool*) ;;
    *) echo compiled >> "$COMPILES"
       [[ -z "${EDIT:-}" ]] || echo "// edited meanwhile" >> "$EDIT"
       while [[ $# -gt 0 ]]; do [[ "$1" == -o ]] && { echo binary > "$2"; chmod +x "$2"; }; shift; done
       exit "${COMPILER_STATUS:-0}" ;;
esac
"""

    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve() / "checkout"
        script = f"{verify.IOS}/build-fixture-app.sh"
        self.view = self.write("App/iOS/Home/HomeView.swift", "struct HomeView {}")
        for path in ("App/Glance/Glance.swift", "App/NotificationContent/Card.swift", "App/FilesShared/Tokens.swift", "App/iOS/Assets.xcassets/Contents.json",
                     "Sources/ShepherdApp/Thread/ComposerMentions.swift", f"{verify.IOS}/ThreadSimulatorFixture.swift", f"{verify.IOS}/FixtureHost.swift",
                     f"{verify.IOS}/Fixtures/HomeFixtures.swift", "Tests/ShepherdTestSupport/MarkdownFixtures.swift",
                     "products/ShepherdUI_ShepherdUI.bundle/Info.plist"):
            self.write(path, path)
        for wrapper in ("MachTaskSelfWrapper", "FastClusterWrapper"):
            self.write(f".build/checkouts/FluidAudio/Sources/{wrapper}/include/wrapper.h", wrapper)
        self.library = self.write("products/ShepherdCore.o", "core")
        self.write(script, (ROOT / script).read_text())
        self.script, self.app = self.root / script, self.root / "kept/ShepherdFixture.app"
        self.compiles, self.toolchain = self.write("compiles", ""), self.write("toolchain", "Swift 6.4")
        # GNU tools can shadow the macOS versions required for BSD stat and in-place sed.
        for name in ("stat", "sed"):
            self.write(f"tools/{name}", "#!/bin/bash\nexit 64\n").chmod(0o755)
        for name, body in (("xcrun", self.XCRUN), ("codesign", "#!/bin/bash\n")):
            self.write(f"tools/{name}", body).chmod(0o755)

    def write(self, path, text):
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)
        return file

    def make(self, *arguments, **environment):
        """How many times the compiler ran, and the script's exit status."""
        before = len(self.compiles.read_text().split())
        result = subprocess.run(["bash", str(self.script), str(self.root / "products"), str(self.app), *arguments], capture_output=True, text=True, timeout=60,
                                env=dict(os.environ, PATH=f"{self.root / 'tools'}:{os.environ['PATH']}", COMPILES=str(self.compiles),
                                         TOOLCHAIN=str(self.toolchain), **environment))
        return len(self.compiles.read_text().split()) - before, result.returncode

    def test_an_unchanged_app_is_kept_and_any_input_makes_it_again(self):
        self.assertEqual(self.make(), (1, 0))
        self.assertEqual(self.make(), (0, 0))
        os.utime(self.view)  # a branch switch and back
        self.assertEqual(self.make(), (0, 0))
        added = self.root / "App/iOS/Home/NewView.swift"
        for name, change in (("an edited source", lambda: self.view.write_text("struct HomeView { }")),
                             ("a new source", lambda: added.write_text("struct NewView {}")),
                             ("a deleted source", added.unlink),
                             ("an asset", lambda: self.write("App/iOS/Assets.xcassets/Contents.json", "{}")),
                             ("a library", lambda: self.library.write_text("core, rebuilt")),
                             ("the toolchain", lambda: self.toolchain.write_text("Swift 6.5"))):
            with self.subTest(name):
                change()
                self.assertEqual(self.make(), (1, 0))
                self.assertEqual(self.make(), (0, 0))
        self.assertEqual(self.make("windows"), (1, 0))

    def test_an_app_that_failed_or_changed_while_it_compiled_is_made_again(self):
        self.assertEqual(self.make(), (1, 0))
        self.view.write_text("struct HomeView { broken")
        self.assertEqual(self.make(COMPILER_STATUS="1"), (1, 1))
        self.assertEqual(self.make(EDIT=str(self.view)), (1, 0))
        self.assertEqual(self.make(), (1, 0))
        self.assertEqual(self.make(), (0, 0))


class ClientCheckTests(unittest.TestCase):
    def test_only_a_failed_or_ci_run_keeps_its_build_folder(self):
        [trap] = re.findall(r"^trap .* EXIT$", (ROOT / verify.IOS / "run.sh").read_text(), re.M)
        for status, ci, removed in ((0, "", True), (1, "", False), (0, "/dev/null", False)):
            with self.subTest(status=status, ci=ci):
                # `rm` only reports here: what matters is whether the trap asks for the folder to go.
                script = f'rm() {{ echo "removed ${{@: -1}}"; }}; build=/tmp/example-build; {trap}\nexit {status}'
                result = subprocess.run(["bash", "-c", script], capture_output=True, text=True, timeout=30,
                                        env=dict(os.environ, GITHUB_ENV=ci))
                self.assertEqual("removed /tmp/example-build" in result.stdout, removed, result.stdout)
                self.assertEqual(result.returncode, status)


@unittest.skipUnless(sys.platform == "darwin", "it clones with APFS")
class KeptModulesTests(unittest.TestCase):
    """run.sh --sidebar-only in a scratch checkout, with a stand-in for the compiler."""

    XCRUN = """#!/bin/bash
case "$*" in
    *--version*) cat "$TOOLCHAIN"; exit ;;
    *--show-sdk-path*) echo /sdk; exit ;;
esac
name=check
while [[ $# -gt 0 ]]; do
    case "$1" in -module-name) name=$2 ;; -emit-module-path) echo module > "$2" ;; -o) out=$2 ;; esac
    shift
done
echo "$name" >> "$COMPILES"
[[ "$name" != "${EDIT_DURING:-}" ]] || echo "// edited meanwhile" >> Sources/ShepherdCore/Pane.swift
printf '%s\\n' '#!/bin/bash' '[[ "$1" != success ]] || { echo "FIXTURE READY readiness-check"; exit 0; }' \\
    '[[ -z "$1" ]] || { echo "FIXTURE FAILED no snapshot"; exit 1; }' > "$out"
chmod +x "$out"
"""

    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        for module in ("ShepherdCore", "ShepherdProtocol", "ShepherdRemote"):
            self.write(f"Sources/{module}/Pane.swift", module)
        self.script = self.write(f"{verify.IOS}/run.sh", (ROOT / verify.IOS / "run.sh").read_text())
        self.compiles, self.toolchain = self.write("compiles", ""), self.write("toolchain", "Swift 6.4")
        self.write("tools/xcrun", self.XCRUN).chmod(0o755)
        # Only macOS cp supports the APFS clone flag.
        self.write("tools/cp", "#!/bin/bash\nexit 64\n").chmod(0o755)
        # CI's build folder outlives the run: here it goes with the scratch folder.
        self.write("tools/mktemp", f"#!/bin/bash\nexec /usr/bin/mktemp -d '{self.root}/build.XXXXXX'\n").chmod(0o755)

    def write(self, path, text):
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)
        return file

    def compiled(self, **environment):
        """The modules this run compiled, after checking that it passed and compiled its two check programs."""
        self.compiles.write_text("")
        result = subprocess.run(["bash", str(self.script), "--sidebar-only"], capture_output=True, text=True, timeout=60,
                                env={**os.environ, "PATH": f"{self.root / 'tools'}:{os.environ['PATH']}", "COMPILES": str(self.compiles),
                                     "TOOLCHAIN": str(self.toolchain), "SHEPHERD_IOS_CHECKS_QUEUED": "1", "GITHUB_ENV": "", **environment})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        names = self.compiles.read_text().split()
        self.assertEqual(names.count("check"), 3)  # the readiness, hosts and sidebar checks
        return [name.removeprefix("Shepherd") for name in names if name != "check"]

    def test_unchanged_modules_are_kept_and_any_input_compiles_all_three(self):
        every = ["Core", "Protocol", "Remote"]
        self.assertEqual(self.compiled(), every)
        self.assertEqual(self.compiled(), [])
        for path, text in (("Sources/ShepherdCore/Pane.swift", "edited"), ("Sources/ShepherdRemote/New.swift", "new"), ("toolchain", "Swift 6.5")):
            with self.subTest(path):
                self.write(path, text)
                self.assertEqual(self.compiled(), every)
                self.assertEqual(self.compiled(), [])
        (self.root / "Sources/ShepherdRemote/New.swift").unlink()
        self.assertEqual(self.compiled(), every)
        self.assertEqual(len(list((self.root / ".build/ios-checks").iterdir())), 1)

    def test_modules_edited_while_they_compiled_are_not_kept(self):
        self.compiled(EDIT_DURING="ShepherdRemote")
        self.assertEqual(len(self.compiled()), 3)
        self.assertEqual(self.compiled(), [])

    def test_ci_always_compiles(self):
        self.compiled()
        self.assertEqual(len(self.compiled(GITHUB_ENV=str(self.root / "github-env"))), 3)

    def test_a_run_by_hand_takes_a_build_slot(self):
        self.write("tools/python3", "#!/bin/bash\necho \"$@\"\n").chmod(0o755)
        result = subprocess.run(["bash", str(self.script), "--fast"], capture_output=True, text=True, timeout=60,
                                env={name: value for name, value in dict(os.environ, PATH=f"{self.root / 'tools'}:{os.environ['PATH']}").items()
                                     if name not in ("GITHUB_ENV", "SHEPHERD_IOS_CHECKS_QUEUED")})
        self.assertEqual(result.stdout, f"scripts/machine_queue.py run build -- bash {verify.IOS}/run.sh --fast\n")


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
        for stub in (patch.object(machine_queue, "short_of_memory", return_value=False), patch.dict(machine_queue.SLOTS, build=2)):
            stub.start()
            self.addCleanup(stub.stop)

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

    def build(self, order, name, slots=2):
        """Another process that takes a build slot, writes its name to `order`, and keeps the slot until its stdin closes."""
        body = (f"import sys; sys.path.insert(0, {str(ROOT / 'scripts')!r}); import machine_queue as q; q.SLOTS['build'] = {slots}; q.short_of_memory = lambda: False\n"
                f"with q.lane('build', {name!r}):\n open({str(order)!r}, 'a').write({name!r}); print('building', flush=True); sys.stdin.read()")
        process = self.child([sys.executable, "-c", body], stdin=subprocess.PIPE)
        self.addCleanup(process.stdin.close)
        return process

    def test_build_slots_and_compiler_jobs(self):
        for cores, memory, slots, jobs in (
            (4, 48 << 30, 1, 2),
            (11, 48 << 30, 1, 5),
            (12, 16 << 30, 2, 4),
            (15, 64 << 30, 2, 5),
            (16, (48 << 30) - 1, 2, 6),
            (16, 48 << 30, 3, 4),
            (20, 64 << 30, 3, 4),
            (24, 64 << 30, 3, 6),
        ):
            with self.subTest(cores=cores, memory=memory):
                self.assertEqual(machine_queue.build_slots(cores, memory), slots)
                with patch.object(machine_queue, "CORES", cores), patch.dict(machine_queue.SLOTS, build=slots):
                    self.assertEqual(machine_queue.jobs(), jobs)
                    self.assertEqual(machine_queue.capped(["xcodebuild"]), ["xcodebuild", "-jobs", str(jobs)])

    def test_three_builds_share_the_first_two_slots_with_older_checkouts_and_a_fourth_waits(self):
        order = self.directory / "builds"
        for name in "ab":
            self.assertEqual(self.build(order, name).stdout.readline(), "building\n")
        third = self.build(order, "c", 3)
        self.assertEqual(third.stdout.readline(), "building\n")
        fourth = self.build(order, "d", 3)
        self.assertIn("Waiting for the build lane", fourth.stdout.readline())
        self.assertEqual(order.read_text(), "abc")
        third.stdin.close()  # Release slot 3 while the older checkouts still hold slots 1 and 2.
        self.assertEqual(fourth.stdout.readline(), "Got the build lane\n")
        self.assertEqual(fourth.stdout.readline(), "building\n")
        self.assertEqual(order.read_text(), "abcd")

    def test_two_builds_run_together_and_the_third_takes_the_first_slot_to_come_free(self):
        for freed in (0, 1):
            order = self.directory / f"builds-{freed}"
            running = [self.build(order, "a"), self.build(order, "b")]
            for process in running:
                self.assertEqual(process.stdout.readline(), "building\n")
            third = self.build(order, "c")
            self.assertRegex(third.stdout.readline(), r"^Waiting for the build lane: .*; ")
            self.assertEqual(sorted(order.read_text()), ["a", "b"])
            running[freed].stdin.close()
            self.assertEqual([third.stdout.readline(), third.stdout.readline()], ["Got the build lane\n", "building\n"])
            # The third still stands in line for the other slot, which must not keep it from finishing and handing on its own.
            third.stdin.close()
            self.assertEqual(third.wait(timeout=30), 0)
            fourth = self.build(order, "d")
            self.assertEqual(fourth.stdout.readline(), "building\n")
            for process in (fourth, running[1 - freed]):
                process.stdin.close()
                self.assertEqual(process.wait(timeout=30), 0)

    def test_a_slot_that_comes_up_after_another_was_taken_is_passed_on(self):
        with machine_queue.lock_path("build", 1).open("a") as first, machine_queue.lock_path("build", 2).open("a") as second:
            fcntl.flock(first, fcntl.LOCK_EX)
            fcntl.flock(second, fcntl.LOCK_EX)
            build = self.build(self.directory / "passed-on", "a")
            self.assertIn("Waiting", build.stdout.readline())
            time.sleep(0.3)
            fcntl.flock(second, fcntl.LOCK_UN)
            self.assertEqual([build.stdout.readline(), build.stdout.readline()], ["Got the build lane\n", "building\n"])
            fcntl.flock(first, fcntl.LOCK_UN)
            time.sleep(0.3)
            fcntl.flock(first, fcntl.LOCK_EX | fcntl.LOCK_NB)

    def test_an_older_checkout_and_a_new_one_build_together(self):
        with machine_queue.lock_path("build").open("a") as older:
            fcntl.flock(older, fcntl.LOCK_EX)
            self.assertEqual(self.build(self.directory / "older", "a").stdout.readline(), "building\n")

    def test_a_nested_lane_does_not_wait_for_itself(self):
        with machine_queue.lane("suite", "outer"), machine_queue.lane("suite", "inner"):
            self.assertEqual(machine_queue.held(), {"suite"})
        self.assertEqual(machine_queue.held(), set())

    def test_a_queued_xcodebuild_that_names_no_job_count_gets_the_machines(self):
        jobs = str(machine_queue.jobs())
        for command, ran in ((["xcodebuild", "-scheme", "Shepherd iOS", "build"], ["xcodebuild", "-jobs", jobs, "-scheme", "Shepherd iOS", "build"]),
                             (["/usr/bin/xcodebuild", "build"], ["/usr/bin/xcodebuild", "-jobs", jobs, "build"]),
                             (["xcodebuild", "-jobs", "4", "build"], ["xcodebuild", "-jobs", "4", "build"]),
                             (["swift", "build"], ["swift", "build"])):
            with self.subTest(command=command), patch.object(machine_queue.shared_packages, "share"), \
                    patch.object(machine_queue.subprocess, "run") as run:
                run.return_value.returncode = 0
                self.assertEqual(machine_queue.main(["run", "build", "--", *command]), 0)
                self.assertEqual(run.call_args.args[0], ["nice", "-n", "10", *ran])

    def test_the_build_lane_cannot_wait_for_the_simulator(self):
        with machine_queue.lane("build", "a build"), self.assertRaises(SystemExit):
            with machine_queue.lane("simulator", "a flow"):
                pass

    def test_only_the_devices_just_taken_are_shut_down(self):
        devices = [{"name": "Shepherd Verify ipad", "udid": "ipad", "state": "Booted"},
                   {"name": "Shepherd Verify iphone", "udid": "iphone", "state": "Booted"},
                   {"name": "Shepherd Verify duo", "udid": "off", "state": "Shutdown"},
                   {"name": "iPhone 18 Pro", "udid": "theirs", "state": "Booted"}]
        for taken, shut in ((("ipad",), ["ipad"]), (machine_queue.DEVICES, ["ipad", "iphone"])):
            with patch.object(machine_queue, "simulators", return_value=devices), patch.object(machine_queue.subprocess, "run") as run:
                machine_queue.shut_down_leftovers(taken)
            self.assertEqual([call.args[0][-1] for call in run.call_args_list], shut)


def locked(path):
    with path.open("a") as file:
        try:
            fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
        return False


# older_runs() finds the older checkouts' runs with macOS's lsof; without it (GitHub's Ubuntu runner) none is ever seen.
SEES_OLDER_RUNS = unittest.skipUnless(os.access("/usr/sbin/lsof", os.X_OK), "no /usr/sbin/lsof")


class SimulatorLaneTests(unittest.TestCase):
    """The simulator's lanes, in a scratch queue folder with no simulator listed."""

    setUp = QueueTests.setUp
    child = QueueTests.child
    STUBS = (f"import sys; sys.path.insert(0, {str(ROOT / 'scripts')!r}); import fcntl, machine_queue as q\n"
             "q.short_of_memory = lambda: False; q.simulators = lambda: []; q.SIDE_BY_SIDE = True\n")

    def run_on(self, spec, setup=""):
        """Another process that takes the lane and keeps it until its stdin closes."""
        body = self.STUBS + setup + f"with q.lane({spec!r}, {spec!r}):\n print('running', flush=True); sys.stdin.read()"
        process = self.child([sys.executable, "-c", body], stdin=subprocess.PIPE)
        self.addCleanup(process.stdin.close)
        return process

    def older_checkout(self):
        """What a checkout from before there were device lanes does: one exclusive lock on the simulator file."""
        body = self.STUBS + ("f = open(q.lock_path('simulator'), 'a'); print('asking', flush=True)\n"
                             "fcntl.flock(f, fcntl.LOCK_EX); q.claim(q.owner_path('simulator'), 'an older run', 1)\n"
                             "print('running', flush=True); sys.stdin.read()")
        process = self.child([sys.executable, "-c", body], stdin=subprocess.PIPE)
        self.addCleanup(process.stdin.close)
        self.assertEqual(process.stdout.readline(), "asking\n")
        return process

    def line(self, process):
        """The next line, or "" once a run that never says it is killed: a lane that never comes must not hang the tests."""
        watchdog = threading.Timer(30, process.kill)
        watchdog.start()
        try:
            return process.stdout.readline()
        finally:
            watchdog.cancel()

    def assert_runs(self, process):
        while (line := self.line(process)) != "running\n":
            self.assertRegex(line, "^(Waiting for|Got) the ")

    def assert_waits(self, process):
        self.assertRegex(self.line(process), "^Waiting for the ")

    def finish(self, process):
        process.stdin.close()
        self.assertEqual(process.wait(timeout=30), 0)

    def test_different_devices_run_together_and_one_device_runs_once(self):
        phone, pad = self.run_on("simulator:iphone"), self.run_on("simulator:ipad")
        self.assert_runs(phone)
        self.assert_runs(pad)
        again = self.run_on("simulator:iphone")
        self.assert_waits(again)
        self.finish(phone)
        self.assert_runs(again)

    def test_a_run_that_names_several_devices_or_none_waits_for_them(self):
        for spec in ("simulator", "simulator:duo,iphone"):
            with self.subTest(spec):
                phone = self.run_on("simulator:iphone")
                self.assert_runs(phone)
                both = self.run_on(spec)
                self.assert_waits(both)
                self.finish(phone)
                self.assert_runs(both)
                after = self.run_on("simulator:duo")
                self.assert_waits(after)
                self.finish(both)
                self.assert_runs(after)
                self.finish(after)

    @patch.object(machine_queue, "SIDE_BY_SIDE", True)
    def test_devices_are_always_taken_in_one_order(self):
        self.assertEqual(machine_queue.parse("simulator:duo,iphone"), ("simulator", ("iphone", "duo")))
        self.assertEqual(machine_queue.parse("simulator"), ("simulator", machine_queue.DEVICES))
        with self.assertRaises(SystemExit):
            machine_queue.parse("simulator:watch")
        self.assertEqual(set(simulator_device.PREFERRED), set(machine_queue.DEVICES))

    def test_a_small_mac_runs_one_simulator_at_a_time(self):
        with patch.object(machine_queue, "SIDE_BY_SIDE", False):
            self.assertEqual(machine_queue.parse("simulator:ipad"), ("simulator", machine_queue.DEVICES))

    def test_an_older_checkout_and_a_new_run_never_overlap(self):
        older = self.older_checkout()
        self.assert_runs(older)
        phone = self.run_on("simulator:iphone")
        self.assert_waits(phone)
        self.finish(older)
        self.assert_runs(phone)
        self.assertIn("simulator:iphone (pid ", machine_queue.owner("simulator"))
        later = self.older_checkout()
        time.sleep(0.3)
        self.assertTrue(locked(machine_queue.lock_path("simulator")))
        self.finish(phone)
        self.assert_runs(later)

    @SEES_OLDER_RUNS
    def test_a_waiting_older_checkout_goes_before_runs_that_come_after_it(self):
        phone = self.run_on("simulator:iphone")
        self.assert_runs(phone)
        older = self.older_checkout()
        time.sleep(0.3)  # from saying so to being in the kernel's line
        pad = self.run_on("simulator:ipad")
        self.assert_waits(pad)
        self.finish(phone)
        self.assert_runs(older)
        self.finish(older)
        self.assert_runs(pad)

    def test_runs_that_waited_for_an_older_checkout_then_go_together(self):
        older = self.older_checkout()
        self.assert_runs(older)
        # As when an older run that came after them has the simulator: nothing to give way to, so they block on it.
        later = "q.older_runs = lambda: set()\n"
        phone, pad = self.run_on("simulator:iphone", later), self.run_on("simulator:ipad", later)
        self.assert_waits(phone)
        self.assert_waits(pad)
        time.sleep(0.3)
        self.finish(older)
        self.assert_runs(phone)
        self.assert_runs(pad)

    @SEES_OLDER_RUNS
    def test_a_run_that_gave_way_keeps_its_place_before_older_runs_that_came_after_it(self):
        phone = self.run_on("simulator:iphone")
        self.assert_runs(phone)
        first = self.older_checkout()
        time.sleep(0.3)
        pad = self.run_on("simulator:ipad")
        self.assert_waits(pad)
        self.finish(phone)
        self.assert_runs(first)
        time.sleep(1.5)  # the new run joins the kernel's line while the first one has the simulator
        later = self.older_checkout()
        time.sleep(0.3)
        self.finish(first)
        self.assert_runs(pad)
        self.finish(pad)
        self.assert_runs(later)

    def test_one_descriptor_with_no_device_takes_every_device(self):
        queue = f"'{sys.executable}' '{QUEUE}'"
        script = f'exec 9>>"$({queue} path simulator)"; {queue} hold 9 simulator "a flow"; echo running; read -r'
        with self.stubbed_xcrun() as environment:
            shell = self.child(["bash", "-c", script], stdin=subprocess.PIPE, env=environment)
            self.addCleanup(shell.stdin.close)
            self.assert_runs(shell)
            phone = self.run_on("simulator:iphone")
            self.assert_waits(phone)
            shell.kill()
            self.assert_runs(phone)

    @contextlib.contextmanager
    def stubbed_xcrun(self):
        tool = self.directory / "xcrun"
        tool.write_text('#!/bin/bash\necho \'{"devices": {}}\'\n')
        tool.chmod(0o755)
        yield dict(os.environ, PATH=f"{self.directory}:{os.environ['PATH']}")

    @unittest.skipUnless(machine_queue.SIDE_BY_SIDE, "with under 32 GB the real script takes every device")
    def test_a_shell_takes_its_devices_until_it_ends(self):
        queue = f"'{sys.executable}' '{QUEUE}'"
        script = f'set -e; lanes=$({queue} take "a \'quoted\' flow" iphone duo); eval "$lanes"; echo running; read -r'
        with self.stubbed_xcrun() as environment:
            shell = self.child(["bash", "-c", script], stdin=subprocess.PIPE, env=environment)
            self.addCleanup(shell.stdin.close)
            self.assert_runs(shell)
        self.assertEqual([locked(machine_queue.device_path(d)) for d in machine_queue.DEVICES],
                         [machine_queue.SIDE_BY_SIDE is True, not machine_queue.SIDE_BY_SIDE, True])
        self.assertTrue(locked(machine_queue.lock_path("simulator")))
        shell.kill()
        shell.wait()
        self.assertFalse(any(locked(machine_queue.device_path(d)) for d in machine_queue.DEVICES))
        self.assertFalse(locked(machine_queue.lock_path("simulator")))

    def test_an_inner_run_cannot_add_devices_to_what_is_held(self):
        with patch.object(machine_queue, "simulators", return_value=[]), patch.object(machine_queue, "SIDE_BY_SIDE", True):
            with machine_queue.lane("simulator:iphone", "outer"):
                with machine_queue.lane("simulator:iphone", "inner"):
                    pass
                with self.assertRaises(SystemExit), machine_queue.lane("simulator:ipad", "inner"):
                    pass
            self.assertEqual(machine_queue.held(), set())
            with machine_queue.lane("simulator", "outer"), machine_queue.lane("simulator:ipad", "inner"):
                pass

    def test_status_shows_each_devices_lane(self):
        def status():
            out = io.StringIO()
            with patch.object(machine_queue, "simulators", return_value=[]), contextlib.redirect_stdout(out):
                machine_queue.status()
            return out.getvalue()

        phone = self.run_on("simulator:iphone")
        self.assert_runs(phone)
        self.assertRegex(status(), r"(?m)^iphone +simulator:iphone \(pid .*\nipad +(free|simulator)")
        self.assertRegex(status(), r"(?m)^duo +")
        self.finish(phone)
        self.assertRegex(status(), r"(?m)^iphone +free\nipad +free\nduo +free$")
        older = self.older_checkout()
        self.assert_runs(older)
        self.assertRegex(status(), r"(?m)^simulator +every device: an older run \(pid ")


class SimulatorScriptTests(unittest.TestCase):
    """The scripts themselves, with every Apple tool stubbed: which device lanes each holds while it uses a simulator."""

    XCRUN = """#!/usr/bin/env python3
import fcntl, json, os, sys
sys.path.insert(0, os.environ["STUB_SCRIPTS"])
import machine_queue as q
arguments = sys.argv[1:]
def held(path):
    with path.open("a") as file:
        try:
            fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
    return False
if arguments[:3] == ["simctl", "list", "devices"]:
    kind = "iPad-Pro-13-inch-M5-16GB" if os.environ["STUB_DEVICE"].endswith("ipad") else "iPhone-18-Pro"
    device = {"name": os.environ["STUB_DEVICE"], "udid": "UDID", "state": "Shutdown", "isAvailable": True,
              "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType." + kind}
    print(json.dumps({"devices": {"rt": [device]}}))
elif arguments[:3] == ["simctl", "list", "runtimes"]:
    types = [{"identifier": "com.apple.CoreSimulator.SimDeviceType." + kind} for kind in ("iPhone-18-Pro", "iPad-Pro-13-inch-M5-16GB")]
    print(json.dumps({"runtimes": [{"identifier": "rt", "version": "27.0", "isAvailable": True, "supportedDeviceTypes": types}]}))
elif arguments[:2] == ["simctl", "install"]:
    with open(os.environ["STUB_LOG"], "a") as log:
        log.write(" ".join(d for d in q.DEVICES if held(q.device_path(d))) + "\\n")
elif arguments[:2] == ["simctl", "io"]:
    print("Recording started", flush=True)
elif arguments[:2] == ["simctl", "launch"]:
    print("FIXTURE READY home")
"""

    def held_while_installing(self, script, device, arguments):
        with tempfile.TemporaryDirectory() as folder:
            scratch = Path(folder)
            tools = {"xcrun": self.XCRUN, "xcodebuild": "#!/bin/bash\n", "codesign": "#!/bin/bash\n",
                     "swiftc": '#!/bin/bash\nshift $(($# - 1)); mkdir -p "${1%/*}"; printf "#!/bin/bash\\n" >"$1"; chmod +x "$1"\n',
                     # `run build` would share this checkout's packages: only run its command.
                     "python3": f'#!/bin/bash\n[[ "$2 $3" == "run build" ]] && {{ shift 4; exec "$@"; }}\nexec \'{sys.executable}\' "$@"\n'}
            for name, body in tools.items():
                (scratch / name).write_text(body)
                (scratch / name).chmod(0o755)
            environment = dict(os.environ, PATH=f"{scratch}:{os.environ['PATH']}", SHEPHERD_QUEUE_DIR=folder, TMPDIR=folder,
                               STUB_SCRIPTS=str(ROOT / "scripts"), STUB_LOG=str(scratch / "held"), STUB_DEVICE=device,
                               SHEPHERD_UI_FLOWS_DERIVED_DATA=str(scratch / "derived"))
            environment.pop("SHEPHERD_QUEUE_HELD", None)
            environment.pop("SHEPHERD_SIMULATOR_SET", None)
            command = ["bash", str(ROOT / verify.IOS / script), *arguments, "-o", str(scratch / "out"), "-p", folder, "-a", folder]
            result = subprocess.run(command + (["home"] if script == "run-simulator.sh" else []),
                                    env=environment, capture_output=True, text=True, timeout=120)
            self.assertTrue((scratch / "held").exists(), result.stdout + result.stderr)
            return set((scratch / "held").read_text().splitlines())

    def setUp(self):
        if not machine_queue.SIDE_BY_SIDE:
            self.skipTest("this Mac runs one simulator at a time")

    def test_renders_take_the_lane_of_the_device_they_draw_on(self):
        renders = lambda device: self.held_while_installing("run-simulator.sh", device, ["-d", "UDID", "-s", "light"])
        self.assertEqual(renders("Shepherd Verify ipad"), {"ipad"})
        self.assertEqual(renders("iPhone 18 Pro"), {"iphone ipad duo"})
        self.assertEqual(self.held_while_installing("run-simulator.sh", "Shepherd Verify iphone", ["--platform", "iphone", "-s", "light"]),
                         {"iphone"})

    def test_flows_take_the_lanes_of_their_platforms(self):
        flows = lambda *arguments, device="iphone": self.held_while_installing(
            "run-ui-flows.sh", f"Shepherd Verify {device}", [*arguments, "-s", "light"])
        self.assertEqual(flows("-c", "iphone"), {"iphone"})
        self.assertEqual(flows("-c", "iphone,ipad-landscape"), {"iphone ipad"})
        self.assertEqual(flows("-c", "duo-open,ipad-landscape,ipad-portrait", device="ipad"), {"ipad duo"})
        self.assertEqual(flows("-c", "iphone", "-d", "UDID"), {"iphone ipad duo"})

if __name__ == "__main__":
    unittest.main()
