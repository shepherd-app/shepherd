"""The Mac release's shape on the release Mac and on GitHub's runners: where each job runs, how the
package gets from the build to the publisher, what runs while Apple notarizes, and the appcast
archive cache. No tokens, runner, network or Apple service: the workflow's own shell runs against
stand-in tools."""
import hermetic_env  # noqa: F401  (must stay first: scrubs ambient SHEPHERD_*/PI_*)
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import release
from test_ci_workflow import jobs
from workflow_text import script, step

RELEASE = (ROOT / ".github/workflows/release.yml").read_text()
BUILD = (ROOT / ".github/workflows/release-build.yml").read_text()
NOTARIZE = "Notarize and zip dSYMs"


def bash(code, cwd, env, timeout=30):
    return subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", code], cwd=cwd,
                          env=env, capture_output=True, text=True, timeout=timeout)


class JobGraphTests(unittest.TestCase):
    def test_the_release_is_published_by_its_own_job_after_the_build_with_the_write_token_only_there(self):
        workflow = jobs(RELEASE)
        release_job = workflow["release"]
        self.assertIn("needs: [plan, build]", release_job)
        self.assertNotIn("if:", release_job.split("    runs-on:")[0])
        self.assertIn("      contents: write\n", release_job)
        # The build compiles repository code beside the signing keys, so it never holds the write token.
        self.assertIn("    permissions:\n      contents: read\n    uses: ./.github/workflows/release-build.yml", workflow["build"])
        self.assertIn("\npermissions:\n  contents: read\n", BUILD)
        self.assertNotIn("write", BUILD.split("\njobs:\n")[0].split("\npermissions:")[1])
        # The plan only reads.
        self.assertIn("    permissions:\n      contents: read\n", workflow["plan"])
        self.assertNotIn("contents: write", workflow["plan"])

    def test_the_package_travels_as_an_artifact_only_between_github_runners(self):
        fetch = step(RELEASE, "Fetch the selected package")
        self.assertIn("if: runner.environment == 'github-hosted'", fetch)
        self.assertIn("name: release-package-${{ github.run_id }}-${{ github.run_attempt }}", fetch)
        upload = step(BUILD, "Keep the complete release package")
        self.assertIn("if: runner.environment == 'github-hosted'", upload)
        self.assertIn("name: release-package-${{ inputs.parent_run }}-${{ inputs.parent_attempt }}", upload)
        self.assertIn("if-no-files-found: error", upload)
        keep = step(BUILD, "Keep the complete release package on the runner")
        self.assertIn("if: runner.environment == 'self-hosted'", keep)
        self.assertNotIn("upload-artifact", keep)
        self.assertEqual(BUILD.count("actions/upload-artifact"), 1)
        self.assertEqual(RELEASE.count("actions/download-artifact"), 1)

    def test_the_publisher_verifies_provenance_before_it_touches_a_tag_or_release(self):
        names = re.findall(r"(?m)^      - name: (.*)$", jobs(RELEASE)["release"])
        self.assertLess(names.index("Locate the package"), names.index("Verify package provenance"))
        self.assertLess(names.index("Verify package provenance"), names.index("Publish release"))
        self.assertIn('python3 scripts/release_runner.py verify --directory "$PACKAGE_DIR"',
                      step(RELEASE, "Verify package provenance"))
        # The checkout never cleans the release Mac's workspace, where the package waits.
        self.assertIn("clean: ${{ runner.environment == 'github-hosted' }}", jobs(RELEASE)["release"])
        # The package is removed only after the release is public.
        self.assertLess(names.index("Publish release"), names.index("Remove the published package"))
        self.assertIn("rm -rf", step(RELEASE, "Remove the published package"))

    def test_both_sides_name_the_same_per_run_package_directory(self):
        with tempfile.TemporaryDirectory() as directory:
            env = {**os.environ, "GITHUB_ENV": str(Path(directory) / "env"), "PARENT_RUN": "77", "PARENT_ATTEMPT": "2"}
            for environment, expected in (("self-hosted", ".build/release-packages/77-2"), ("github-hosted", ".")):
                with self.subTest(environment=environment):
                    Path(env["GITHUB_ENV"]).write_text("")
                    result = bash(script(RELEASE, "Locate the package"), directory, {**env, "RUNNER_ENVIRONMENT": environment})
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(Path(env["GITHUB_ENV"]).read_text(), f"PACKAGE_DIR={expected}\n")
        self.assertIn('package=".build/release-packages/$PARENT_RUN-$PARENT_ATTEMPT"', script(BUILD, "Keep the complete release package on the runner"))

    def test_the_testflight_job_leaves_nothing_behind_on_the_persistent_runner(self):
        job = jobs(RELEASE)["testflight"]
        names = re.findall(r"(?m)^      - name: (.+)$", job)
        cleanup = "Restore keychains and remove signing material"
        self.assertEqual(names[-1], cleanup)
        self.assertIn("if: always()", job.split(f"- name: {cleanup}", 1)[1].split("run:", 1)[0])
        # Other apps on the release Mac save to the default keychain; the job never swaps it.
        self.assertNotIn("default-keychain", job)
        text = job.split(f"- name: {cleanup}", 1)[1]
        for leftover in ("ios-release.keychain-db", "delete-keychain", "ios-keychains.txt",
                         "Provisioning Profiles", '"asc"', '"export"', '"Shepherd-iOS.xcarchive"'):
            self.assertIn(leftover, text)
        # Its keychain is its own, and the job starts from none a dead job left.
        setup = job.split("- name: Use a temporary keychain and note the installed profiles", 1)[1].split("- name:", 1)[0]
        self.assertLess(setup.index("delete-keychain"), setup.index("create-keychain"))
        self.assertIn("unlock-keychain", setup)
        self.assertIn("ios-release.keychain-db", setup)
        self.assertNotIn("release-build.keychain-db", job)



class BuildPreparationTests(unittest.TestCase):
    name = "Resolve pinned Swift packages and stage the pi engine"

    def test_nightly_overlaps_independent_inputs_and_joins_even_on_error(self):
        # A FIFO rendezvous proves both are running together without timing the scheduler.
        tools = r'''
        xcodebuild() {
          read -r message < stage-started
          echo resolved > resolver-started
          [[ "$*" == *"-onlyUsePackageVersionsFromResolvedFile -resolvePackageDependencies"* ]] || return 91
          return "$RESOLVE_STATUS"
        }
        python3() {
          echo staging > stage-started
          read -r message < resolver-started
          [[ "$*" == 'scripts/pi_engine.py stage' ]] || return 92
          return "$STAGE_STATUS"
        }
        '''
        for resolve, stage in [(0, 0), (9, 0), (0, 8), (9, 8)]:
            with self.subTest(resolve=resolve, stage=stage), tempfile.TemporaryDirectory() as directory:
                for pipe in ('stage-started', 'resolver-started'):
                    os.mkfifo(Path(directory) / pipe)
                result = bash(tools + script(BUILD, self.name), directory,
                              dict(CHANNEL='nightly', RESOLVE_STATUS=str(resolve), STAGE_STATUS=str(stage)), timeout=5)
                self.assertEqual(result.returncode, resolve or stage, result.stdout + result.stderr)
                self.assertIn(f'(status {stage})', result.stdout)
        self.assertLess(BUILD.index(self.name), BUILD.index('Import Developer ID certificate'))

    def test_hosted_hit_still_stages_and_tagged_resolution_stays_serial(self):
        tools = '''
        xcodebuild() { echo resolved; }
        python3() { echo staged; }
        '''
        for channel, hit in [('nightly', 'true'), ('stable', 'false'), ('beta', 'true')]:
            with self.subTest(channel=channel), tempfile.TemporaryDirectory() as directory:
                result = bash(tools + script(BUILD, self.name), directory, dict(CHANNEL=channel, SPM_CACHE_HIT=hit))
                self.assertEqual(result.returncode, 0, result.stderr)
                calls = [line for line in result.stdout.splitlines() if line in ('resolved', 'staged')]
                self.assertEqual(calls, ['staged'] if hit == 'true' else ['resolved', 'staged'])


class PackageStagingTests(unittest.TestCase):
    def test_only_signed_nightly_checks_the_final_copy_before_creating_the_dmg(self):
        body = script(BUILD, "Package DMG").split("hdiutil create")[0]
        fake = '''
        mktemp() { echo stage; }
        cp() { echo copied; }
        ln() { :; }
        python3() { echo "$*"; return 43; }
        '''
        for channel, identity, checked in (("nightly", "Developer ID", True), ("nightly", "-", False),
                                           ("stable", "Developer ID", False)):
            with self.subTest(channel=channel, identity=identity), tempfile.TemporaryDirectory() as directory:
                code = fake + body.replace("${{ steps.cert.outputs.identity }}", identity)
                result = bash(code, directory, dict(CHANNEL=channel, PRODUCT="Shepherd Nightly.app"))
                self.assertEqual(result.returncode, 43 if checked else 0, result.stderr)
                self.assertEqual(result.stdout, "copied\n" + (
                    "scripts/release.py verify-signed-nightly stage/Shepherd Nightly.app\n" if checked else ""))

    def run_staging(self, files):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name in files:
                (root / name).write_text(name)
            result = bash(script(BUILD, "Keep the complete release package on the runner"), root,
                          {**os.environ, "PARENT_RUN": "9", "PARENT_ATTEMPT": "1", "DMG": "Shepherd-Nightly.dmg",
                           "DSYMS": "Shepherd-Nightly-dSYMs.zip"})
            package = root / ".build/release-packages/9-1"
            return result, sorted(path.name for path in package.glob("*")), sorted(path.name for path in root.glob("*"))

    def test_the_package_moves_into_the_runs_directory_and_leaves_nothing_at_the_root(self):
        result, kept, rest = self.run_staging(["Shepherd-Nightly.dmg", "shepherd-appcast.json", "release-package.json",
                                               "Shepherd-Nightly-dSYMs.zip"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(kept, ["Shepherd-Nightly-dSYMs.zip", "Shepherd-Nightly.dmg", "release-package.json", "shepherd-appcast.json"])
        self.assertEqual(rest, [".build"])

    def test_the_dsyms_are_optional_but_the_dmg_and_its_provenance_are_not(self):
        result, kept, _ = self.run_staging(["Shepherd-Nightly.dmg", "shepherd-appcast.json", "release-package.json"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(kept, ["Shepherd-Nightly.dmg", "release-package.json", "shepherd-appcast.json"])
        for missing in ("Shepherd-Nightly.dmg", "shepherd-appcast.json", "release-package.json"):
            with self.subTest(missing=missing):
                files = [f for f in ("Shepherd-Nightly.dmg", "shepherd-appcast.json", "release-package.json") if f != missing]
                result, _, _ = self.run_staging(files)
                self.assertEqual(result.returncode, 1)
                self.assertIn(missing, result.stdout)

    def test_a_package_of_another_run_is_never_touched_by_this_builds_cleanup_of_its_own_files(self):
        script_text = script(BUILD, "Remove the previous build's package")
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / ".build/release-packages/8-1").mkdir(parents=True)
            (root / ".build/release-packages/8-1/Shepherd-Nightly.dmg").write_text("pending publish")
            old = root / ".build/release-packages/1-1"
            old.mkdir()
            (old / "x").write_text("x")
            os.utime(old, (0, 0))
            (root / "build/Build/Products/Nightly").mkdir(parents=True)
            result = bash(script_text, root, {**os.environ, "PRODUCTS": "build/Build/Products/Nightly", "PRODUCT": "Shepherd Nightly.app",
                                              "DMG": "Shepherd-Nightly.dmg", "DSYMS": "Shepherd-Nightly-dSYMs.zip"})
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue((root / ".build/release-packages/8-1/Shepherd-Nightly.dmg").exists())
            self.assertFalse(old.exists(), "a package nobody published for days is dropped")


class NotarizationOverlapTests(unittest.TestCase):
    """The Notarize step zips the dSYMs while Apple's service works."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.run_temp = self.root / "temp"
        self.run_temp.mkdir()
        self.work = self.root / "work"
        (self.work / "scripts").mkdir(parents=True)
        (self.work / "build/Build/Products/Nightly/Shepherd Nightly.app").mkdir(parents=True)
        (self.work / "build/Build/Products/Nightly/Shepherd Nightly.app.dSYM").mkdir()
        (self.work / "build/Build/Products/Nightly/Shepherd Nightly.app.dSYM/info").write_text("symbols")
        self.log = self.root / "log"
        self.log.write_text("")
        self.program("xcrun", r'''#!/bin/bash
echo "xcrun $1 $2" >> "$FAKE_LOG"
case "$1 $2" in
  "notarytool submit")
    # Apple takes its time; the side task must finish meanwhile (it is what this waits for).
    for _ in $(seq 1 300); do
      [ -f "$FAKE_WORK/Shepherd-Nightly-dSYMs.zip" ] && break
      sleep 0.02
    done
    [ -f "$FAKE_WORK/Shepherd-Nightly-dSYMs.zip" ] && echo "side task overlapped" >> "$FAKE_LOG"
    exit "${FAKE_NOTARY_STATUS:-0}" ;;
  "stapler staple")
    [ -f "$RUNNER_TEMP/release-side-tasks/dsyms.status" ] && echo "staple after join" >> "$FAKE_LOG"
    exit 0 ;;
esac
''')
        self.program("ditto", '#!/bin/bash\nfor last; do :; done\ntouch "$last"\n')

    def program(self, name, text):
        path = self.bin / name
        path.write_text(text)
        path.chmod(0o700)

    def env(self, **extra):
        return {**os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}", "RUNNER_TEMP": str(self.run_temp),
                "GITHUB_WORKSPACE": str(self.work), "PRODUCTS": "build/Build/Products/Nightly",
                "PRODUCT": "Shepherd Nightly.app", "DSYMS": "Shepherd-Nightly-dSYMs.zip",
                "IDENTITY": "Developer ID Application: Fixture", "NOTARY_KEY": "notary-secret", "NOTARY_KEY_ID": "id",
                "NOTARY_ISSUER_ID": "issuer", "FAKE_LOG": str(self.log),
                "FAKE_WORK": str(self.work), **extra}

    def run_step(self, **extra):
        return bash(script(BUILD, NOTARIZE), self.work, self.env(**extra))

    def report(self, name):
        return bash(script(BUILD, name), self.work, self.env())

    def lines(self):
        return self.log.read_text().splitlines()

    def test_the_dsym_zip_finishes_during_the_wait_and_before_the_app_is_stapled(self):
        result = self.run_step()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("side task overlapped", self.lines())
        self.assertIn("staple after join", self.lines())
        self.assertLess(self.lines().index("side task overlapped"), self.lines().index("staple after join"))
        self.assertTrue((self.work / "Shepherd-Nightly-dSYMs.zip").is_file())
        self.assertEqual(self.report("Zip dSYMs").returncode, 0)

    def test_the_build_beside_the_signing_keys_uploads_no_symbols_and_never_sees_sentrys_token(self):
        self.assertNotIn("SENTRY_AUTH_TOKEN", BUILD)
        self.assertNotIn("upload-sentry-symbols", BUILD)

    def test_a_failed_dsym_zip_is_reported_removes_the_partial_file_and_does_not_stop_notarization(self):
        for child in (self.work / "build/Build/Products/Nightly").glob("*.dSYM"):
            (child / "info").unlink()
            child.rmdir()
        (self.work / "Shepherd-Nightly-dSYMs.zip").write_text("stale half-written archive")
        self.program("zip", "#!/bin/bash\necho 'zip: nothing to do' >&2\nexit 12\n")
        result = self.run_step()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse((self.work / "Shepherd-Nightly-dSYMs.zip").exists())
        self.assertTrue(any(line.startswith("xcrun stapler staple") for line in self.lines()))
        self.assertNotEqual(self.report("Zip dSYMs").returncode, 0)
        self.assertIn("continue-on-error: true", step(BUILD, "Zip dSYMs"))

    def test_a_rejected_notarization_fails_the_step_after_the_zip_ends_and_never_staples(self):
        result = self.run_step(FAKE_NOTARY_STATUS="7")
        self.assertEqual(result.returncode, 7, result.stdout + result.stderr)
        self.assertIn("::error::Notarization failed (exit 7).", result.stdout)
        self.assertFalse(any(line.startswith("xcrun stapler") for line in self.lines()))
        self.assertTrue((self.work / "Shepherd-Nightly-dSYMs.zip").is_file(), "the zip is joined, not abandoned")

    def test_an_ad_hoc_build_skips_notarization_but_still_zips(self):
        result = self.run_step(IDENTITY="-")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(any(line.startswith("xcrun") for line in self.lines()))
        self.assertTrue((self.work / "Shepherd-Nightly-dSYMs.zip").is_file())

    def test_the_step_takes_the_identity_from_its_environment(self):
        self.assertNotIn("steps.cert", step(BUILD, NOTARIZE).split("        run: |")[1])

    def test_the_step_order_keeps_signing_and_verification_before_notarization_and_the_dmg_after(self):
        names = re.findall(r"(?m)^      - name: (.*)$", jobs_of_build())
        for earlier in ("Strip debug symbols", "Sign", "Verify the iCloud entitlements", "Smoke test the shipped SDK"):
            self.assertLess(names.index(earlier), names.index(NOTARIZE))
        for later in ("Zip dSYMs", "Package DMG", "Record package provenance"):
            self.assertLess(names.index(NOTARIZE), names.index(later))


def jobs_of_build():
    return BUILD.split("\njobs:\n", 1)[1]


class SymbolUploadTests(unittest.TestCase):
    """The job that sends the published dSYMs to Sentry comes after the release and can fail nothing."""

    def setUp(self):
        self.job = RELEASE.split("\n  symbols:\n", 1)[1].split("\n  publish-appcasts:\n", 1)[0]
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        for name in ("bin", "temp", "published/Shepherd Nightly.app.dSYM/Contents"):
            (self.root / name).mkdir(parents=True)
        (self.root / "published/Shepherd Nightly.app.dSYM/Contents/Info.plist").write_text("symbols")

    def fetch(self, answer, status=0):
        """Runs the fetch step against a stand-in gh whose `release view` answers this."""
        gh = self.root / "bin/gh"
        gh.write_text(f"""#!/bin/bash
[ "$3" = nightly-1 ] || exit 9
case "$2" in
  view) printf '%s\\n' '{answer}' >&{1 if status == 0 else 2}; exit {status} ;;
  download) for last; do :; done; cd "$PUBLISHED" && zip -qr "$last" ./*.dSYM ;;
esac
""")
        gh.chmod(0o700)
        output = self.root / "output"
        output.write_text("")
        result = bash(script(RELEASE, "Fetch the published dSYMs"), self.root, {
            **os.environ, "PATH": f"{self.root / 'bin'}:{os.environ['PATH']}", "RUNNER_TEMP": str(self.root / "temp"),
            "GITHUB_OUTPUT": str(output), "TAG": "nightly-1", "DSYMS": "Shepherd-Nightly-dSYMs.zip",
            "PUBLISHED": str(self.root / "published")})
        return result, output.read_text()

    def test_nothing_waits_for_it_and_its_failure_does_not_fail_the_run(self):
        self.assertIn("    continue-on-error: true\n", self.job)
        self.assertIn("    needs: [plan, release]\n", self.job)
        # The run's concurrency group makes the next nightly wait for this job too, so every part of it is short.
        self.assertEqual(re.findall(r"timeout-minutes: (\d+)", self.job), ["5", "1", "2"])
        self.assertNotRegex(RELEASE, r"needs: .*\bsymbols\b")
        self.assertIn("contents: read", self.job)
        self.assertNotIn("concurrency:", self.job)

    def test_the_dsyms_are_attached_once_the_release_is_public_and_before_the_package_goes(self):
        names = ("Publish release", "Attach the dSYMs", "Remove the published package")
        self.assertEqual(sorted(names, key=lambda name: RELEASE.index(f"- name: {name}\n")), list(names))
        attach = step(RELEASE, "Attach the dSYMs")
        for line in ("if: steps.publish.outputs.published == 'true'", "continue-on-error: true", "timeout-minutes: 5"):
            self.assertIn(line, attach)
        gh, calls = self.root / "bin/gh", self.root / "calls"
        gh.write_text('#!/bin/bash\necho "$*" >> "$CALLS"\n[ "$(wc -l < "$CALLS")" -gt "$FAILS" ]\n')
        gh.chmod(0o700)
        (self.root / "package").mkdir()
        (self.root / "package/dSYMs.zip").write_text("symbols")
        for fails, tried in ((0, 1), (1, 2), (9, 2)):
            with self.subTest(fails=fails):
                calls.write_text("")
                result = bash(script(RELEASE, "Attach the dSYMs"), self.root, {
                    **os.environ, "PATH": f"{self.root / 'bin'}:{os.environ['PATH']}", "CALLS": str(calls), "FAILS": str(fails),
                    "TAG": "nightly-1", "DSYMS": "dSYMs.zip", "PACKAGE_DIR": "package"})
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(calls.read_text(), "release upload nightly-1 package/dSYMs.zip --clobber\n" * tried)
                self.assertEqual("::warning::" in result.stdout, fails == 9)

    def test_only_the_upload_sees_the_token_and_only_once_there_are_symbols(self):
        before, upload = self.job.split("      - name: Upload optional Sentry symbols\n")
        self.assertNotIn("SENTRY", before)
        self.assertIn("secrets.SENTRY_AUTH_TOKEN", upload)
        self.assertIn("if: steps.dsyms.outputs.ready == 'true'", upload)
        self.assertIn('run: python3 scripts/upload-sentry-symbols.py "$RUNNER_TEMP/dsyms"', upload)

    def test_the_published_dsyms_are_unpacked_where_the_uploader_looks(self):
        result, output = self.fetch("Shepherd-Nightly.dmg\nShepherd-Nightly-dSYMs.zip")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(output, "ready=true\n")
        self.assertTrue((self.root / "temp/dsyms/Shepherd Nightly.app.dSYM/Contents/Info.plist").is_file())

    def test_a_release_without_dsyms_or_a_run_that_published_none_uploads_nothing(self):
        for answer, status in (("Shepherd-Nightly.dmg", 0), ("release not found", 1)):
            result, output = self.fetch(answer, status)
            self.assertEqual((result.returncode, output), (0, ""), result.stdout + result.stderr)
            self.assertIn("::notice::", result.stdout)

    def test_any_other_lookup_error_is_reported(self):
        result, output = self.fetch("HTTP 502", 1)
        self.assertEqual((result.returncode, output), (1, ""))
        self.assertIn("HTTP 502", result.stderr)


class ArchiveCacheTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.cache = str(self.root / "cache")
        self.content = b"signed archive fixture"
        self.row = {"tag": "nightly-202610010001", "asset": "Shepherd-Nightly.dmg", "id": "RA_kwDOFixture1",
                    "size": len(self.content), "updatedAt": "2026-10-10T00:00:00Z",
                    "digest": "sha256:" + hashlib.sha256(self.content).hexdigest()}
        self.snapshot = self.write_snapshot([self.row])
        self.download = self.root / "download.dmg"
        self.download.write_bytes(self.content)

    def write_snapshot(self, rows):
        path = self.root / "snapshot.jsonl"
        path.write_text("".join(json.dumps(row, sort_keys=True) + "\n" for row in rows))
        return str(path)

    def store(self):
        release.cache_archive(self.cache, self.snapshot, self.row["tag"], str(self.download))

    def lookup(self, dest="out.dmg"):
        dest = str(self.root / dest)
        return release.cached_archive(self.cache, self.snapshot, self.row["tag"], dest), Path(dest)

    def test_published_nightly_seeds_the_cache_only_with_a_matching_github_digest(self):
        tools = r'''
        git() { :; }
        gh() {
          case "$2" in
            create) return 0 ;;
            edit) touch public ;;
            view) test -f public && echo "$METADATA" ;;
            *) return 1 ;;
          esac
        }
        '''
        (self.root / 'scripts').symlink_to(ROOT / 'scripts')
        (self.root / 'shepherd-appcast.json').write_text('{}')
        dmg = self.root / self.row['asset']
        dmg.write_bytes(self.content)
        tag = self.row['tag']
        self.cache = str(self.root / '.build/appcast-archives')
        metadata = dict(tagName=tag, isDraft=False, assets=[dict(self.row, name=dmg.name)])
        for host, response, expected in [
            ('github-hosted', metadata, False),
            ('self-hosted', dict(metadata, isDraft=True), False),
            ('self-hosted', dict(metadata, tagName='nightly-202610010002'), False),
            ('self-hosted', dict(metadata, assets=[dict(self.row, name=dmg.name, digest=None)]), False),
            ('self-hosted', dict(metadata, assets=[dict(self.row, name=dmg.name, digest='sha256:' + '0'*64)]), False),
            ('self-hosted', metadata, True),
        ]:
            with self.subTest(host=host, response=response):
                (self.root / 'public').unlink(missing_ok=True)
                env = dict(PATH=os.environ['PATH'], CHANNEL='nightly', SEED_ARCHIVE=str(host == 'self-hosted').lower(),
                           PACKAGE_DIR='.', GITHUB_OUTPUT=os.devnull, TAG=tag, DMG=dmg.name, METADATA=json.dumps(response))
                result = bash(tools + script(RELEASE, 'Publish release'), self.root, env)
                self.assertEqual(result.returncode, 0, result.stderr)
                hit, dest = self.lookup()
                self.assertEqual(hit, expected, result.stdout + result.stderr)
                if hit:
                    self.assertEqual(dest.read_bytes(), self.content)
        self.snapshot = self.write_snapshot([dict(self.row, id='RA_replaced')])
        self.assertFalse(self.lookup()[0])

    def test_a_stored_archive_comes_back_byte_for_byte_and_a_cold_cache_misses(self):
        hit, _ = self.lookup()
        self.assertFalse(hit)
        self.store()
        hit, dest = self.lookup()
        self.assertTrue(hit)
        self.assertEqual(dest.read_bytes(), self.content)
        self.assertEqual([p.name for p in self.root.glob("*.partial")], [])

    def test_a_replaced_release_asset_is_never_served_from_the_cache(self):
        for change in ({"id": "RA_kwDOFixture2"}, {"updatedAt": "2026-10-11T00:00:00Z"},
                       {"size": len(self.content) + 1}, {"digest": "sha256:" + "b" * 64}, {"digest": None}):
            with self.subTest(change=change):
                self.snapshot = self.write_snapshot([self.row])
                self.store()
                self.snapshot = self.write_snapshot([{**self.row, **change}])
                hit, dest = self.lookup()
                self.assertFalse(hit)
                self.assertFalse(dest.exists())
                self.assertFalse(Path(self.cache, self.row["tag"]).exists(), "a stale entry is dropped")

    def test_a_corrupted_cached_file_is_dropped_even_when_its_size_is_right(self):
        self.store()
        Path(self.cache, self.row["tag"], "archive").write_bytes(b"X" * len(self.content))
        hit, dest = self.lookup()
        self.assertFalse(hit)
        self.assertFalse(dest.exists())
        self.assertFalse(Path(self.cache, self.row["tag"]).exists())

    def test_a_cached_file_that_is_not_a_plain_file_or_lost_its_record_is_a_miss(self):
        self.store()
        entry = Path(self.cache, self.row["tag"])
        (entry / "entry.json").write_text("not json")
        self.assertFalse(self.lookup()[0])
        self.store()
        (entry / "archive").unlink()
        (entry / "archive").symlink_to(self.download)
        self.assertFalse(self.lookup()[0])

    def test_without_a_reported_digest_the_recorded_checksum_still_catches_corruption(self):
        self.row["digest"] = None
        self.snapshot = self.write_snapshot([self.row])
        self.store()
        self.assertTrue(self.lookup()[0])
        Path(self.cache, self.row["tag"], "archive").write_bytes(b"Y" * len(self.content))
        self.assertFalse(self.lookup()[0])

    def test_a_download_that_is_not_the_release_asset_is_refused_and_never_cached(self):
        for content in (self.content + b"!", b"Z" * len(self.content)):
            with self.subTest(size=len(content)):
                self.download.write_bytes(content)
                with self.assertRaisesRegex(ValueError, "does not match"):
                    self.store()
                self.assertEqual(sorted(os.listdir(self.cache)) if os.path.isdir(self.cache) else [], [])

    def test_the_snapshot_must_name_the_tag_exactly_once(self):
        with self.assertRaises(ValueError):
            release.cached_archive(self.cache, self.snapshot, "nightly-202610019999", str(self.root / "o"))
        self.snapshot = self.write_snapshot([self.row, {**self.row, "id": "RA_kwDOFixture9"}])
        with self.assertRaises(ValueError):
            self.store()

    def test_pruning_keeps_only_releases_in_the_snapshot_and_clears_interrupted_stores(self):
        self.store()
        os.makedirs(os.path.join(self.cache, "nightly-202609010001"))
        os.makedirs(os.path.join(self.cache, ".partial-abc"))
        self.assertEqual(release.prune_archive_cache(self.cache, self.snapshot), [".partial-abc", "nightly-202609010001"])
        self.assertEqual(os.listdir(self.cache), [self.row["tag"]])
        self.assertEqual(release.prune_archive_cache(str(self.root / "none"), self.snapshot), [])

    def test_the_command_line_reports_hit_or_miss(self):
        script_path = str(ROOT / "scripts/release.py")
        def run(*args):
            return subprocess.run([sys.executable, script_path, *args], capture_output=True, text=True, timeout=20)
        dest = str(self.root / "cli.dmg")
        self.assertEqual(run("cached-archive", self.cache, self.snapshot, self.row["tag"], dest).stdout.strip(), "miss")
        self.assertEqual(run("cache-archive", self.cache, self.snapshot, self.row["tag"], str(self.download)).returncode, 0)
        self.assertEqual(run("cached-archive", self.cache, self.snapshot, self.row["tag"], dest).stdout.strip(), "hit")
        self.assertEqual(Path(dest).read_bytes(), self.content)
        self.assertEqual(run("prune-archives", self.cache, self.snapshot).returncode, 0)

    def test_the_cache_is_the_release_macs_only_and_holds_no_secret(self):
        update = step(RELEASE, "Update appcasts")
        self.assertIn("APPCAST_ARCHIVE_CACHE: ${{ runner.environment == 'self-hosted' && "
                      "format('{0}/.build/appcast-archives', github.workspace) || '' }}", update)
        # The cache sits in .build (the persistent workspace, git-ignored), never in the scratch space the
        # cleanup step deletes, and the Sparkle key stays out of it.
        self.assertIn("rm -rf casts pages", step(RELEASE, "Remove the Sparkle key and the publication scratch space"))
        self.assertNotIn("appcast-archives", step(RELEASE, "Remove the Sparkle key and the publication scratch space"))
        self.assertNotIn("sparkle_key", update.split("fetch_archive()", 1)[1].split("generate_appcast", 1)[0])
        self.assertIn(".build/", (ROOT / ".gitignore").read_text())


if __name__ == "__main__":
    unittest.main()
