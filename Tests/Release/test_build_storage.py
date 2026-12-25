"""scripts/build_storage.py removes only rebuildable output, only from idle worktrees, only when disk space is low.

It deletes from other people's checkouts, so every reason to leave one alone has a case here.
"""
import hermetic_env  # noqa: F401  (must stay first: scrubs ambient SHEPHERD_*/PI_*)
import contextlib
import fcntl
import io
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import build_storage


class BuildStorageTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.base = Path(folder.name).resolve()
        self.primary = self.base / "primary"
        self.primary.mkdir()
        self.git("init", "-q")
        (self.primary / ".gitignore").write_text(".build/\n")
        (self.primary / "Atlas.swift").write_text("let one = 1")
        self.git("add", ".")
        self.git("-c", "user.name=Atlas", "-c", "user.email=atlas@example.com", "-c", "commit.gpgsign=false", "commit", "-qm", "first")
        self.here, self.old, self.older = (self.worktree(name) for name in ("here", "old", "older"))
        patcher = patch.object(build_storage, "ROOT", self.here)
        patcher.start()
        self.addCleanup(patcher.stop)
        for path, hours in ((self.primary, 90), (self.here, 80), (self.old, 5), (self.older, 9)):
            self.output(path)
            self.age(path, hours)

    def git(self, *arguments, cwd=None):
        subprocess.run(["git", *arguments], cwd=cwd or self.primary, check=True, capture_output=True)

    def worktree(self, name):
        self.git("worktree", "add", "-q", "-b", name, str(self.base / name))
        return self.base / name

    def output(self, worktree):
        for name in ("out/Products/App", "ios-dd/info.plist", "ios-dd/Build/App.o", "artifacts/Atlas.zip", "logs/run.log",
                     "workspace-state.json", "shots/home.png"):
            path = worktree / ".build" / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("fixture")

    def age(self, worktree, hours):
        then = time.time() - hours * 3600
        folders = [worktree] if worktree == self.primary else [worktree, self.primary / ".git/worktrees" / worktree.name]
        for folder in folders:
            for path in [folder, *folder.rglob("*")]:
                os.utime(path, (then, then), follow_symlinks=False)

    def removed(self, free=lambda: 1, opened=lambda: {b"/usr/lib"}, **options):
        with contextlib.redirect_stdout(io.StringIO()):
            folders = build_storage.make_room(free=free, opened=opened, **options)
        return [str(folder.relative_to(self.base)) for folder in folders]

    def test_removes_only_build_output_from_idle_worktrees_oldest_first(self):
        self.assertEqual([name.split("/")[0] for name in self.removed()], ["older", "older", "old", "old"])
        for worktree in (self.old, self.older):
            self.assertEqual(sorted(path.name for path in (worktree / ".build").iterdir()), ["artifacts", "logs", "shots", "workspace-state.json"])
            self.assertTrue((worktree / "Atlas.swift").exists())
        for worktree in (self.primary, self.here):
            self.assertTrue((worktree / ".build/out/Products/App").exists() and (worktree / ".build/ios-dd/Build/App.o").exists())

    def test_does_nothing_with_enough_space_and_stops_once_there_is(self):
        self.assertEqual(self.removed(free=lambda: build_storage.FLOOR), [])
        enough = iter([1, 1, build_storage.FLOOR])
        self.assertEqual({name.split("/")[0] for name in self.removed(free=lambda: next(enough))}, {"older"})

    def test_a_dry_run_lists_and_keeps_everything(self):
        self.assertEqual(len(self.removed(dry_run=True)), 4)
        self.assertTrue((self.older / ".build/out/Products/App").exists())

    def test_leaves_a_worktree_alone_while_anything_says_it_is_in_use(self):
        building, other = (subprocess.Popen([name, "600"], executable="/bin/sleep") for name in ("swift-build", "atlas"))
        for process in (building, other):
            self.addCleanup(process.wait)
            self.addCleanup(process.kill)
            while not subprocess.check_output(["ps", "-p", str(process.pid), "-o", "args="]).startswith(process.args[0].encode()):
                self.assertIsNone(process.poll())  # Linux can list a new process before its arguments are there
        for process, expected in ((building.pid, {"older"}), (other.pid, {"old", "older"}), (10 ** 30, {"old", "older"})):
            (self.old / ".build/.lock").write_text(str(process))
            self.age(self.old, 5)
            self.assertEqual({name.split("/")[0] for name in self.removed(dry_run=True)}, expected, "building")
        with (self.old / build_storage.IN_USE).open("w") as held:
            fcntl.flock(held, fcntl.LOCK_SH)
            self.age(self.old, 5)
            self.assertEqual({name.split("/")[0] for name in self.removed(dry_run=True)}, {"older"}, "check.py runs or waits")
        for name in (".build/ios-dd/Build/App.o", ".build/ios-dd", ".BUILD/OUT/Products"):
            running = os.fsencode(self.old / name)
            self.assertEqual({entry.split("/")[0] for entry in self.removed(dry_run=True, opened=lambda: {running})}, {"older"}, name)
        beside = {os.fsencode(self.old / name) for name in (".build", ".build/logs/run.log")}
        self.assertEqual(len(self.removed(dry_run=True, opened=lambda: beside)), 4, "open, but not build output")
        for name in ("Atlas.swift", "New.swift", ".build/out/Products/App2"):
            with self.subTest(recent=name):
                (self.old / name).write_text("let one = 2")
                self.assertEqual({entry.split("/")[0] for entry in self.removed(dry_run=True)}, {"older"})
                self.age(self.old, 5)
        self.git("worktree", "lock", str(self.old))
        self.assertEqual({name.split("/")[0] for name in self.removed()}, {"older"}, "locked")

    def test_looks_again_right_before_each_worktree(self):
        def someone_starts_work():  # while the open files of the first worktree are listed
            (self.old / "Atlas.swift").write_text("let one = 2")
            return {b"/usr/lib"}
        self.assertEqual({name.split("/")[0] for name in self.removed(opened=someone_starts_work)}, {"older"})
        self.assertTrue((self.old / ".build/out/Products/App").exists())

    def test_sees_work_that_starts_while_open_files_are_listed(self):
        def someone_starts_here():
            for worktree in (self.old, self.older):
                (worktree / "Atlas.swift").write_text("let one = 2")
            return {b"/usr/lib"}
        self.assertEqual(self.removed(opened=someone_starts_here), [])

    def test_finishes_what_a_stopped_run_left(self):
        (self.older / ".build/out").rename(self.older / ".build/removing-out-123")
        self.age(self.older, 9)
        self.assertIn("older/.build/removing-out-123", self.removed())
        self.assertFalse((self.older / ".build/removing-out-123").exists())

    def test_one_broken_worktree_does_not_stop_the_others(self):
        (self.primary / ".git/worktrees/older/index").write_bytes(b"broken")
        self.age(self.older, 9)
        self.assertEqual({name.split("/")[0] for name in self.removed()}, {"old"})
        self.assertTrue((self.older / ".build/out/Products/App").exists())

    def test_leaves_folders_that_are_not_a_build_tools_own(self):
        out = self.old / ".build/out"
        (out / "Products").rename(out / "Notes")
        (self.old / ".build/ios-dd/info.plist").unlink()
        outside = self.base / "outside"
        (self.older / ".build/out").rename(outside)
        (self.older / ".build/out").symlink_to(outside)
        self.git("add", "-f", ".build/ios-dd/Build/App.o", cwd=self.older)
        for worktree, hours in ((self.old, 5), (self.older, 9)):
            self.age(worktree, hours)
        self.assertEqual(self.removed(), [])
        self.assertTrue((outside / "Products/App").exists())

    def test_removes_nothing_when_open_files_cannot_be_listed(self):
        def fail():
            raise RuntimeError("no answer")
        self.assertEqual(self.removed(opened=fail), [])
        self.assertTrue((self.older / ".build/out/Products/App").exists())


if __name__ == "__main__":
    unittest.main()
