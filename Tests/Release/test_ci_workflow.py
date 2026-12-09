"""The behaviour of the shell inside .github/workflows/ci.yml and the swift-build action.

The workflow is read as text (the repository's tests are stdlib only) and its scripts run against
stand-in tools. What it names and in what order is not tested; what the scripts do is. Run:
python3 -m unittest discover -s Tests/Release -v
"""
import hermetic_env  # noqa: F401  (must stay first: scrubs ambient SHEPHERD_*/PI_*)
import json
import os
import re
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "scripts"))
import ci_plan  # noqa: E402


def read(*parts):
    with open(os.path.join(ROOT, *parts), encoding="utf-8") as f:
        return f.read()


WORKFLOW = read(".github", "workflows", "ci.yml")
ACTION = read(".github", "actions", "swift-build", "action.yml")


def jobs(text):
    """Job name to its text, for the jobs under the top-level `jobs:` key."""
    out, name, lines = {}, None, []
    for line in text.split("\njobs:\n", 1)[1].splitlines():
        m = re.match(r"^  ([a-z][a-z-]*):\s*$", line)
        if m or re.match(r"^  \S", line):
            if name:
                out[name] = "\n".join(lines) + "\n"
            name, lines = (m.group(1) if m else None), []
        elif name:
            lines.append(line)
    if name:
        out[name] = "\n".join(lines) + "\n"
    return out


def needs(job):
    m = re.search(r"^    needs: (?:\[([^\]]*)\]|(\S+))\s*$", job, re.M)
    if not m:
        return []
    return [n.strip() for n in (m.group(1) or m.group(2)).split(",")]


def run_script(job):
    """The script of the first `run: |` step of a job."""
    m = re.search(r"^( +)(?:- )?run: \|\n((?:\1  .*\n?)+)", job, re.M)
    assert m, "no run: | step"
    return "\n".join(line[len(m.group(1)) + 2:] for line in m.group(2).splitlines())


JOBS = jobs(WORKFLOW)


class WorkflowShapeTests(unittest.TestCase):
    def test_no_path_filter_can_stop_ci_from_reporting(self):
        # A workflow filtered out by paths never reports `CI`, so a pull request would wait for it for ever.
        self.assertNotRegex(WORKFLOW, r"(?m)^\s+paths(-ignore)?:")

    def test_ci_is_the_one_gate_and_it_waits_for_every_job_that_can_fail_a_run(self):
        gate = JOBS["ci"]
        self.assertEqual(sorted(needs(gate)), ["extensions", "extensions-canary", "extensions-pi", "plan", "release-rules", "tests"])
        self.assertIn("!cancelled()", gate)

    def test_the_gate_passes_for_success_and_skipped_and_fails_for_anything_else(self):
        script = run_script(JOBS["ci"])
        for results, required, swift, passes in (("success success success success success success", "true", "success", True),
                                                ("success success success skipped skipped skipped", "false", "skipped", True),
                                                ("success success success skipped skipped skipped", "true", "skipped", False),
                                                ("success failure success success success success", "true", "success", False),
                                                ("success success success success skipped cancelled", "true", "cancelled", False),
                                                ("failure skipped skipped skipped skipped skipped", "", "skipped", False)):
            done = subprocess.run(["bash", "-c", script], env={"RESULTS": results, "PATH": os.environ["PATH"],
                                                              "SWIFT_REQUIRED": required, "SWIFT_RESULT": swift},
                                  capture_output=True, text=True, timeout=10)
            self.assertEqual(done.returncode == 0, passes, results)

    def test_no_job_may_write_and_nothing_runs_on_a_schedule(self):
        self.assertNotIn("contents: write", WORKFLOW)
        self.assertNotIn("issues: write", WORKFLOW)
        self.assertNotIn("schedule", WORKFLOW)

    def test_every_script_the_workflow_runs_exists(self):
        for script in set(re.findall(r"scripts/(\w+\.py)", WORKFLOW)):
            self.assertTrue(os.path.exists(os.path.join(ROOT, "scripts", script)), script)

    def test_the_plan_step_picks_the_tier_from_the_event_and_the_branch_it_targets(self):
        script = run_script(JOBS["plan"])
        tiers = re.search(r"TIER: \$\{\{ (.*) \}\}", JOBS["plan"]).group(1)
        self.assertNotIn("nightly", re.search(r"pull_request:\n    branches: \[(.*)\]", WORKFLOW).group(1))
        for event, base, labels, tier, larger in (("pull_request", "master", [], "full", ""),
                                                  ("pull_request", "master", ["full-ci"], "full", ""),
                                                  ("push", "", [], "full", ""),
                                                  ("workflow_dispatch", "", [], "full", "false"),
                                                  ("workflow_dispatch", "", [], "larger-text", "true")):
            expression = (tiers.replace("github.event.inputs.larger_text", repr(larger))
                          .replace("github.event_name", repr(event))
                          .replace("github.event.pull_request.base.ref", repr(base))
                          .replace("contains(github.event.pull_request.labels.*.name, 'full-ci')", repr("full-ci" in labels)))
            actual = eval(expression.replace("&&", " and ").replace("||", " or ").replace("!", " not "), {"__builtins__": {}})
            self.assertEqual(actual, tier, (event, base, labels))
        fixture = 'python3() { command "$PYTHON" "$PLANNER" "${@:2}"; }\ngit() { printf "Sources/ShepherdCore/Models.swift\\n"; }\n'
        for event, tier, canary, lanes in (("pull_request", "fast", "", ["selected"]),
                                           ("pull_request", "full", "", list(ci_plan.FULL_LANES)),
                                           ("workflow_dispatch", "full", "true", list(ci_plan.FULL_LANES))):
            with self.subTest(event=event, tier=tier), tempfile.TemporaryDirectory() as directory:
                output = Path(directory) / "output"
                result = subprocess.run(["bash", "-e", "-c", fixture + script], cwd=directory,
                                        env={**os.environ, "EVENT": event, "DIAGNOSTICS": "none", "CANARY": canary, "TIER": tier,
                                             "GITHUB_OUTPUT": str(output), "PYTHON": sys.executable,
                                             "PLANNER": str(Path(ROOT) / "scripts/ci_plan.py")},
                                        capture_output=True, text=True, timeout=5)
                self.assertEqual(result.returncode, 0, result.stderr)
                fields = dict(line.split("=", 1) for line in output.read_text().splitlines())
                self.assertEqual((fields["tier"], json.loads(fields["lanes"])), (tier, lanes))
                self.assertEqual(fields["canary"], "true" if canary else "false")
                self.assertEqual(bool(json.loads(fields["filters"])), tier == "fast")

    def test_manual_diagnostics_are_fixed_validated_filters_and_never_named_ci(self):
        self.assertIn("github.event_name == 'workflow_dispatch' && github.event.inputs.diagnostics == 'ui'", JOBS["ci"])
        name = re.search(r"name: \$\{\{(.*?)\}\}", JOBS["ci"]).group(1)
        for event in ("pull_request", "push", "schedule", "workflow_dispatch"):
            for diagnostic in ("none", "ui"):
                expression = name.replace("github.event_name", repr(event)).replace("github.event.inputs.diagnostics", repr(diagnostic))
                actual = eval(expression.replace("&&", " and ").replace("||", " or "), {"__builtins__": {}})
                self.assertEqual(actual, "UI diagnostics" if event == "workflow_dispatch" and diagnostic == "ui" else "CI")
        script = run_script(JOBS["plan"])
        fixture = 'python3() { command "$PYTHON" "$PLANNER" "${@:2}"; }\ngit() { printf "Package.swift\\n"; }\n'
        for event, diagnostic, expected in (("workflow_dispatch", "ui", ci_plan.UI_DIAGNOSTICS),
                                            ("workflow_dispatch", "none", []), ("pull_request", "ui", [])):
            with self.subTest(event=event, diagnostic=diagnostic), tempfile.TemporaryDirectory() as directory:
                output = Path(directory) / "output"
                result = subprocess.run(["bash", "-e", "-c", fixture + script], cwd=directory,
                                        env={**os.environ, "EVENT": event, "DIAGNOSTICS": diagnostic, "CANARY": "", "TIER": "full",
                                             "GITHUB_OUTPUT": str(output), "PYTHON": sys.executable,
                                             "PLANNER": str(Path(ROOT) / "scripts/ci_plan.py")},
                                        capture_output=True, text=True, timeout=5)
                self.assertEqual(result.returncode, 0, result.stderr)
                fields = dict(line.split("=", 1) for line in output.read_text().splitlines())
                self.assertEqual(json.loads(fields["filters"]), expected)
                self.assertEqual(json.loads(fields["lanes"]), ["selected"] if expected else list(ci_plan.FULL_LANES))


class SwiftRunTests(unittest.TestCase):
    """The step that runs a lane's Swift tests, against a stand-in `swift`: what its exit status says, what it
    retries, and what it reports as flaky."""

    SCRIPT = run_script(JOBS["tests"].split("- name: Run tests", 1)[1])
    # `swift list` names three tests in two modules; any other call runs one module (the step runs each by itself)
    # and writes the xunit file it was asked for. A module's first run fails the IDs in FIRST_FAILS and crashes,
    # writing nothing, when it is in FIRST_CRASH; a second run does the same with RETRY_FAILS and RETRY_CRASH.
    FIXTURE = r'''swift() {
      if [ "$2" = list ]; then printf 'Module.Suite/a()\nModule.Suite/b()\nOther.Suite/c()\n'; return 0; fi
      while [ $# -gt 0 ]; do case "$1" in --xunit-output) xunit="$2";; --filter) filter="$2";; esac; shift; done
      module=$(basename "${xunit%.xml}")
      echo "native run: $filter"
      if [ ! -e "$RUNNER_TEMP/ran-$module" ]; then fails="$FIRST_FAILS"; crash="$FIRST_CRASH"; touch "$RUNNER_TEMP/ran-$module"
      else fails="$RETRY_FAILS"; crash="$RETRY_CRASH"; fi
      case " $crash " in *" $module "*) return 139;; esac
      cases="" code=0
      for id in "Module.Suite/a()" "Module.Suite/b()" "Other.Suite/c()"; do
        [ "${id%%.*}" = "$module" ] || continue
        name="${id#*/}" failure=""
        case " $fails " in *" $id "*) failure='<failure message="x"/>'; code="$STATUS";; esac
        cases="$cases<testcase classname=\"${id%%/*}\" name=\"$name\">$failure</testcase>"
      done
      printf '<testsuites><testsuite>%s</testsuite></testsuites>' "$cases" > "${xunit%.xml}-swift-testing.xml"
      return "$code"
    }
    '''

    def run_step(self, **env):
        with tempfile.TemporaryDirectory() as directory:
            base = {**os.environ, "RUNNER_TEMP": directory, "SWIFTPM_FLAGS": "", "SWIFT_FILTERS": '["^Module\\\\."]',
                    "SWIFT_LANE": "selected", "STATUS": "1", "FIRST_FAILS": "", "RETRY_FAILS": "",
                    "FIRST_CRASH": "", "RETRY_CRASH": ""}
            result = subprocess.run(["bash", "-e", "-c", self.FIXTURE + self.SCRIPT], cwd=ROOT, env={**base, **env},
                                    capture_output=True, text=True, timeout=20)
            files = {path.name: path.read_text() for path in Path(directory).rglob("*") if path.is_file()}
            return result, files

    def test_a_clean_run_passes_and_keeps_the_inventory_and_log(self):
        result, files = self.run_step()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Native test IDs listed (before filtering): 3", result.stdout)
        self.assertEqual(files["swift-selected-tests.txt"], "Module.Suite/a()\nModule.Suite/b()\n")
        self.assertEqual(files["swift-test.log"].count("native run"), 1)

    def test_a_failure_that_passes_on_its_own_retry_passes_the_run_and_is_reported_flaky(self):
        result, files = self.run_step(FIRST_FAILS="Module.Suite/a()")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Retrying the failed tests", result.stdout)
        self.assertIn("FLAKY (passed on retry): `Module.Suite/a()`", result.stdout)
        self.assertIn("Module.Suite/a()", files["flaky-selected.json"])
        # The retry runs only the failed test.
        self.assertIn(r"native run: ^(?=Module\.)(?=.*?(?:^(?:Module\.Suite/a\(\))(?:/|$)))", files["swift-test-retry.log"])

    def test_a_failure_that_fails_again_fails_the_run(self):
        result, _ = self.run_step(FIRST_FAILS="Module.Suite/a()", RETRY_FAILS="Module.Suite/a()")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("FAILED (again on retry)", result.stdout)

    def test_a_module_that_crashes_hides_no_other_modules_failures_and_is_run_again(self):
        # SwiftPM writes no results when one module's process crashes; each module runs and reports by itself.
        result, files = self.run_step(SWIFT_FILTERS='["^(?:Module|Other)\\\\."]', FIRST_CRASH="Other",
                                      FIRST_FAILS="Module.Suite/a()")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("FLAKY (passed on retry): `Module.Suite/a()`", result.stdout)
        self.assertIn("FLAKY (passed on retry): `Other (crashed)`", result.stdout)
        retried = [line for line in files["swift-test-retry.log"].splitlines() if line.startswith("native run")]
        # The crashed module's whole selection again, and only the failed test of the other.
        retry = r"^(?:Module\.Suite/a\(\))(?:/|$)|^(?=Other\.)(?=.*?(?:(?:^(?:Module|Other)\.)))"
        self.assertEqual(retried, [rf"native run: ^(?=Module\.)(?=.*?(?:{retry}))", rf"native run: ^(?=Other\.)(?=.*?(?:{retry}))"])

    def test_a_module_that_crashes_again_fails_the_run(self):
        result, _ = self.run_step(SWIFT_FILTERS='["^(?:Module|Other)\\\\."]', FIRST_CRASH="Other", RETRY_CRASH="Other")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("FAILED (again on retry): `Other (crashed)`", result.stdout)

    def test_a_failure_in_a_crashed_modules_rerun_fails_the_run(self):
        result, _ = self.run_step(SWIFT_FILTERS='["^(?:Module|Other)\\\\."]', FIRST_CRASH="Other", RETRY_FAILS="Other.Suite/c()")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("FAILED (again on retry): `Other.Suite/c()`", result.stdout)
        self.assertIn("FLAKY (passed on retry): `Other (crashed)`", result.stdout)

    def test_a_flake_the_lanes_record_already_holds_fails_the_run_and_only_a_push_adds_to_it(self):
        with tempfile.TemporaryDirectory() as directory:
            history = Path(directory) / "flaky-history"
            history.mkdir()
            (history / "selected.json").write_text(json.dumps({"runs": [["Module.Suite/a()"]]}))
            env = {**os.environ, "RUNNER_TEMP": directory, "SWIFTPM_FLAGS": "", "SWIFT_FILTERS": '["^Module\\\\."]',
                   "SWIFT_LANE": "selected", "STATUS": "1", "FIRST_FAILS": "Module.Suite/a()", "RETRY_FAILS": "", "FIRST_CRASH": "", "RETRY_CRASH": ""}
            result = subprocess.run(["bash", "-e", "-c", self.FIXTURE + self.SCRIPT], cwd=ROOT, env=env,
                                    capture_output=True, text=True, timeout=20)
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertEqual(json.loads((history / "selected.json").read_text()), {"runs": [["Module.Suite/a()"]]})

    def test_the_runner_exit_status_not_printed_fixtures_decides_test_success(self):
        self.assertIn("swift test --no-parallel", self.SCRIPT)
        self.assertIn('2>&1 | tee -a "$3"', self.SCRIPT)
        self.assertIn('run_modules "$filter" "$first" "$RUNNER_TEMP/swift-test.log"', self.SCRIPT)
        self.assertIn("set -o pipefail", self.SCRIPT)
        fixture = '''swift() {
          if [ "$2" = list ]; then printf 'Module.Suite/a()\\n'; return 0; fi
          echo "Test run with 5 tests failed after 1 second with 1 issue."
          echo "fixture stderr" >&2
          return "$STATUS"
        }\n'''
        for status in (0, 1, 23, 134):
            with self.subTest(status=status), tempfile.TemporaryDirectory() as directory:
                result = subprocess.run(["bash", "-e", "-c", fixture + self.SCRIPT], cwd=ROOT,
                                        env={**os.environ, "RUNNER_TEMP": directory, "SWIFTPM_FLAGS": "", "STATUS": str(status),
                                             "SWIFT_FILTERS": '["^Module\\\\."]', "SWIFT_LANE": "selected"},
                                        capture_output=True, text=True, timeout=20)
                # No results and a non-zero exit is a crash: the module runs again, and fails the run when it crashes again.
                self.assertEqual(result.returncode, 0 if status == 0 else 1, result.stderr)
                self.assertIn("Test run with 5 tests failed", result.stdout)
                self.assertIn("fixture stderr", result.stdout)
                self.assertIn(r"(?:^Module\.)", result.stdout)
                self.assertEqual((Path(directory) / "swift-test.log").read_text(),
                                 "Test run with 5 tests failed after 1 second with 1 issue.\nfixture stderr\n")

    def test_a_filter_that_matches_no_native_test_stops_before_any_test_runs(self):
        result, files = self.run_step(SWIFT_FILTERS='["missing"]')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no native tests matched", result.stderr)
        self.assertNotIn("swift-test.log", files)

    def test_full_lanes_record_complete_unique_coverage(self):
        expected = {
            "thread": ["ShepherdAppIntegrationTests.ThreadTailFlowTests/run()"],
            "features": ["ShepherdAppIntegrationTests.ComposerMenuTests/run()"],
            "app": ["ShepherdAppIntegrationTests.ThreadCompletionReproductionTests/run()"],
            "other": ["NewTarget.Suite/run()", "ShepherdSessionsIntegrationTests.RPCSessionTests/run()"],
        }
        ids = [name for names in expected.values() for name in names]
        fixture = '''swift() {
          if [ "$2" = list ]; then printf '%s\\n' "$TEST_IDS"; return 0; fi
          printf '%s\\n' "$@" >> "$RUNNER_TEMP/args"
          echo 'native lane run'
        }
        '''
        for lane, selected in expected.items():
            for filters in ([], [r"^(?!NewTarget\.)"]):
                matches = [name for name in selected if not filters or re.search(filters[0], name)]
                with self.subTest(lane=lane, filters=filters), tempfile.TemporaryDirectory() as directory:
                    result = subprocess.run(["bash", "-e", "-c", fixture + self.SCRIPT], cwd=ROOT,
                                            env={**os.environ, "RUNNER_TEMP": directory, "SWIFTPM_FLAGS": "",
                                                 "TEST_IDS": "\n".join(ids), "SWIFT_FILTERS": json.dumps(filters), "SWIFT_LANE": lane},
                                            capture_output=True, text=True, timeout=20)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    root = Path(directory)
                    self.assertEqual((root / "swift-selected-tests.txt").read_text().splitlines(), matches)
                    # One run per module: together they select the lane's tests, each exactly once.
                    args = (root / "args").read_text().splitlines()
                    patterns = [args[index + 1] for index, arg in enumerate(args) if arg == "--filter"]
                    self.assertEqual(sorted(name for name in ids for pattern in patterns if re.search(pattern, name)), sorted(matches))

    def test_a_failed_log_writer_cannot_turn_a_successful_native_run_green(self):
        fixture = 'swift() { echo "Module.Suite/a()"; }; tee() { command tee "$@"; return 7; };\n'
        with tempfile.TemporaryDirectory() as directory:
            result = subprocess.run(["bash", "-e", "-c", fixture + self.SCRIPT], cwd=ROOT,
                                    env={**os.environ, "RUNNER_TEMP": directory,
                                         "SWIFTPM_FLAGS": "", "SWIFT_FILTERS": '["^Module\\\\."]', "SWIFT_LANE": "selected"},
                                    capture_output=True, text=True, timeout=20)
            self.assertNotEqual(result.returncode, 0, result.stderr)
            self.assertEqual((Path(directory) / "swift-test.log").read_text(), "Module.Suite/a()\n")


class SwiftBuildActionTests(unittest.TestCase):
    def test_hosted_git_metadata_guard_blocks_credentials_without_disclosing_them(self):
        step = ACTION.split("- name: Guard hosted cache Git metadata", 1)[1].split("- name:", 1)[0]
        self.assertNotIn("if:", step)
        self.assertNotIn("continue-on-error", step)
        self.assertLess(ACTION.index("swift build --build-tests"), ACTION.index("- name: Guard hosted cache Git metadata"))
        self.assertLess(ACTION.index("- name: Guard hosted cache Git metadata"), ACTION.index("uses: actions/cache/save@v4"))
        # Execute the actual inline Python, never Swift or the surrounding build script.
        script = run_script(step).split("python3 - <<'PY'\n", 1)[1].rsplit("\nPY", 1)[0]
        public = '[remote "origin"]\n url = https://github.com/example/public.git\n[core]\n bare = true\n'
        secret = "fixture-private-value"
        cases = [
            (public, True),
            ('[http "https://github.com"]\n extraheader = AUTHORIZATION: basic ' + secret, False),
            ('[HTTP "https://github.com"]\n ExtraHeader = Authorization: Bearer ' + secret, False),
            ('[credential]\n helper = !echo ' + secret, False),
            ('[CrEdEnTiAl "https://github.com"]\n username = ' + secret, False),
            ('[credential]\n helper =\n', False),
            ('[http]\n cookieFile = /scratch/' + secret, False),
            ('[http]\n saveCookies = true\n', False),
            ('[remote "origin"]\n url = https://' + secret + ':password@github.com/example/public.git', False),
            ('[remote "origin"]\n url = https://github.com/example/public.git?access_token=' + secret, False),
            ('[remote "origin"]\n url = https://github.com/example/public.git?API_KEY=' + secret, False),
            ('[remote "origin"]\n url = https://github.com/example/public.git?%74oken=' + secret, False),
            ('[remote "origin"]\n url = https://github.com/example/public.git?to\\\nken=' + secret, False),
            ('[include]\n path = /scratch/' + secret, False),
        ]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            # A credential-bearing config outside .build must never be read.
            (root / "config").write_text('[credential]\n helper = ' + secret)
            for location in ("repositories/bare/config", "checkouts/public/.git/config",
                             "checkouts/public/.git/config.worktree"):
                path = root / ".build" / location
                path.parent.mkdir(parents=True, exist_ok=True)
                for case, (text, passes) in enumerate(cases):
                    with self.subTest(location=location, case=case):
                        path.write_text(text)
                        result = subprocess.run([sys.executable, "-c", script], cwd=root,
                                                capture_output=True, text=True, timeout=5)
                        self.assertEqual(result.returncode == 0, passes, result.stdout + result.stderr)
                        self.assertNotIn(secret, result.stdout + result.stderr)
                path.unlink()
            # Public dependency plugins share source directories through ordinary symlinks.
            plugins = root / ".build" / "checkouts" / "public" / "Plugins"
            (plugins / "Shared").mkdir(parents=True)
            (plugins / "Generator").symlink_to("Shared", target_is_directory=True)
            result = subprocess.run([sys.executable, "-c", script], cwd=root,
                                    capture_output=True, text=True, timeout=5)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertNotIn(secret, result.stdout + result.stderr)
            # Submodule gitdir files may refer to inspected metadata inside this build root.
            module = root / ".build" / "repositories" / "submodule"
            module.mkdir()
            (module / "config").write_text(public)
            indirect = root / ".build" / "checkouts" / "public" / "Submodule" / ".git"
            indirect.parent.mkdir()
            alias = root / ".build" / "artifacts" / "metadata-link"
            alias.parent.mkdir()
            alias.symlink_to(root, target_is_directory=True)
            for target, passes in ((str(module), True), (os.path.relpath(module, indirect.parent), True),
                                   (str(root / secret), False), (str(alias), False)):
                with self.subTest(gitdir=passes, absolute=os.path.isabs(target)):
                    indirect.write_text("gitdir: " + target + "\n")
                    result = subprocess.run([sys.executable, "-c", script], cwd=root,
                                            capture_output=True, text=True, timeout=5)
                    self.assertEqual(result.returncode == 0, passes, result.stdout + result.stderr)
                    self.assertNotIn(secret, result.stdout + result.stderr)
            indirect.unlink()
            path = root / ".build" / "repositories" / secret / "config"
            path.parent.mkdir()
            path.write_bytes(b"\xff")
            result = subprocess.run([sys.executable, "-c", script], cwd=root,
                                    capture_output=True, text=True, timeout=5)
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn(secret, result.stdout + result.stderr)
            path.unlink()
            path.symlink_to(root / "config")
            result = subprocess.run([sys.executable, "-c", script], cwd=root,
                                    capture_output=True, text=True, timeout=5)
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn(secret, result.stdout + result.stderr)
            path.unlink()
            path.parent.rmdir()
            path.parent.symlink_to(root, target_is_directory=True)
            result = subprocess.run([sys.executable, "-c", script], cwd=root,
                                    capture_output=True, text=True, timeout=5)
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn(secret, result.stdout + result.stderr)
            path.parent.unlink()
            metadata = root / ".build" / "checkouts" / "public" / ".git"
            metadata.rmdir()
            metadata.symlink_to(root, target_is_directory=True)
            result = subprocess.run([sys.executable, "-c", script], cwd=root,
                                    capture_output=True, text=True, timeout=5)
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn(secret, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
