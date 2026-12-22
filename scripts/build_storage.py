#!/usr/bin/env python3
"""Free disk space by removing build output from this repository's idle worktrees.

    build_storage.py [--dry-run] [--floor GB]

Does nothing while at least 40 GB is free. Below that, it takes linked worktrees, the longest idle first, and
removes their build output until 40 GB is free again. `scripts/check.py` runs it before each build.

It removes only what a build makes again: `.build/out` (SwiftPM) and Xcode derived data folders inside `.build`,
with the package checkouts and Xcode logs in them. SwiftPM's own downloads, the staged engine, screenshots and source
stay. It never touches the primary checkout, the worktree it runs from, a locked worktree, one used in the last
2 hours, one that is building, or output that a process has open. When it can't tell, it removes nothing.
"""
import argparse
import contextlib
import fcntl
import os
from pathlib import Path
import re
import shutil
import subprocess
import time

ROOT = Path(__file__).resolve().parents[1]
FLOOR = 40
IDLE = 2 * 3600
IN_USE = ".build/in-use.lock"  # check.py shares this lock while it runs or waits
REMOVING = re.compile(r"removing-.+-\d+")  # output renamed by a run that was stopped before it finished deleting


def git(*arguments, cwd):
    """A Git hook exports GIT_DIR, which would name another checkout than `cwd`."""
    environment = {name: value for name, value in os.environ.items() if not name.startswith("GIT_")}
    return subprocess.run(["git", "--no-optional-locks", *arguments], cwd=cwd, env=environment, capture_output=True, check=True, timeout=60).stdout


def free_gb():
    return shutil.disk_usage(ROOT).free / 1e9


def linked_worktrees():
    """This repository's worktrees, without the primary checkout, which git lists first."""
    found = []
    for entry in git("worktree", "list", "--porcelain", "-z", cwd=ROOT).split(b"\0\0")[1:]:
        fields = entry.split(b"\0")
        path = Path(os.fsdecode(fields[0].removeprefix(b"worktree ")))
        kept = any(field.split(b" ")[0] in (b"locked", b"prunable") for field in fields)
        if fields[0].startswith(b"worktree ") and not kept and path.is_dir():
            found.append(path.resolve())
    return found


def is_folder(path):
    return path.is_dir() and not path.is_symlink()


def build_output(worktree):
    """SwiftPM's output folder, Xcode derived data and leftovers, each recognised by its layout, never through a link."""
    build = worktree / ".build"
    if not is_folder(build):
        return []
    folders = [folder for folder in build.iterdir() if is_folder(folder) and (
        REMOVING.fullmatch(folder.name)
        or (folder.name == "out" and (is_folder(folder / "Products") or is_folder(folder / "Intermediates.noindex")))
        or ((folder / "info.plist").is_file() and is_folder(folder / "Build")))]
    names = [f".build/{folder.name}" for folder in folders]
    if not names or git("ls-files", "-z", "--", *names, cwd=worktree):
        return []
    return folders


def last_used(worktree, folders):
    """The latest edit, git command or build in a worktree."""
    folder = Path(os.fsdecode(git("rev-parse", "--absolute-git-dir", cwd=worktree).strip()))
    paths = [folder / "index", folder / "HEAD", folder / "logs/HEAD", worktree / ".build", *(worktree / ".build").iterdir()]
    for output in folders:
        paths += [output, *output.iterdir()]
    paths += [worktree / os.fsdecode(name) for name in git("ls-files", "-z", "-co", "--exclude-standard", cwd=worktree).split(b"\0") if name]
    return max(path.lstat().st_mtime for path in paths if os.path.lexists(path))


def open_paths():
    """Every path this user's processes have open or run from. A RuntimeError, when lsof can't answer, stops the cleanup."""
    command = ["/usr/sbin/lsof", "-nP", "-w", "-F0n", "-u", str(os.getuid())]
    try:
        result = subprocess.run(command, capture_output=True, timeout=120, env={**os.environ, "LC_ALL": "en_US.UTF-8"})
    except (OSError, subprocess.SubprocessError) as error:
        raise RuntimeError(f"can't list open files: {error}") from error
    paths = {field[1:] for line in result.stdout.split(b"\n") for field in line.split(b"\0") if field.startswith(b"n/")}
    if not paths or result.returncode < 0:
        raise RuntimeError("can't list open files: lsof stopped early")
    return paths


def is_open(folders, paths):
    """Letter case is ignored: git and lsof can spell one folder differently."""
    inside = tuple(os.fsencode(folder).lower() + b"/" for folder in folders)
    return any((path.lower() + b"/").startswith(inside) for path in paths)


def is_building(worktree):
    """SwiftPM leaves the process ID of its latest run in `.build/.lock`, which another program may have by now."""
    try:
        process = int((worktree / ".build/.lock").read_text())
    except (FileNotFoundError, ValueError):
        return False
    return b"swift" in subprocess.run(["ps", "-p", str(process), "-o", "command="], capture_output=True, timeout=60).stdout


@contextlib.contextmanager
def claim(worktree):
    """Yields whether no `check.py` runs or waits there. One that starts meanwhile waits until the delete is done."""
    try:
        lock = (worktree / IN_USE).open()
    except FileNotFoundError:
        lock = contextlib.nullcontext()
    with lock as file:
        try:
            if file:
                fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            unused = True
        except BlockingIOError:
            unused = False
        yield unused


@contextlib.contextmanager
def skipping_trouble(worktree):
    """A broken index, or an agent removing its worktree right now, must not stop the cleanup of the others."""
    try:
        yield
    except (OSError, subprocess.SubprocessError) as error:
        print(f"Left the rest of {worktree} alone: {error}", flush=True)


def make_room(floor=FLOOR, dry_run=False, free=free_gb, opened=open_paths):
    """Returns the folders removed, or that a dry run would remove. Never raises: a build must go on without it."""
    removed = []
    try:
        if free() >= floor:
            return removed
        candidates = []
        for worktree in linked_worktrees():
            with skipping_trouble(worktree):
                if not worktree.samefile(ROOT) and (folders := build_output(worktree)):
                    candidates.append((last_used(worktree, folders), worktree))
        for used, worktree in sorted(candidates):
            if time.time() - used < IDLE or free() >= floor:
                break
            # Everything is asked again here, the slow question first, so that little time passes before the delete.
            paths = opened()
            with skipping_trouble(worktree), claim(worktree) as unused:
                folders = build_output(worktree)
                if not unused or not folders or is_open(folders, paths) or is_building(worktree) \
                        or time.time() - last_used(worktree, folders) < IDLE:
                    continue
                for folder in folders:
                    if not dry_run:
                        remove(folder)
                    removed.append(folder)
    except (OSError, subprocess.SubprocessError, RuntimeError) as error:
        print(f"Didn't finish freeing disk space: {error}", flush=True)
    return removed


def remove(folder):
    # Renamed first, so a build that starts now sees no output rather than half of it.
    if not REMOVING.fullmatch(folder.name):
        folder = folder.rename(folder.with_name(f"removing-{folder.name}-{os.getpid()}"))
    shutil.rmtree(folder)


def report(removed, before, dry_run=False):
    if removed:
        print(f"Low disk space ({before:.0f} GB free): {'would remove' if dry_run else 'removed'} build output from idle worktrees")
        for folder in removed:
            print(f"  {folder}")
        if not dry_run:
            print(f"  now {free_gb():.0f} GB free", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--dry-run", action="store_true", help="list what every idle worktree would lose, and remove nothing")
    parser.add_argument("--floor", type=float, default=FLOOR, help="GB to keep free (default %(default)s)")
    args = parser.parse_args()
    before = free_gb()
    removed = make_room(args.floor, args.dry_run)
    report(removed, before, args.dry_run)
    if not removed:
        print(f"{before:.0f} GB free: nothing to remove")


if __name__ == "__main__":
    main()
