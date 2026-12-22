#!/usr/bin/env python3
"""Share this machine: one heavy build and one simulator at a time, across every worktree and agent.

    scripts/machine_queue.py run <build|simulator> -- <command>   wait for the lane, then run the command at low priority
    scripts/machine_queue.py status                               who holds each lane, the load, the booted simulators
    scripts/machine_queue.py hold <fd> <lane> [what]              lock a descriptor the calling shell opened (below)

Lanes are flock(2) locks in /tmp, so the kernel releases one however its holder dies. Before heavy work starts, the
holder also waits (up to five minutes) while the machine is overloaded by something outside the queue.

A shell script takes a lane until it exits. The lock belongs to the open file, which both processes share:

    exec 9>>"$(python3 scripts/machine_queue.py path simulator)"
    python3 scripts/machine_queue.py hold 9 simulator "what this is"

Take the simulator lane before the build lane, never the reverse: two holders waiting on each other would never finish.
"""
from __future__ import annotations

import contextlib
import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import time

# The build and suite names are the ones check.py has always used, so checkouts on older branches share them.
LANES = {"build": "shepherd-swift-build", "suite": "shepherd-swift-suite", "simulator": "shepherd-simulator"}
HELD = "SHEPHERD_QUEUE_HELD"  # lanes an ancestor process already holds
VERIFY_DEVICE = "Shepherd Verify "  # simulator_device.py's reusable devices
CALM_WAIT = 300


def lock_path(lane: str) -> Path:
    return Path(os.environ.get("SHEPHERD_QUEUE_DIR", "/tmp")) / f"{LANES[lane]}-{os.getuid()}.lock"


def owner_path(lane: str) -> Path:
    return lock_path(lane).with_suffix(".owner")


def held() -> set[str]:
    return set(filter(None, os.environ.get(HELD, "").split(",")))


def jobs() -> int:
    """Compiler jobs for one build: half the cores, so the person at the machine keeps the rest."""
    return max(2, (os.cpu_count() or 4) // 2)


def overloaded() -> bool:
    return os.getloadavg()[0] > 2 * (os.cpu_count() or 4)


def owner(lane: str) -> str:
    try:
        o = json.loads(owner_path(lane).read_text())
        return f"{o['what']} (pid {o['pid']}, {(time.time() - o['since']) / 60:.0f} min, {o['cwd']})"
    except (OSError, ValueError, KeyError):
        return "another Shepherd checkout"  # one whose check.py predates the owner file


def lock(fd: int, lane: str, what: str, pid: int) -> None:
    """Block until fd holds the lane, saying who has it."""
    if lane == "simulator" and "build" in held():
        raise SystemExit("machine_queue: take the simulator lane before the build lane (see scripts/machine_queue.py)")
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        print(f"Waiting for the {lane} lane: {owner(lane)}", flush=True)
        # Wait in the kernel's line. A poll loses every turn to the waiters blocked there, and a signal (a timer that
        # repeats the message, say) sends this one to the back.
        fcntl.flock(fd, fcntl.LOCK_EX)
        print(f"Got the {lane} lane", flush=True)
    owner_path(lane).write_text(json.dumps({"pid": pid, "what": what, "cwd": os.getcwd(), "since": time.time()}))
    if lane == "simulator":
        shut_down_leftovers()
    if lane != "suite":
        wait_until_calm()


def wait_until_calm(limit: float = CALM_WAIT) -> None:
    started, said = time.monotonic(), False
    while overloaded() and time.monotonic() - started < limit:
        if not said:
            print(f"Load is {os.getloadavg()[0]:.0f} on {os.cpu_count()} cores: waiting up to {limit / 60:.0f} min for it to settle",
                  flush=True)
            said = True
        time.sleep(5)
    if said:
        print("Starting", flush=True)


def simulators() -> list[dict]:
    try:
        listing = subprocess.run(["xcrun", "simctl", "list", "devices", "-j"], capture_output=True, text=True, timeout=120).stdout
        return [device for group in json.loads(listing)["devices"].values() for device in group]
    except (OSError, ValueError, KeyError, subprocess.TimeoutExpired):
        return []


def shut_down_leftovers() -> None:
    """A killed run (SIGKILL runs no trap) leaves its device booted. Only the lane's holder boots these, so any
    that is booted when the lane changes hands is a leftover. Nobody else's devices are touched."""
    for device in simulators():
        if device["name"].startswith(VERIFY_DEVICE) and device["state"] != "Shutdown":
            subprocess.run(["xcrun", "simctl", "shutdown", device["udid"]], capture_output=True)


@contextlib.contextmanager
def lane(name: str, what: str):
    if name in held():
        yield
        return
    before = os.environ.get(HELD)
    with lock_path(name).open("a") as file:
        lock(file.fileno(), name, what, os.getpid())
        os.environ[HELD] = ",".join(sorted(held() | {name}))
        try:
            yield
        finally:
            if before is None:
                os.environ.pop(HELD, None)
            else:
                os.environ[HELD] = before
            owner_path(name).unlink(missing_ok=True)


def status() -> None:
    for name in LANES:
        with lock_path(name).open("a") as file:
            try:
                fcntl.flock(file, fcntl.LOCK_SH | fcntl.LOCK_NB)
                print(f"{name:10} free")
            except BlockingIOError:
                print(f"{name:10} {owner(name)}")
    print(f"load       {os.getloadavg()[0]:.0f} on {os.cpu_count()} cores{' (overloaded)' if overloaded() else ''}")
    for device in simulators():
        if device["state"] == "Booted":
            print(f"booted     {device['name']} ({device['udid']})")


def main(argv: list[str]) -> int:
    if argv == ["status"]:
        status()
        return 0
    if len(argv) == 2 and argv[0] == "path" and argv[1] in LANES:
        print(lock_path(argv[1]))
        return 0
    if len(argv) in (3, 4) and argv[0] == "hold" and argv[2] in LANES:
        if argv[2] not in held():
            lock(int(argv[1]), argv[2], argv[3] if len(argv) == 4 else "a script", os.getppid())
        return 0
    if len(argv) > 3 and argv[0] == "run" and argv[1] in LANES and argv[2] == "--":
        with lane(argv[1], " ".join(argv[3:])[:120]):
            return subprocess.run(["nice", "-n", "10", *argv[3:]]).returncode
    print(__doc__)
    return 64


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except KeyboardInterrupt:
        sys.exit(130)
