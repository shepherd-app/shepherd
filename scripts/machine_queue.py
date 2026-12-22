#!/usr/bin/env python3
"""Share this machine: two heavy builds and one simulator at a time, across every worktree and agent.

    scripts/machine_queue.py run <build|simulator> -- <command>   wait for the lane, then run the command at low priority
    scripts/machine_queue.py status                               who holds each lane, the load, the booted simulators
    scripts/machine_queue.py hold <fd> <lane> [what]              lock a descriptor the calling shell opened (below)

Lanes are flock(2) locks in /tmp, so the kernel releases one however its holder dies. The build lane has two slots on a
Mac with 12 cores or more, else one. Before heavy work starts, the holder also waits (up to two minutes) while macOS is
short of memory.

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
import threading
import time

import shared_packages

# The build and suite names are the ones check.py has always used, so checkouts on older branches share them.
LANES = {"build": "shepherd-swift-build", "suite": "shepherd-swift-suite", "simulator": "shepherd-simulator"}
CORES = os.cpu_count() or 4
SLOTS = {"build": 2 if CORES >= 12 else 1}
HELD = "SHEPHERD_QUEUE_HELD"  # lanes an ancestor process already holds
VERIFY_DEVICE = "Shepherd Verify "  # simulator_device.py's reusable devices
MEMORY_WAIT = 120


def lock_path(lane: str, slot: int = 1) -> Path:
    """Slot 1 keeps the name that checkouts from before there were slots wait for."""
    name = LANES[lane] if slot == 1 else f"{LANES[lane]}-slot{slot}"
    return Path(os.environ.get("SHEPHERD_QUEUE_DIR", "/tmp")) / f"{name}-{os.getuid()}.lock"


def owner_path(lane: str, slot: int = 1) -> Path:
    return lock_path(lane, slot).with_suffix(".owner")


def held() -> set[str]:
    return set(filter(None, os.environ.get(HELD, "").split(",")))


def jobs() -> int:
    """Compiler jobs for one build: half the cores, or three eighths when two can run. The person at the machine keeps the rest."""
    return max(2, CORES * 3 // 8 if SLOTS["build"] > 1 else CORES // 2)


def overloaded() -> bool:
    return os.getloadavg()[0] > 2 * CORES


def short_of_memory() -> bool:
    """macOS's own verdict. Builds run at low priority, so a busy processor only slows them, and the load average can stay
    at three times the core count while half the processor is idle."""
    try:
        level = subprocess.run(["/usr/sbin/sysctl", "-n", "kern.memorystatus_vm_pressure_level"], capture_output=True, text=True, timeout=10)
        return int(level.stdout) > 1
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return False


def owner(lane: str, slot: int = 1) -> str:
    try:
        o = json.loads(owner_path(lane, slot).read_text())
        return f"{o['what']} (pid {o['pid']}, {(time.time() - o['since']) / 60:.0f} min, {o['cwd']})"
    except (OSError, ValueError, KeyError):
        return "another Shepherd checkout"  # one whose check.py predates the owner file


def lock(files: dict[int, int], lane: str, what: str, pid: int) -> int:
    """Block until one of the slots' descriptors holds the lane, saying who has it. Returns that slot; the others are
    closed, or will be."""
    if lane == "simulator" and "build" in held():
        raise SystemExit("machine_queue: take the simulator lane before the build lane (see scripts/machine_queue.py)")
    slot = free_slot(files)
    if slot is None:
        print(f"Waiting for the {lane} lane: {'; '.join(owner(lane, number) for number in sorted(files))}", flush=True)
        slot = first_slot(files)
        print(f"Got the {lane} lane", flush=True)
    owner_path(lane, slot).write_text(json.dumps({"pid": pid, "what": what, "cwd": os.getcwd(), "since": time.time()}))
    if lane == "simulator":
        shut_down_leftovers()
    if lane != "suite":
        wait_for_memory()
    return slot


def free_slot(files: dict[int, int]) -> int | None:
    """The last slot first: checkouts from before there were slots can only use slot 1."""
    for slot in sorted(files, reverse=True):
        with contextlib.suppress(BlockingIOError):
            fcntl.flock(files[slot], fcntl.LOCK_EX | fcntl.LOCK_NB)
            for other in files.keys() - {slot}:
                os.close(files[other])
            return slot
    return None


def first_slot(files: dict[int, int]) -> int:
    """Wait in the kernel's line for each slot. A poll loses every turn to the waiters blocked there, and a signal (a
    timer that repeats the message, say) sends this one to the back. A slot that comes up later is passed on at once, by
    the thread that waits for it: closing its file from here would block until then."""
    if len(files) == 1:
        [(slot, file)] = files.items()
        fcntl.flock(file, fcntl.LOCK_EX)
        return slot
    won: list[int] = []
    deciding, decided = threading.Lock(), threading.Event()

    def wait(slot: int) -> None:
        fcntl.flock(files[slot], fcntl.LOCK_EX)
        with deciding:
            if won:
                os.close(files[slot])
            else:
                won.append(slot)
        decided.set()

    for slot in files:
        threading.Thread(target=wait, args=(slot,), daemon=True).start()
    decided.wait()
    return won[0]


def wait_for_memory(limit: float = MEMORY_WAIT) -> None:
    started, said = time.monotonic(), False
    while short_of_memory() and time.monotonic() - started < limit:
        if not said:
            print(f"macOS is short of memory: waiting up to {limit / 60:.0f} min", flush=True)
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
    files = {slot: os.open(lock_path(name, slot), os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644) for slot in range(1, SLOTS.get(name, 1) + 1)}
    slot = lock(files, name, what, os.getpid())
    os.environ[HELD] = ",".join(sorted(held() | {name}))
    try:
        yield
    finally:
        if before is None:
            os.environ.pop(HELD, None)
        else:
            os.environ[HELD] = before
        owner_path(name, slot).unlink(missing_ok=True)
        os.close(files[slot])


def status() -> None:
    for name, slot in [(name, slot) for name in LANES for slot in range(1, SLOTS.get(name, 1) + 1)]:
        with lock_path(name, slot).open("a") as file:
            try:
                fcntl.flock(file, fcntl.LOCK_SH | fcntl.LOCK_NB)
                print(f"{name:10} free")
            except BlockingIOError:
                print(f"{name:10} {owner(name, slot)}")
    print(f"load       {os.getloadavg()[0]:.0f} on {CORES} cores{', short of memory' if short_of_memory() else ''}")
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
            lock({1: int(argv[1])}, argv[2], argv[3] if len(argv) == 4 else "a script", os.getppid())
        return 0
    if len(argv) > 3 and argv[0] == "run" and argv[1] in LANES and argv[2] == "--":
        with lane(argv[1], " ".join(argv[3:])[:120]):
            if argv[1] == "build":
                shared_packages.share()
            return subprocess.run(["nice", "-n", "10", *argv[3:]]).returncode
    print(__doc__)
    return 64


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except KeyboardInterrupt:
        sys.exit(130)
