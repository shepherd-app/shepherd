"""Evaluate the native CI runner fence without GitHub or a YAML dependency."""
import hermetic_env  # noqa: F401  (must stay first: scrubs ambient SHEPHERD_*/PI_*)
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

from test_ci_workflow import ACTION, JOBS, run_script

ROOT = Path(__file__).resolve().parents[2]
WORKFLOWS = ROOT / ".github/workflows"
CI = (WORKFLOWS / "ci.yml").read_text()
RELEASE = (WORKFLOWS / "release.yml").read_text()
RELEASE_BUILD = (WORKFLOWS / "release-build.yml").read_text()


def select(expression, metadata):
    # These fences compare strings and return lowercase labels. GitHub ignores case in
    # string comparisons; normalize their operands, including values used by format().
    expression = re.sub(r"'(?:''|[^'])*'", lambda m: m[0].casefold(), expression)
    expression = re.sub(r"(?:github|vars|inputs|runner|steps|matrix)\.[\w.-]+", lambda m: repr(
        metadata[m[0]].casefold() if isinstance(metadata.get(m[0]), str) else metadata.get(m[0])), expression)
    expression = expression.replace("&&", " and ").replace("||", " or ")
    return eval(" ".join(expression.split()), {"__builtins__": {}, "format": str.format})


def metadata(event="pull_request"):
    ref = "refs/pull/236/merge" if event == "pull_request" else "refs/heads/nightly"
    return {
        "inputs.save-cache": "true",
        "github.event_name": event,
        "github.ref": ref,
        "github.ref_type": "branch",
        "github.event.pull_request.number": 236,
        "github.event.pull_request.head.repo.full_name": "owner/Shepherd",
        "runner.environment": "github-hosted",
    }


HOSTED_LABEL = r"^(ubuntu-24\.04|macos-26|xcode-27)$"
# CI's Swift lanes: the owner's Mac mini (its release runner, labelled only `shepherd-release`) for Shepherd's own
# runs, GitHub's xcode-27 for a fork's pull request or while the repository variable SHEPHERD_CI_RUNNER is `hosted`.
CI_FENCE = ("vars.SHEPHERD_CI_RUNNER != 'hosted' && github.repository == 'shepherd-app/shepherd' && "
            "(github.event_name != 'pull_request' || "
            "github.event.pull_request.head.repo.full_name == 'shepherd-app/shepherd')")
CI_RUNS_ON = "${{ " + CI_FENCE + " && 'shepherd-release' || 'xcode-27' }}"
CI_DEVELOPER_DIR = ("${{ " + CI_FENCE + " && '/Applications/Xcode-27.1.0.app/Contents/Developer' "
                    "|| '/Applications/Xcode_27.2.app/Contents/Developer' }}")
# The release Mac: one self-hosted runner labelled only `shepherd-release`. Release's Mac path may run there
# from plan to appcasts, unless the repository variable SHEPHERD_RELEASE_RUNNER is `hosted`. The macOS jobs
# fall back to macos-26; the plan and publish jobs, which need no macOS, to ubuntu-24.04.
RELEASE_RUNS_ON = "${{ vars.SHEPHERD_RELEASE_RUNNER == 'hosted' && 'macos-26' || 'shepherd-release' }}"
PUBLISH_RUNS_ON = "${{ vars.SHEPHERD_RELEASE_RUNNER == 'hosted' && 'ubuntu-24.04' || 'shepherd-release' }}"
# Only a nightly push plans on the release Mac: a tag's plan also runs the release tests and stays hosted.
PLAN_RUNS_ON = ("${{ vars.SHEPHERD_RELEASE_RUNNER != 'hosted' && github.ref == 'refs/heads/nightly' "
                "&& 'shepherd-release' || 'ubuntu-24.04' }}")
# The iOS TestFlight job follows the same switch, falling back to GitHub's xcode-27 image (Xcode 27.1).
TESTFLIGHT_RUNS_ON = "${{ vars.SHEPHERD_RELEASE_RUNNER == 'hosted' && 'xcode-27' || 'shepherd-release' }}"
RELEASE_MAC_JOBS = {
    "release-build.yml": {"build": RELEASE_RUNS_ON},
    "release.yml": {"plan": PLAN_RUNS_ON, "release": PUBLISH_RUNS_ON,
                    "publish-appcasts": RELEASE_RUNS_ON, "publish-appcasts-retry": RELEASE_RUNS_ON,
                    "testflight": TESTFLIGHT_RUNS_ON},
}


def code(text):
    """The workflow without its comment lines."""
    return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))


def jobs_of(text):
    body = text.split("\njobs:\n", 1)[1]
    parts = re.split(r"\n(?=  [a-z][a-z-]*:\n)", "\n" + body)
    return {re.match(r"\s*([a-z-]+):", part).group(1): part for part in parts if part.strip()}


def label_of(job):
    return re.search(r"(?m)^    runs-on: (.+)$", job).group(1)


class CIRunnerTests(unittest.TestCase):
    def test_ci_runs_its_swift_lanes_on_the_mini_and_every_other_job_on_github_hosted_runners(self):
        job = JOBS["tests"]
        self.assertEqual(label_of(job), CI_RUNS_ON)
        self.assertIn(f"      DEVELOPER_DIR: {CI_DEVELOPER_DIR}\n", job)
        self.assertIn("timeout-minutes: 90", job)
        for name, job in JOBS.items():
            if name != "tests":
                self.assertIn("runs-on: ubuntu-24.04", job)
        # The label appears in that one expression; the mini is otherwise named only by what it is.
        self.assertEqual(code(CI).count("shepherd-release"), 1)
        self.assertNotIn("shepherd-release", ACTION)
        for text in (CI, ACTION):
            remainder = re.sub(r"runner\.environment == '(?:github-hosted|self-hosted)'", "", code(text))
            self.assertNotRegex(remainder, r"(?i)self-?hosted")
            labels = re.findall(r"(?m)^\s+runs-on: (\S+)$", text)
            self.assertTrue(labels or text is ACTION)
            for label in labels:
                self.assertRegex(label, HOSTED_LABEL)
        for name, text in (("release.yml", RELEASE), ("release-build.yml", RELEASE_BUILD)):
            for job_name, job in jobs_of(text).items():
                with self.subTest(workflow=name, job=job_name):
                    if "\n    uses: " in job:
                        continue  # a call into a reusable workflow, which names the runner itself
                    if job_name in RELEASE_MAC_JOBS.get(name, ()):
                        self.assertEqual(label_of(job), RELEASE_MAC_JOBS[name][job_name])
                    else:
                        self.assertRegex(label_of(job), HOSTED_LABEL)
            # The label appears only in those expressions, and no other self-hosted selector exists.
            expected = len(RELEASE_MAC_JOBS.get(name, ()))
            self.assertEqual(code(text).count("shepherd-release"), expected)
            remainder = re.sub(r"runner\.environment == '(?:github-hosted|self-hosted)'|SELFHOSTED_(?:HOSTNAME|LOG_MASK)",
                               "", code(text))
            self.assertNotRegex(remainder, r"(?i)self-?hosted")
            self.assertNotIn("SHEPHERD_CI_RUNNER", text)

    def test_only_shepherds_own_runs_reach_the_mini_and_the_variable_sends_everything_back(self):
        events = [("push", None), ("workflow_dispatch", None),
                  ("pull_request", "shepherd-app/shepherd"), ("pull_request", "fork/shepherd"),
                  ("pull_request", None), ("pull_request", "Shepherd-App/Shepherd-fork")]
        for variable in (None, "", "hosted", "HOSTED", "self-hosted"):
            for repository in ("shepherd-app/shepherd", "fork/shepherd"):
                for event, head in events:
                    with self.subTest(variable=variable, repository=repository, event=event, head=head):
                        data = {"vars.SHEPHERD_CI_RUNNER": variable, "github.repository": repository,
                                "github.event_name": event, "github.event.pull_request.head.repo.full_name": head}
                        mini = (variable or "").casefold() != "hosted" and repository == "shepherd-app/shepherd" and (
                            event != "pull_request" or head == "shepherd-app/shepherd")
                        label = select(CI_RUNS_ON.removeprefix("${{").removesuffix("}}"), data)
                        xcode = select(CI_DEVELOPER_DIR.removeprefix("${{").removesuffix("}}"), data)
                        self.assertEqual(label, "shepherd-release" if mini else "xcode-27")
                        self.assertEqual(xcode, ("/applications/xcode-27.1.0.app/contents/developer" if mini
                                                 else "/applications/xcode_27.2.app/contents/developer"))

    def test_the_release_macs_jobs_never_run_for_a_pull_request(self):
        # A fork's pull request must never reach the persistent machine: neither workflow listens for one,
        # and the build workflow is reachable only as a reusable workflow from Release.
        on = RELEASE.split("\njobs:\n", 1)[0].split("\non:\n", 1)[1]
        self.assertNotRegex(on, r"pull_request")
        self.assertNotRegex(on, r"(?m)^\s+(?:workflow_run|issue_comment|schedule|repository_dispatch):")
        self.assertEqual(re.findall(r"(?m)^  ([a-z_]+):", on.split("\npermissions:", 1)[0]), ["push", "workflow_dispatch"])
        build_on = RELEASE_BUILD.split("\njobs:\n", 1)[0].split("\non:\n", 1)[1].split("\npermissions:", 1)[0]
        self.assertEqual(re.findall(r"(?m)^  ([a-z_]+):", build_on), ["workflow_call"])
        # A job here that mentions pull requests keeps the release Mac out, unless it only mentions them to
        # exclude them (the TestFlight job's `github.event_name != 'pull_request'`, which can never be true here).
        for name, job in jobs_of(RELEASE).items():
            if "pull_request" in job and name in RELEASE_MAC_JOBS["release.yml"]:
                self.assertEqual(name, "testflight")
                self.assertRegex(job, r"(?m)^    if: github\.event_name != 'pull_request' && ")
                self.assertEqual(job.count("pull_request"), 1)
        for text in (CI, ACTION):
            self.assertNotIn("SHEPHERD_RELEASE_RUNNER", text)

    def test_cache_writes_are_pr_scoped_or_trusted_branch_events_only(self):
        save = ACTION.split("- name: Save the hosted build", 1)[1]
        expression = save.split("if: >-\n", 1)[1].split("uses:", 1)[0].strip()
        for hit in ("true", "false", ""):
            for event in ("pull_request", "push", "workflow_dispatch", "schedule",
                          "pull_request_target", "workflow_run", "issue_comment", "repository_dispatch"):
                for ref_type in ("branch", "tag"):
                    with self.subTest(hit=hit, event=event, ref_type=ref_type):
                        data = metadata(event=event)
                        data.update({"steps.cache.outputs.cache-hit": hit, "github.ref_type": ref_type})
                        allowed = hit != "true" and (
                            event == "pull_request" or event in ("push", "workflow_dispatch") and ref_type == "branch")
                        self.assertEqual(bool(select(expression, data)), allowed)
        data = metadata()
        data.update({"steps.cache.outputs.cache-hit": "false", "github.ref": "refs/heads/nightly"})
        self.assertFalse(select(expression, data), "a PR must never write the base branch scope")
        # The mini keeps .build in its workspace and never uploads it.
        for event in ("push", "workflow_dispatch", "pull_request"):
            data = metadata(event=event)
            data.update({"steps.cache.outputs.cache-hit": "false", "runner.environment": "self-hosted"})
            self.assertFalse(select(expression, data))
        # Fork PRs are safe to save only because GitHub isolates their merge-ref cache.
        data = metadata()
        data.update({"steps.cache.outputs.cache-hit": "false",
                     "github.event.pull_request.head.repo.full_name": "fork/Shepherd"})
        self.assertTrue(select(expression, data))

    def test_only_one_parallel_lane_saves_the_shared_build(self):
        expression = re.search(r"save-cache: \$\{\{(.*?)\}\}", JOBS["tests"]).group(1)
        for lanes in (("selected",), ("thread", "features", "app", "other")):
            writers = [lane for lane in lanes if select(expression, {"matrix.lane": lane})]
            self.assertEqual(len(writers), 1)
        save = ACTION.split("- name: Save the hosted build", 1)[1]
        fence = save.split("if: >-\n", 1)[1].split("uses:", 1)[0].strip()
        data = metadata()
        data.update({"steps.cache.outputs.cache-hit": "false", "inputs.save-cache": "false"})
        self.assertFalse(select(fence, data))


class SharedWorkspaceTests(unittest.TestCase):
    """CI's lanes and Release share the mini's runner and its workspace. A release can be waiting behind a lane, with
    its package in the workspace for the publish job that runs next."""

    RELEASE_FILES = ("build/Build/Products/app", "build-ios/Build/app", ".build/release-packages/41-1/Shepherd.dmg",
                     ".build/appcast-archives/nightly.zip")

    def test_a_ci_lane_leaves_a_waiting_release_its_files_and_removes_its_own(self):
        prepare = run_script(JOBS["tests"].split("- name: Prepare the persistent workspace", 1)[1])
        start_over = run_script(ACTION.split("- name: Start over when the toolchain changed", 1)[1])
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            work, tools, temp = root / "work", root / "bin", root / "temp"
            for folder in (work, tools, temp):
                folder.mkdir()
            # Low on space while CI's own products are there, so the guard discards them and then passes.
            (tools / "df").write_text("#!/bin/sh\nif [ -e .build/out ]; then kb=1048576; else kb=104857600; fi\n"
                                      "printf 'Filesystem 1024-blocks Used Available Capacity Mounted\\n"
                                      "/dev/disk7s1 1 1 %s 1%% /Volumes/Storage\\n' \"$kb\"\n")
            (tools / "df").chmod(0o755)
            env = {**os.environ, "PATH": f"{tools}:/usr/bin:/bin", "RUNNER_TEMP": str(temp),
                   "GITHUB_ENV": str(temp / "env"), "CLEAN": "true", "VERSION": "toolchain"}
            git = ["git", "-c", "user.name=t", "-c", "user.email=t@example.com"]
            subprocess.run(git + ["init", "-q"], cwd=work, check=True)
            (work / "Package.swift").write_text("tracked\n")
            subprocess.run(git + ["add", "."], cwd=work, check=True)
            subprocess.run(git + ["commit", "-qm", "fixture"], cwd=work, check=True)

            def write(*paths):
                for path in paths:
                    (work / path).parent.mkdir(parents=True, exist_ok=True)
                    (work / path).write_text("x")

            write(*self.RELEASE_FILES, "stray.txt", "casts/appcast.xml", ".build/out/Products/test",
                  ".build/checkouts/dependency/Package.swift")
            result = subprocess.run(["bash", "-e", "-c", prepare], cwd=work, env=env, capture_output=True, text=True,
                                    timeout=30)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("discarding CI's .build", result.stdout)
            for path in self.RELEASE_FILES + ("Package.swift",):
                self.assertTrue((work / path).exists(), path)
            for path in ("stray.txt", "casts", ".build/out", ".build/checkouts"):
                self.assertFalse((work / path).exists(), path)

            write(".build/out/Products/test")
            result = subprocess.run(["bash", "-e", "-c", start_over], cwd=work, env=env, capture_output=True,
                                    text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            for path in self.RELEASE_FILES:
                self.assertTrue((work / path).exists(), path)
            self.assertFalse((work / ".build/out").exists())

    def test_reduce_motion_is_written_only_when_it_is_on(self):
        # The mini's runner can't write com.apple.universalaccess (macOS privacy protection); its Mac has it off.
        turn_off = run_script(JOBS["tests"].split("- name: Turn off Reduce Motion", 1)[1])
        for current, writes in ((None, False), ("0", False), ("1", True)):
            with self.subTest(current=current), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                read = f"echo {current}" if current else "exit 1"
                (root / "defaults").write_text("#!/bin/sh\n" f'case "$1" in read) {read} ;; '
                                               'write) echo "$*" >> "$RUNNER_TEMP/writes"; exit 1 ;; esac\n')
                (root / "defaults").chmod(0o755)
                env = {**os.environ, "PATH": f"{root}:/usr/bin:/bin", "RUNNER_TEMP": directory}
                result = subprocess.run(["bash", "-e", "-c", turn_off], env=env, capture_output=True, text=True,
                                        timeout=30)
                self.assertEqual((root / "reduce-motion-before").read_text().strip(), current or "unset")
                self.assertEqual((root / "writes").exists(), writes)
                # A write fails like the mini's, so only a Mac that has it on would fail the step.
                self.assertEqual(result.returncode != 0, writes, result.stderr)

    def test_only_the_tests_crash_reports_leave_the_mini(self):
        # On the mini the runner is the owner's user: its reports folder holds the owner's crashes, and artifacts are public.
        collect = run_script(JOBS["tests"].split("- name: Collect crash reports", 1)[1])
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            reports, temp = root / "Library/Logs/DiagnosticReports", root / "temp"
            reports.mkdir(parents=True)
            temp.mkdir()
            (temp / "swift-tests.txt").write_text("")
            os.utime(temp / "swift-tests.txt", (1, 1))
            ours = ("swiftpm-testing-helper-2026-12-09-170244.ips", "xctest-2026-12-09-170244.ips",
                    "ShepherdSessionsIntegrationTests-2026-12-09-170244.ips", "shepherd-cli-2026-12-09-170244.ips")
            theirs = ("assistantd-2026-12-09-172100.ips", "Shepherd Nightly-2026-12-09-172100.ips")
            for name in ours + theirs:
                (reports / name).write_text("{}")
            env = {**os.environ, "HOME": directory, "RUNNER_TEMP": str(temp)}
            result = subprocess.run(["bash", "-e", "-c", collect], env=env, capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(sorted(p.name for p in (temp / "crash-reports").iterdir()), sorted(ours))
            self.assertEqual(sorted(p.name for p in reports.iterdir()), sorted(theirs))


if __name__ == "__main__":
    unittest.main()
