"""Execute Release's publication shell against fake gh/Sparkle and a scratch git remote."""
import hermetic_env  # noqa: F401  (must stay first: scrubs ambient SHEPHERD_*/PI_*)
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import threading
import time
import unittest
from workflow_text import script

ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = (ROOT / ".github/workflows/release.yml").read_text()


def shell_step(name):
    return "set -euo pipefail\n" + script(WORKFLOW, name).replace("${{ github.repository }}", "fixture/shepherd")


class PublicationRoutingTests(unittest.TestCase):
    def test_a_successful_selected_package_publishes_when_the_other_build_was_skipped(self):
        job = WORKFLOW.split('  publish-appcasts:\n')[1].split('  testflight:\n')[0]
        # An explicit status function avoids GitHub's implicit success() after a skipped ancestor.
        # Keep the successful-release check and cancellation fence; do not use unconditional always().
        self.assertIn("if: ${{ !cancelled() && needs.release.result == 'success' }}", job)


    def test_a_publisher_github_dropped_is_tried_once_more_with_the_same_steps(self):
        jobs = WORKFLOW.split('\njobs:\n', 1)[1]
        first = jobs.split('  publish-appcasts:\n')[1].split('  publish-appcasts-retry:\n')[0]
        retry = jobs.split('  publish-appcasts-retry:\n')[1].split('  testflight:\n')[0]
        # The publisher's steps are written once and reused, so the retry can't drift from it.
        self.assertIn('    steps: &publish-appcasts-steps\n', first)
        self.assertIn('    steps: *publish-appcasts-steps\n', retry)
        self.assertEqual(WORKFLOW.count('      - name: Update appcasts\n'), 1)
        # Only after a successful release whose publisher was dropped or failed, never after a cancelled run.
        self.assertIn('needs: [plan, release, publish-appcasts]', retry)
        self.assertIn("if: ${{ !cancelled() && needs.release.result == 'success' && "
                      "(needs.publish-appcasts.result == 'cancelled' || needs.publish-appcasts.result == 'failure') }}", retry)
        # Same macOS runner, time limit, slot and tag as the publisher it stands in for.
        for line in ("runs-on: ${{ vars.SHEPHERD_RELEASE_RUNNER == 'hosted' && 'macos-26' || 'shepherd-release' }}",
                     'timeout-minutes: 45', 'group: appcast-publication',
                     'cancel-in-progress: false', 'TAG: ${{ fromJSON(needs.plan.outputs.plan).tag }}'):
            self.assertIn(line, first)
            self.assertIn(line, retry)
        self.assertNotRegex(jobs, r'(?m)^  [a-z-]+:\n(?:    .*\n)*?    needs: .*publish-appcasts-retry',
                            'nothing waits on the retry')


class PublicationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.state = self.root / "releases.json"
        self.log = self.root / "gh.log"
        self.remote = self.root / "remote.git"
        self.git("init", "--bare", str(self.remote))
        self.env = {**os.environ, "PATH": str(self.bin) + os.pathsep + os.environ["PATH"],
                    "FAKE_RELEASES": str(self.state), "FAKE_LOG": str(self.log),
                    "SPARKLE_PRIVATE_KEY": "fixture-not-secret", "TAG": "trigger", "GH_TOKEN": "fake"}
        self.pin = {"identity": "sparkle", "state": {"revision": "c" * 40}}
        self.limits = ("attempt 90,180,1200", "attempt 10,10,10")  # the workflow's, and a shorter pause between attempts
        self.program("curl", '''#!/usr/bin/env python3
import os, sys
from pathlib import Path
args=sys.argv[1:]
expected='https://raw.githubusercontent.com/sparkle-project/Sparkle/'+'c'*40+'/Package.swift'
if expected not in args: sys.exit(42)
if os.environ.get('FAKE_MANIFEST_FAIL'): sys.exit(23)
Path(args[args.index('-o')+1]).write_text('// fixture manifest at the locked revision')
''')
        self.program("gh", '''#!/usr/bin/env python3
import hashlib, json, os, sys
from pathlib import Path
args=sys.argv[1:]; state=Path(os.environ['FAKE_RELEASES']); releases=json.loads(state.read_text())
with open(os.environ['FAKE_LOG'],'a') as f: f.write(json.dumps(args)+'\\n')
if os.environ.get('FAKE_LOSE_ANSWERS'):
 # Each question's first answer is cut off, as a dropped connection does.
 lost=Path(os.environ['FAKE_LOG']).with_name('lost-'+hashlib.sha256(json.dumps(args[:4]).encode()).hexdigest()[:12])
 if args[1] in ('list','view') and not lost.exists():
  lost.touch(); print('{"isDraft":'); sys.exit('TLS handshake timeout')
if args[:2]==['release','list']:
 print('\\n'.join(r['tag'] for r in releases if not r.get('draft')))
elif args[:2]==['release','view']:
 r=next(r for r in releases if r['tag']==args[2]); size,digest=123,'sha256:'+'a'*64
 if os.environ.get('FAKE_REAL_ASSETS'):
  body=r.get('content',r['tag']).encode(); size,digest=len(body),'sha256:'+hashlib.sha256(body).hexdigest()
 assets=[{'name':r.get('asset','Shepherd.dmg'),
  'id':r.get('assetID','RA_kwDOFixture1'), 'size':size, 'updatedAt':'2026-10-10T00:00:00Z',
  'digest':digest}]
 if 'policy' in r: assets.append({'name':'shepherd-appcast.json'})
 print(json.dumps({'isDraft':r.get('draft',False),'assets':assets}))
elif args[:2]==['release','download']:
 r=next(r for r in releases if r['tag']==args[2]); asset=args[args.index('-p')+1]
 if r.get('downloadFails'): sys.exit(23)
 if r.get('stalls') and asset!='shepherd-appcast.json':
  # A transfer that stops partway, once: part of the file, then nothing.
  first=Path(os.environ['FAKE_LOG']).with_name('stalled')
  if not first.exists():
   import time; first.touch(); Path(args[args.index('-O')+1]).write_text('part'); time.sleep(60)
 content=json.dumps(r['policy']) if asset=='shepherd-appcast.json' else r.get('downloads',r['tag'])
 Path(args[args.index('-O')+1]).write_text(content)
elif args[:2]==['release','delete']:
 releases=[r for r in releases if r['tag']!=args[2]]; state.write_text(json.dumps(releases))
elif args[:2]==['release','create']:
 archive=os.environ['DMG']
 if not any(Path(a).name==archive and Path(a).is_file() for a in args[3:]): sys.exit(24)
 policy=json.loads(next(Path(a) for a in args[3:] if Path(a).name=='shepherd-appcast.json').read_text())
 releases.append({'tag':args[2],'draft':'--draft' in args,'policy':policy}); state.write_text(json.dumps(releases))
elif args[:2]==['release','edit']:
 r=next(r for r in releases if r['tag']==args[2]); r['draft']=False; state.write_text(json.dumps(releases))
elif args[:2]==['release','upload']: pass
else: raise RuntimeError(args)
''')
        self.program("swift", '''#!/bin/sh
[ "$#" = 6 ] && [ "$1" = package ] && [ "$2" = --package-path ] && [ "$4" = --cache-path ] && [ "$6" = resolve ] || exit 42
tools="$3"
[ -s "$tools/Package.swift" ] || exit 42
# Native SwiftPM refuses corrupted binary checksums before any executable is run.
[ -z "${FAKE_RESOLVE_FAIL:-}" ] || exit 23
if [ -n "${FAKE_GATE:-}" ]; then
  touch "$FAKE_GATE/entered"
  n=0
  until [ -f "$FAKE_GATE/released" ]; do
    n=$((n+1)); [ "$n" -lt 500 ] || exit 43
    sleep 0.01
  done
fi
mkdir -p "$tools/.build/artifacts/Sparkle/bin"
[ -z "${FAKE_TOOL_MISSING:-}" ] || exit 0
cp "$FAKE_GENERATOR" "$tools/.build/artifacts/Sparkle/bin/generate_appcast"
''')
        generator = self.program("generator", '''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
args=sys.argv[1:]; target=Path(args[args.index('-o')+1]); directory=Path(args[-1])
with open(os.environ['FAKE_LOG'],'a') as f: f.write(json.dumps(['generate',directory.name])+'\\n')
if os.environ.get('FAKE_GENERATE_FAIL') == directory.name: sys.exit(23)
# Sparkle keeps fewer items than input archives; checkpoint full inputs, not emitted items.
archives=sorted(directory.glob('*.dmg'), reverse=True)[:3]
prefix=args[args.index('--download-url-prefix')+1]
deltas=''
if len(archives)>1:
 name=('Shepherd Nightly' if directory.name=='shepherd-nightly' else 'Shepherd')+'2-1.delta'
 (directory/name).write_text('fixture delta')
 deltas='<sparkle:deltas><enclosure url="'+prefix+name.replace(' ', '%20')+'"/></sparkle:deltas>'
items=''.join('<item><title>'+p.read_text()+'</title><sparkle:version>1</sparkle:version><enclosure url="'+prefix+p.name+'"/>'+deltas+'</item>' for p in archives)
target.write_text('<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>'+items+'</channel></rss>')
''')
        self.env["FAKE_GENERATOR"] = str(generator)

    def program(self, name, text):
        file = self.bin / name
        file.write_text(text)
        file.chmod(0o700)
        return file

    def git(self, *args, cwd=None):
        return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout

    def clone_checkout(self, name, *clone_args):
        checkout = self.root / name
        self.git("clone", *clone_args, str(self.remote), str(checkout))
        self.git("config", "user.email", "fixture@example.invalid", cwd=checkout)
        self.git("config", "user.name", "fixture", cwd=checkout)
        return checkout

    def publish_release(self, cwd, **env):
        defaults = {"TITLE": "Fixture", "NOTES": "fixture", "PRERELEASE": "false", "CHANNEL": "stable",
                    "GITHUB_OUTPUT": str(self.root / "published")}
        (self.root / "published").write_text("")
        return subprocess.run(["bash", "-c", shell_step("Publish release")], cwd=cwd,
                              env={**self.env, **defaults, **env}, capture_output=True, text=True, timeout=10)

    def publish(self, releases, expected=0, pins=None, reuse=None):
        self.state.write_text(json.dumps(releases))
        if reuse is not None:
            # A persistent runner's workspace: whatever the last publication left is still there.
            checkout = reuse
            temp = checkout / "temp"
            shutil.rmtree(temp)
            temp.mkdir()
        else:
            checkout = self.clone_checkout("publisher-" + str(len(list(self.root.glob('publisher-*')))))
            (checkout / "seed").write_text("fixture")
            self.git("add", "seed", cwd=checkout)
            self.git("commit", "--allow-empty", "-m", "fixture", cwd=checkout)
            (checkout / "scripts").mkdir()
            for file in ("release.py", "pi_engine.py"):
                shutil.copyfile(ROOT / "scripts" / file, checkout / "scripts" / file)
            for file in ("App/Info.plist", ".github/workflows/release.yml"):
                target = checkout / file
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(ROOT / file, target)
            (checkout / "Package.resolved").write_text(json.dumps({"pins": [self.pin] if pins is None else pins}))
            temp = checkout / "temp"
            temp.mkdir()
        self.checkout = checkout
        step = shell_step("Update appcasts")
        self.assertIn(self.limits[0], step)
        result = subprocess.run(["bash", "-c", step.replace(*self.limits)], cwd=checkout,
                                env={**self.env, "RUNNER_TEMP": str(temp)}, capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
        return result

    def test_the_newest_unpacked_archives_stay_and_the_rest_leave_the_startup_disk(self):
        cache = self.root / "Library" / "Caches" / "Sparkle_generate_appcast"
        for age in range(12):
            app = cache / f"archive{age}" / "Shepherd Nightly.app"
            app.mkdir(parents=True)
            os.utime(app.parent, (1_700_000_000 - age * 60,) * 2)
        self.git("init", str(self.root))
        for _ in range(2):  # a second run finds nothing more to drop
            subprocess.run(["bash", "-e", "-c", shell_step("Remove the Sparkle key and the publication scratch space")], cwd=self.root,
                           env={**self.env, "HOME": str(self.root), "RUNNER_TEMP": str(self.root)}, check=True, capture_output=True, timeout=10)
            self.assertEqual({entry.name for entry in cache.iterdir()}, {f"archive{age}" for age in range(8)})

    def test_a_persistent_workspace_publishes_again_over_the_last_publications_leftovers(self):
        releases = [{"tag": "v1.1.0-beta.1"}, {"tag": "v1.0.0"}]
        self.publish(releases)
        checkout = self.checkout
        self.assertTrue((checkout / "pages/.git").exists() and (checkout / "casts").is_dir())
        # The first publication was an orphan one, so its local gh-pages branch is a leftover too.
        self.assertIn("gh-pages", self.git("branch", "--list", "gh-pages", cwd=checkout))
        # The release Mac's checkout does not git clean, and a killed job runs no cleanup: the worktree,
        # the downloaded archives and the sparkle key are all still there.
        self.publish(releases + [{"tag": "v1.2.0"}], reuse=checkout)
        self.assertIn("v1.2.0", self.published_files()["appcast.xml"])
        # And a hosted-style cleaning checkout that deleted pages/ but left the worktree registered.
        shutil.rmtree(checkout / "pages")
        self.publish(releases + [{"tag": "v1.2.0"}, {"tag": "v1.3.0"}], reuse=checkout)
        self.assertIn("v1.3.0", self.published_files()["appcast.xml"])

    def feeds(self):
        return self.git("--git-dir", str(self.remote), "show", "gh-pages:appcast-beta.xml")

    def published_files(self):
        names = self.git("--git-dir", str(self.remote), "ls-tree", "--name-only", "gh-pages").splitlines()
        return {name: self.git("--git-dir", str(self.remote), "show", "gh-pages:" + name) for name in names}

    def calls(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def test_nightly_changes_preserve_main_feeds_and_skip_their_archives_and_deltas(self):
        main = [{"tag": "v1.1.0-beta.1"}, {"tag": "v1.0.0"}]
        night = {"tag": "nightly-202610010001", "asset": "Shepherd-Nightly.dmg"}
        self.publish([night] + main)
        before = self.published_files()
        self.log.write_text("")
        newer = {**night, "tag": "nightly-202610010002"}
        self.publish([newer, night] + main)
        after = self.published_files()
        for name in ("appcast.xml", "appcast-beta.xml", "appcast-rc.xml", "appcast-nightly.xml"):
            self.assertEqual(after[name], before[name], name)
        self.assertEqual([c for c in self.calls() if c[0] == "generate"], [["generate", "shepherd-nightly"]])
        downloads = [c[2] for c in self.calls() if c[:2] == ["release", "download"]]
        self.assertEqual(downloads, [newer["tag"], night["tag"]])
        uploads = [c for c in self.calls() if c[:2] == ["release", "upload"]]
        self.assertEqual(len(uploads), 1)
        self.assertEqual(uploads[0][2], newer["tag"])
        self.assertIn("Shepherd-Nightly2-1.delta", uploads[0][3])
        self.assertIn(newer["tag"] + "/Shepherd-Nightly2-1.delta", after["appcast-shepherd-nightly.xml"])
        self.log.write_text("")
        self.publish([newer, night] + main)
        self.assertEqual(self.published_files(), after)
        self.assertFalse(any(c[0] == "generate" or c[:2] in (["release", "download"], ["release", "upload"])
                             for c in self.calls()))

    def archive_downloads(self):
        return [c[2] for c in self.calls() if c[:2] == ["release", "download"] and "-O" in c and "shepherd-appcast.json" not in c]

    def test_the_release_macs_archive_cache_downloads_only_what_is_new_and_never_serves_a_stale_archive(self):
        self.env.update({"FAKE_REAL_ASSETS": "1", "APPCAST_ARCHIVE_CACHE": str(self.root / "archives")})
        first = {"tag": "nightly-202610010001", "asset": "Shepherd-Nightly.dmg"}
        second = {**first, "tag": "nightly-202610010002"}
        third = {**first, "tag": "nightly-202610010003"}
        self.publish([first])
        self.assertEqual(self.archive_downloads(), [first["tag"]])
        # A warm cache: the next run downloads only the release it has not seen.
        self.log.write_text("")
        self.publish([second, first])
        self.assertEqual(self.archive_downloads(), [second["tag"]])
        self.assertIn(second["tag"], self.published_files()["appcast-shepherd-nightly.xml"])
        self.assertIn(first["tag"], self.published_files()["appcast-shepherd-nightly.xml"])
        self.assertEqual(sorted(os.listdir(self.root / "archives")), [first["tag"], second["tag"]])
        # An archive replaced on GitHub (new asset id) or damaged on disk is downloaded again, and what
        # leaves the cache is exactly what the release asset says.
        self.log.write_text("")
        (self.root / "archives" / first["tag"] / "archive").write_bytes(b"x" * len(first["tag"]))
        self.publish([third, {**second, "assetID": "RA_kwDOFixture2"}, first])
        self.assertEqual(sorted(self.archive_downloads()), sorted([third["tag"], second["tag"], first["tag"]]))
        # A download that is not the release asset stops publication before any feed changes.
        before = self.published_files()
        self.publish([{**third, "tag": "nightly-202610010004", "downloads": "corrupt!"}, third, second, first], expected=1)
        self.assertEqual(self.published_files(), before)
        self.assertNotIn("nightly-202610010004", os.listdir(self.root / "archives"))
        # Releases that drop out of the snapshot leave the cache.
        self.publish([{**third, "tag": "nightly-202610010005"}, third])
        self.assertEqual(sorted(os.listdir(self.root / "archives")), ["nightly-202610010003", "nightly-202610010005"])

    def test_a_download_that_stalls_partway_is_killed_and_started_again(self):
        self.env["FAKE_REAL_ASSETS"] = "1"
        self.env["APPCAST_ARCHIVE_CACHE"] = str(self.root / "archives")
        night = {"tag": "nightly-202610010001", "asset": "Shepherd-Nightly.dmg", "stalls": True}
        self.limits = ("attempt 90,180,1200", "attempt 6,30")
        result = self.publish([night])
        self.assertIn("Attempt 1 of 2 did not finish in 6s", result.stderr)
        self.assertEqual(self.archive_downloads(), [night["tag"]] * 2)
        self.assertIn(night["tag"], self.published_files()["appcast-shepherd-nightly.xml"])
        # What was published and cached is the whole archive, not the part that arrived first.
        self.assertEqual((self.root / "archives" / night["tag"] / "archive").read_text(), night["tag"])

    def test_a_lost_answer_is_asked_for_again_and_its_first_half_never_used(self):
        self.env["FAKE_LOSE_ANSWERS"] = "1"
        result = self.publish([{"tag": "v1.1.0", "policy": {"version": 1, "tag": "v1.1.0", "eligible": True}}, {"tag": "v1.0.0"}])
        self.assertEqual(result.stderr.count("Attempt 1 of 3 failed (exit 1): gh release"), 3)
        self.assertIn("v1.1.0", self.published_files()["appcast.xml"])

    def test_a_download_that_keeps_failing_stops_publication_after_the_last_attempt(self):
        self.publish([{"tag": "v1.0.0"}])
        before = self.published_files()
        self.log.write_text("")
        self.publish([{"tag": "v1.1.0", "downloadFails": True}, {"tag": "v1.0.0"}], expected=23)
        self.assertEqual(self.archive_downloads(), ["v1.1.0"] * 3)
        self.assertEqual(self.published_files(), before)

    def test_without_the_cache_the_archives_download_as_before(self):
        releases = [{"tag": "nightly-202610010002", "asset": "Shepherd-Nightly.dmg"},
                    {"tag": "nightly-202610010001", "asset": "Shepherd-Nightly.dmg"}]
        self.publish(releases[1:])
        self.log.write_text("")
        self.publish(releases)
        self.assertEqual(self.archive_downloads(), ["nightly-202610010002", "nightly-202610010001"])
        self.assertFalse((self.root / "archives").exists())

    def test_unchanged_history_is_skipped_even_when_sparkle_truncates_items(self):
        releases = [{"tag": f"v1.{n}.0"} for n in range(5, 0, -1)]
        self.publish(releases)
        self.assertEqual(self.feeds().count("<item>"), 3)
        self.log.write_text("")
        self.publish(releases)
        self.assertFalse(any(c[0] == "generate" or c[:2] == ["release", "download"] for c in self.calls()))

    def test_coalesced_cross_channel_updates_and_archive_replacements_are_not_skipped(self):
        releases = [{"tag": "nightly-202610010001", "asset": "Shepherd-Nightly.dmg"}, {"tag": "v1.0.0"}]
        self.publish(releases)
        self.log.write_text("")
        # Trigger remains unrelated; a skipped beta publisher and a replaced stable asset
        # both need catching up, but unchanged Nightly output does not.
        self.publish([{"tag": "v1.1.0-beta.1"}, releases[0], {"tag": "v1.0.0", "assetID": "RA_kwDOFixture2"}])
        self.assertEqual([c for c in self.calls() if c[0] == "generate"],
                         [["generate", "stable"], ["generate", "beta"]])
        self.assertIn("v1.1.0-beta.1", self.feeds())

    def test_ineligible_removal_regenerates_empty_feeds_and_malformed_unchanged_policy_fails(self):
        self.publish([{"tag": "v1.0.0"}])
        before = self.published_files()
        for extra in ({"policy": {"eligible": True}}, {"assetID": 1}, {"assetID": ""}, {"assetID": {"unexpected": True}}):
            self.publish([{"tag": "v1.0.0", **extra}], expected=1)
            self.assertEqual(self.published_files(), before)
        self.publish([{"tag": "v1.0.0", "policy": {"version": 1, "tag": "v1.0.0", "eligible": False}}])
        self.assertNotIn("v1.0.0", self.feeds())

    def test_missing_alias_or_checkpoint_and_edited_feed_are_rebuilt(self):
        releases = [{"tag": "v1.0.0"}]
        self.publish(releases)
        for file, replacement, expected in [
                ("appcast-rc.xml", None, [["generate", "beta"]]),
                ("appcast-beta.xml", "not xml", [["generate", "beta"]]),
                ("appcast-inputs.json", None, [["generate", "stable"], ["generate", "beta"]])]:
            with self.subTest(file=file):
                checkout = self.clone_checkout("editor-" + file, "--branch", "gh-pages")
                if replacement is None:
                    (checkout / file).unlink()
                else:
                    (checkout / file).write_text(replacement)
                self.git("add", file, cwd=checkout)
                self.git("commit", "-m", "fixture missing or edited output", cwd=checkout)
                self.git("push", "origin", "HEAD:gh-pages", cwd=checkout)
                self.log.write_text("")
                self.publish(releases)
                self.assertEqual([c for c in self.calls() if c[0] == "generate"], expected)
                self.assertIn("v1.0.0", self.published_files()["appcast-rc.xml"])

    def test_generation_failure_preserves_all_feeds_and_input_record(self):
        self.publish([{"tag": "v1.0.0"}])
        before = self.published_files()
        self.env['FAKE_GENERATE_FAIL'] = 'beta'
        self.publish([{"tag": "v1.1.0"}, {"tag": "v1.0.0"}], expected=23)
        self.assertEqual(self.published_files(), before)

    def test_coalesced_publisher_regenerates_all_completed_tagged_releases(self):
        # These are successive owners of the workflow's single publication slot. Waiting
        # triggers may be replaced, but neither owner's tag limits its input snapshot.
        self.publish([{"tag": "v1.0.0"}])
        self.publish([{"tag": "v1.2.0-beta.1"}, {"tag": "v1.1.0"}, {"tag": "v1.0.0"},
                      {"tag": "v2.0.0", "draft": True}])
        xml = self.feeds()
        for tag in ("v1.0.0", "v1.1.0", "v1.2.0-beta.1"):
            self.assertIn(tag, xml)
        self.assertNotIn("v2.0.0", xml)

    def test_publisher_takes_its_release_snapshot_after_entering_its_job(self):
        gate = self.root / 'gate'
        gate.mkdir()
        self.env['FAKE_GATE'] = str(gate)
        failures = []
        def run():
            try:
                self.publish([{'tag': 'v1.0.0'}])
            except BaseException as error:
                failures.append(error)
        worker = threading.Thread(target=run)
        worker.start()
        try:
            deadline = time.monotonic() + 5
            while not (gate / 'entered').exists():
                if time.monotonic() > deadline:
                    self.fail('publisher never entered its setup gate')
                time.sleep(0.01)
            # Another tagged build completes while the admitted publisher prepares its tools.
            self.state.write_text(json.dumps([{'tag': 'v1.1.0'}, {'tag': 'v1.0.0'}]))
        finally:
            (gate / 'released').touch()
            worker.join(timeout=90)
        self.assertFalse(worker.is_alive())
        if failures:
            raise failures[0]
        self.assertIn('v1.1.0', self.feeds())
        self.assertIn('v1.0.0', self.feeds())

    def test_tool_acquisition_failures_never_publish_or_prune(self):
        self.publish([{"tag": "v1.0.0"}])
        before = self.feeds()
        releases = [{"tag": f"nightly-20261001000{n}", "asset": "Shepherd-Nightly.dmg"} for n in range(6, 0, -1)]
        for flag, status in (("FAKE_MANIFEST_FAIL", 23), ("FAKE_RESOLVE_FAIL", 23), ("FAKE_TOOL_MISSING", 1)):
            with self.subTest(flag=flag):
                self.env[flag] = "1"
                self.publish(releases, expected=status)
                self.env.pop(flag)
                self.assertEqual(self.feeds(), before)
                self.assertEqual(json.loads(self.state.read_text()), releases)
        for pins in ([], [self.pin, self.pin], [{"identity": "sparkle", "state": {"revision": "../floating"}}]):
            with self.subTest(pins=pins):
                self.publish(releases, expected=1, pins=pins)
                self.assertEqual(self.feeds(), before)
                self.assertEqual(json.loads(self.state.read_text()), releases)

    def test_release_upload_is_draft_first_and_records_signing_eligibility(self):
        # The release Mac publishes from the run's own package directory; a hosted run from the workspace root.
        for package in (".", ".build/release-packages/10-1"):
            directory = self.root / package
            directory.mkdir(parents=True, exist_ok=True)
            (directory / "Shepherd.dmg").write_bytes(b"fixture archive")
            for identity, eligible in [("-", False), ("", False), ("Developer ID Application: Fixture", True)]:
                with self.subTest(package=package, identity=identity):
                    self.state.write_text("[]")
                    (directory / "shepherd-appcast.json").write_text(json.dumps(
                        {"version": 1, "tag": "v1.1.0", "eligible": eligible}))
                    result = self.publish_release(self.root, SIGNING_IDENTITY=identity, TAG="v1.1.0",
                                                  DMG="Shepherd.dmg", PACKAGE_DIR=package)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(json.loads(self.state.read_text()), [{"tag": "v1.1.0", "draft": False,
                        "policy": {"version": 1, "tag": "v1.1.0", "eligible": eligible}}])
                    calls = [json.loads(line) for line in self.log.read_text().splitlines()]
                    self.assertIn("--draft", calls[-2])
                    self.assertEqual(calls[-1], ["release", "edit", "v1.1.0", "--draft=false"])
                    self.assertEqual((self.root / "published").read_text(), "published=true\n")

    def test_a_nightly_tag_is_pushed_even_when_an_earlier_attempt_left_it_in_the_persistent_checkout(self):
        directory = self.root / "package"
        directory.mkdir()
        (directory / "Shepherd-Nightly.dmg").write_bytes(b"fixture archive")
        (directory / "shepherd-appcast.json").write_text(json.dumps({"version": 1, "tag": "nightly-1", "eligible": True}))
        checkout = self.clone_checkout("checkout")
        self.git("commit", "--allow-empty", "-m", "fixture", cwd=checkout)
        self.git("tag", "nightly-1", cwd=checkout)  # left by a failed earlier attempt, never pushed
        self.state.write_text("[]")
        result = self.publish_release(checkout, TAG="nightly-1", PRERELEASE="true", CHANNEL="nightly",
                                      DMG="Shepherd-Nightly.dmg", PACKAGE_DIR=str(directory))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("nightly-1", self.git("--git-dir", str(self.remote), "tag", "--list"))

    def test_a_refused_nightly_tag_stands_down_only_when_nightly_moved_on(self):
        directory = self.root / "package"
        directory.mkdir()
        (directory / "Shepherd-Nightly.dmg").write_bytes(b"fixture archive")
        (directory / "shepherd-appcast.json").write_text(json.dumps({"version": 1, "tag": "nightly-1", "eligible": True}))
        # GitHub refuses the workflow token a tag on a commit whose workflow files no branch still holds.
        hook = self.remote / "hooks/pre-receive"
        hook.write_text("#!/bin/sh\ngrep -q refs/tags/ && { echo 'refusing to allow a GitHub App to create or update workflow' >&2; exit 1; }\nexit 0\n")
        hook.chmod(0o700)
        checkout = self.clone_checkout("checkout")
        self.git("commit", "--allow-empty", "-m", "built", cwd=checkout)
        built = self.git("rev-parse", "HEAD", cwd=checkout).strip()
        self.git("push", "origin", "HEAD:refs/heads/nightly", cwd=checkout)

        def run():
            self.state.write_text("[]")
            return self.publish_release(checkout, TAG="nightly-1", PRERELEASE="true", CHANNEL="nightly",
                                        DMG="Shepherd-Nightly.dmg", PACKAGE_DIR=str(directory), SOURCE_SHA=built)

        # Refused while this run's commit is still nightly's tip: a real failure.
        result = run()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertFalse(self.log.exists(), "a refused tag never creates a release")
        # A newer push to nightly superseded the build: stand down, leaving it to the newer run.
        self.git("commit", "--allow-empty", "-m", "newer", cwd=checkout)
        self.git("push", "origin", "HEAD:refs/heads/nightly", cwd=checkout)
        self.git("reset", "--hard", built, cwd=checkout)
        result = run()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("::notice::nightly moved on", result.stdout)
        self.assertFalse(self.log.exists(), "a superseded run creates no release")
        self.assertEqual((self.root / "published").read_text(), "", "there is nothing to attach dSYMs to")

    def test_a_missing_required_archive_never_publishes_a_release(self):
        self.state.write_text("[]")
        (self.root / "shepherd-appcast.json").write_text(json.dumps(
            {"version": 1, "tag": "v1.1.0", "eligible": True}))
        result = self.publish_release(self.root, SIGNING_IDENTITY="Developer ID Application: Fixture",
                                      TAG="v1.1.0", DMG="missing.dmg", PACKAGE_DIR=".")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(json.loads(self.state.read_text()), [])
        self.assertFalse(self.log.exists(), "missing package must stop before any GitHub mutation")

    def test_new_ad_hoc_is_excluded_from_every_future_regeneration(self):
        self.publish([{"tag": "v1.1.0", "policy": {"version": 1, "tag": "v1.1.0", "eligible": False}},
                      {"tag": "v1.0.0"}])
        self.assertNotIn("v1.1.0", self.feeds())
        self.assertIn("v1.0.0", self.feeds())

    def test_bad_present_policy_or_download_never_overwrites_feeds(self):
        self.publish([{"tag": "v1.0.0"}])
        before = self.feeds()
        for extra in ({"policy": {"eligible": True}},
                      {"policy": {"version": True, "tag": "v1.1.0", "eligible": True}},
                      {"policy": {"version": 1, "tag": "wrong", "eligible": True}},
                      {"policy": {"version": 1, "tag": "v1.1.0", "eligible": "true"}}, {"downloadFails": True}):
            with self.subTest(extra=extra):
                self.publish([{"tag": "v1.1.0", **extra}, {"tag": "v1.0.0"}], expected=1 if 'policy' in extra else 23)
                self.assertEqual(self.feeds(), before)

    def test_pruning_happens_only_after_success_and_never_names_a_draft(self):
        releases = [{"tag": f"nightly-20261001000{n}", "asset": "Shepherd-Nightly.dmg"} for n in range(6, 0, -1)]
        releases.insert(0, {"tag": "nightly-draft", "draft": True})
        self.publish(releases)
        remaining = [r['tag'] for r in json.loads(self.state.read_text())]
        self.assertEqual(remaining, ["nightly-draft", "nightly-202610010006", "nightly-202610010005", "nightly-202610010004", "nightly-202610010003"])
        xml = self.git("--git-dir", str(self.remote), "show", "gh-pages:appcast-shepherd-nightly.xml")
        self.assertNotIn("nightly-202610010002", xml)
        self.assertIn("nightly-202610010006", xml)

    def test_push_failure_never_prunes_and_the_next_owner_reads_fresh_releases(self):
        self.publish([{"tag": "v1.0.0"}])
        before = self.feeds()
        hook = self.remote / "hooks/pre-receive"
        hook.write_text("#!/bin/sh\nexit 1\n")
        hook.chmod(0o700)
        releases = [{"tag": f"nightly-20261001000{n}", "asset": "Shepherd-Nightly.dmg"} for n in range(6, 0, -1)]
        self.publish(releases + [{"tag": "v1.1.0"}, {"tag": "v1.0.0"}], expected=1)
        self.assertEqual(len(json.loads(self.state.read_text())), 8)
        self.assertEqual(self.feeds(), before)
        hook.unlink()
        self.publish(releases + [{"tag": "v1.2.0"}, {"tag": "v1.1.0"}, {"tag": "v1.0.0"}])
        for tag in ("v1.2.0", "v1.1.0", "v1.0.0"):
            self.assertIn(tag, self.feeds())

    def test_missing_sparkle_key_skips_publication_and_pruning(self):
        self.env['SPARKLE_PRIVATE_KEY'] = ''
        self.publish([{"tag": "v1.0.0"}])
        self.assertFalse(self.log.exists())
        self.assertEqual(list((self.remote / 'refs/heads').iterdir()), [])

    def test_only_publication_uses_the_shared_replaceable_slot(self):
        top = re.search(r'^concurrency:\n((?:  .*\n)+)', WORKFLOW, re.M).group(1)
        self.assertIn('github.ref', top)
        self.assertRegex(WORKFLOW, r"(?m)^concurrency:\n  group: release-\$\{\{ github\.ref \}\}.*\n  cancel-in-progress: false\n")
        # No other job takes the appcast slot or the release's own group.
        self.assertEqual(WORKFLOW.count("group: appcast-publication"), 2)
        job = WORKFLOW.split('  publish-appcasts:\n')[1].split('  testflight:\n')[0]
        self.assertIn('needs: [plan, release]', job)
        self.assertIn('group: appcast-publication', job)
        self.assertIn('cancel-in-progress: false', job)
        self.assertIn('timeout-minutes: 45', job)
        self.assertIn('gh release list --limit 100 --exclude-drafts', job)
        build = WORKFLOW.split('  release:\n')[1].split('  publish-appcasts:\n')[0]
        self.assertNotIn('appcast-publication', build)
        self.assertNotIn('gh release delete', build)


if __name__ == '__main__':
    unittest.main()
