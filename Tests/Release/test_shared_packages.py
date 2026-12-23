"""scripts/shared_packages.py gives a new worktree another one's Swift packages, or leaves it exactly as it was.

A wrong or half copy would build against other versions than the pinned ones.
"""
import hermetic_env  # noqa: F401  (must stay first: scrubs ambient SHEPHERD_*/PI_*)
import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import machine_queue
import shared_packages


@unittest.skipUnless(sys.platform == "darwin", "it clones with APFS")
class SharedPackagesTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.base = Path(folder.name).resolve()
        self.donor = self.base / "primary"
        self.donor.mkdir()
        self.git("init", "-q")
        (self.donor / ".gitignore").write_text(".build/\n")
        (self.donor / "Package.resolved").write_text(json.dumps({"pins": [{"identity": "atlas", "state": {"revision": "a1"}}]}))
        self.git("add", ".")
        self.git("-c", "user.name=Atlas", "-c", "user.email=atlas@example.com", "-c", "commit.gpgsign=false", "commit", "-qm", "first")
        self.here = self.base / "here"
        self.git("worktree", "add", "-q", "-b", "here", str(self.here))
        self.fill(self.donor)
        patcher = patch.object(shared_packages, "ROOT", self.here)
        patcher.start()
        self.addCleanup(patcher.stop)

    def git(self, *arguments):
        subprocess.run(["git", *arguments], cwd=self.donor, check=True, capture_output=True)

    def fill(self, worktree, revision="a1"):
        build = worktree / ".build"
        for name, text in (("checkouts/Atlas/Package.swift", "atlas"), ("repositories/Atlas-1/HEAD", "ref"),
                           ("artifacts/sentry/Sentry.xcframework/Info.plist", "binary"),
                           ("checkouts/Atlas/.git/objects/info/alternates", f"{build}/repositories/Atlas-1/objects\n")):
            (build / name).parent.mkdir(parents=True, exist_ok=True)
            (build / name).unlink(missing_ok=True)
            (build / name).write_text(text)
        (build / "checkouts/Atlas/.git/objects/info/alternates").chmod(0o444)
        (build / "workspace-state.json").write_text(json.dumps({"version": 7, "object": {
            "artifacts": [{"path": f"{build}/artifacts/sentry/Sentry.xcframework", "packageRef": {"location": f"{worktree}/Vendor/Sentry"}}],
            "dependencies": [
                {"packageRef": {"identity": "atlas", "location": "https://example.com/atlas"}, "subpath": "Atlas",
                 "state": {"name": "sourceControlCheckout", "checkoutState": {"revision": revision}}},
                {"packageRef": {"identity": "sentry", "location": f"{worktree}/Vendor/Sentry"}, "state": {"name": "fileSystem"}, "subpath": "sentry"},
                {"packageRef": {"identity": "primary", "location": str(worktree)}, "state": {"name": "fileSystem"}, "subpath": "primary"}]}}))

    def share(self):
        self.output = io.StringIO()
        with contextlib.redirect_stdout(self.output):
            return shared_packages.share()

    def assert_untouched(self):
        self.assertIsNone(self.share())
        build = self.here / ".build"
        self.assertEqual(list(build.iterdir()) if build.exists() else [], [])

    def test_a_new_worktree_gets_every_package_under_its_own_paths(self):
        self.assertEqual(self.share(), self.donor)
        build = self.here / ".build"
        self.assertEqual(sorted(path.name for path in build.iterdir()), ["artifacts", "checkouts", "repositories", "workspace-state.json"])
        self.assertEqual((build / "artifacts/sentry/Sentry.xcframework/Info.plist").read_text(), "binary")
        self.assertEqual((build / "checkouts/Atlas/.git/objects/info/alternates").read_text(), f"{build}/repositories/Atlas-1/objects\n")
        text = (build / "workspace-state.json").read_text()
        self.assertNotIn(str(self.donor), text)
        self.assertEqual([d["packageRef"]["identity"] for d in json.loads(text)["object"]["dependencies"]], ["atlas", "sentry"])
        self.assertIn(str(self.donor), (self.donor / ".build/checkouts/Atlas/.git/objects/info/alternates").read_text())

    def test_a_worktree_that_has_packages_keeps_them(self):
        (self.here / ".build/checkouts").mkdir(parents=True)
        self.assertIsNone(self.share())
        self.assertEqual([path.name for path in (self.here / ".build").iterdir()], ["checkouts"])

    def test_nothing_is_copied_from_a_worktree_with_other_versions_or_missing_files(self):
        for name, spoil in (("another version", lambda build: self.fill(self.donor, "b2")),
                            ("no checkout", lambda build: (build / "checkouts/Atlas").rename(build / "gone")),
                            ("no binary", lambda build: (build / "artifacts/sentry/Sentry.xcframework").rename(build / "gone")),
                            ("no repositories", lambda build: (build / "repositories").rename(build / "gone")),
                            ("an unreadable state", lambda build: (build / "workspace-state.json").write_text("{"))):
            with self.subTest(name), tempfile.TemporaryDirectory() as kept:
                spoil(self.donor / ".build")
                self.assert_untouched()
                (self.donor / ".build").rename(Path(kept) / "spoiled")
                self.fill(self.donor)

    def test_the_next_worktree_is_asked_when_the_first_does_not_fit(self):
        other = self.base / "other"
        self.git("worktree", "add", "-q", "-b", "other", str(other))
        self.fill(self.donor, "b2")
        self.fill(other)
        self.assertEqual(self.share(), other)

    def test_a_worktree_that_is_building_is_left_alone(self):
        with patch.object(shared_packages.build_storage, "is_building", return_value=True):
            self.assert_untouched()

    def test_a_copy_that_changed_on_the_way_or_failed_leaves_nothing_behind(self):
        real = subprocess.run

        def changed(command, **options):
            if command[0] == "/bin/cp" and command[2].endswith("artifacts"):
                self.fill(self.donor, "b2")
            return real(command, **options)

        def failed(command, **options):
            if command[0] == "/bin/cp" and command[2].endswith("artifacts"):
                raise subprocess.CalledProcessError(1, command)
            return real(command, **options)

        for run in (failed, changed):
            with self.subTest(run.__name__), patch.object(shared_packages.subprocess, "run", run):
                self.assert_untouched()

    def test_a_queued_build_starts_with_the_packages_and_a_simulator_run_does_not_copy_them(self):
        with tempfile.TemporaryDirectory() as queue, patch.dict(os.environ, SHEPHERD_QUEUE_DIR=queue), \
                patch.object(machine_queue, "short_of_memory", return_value=False), patch.object(machine_queue, "shut_down_leftovers"), \
                contextlib.redirect_stdout(io.StringIO()):
            there = ["test", "-f", str(self.here / ".build/workspace-state.json")]
            self.assertEqual(machine_queue.main(["run", "simulator", "--", *there]), 1)
            self.assertEqual(machine_queue.main(["run", "build", "--", *there]), 0)


if __name__ == "__main__":
    unittest.main()
