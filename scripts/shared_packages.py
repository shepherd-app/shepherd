#!/usr/bin/env python3
"""Give a new worktree its Swift packages without unpacking another 1.6 GB of them.

`scripts/check.py` and `scripts/machine_queue.py run build` run this before a build. When `.build` holds no packages
yet, it clones them from another worktree of this repository that has every version `Package.resolved` pins. APFS
clones share their blocks, so the copy takes almost no space. With no such worktree, or on any trouble, it does
nothing and the build downloads them as usual.

Xcode builds read the same folder: pass `-clonedSourcePackagesDirPath .build`.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess

import build_storage

ROOT = Path(__file__).resolve().parents[1]
FOLDERS = ("repositories", "checkouts", "artifacts")
STATE = "workspace-state.json"


def worktrees():
    listed = build_storage.git("worktree", "list", "--porcelain", "-z", cwd=ROOT)
    return [Path(os.fsdecode(field[len(b"worktree "):])) for field in listed.split(b"\0") if field.startswith(b"worktree ")]


def pinned():
    return {pin["identity"]: pin["state"]["revision"] for pin in json.loads((ROOT / "Package.resolved").read_text())["pins"]}


def complete_state(worktree, pins):
    """The text of a worktree's package state, or None unless every pinned version and every binary is there."""
    build = worktree / ".build"
    try:
        text = (build / STATE).read_text()
        state = json.loads(text)["object"]
        checkouts = {dependency["packageRef"]["identity"]: (dependency["state"]["checkoutState"]["revision"], dependency["subpath"])
                     for dependency in state["dependencies"] if dependency["state"]["name"] == "sourceControlCheckout"}
        found = {identity: revision for identity, (revision, folder) in checkouts.items() if (build / "checkouts" / folder).is_dir()}
        inside = all(Path(artifact["path"]).is_relative_to(build) and Path(artifact["path"]).is_dir() for artifact in state["artifacts"])
    except (OSError, ValueError, KeyError, TypeError):
        return None
    return text if inside and found == pins and all((build / name).is_dir() for name in FOLDERS) else None


def moved(text, donor):
    """SwiftPM keeps absolute paths. The donor's own root package, which Xcode records, stays behind."""
    state = json.loads(text.replace(f"{donor}/", f"{ROOT}/"))
    dependencies = state["object"]["dependencies"]
    state["object"]["dependencies"] = [d for d in dependencies if d["packageRef"].get("location") != str(donor)]
    return json.dumps(state, indent=2)


def clone(donor, text, pins):
    """Copies beside the real names first: a build never sees half of the packages."""
    build = ROOT / ".build"
    partial = build / f"packages-{os.getpid()}"
    partial.mkdir(parents=True)
    try:
        for name in FOLDERS:
            subprocess.run(["/bin/cp", "-cR", str(donor / ".build" / name), str(partial)], check=True, capture_output=True)
        if complete_state(donor, pins) != text:
            return False  # it changed while it was copied
        for alternates in partial.glob("checkouts/*/.git/objects/info/alternates"):
            borrowed = alternates.read_text().replace(f"{donor}/", f"{ROOT}/")
            alternates.chmod(0o644)
            alternates.write_text(borrowed)
        (partial / STATE).write_text(moved(text, donor))
        for name in (*FOLDERS, STATE):  # the state last: until it is there, SwiftPM resolves again
            (partial / name).rename(build / name)
        return True
    finally:
        shutil.rmtree(partial, ignore_errors=True)


def share():
    """Returns the worktree the packages came from, or None. Never raises: a build can always download them."""
    try:
        if any(os.path.lexists(ROOT / ".build" / name) for name in (*FOLDERS, STATE)):
            return None
        pins = pinned()
        for donor in worktrees():
            if donor == ROOT or not (text := complete_state(donor, pins)) or build_storage.is_building(donor):
                continue
            if clone(donor, text, pins):
                print(f"Swift packages cloned from {donor}", flush=True)
                return donor
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        print(f"Couldn't share Swift packages, so this build downloads them: {error}", flush=True)
    return None


if __name__ == "__main__":
    share()
