#!/usr/bin/env python3
"""Free disk space by removing build output from this repository's idle worktrees.

    build_storage.py [--dry-run] [--floor GB]

Does nothing while at least 40 GB is free. Below that, it takes linked worktrees, the longest idle first, and
removes their build output until 40 GB is free again. `scripts/check.py` runs it before each build.

It removes only what a build makes again: `.build/out` (SwiftPM) and Xcode derived data folders inside `.build`.
Package downloads, the staged engine, logs, screenshots and source stay. It never touches the primary checkout,
the worktree it runs from, a locked worktree, one used in the last 2 hours, or output that a process has open.
When it can't tell, it removes nothing.
"""
import argparse
import fcntl
import os
from pathlib import Path
import shutil
import subprocess
import time

ROOT = Path(__file__).resolve().parents[1]
FLOOR = 40
IDLE = 2 * 3600


def git(*arguments, cwd):
    return subprocess.run(["git", "--no-optional-locks", *arguments], cwd=cwd, capture_output=True, check=True, timeout=60).stdout


def free_gb():
    return shutil.disk_usage(ROOT).free / 1e9


def linked_worktrees():
    """The other worktrees of this repository. The first one git lists is the primary checkout."""
    found = []
    for entry in git("worktree", "list", "--porcelain", "-z", cwd=ROOT).split(b"\0\0")[1:]:
        fields = entry.split(b"\0")
        path = Path(os.fsdecode(fields[0].removeprefix(b"worktree ")))
        kept = any(field.split(b" ")[0] in (b"locked", b"prunable") for field in fields)
        if fields[0].startswith(b"worktree ") and not kept and path.is_dir() and path.resolve() != ROOT:
            found.append(path.resolve())
    return found


def is_folder(path):
    return path.is_dir() and not path.is_symlink()


def build_output(worktree):
    """SwiftPM's output folder and Xcode derived data, each recognised by its own layout, never through a link."""
    build = worktree / ".build"
    if not is_folder(build):
        return []
    folders = [folder for folder in build.iterdir() if is_folder(folder) and (
        (folder.name == "out" and (is_folder(folder / "Products") or is_folder(folder / "Intermediates.noindex")))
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
    """Every path this user's processes have open or run from. Raises when lsof can't answer."""
    listed = subprocess.run(["/usr/sbin/lsof", "-nP", "-w", "-F0n", "-u", str(os.getuid())], capture_output=True, timeout=120).stdout
    paths = {field[1:] for line in listed.split(b"\n") for field in line.split(b"\0") if field.startswith(b"n/")}
    if not paths:
        raise OSError("lsof listed nothing")
    return paths


def is_building(worktree):
    """SwiftPM holds `.build/.lock` while it builds."""
    try:
        with (worktree / ".build/.lock").open("rb") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except FileNotFoundError:
        return False
    except OSError:
        return True
    return False


def make_room(floor=FLOOR, dry_run=False, free=free_gb, opened=open_paths):
    """Returns the folders removed, or that a dry run would remove. Never raises: a build must go on without it."""
    removed = []
    try:
        if free() >= floor:
            return removed
        idle = []
        for worktree in linked_worktrees():
            folders = build_output(worktree)
            if folders and time.time() - (used := last_used(worktree, folders)) >= IDLE:
                idle.append((used, worktree, folders))
        paths = opened() if idle else set()
        for _, worktree, folders in sorted(idle):
            if free() >= floor:
                break
            inside = [os.fsencode(folder) + b"/" for folder in folders]
            if is_building(worktree) or any(path.startswith(tuple(inside)) for path in paths):
                continue
            for folder in folders:
                if not dry_run:
                    # Renamed first, so a build that starts now sees no output rather than half of it.
                    doomed = folder.with_name(f"removing-{folder.name}-{os.getpid()}")
                    folder.rename(doomed)
                    shutil.rmtree(doomed)
                removed.append(folder)
    except (OSError, subprocess.SubprocessError) as error:
        print(f"Didn't finish freeing disk space: {error}", flush=True)
    return removed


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
