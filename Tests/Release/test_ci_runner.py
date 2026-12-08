"""Evaluate the native CI runner fence without GitHub or a YAML dependency."""
import hermetic_env  # noqa: F401  (must stay first: scrubs ambient SHEPHERD_*/PI_*)
from pathlib import Path
import re
import unittest

from test_ci_workflow import ACTION, JOBS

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
    }


HOSTED_LABEL = r"^(ubuntu-24\.04|macos-26|xcode-27)$"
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
    def test_ci_and_every_job_but_the_release_macs_run_on_github_hosted_runners(self):
        job = JOBS["tests"]
        self.assertIn("    runs-on: xcode-27\n", job)
        self.assertIn("DEVELOPER_DIR: /Applications/Xcode_27.2.app/Contents/Developer", job)
        self.assertIn("timeout-minutes: 60", job)
        for name, job in JOBS.items():
            if name != "tests":
                self.assertIn("runs-on: ubuntu-24.04", job)
        for text in (CI, ACTION):
            self.assertNotIn("runner.environment", text)
            self.assertNotIn("shepherd-release", text)
            self.assertNotRegex(text, r"(?i)self-?hosted")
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

    def test_the_release_runner_variable_picks_the_release_mac_unless_it_says_hosted(self):
        expression = re.fullmatch(r"\$\{\{ (.*) \}\}", RELEASE_RUNS_ON).group(1)
        for value, label in (("", "shepherd-release"), ("other", "shepherd-release"), ("true", "shepherd-release"),
                             ("hosted", "macos-26"), ("Hosted", "macos-26"), ("HOSTED", "macos-26")):
            with self.subTest(value=value):
                self.assertEqual(select(expression, {"vars.SHEPHERD_RELEASE_RUNNER": value}), label)
        # The macOS jobs and their retry share one expression, so the variable moves them together.
        for name, jobs in RELEASE_MAC_JOBS.items():
            for job_name, expression in jobs.items():
                text = RELEASE if name == "release.yml" else RELEASE_BUILD
                self.assertEqual(label_of(jobs_of(text)[job_name]), expression)

    def test_the_testflight_job_follows_the_switch_and_picks_its_own_xcode_per_runner(self):
        expression = re.fullmatch(r"\$\{\{ (.*) \}\}", TESTFLIGHT_RUNS_ON).group(1)
        for value, label in (("", "shepherd-release"), ("other", "shepherd-release"), ("hosted", "xcode-27"),
                             ("HOSTED", "xcode-27")):
            with self.subTest(value=value):
                self.assertEqual(select(expression, {"vars.SHEPHERD_RELEASE_RUNNER": value}), label)
        job = jobs_of(RELEASE)["testflight"]
        env = re.search(r"(?m)^      DEVELOPER_DIR: \$\{\{ (.*) \}\}$", job).group(1)
        for value, path in (("", "/Applications/Xcode-27.1.0.app/Contents/Developer"),
                            ("hosted", "/Applications/Xcode_27.1.app/Contents/Developer")):
            with self.subTest(value=value):
                self.assertEqual(select(env, {"vars.SHEPHERD_RELEASE_RUNNER": value}), path.casefold())
        # It never gets a concurrency group of its own: the one runner serializes jobs and nothing cancels.
        self.assertNotIn("concurrency:", job)
        # The persistent workspace is never cleaned, and its build products stay out of the Mac build's paths.
        self.assertIn("clean: ${{ runner.environment == 'github-hosted' }}", job)
        self.assertIn("-derivedDataPath build-ios", job)
        for mac_path in ("-derivedDataPath build ", "-derivedDataPath build\n", "pi-engine-cache", "release-packages"):
            self.assertNotIn(mac_path, job)

    def test_the_jobs_that_need_no_macos_fall_back_to_ubuntu_and_a_tags_plan_never_visits_the_release_mac(self):
        publish = re.fullmatch(r"\$\{\{ (.*) \}\}", PUBLISH_RUNS_ON).group(1)
        plan = re.fullmatch(r"\$\{\{ (.*) \}\}", PLAN_RUNS_ON).group(1)
        for value, label in (("", "shepherd-release"), ("other", "shepherd-release"), ("hosted", "ubuntu-24.04"),
                             ("HOSTED", "ubuntu-24.04")):
            with self.subTest(value=value):
                self.assertEqual(select(publish, {"vars.SHEPHERD_RELEASE_RUNNER": value}), label)
                for ref, expected in (("refs/heads/nightly", "ubuntu-24.04" if value.lower() == "hosted" else label),
                                      ("refs/tags/v1.2.3", "ubuntu-24.04"), ("refs/tags/v1.2.3-beta.1", "ubuntu-24.04"),
                                      ("refs/heads/feature", "ubuntu-24.04")):
                    self.assertEqual(select(plan, {"vars.SHEPHERD_RELEASE_RUNNER": value, "github.ref": ref}),
                                     expected, (value, ref))
        # Every label either expression can produce is one the release Mac's guard or GitHub's fleet takes.
        for text in (PUBLISH_RUNS_ON, PLAN_RUNS_ON):
            for label in re.findall(r"'([^']+)'", text):
                self.assertRegex(label, r"^(shepherd-release|ubuntu-24\.04|hosted|refs/heads/nightly)$")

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


if __name__ == "__main__":
    unittest.main()
