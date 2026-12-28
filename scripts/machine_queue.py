#!/usr/bin/env python3
"""Share this machine: up to three heavy builds and one run per simulator device, across every worktree and agent.

    scripts/machine_queue.py run <build|simulator[:devices]> -- <command>   wait for the lane, then run the command at low priority
    scripts/machine_queue.py status                                         who holds each lane, the load, the booted simulators
    scripts/machine_queue.py take <what> [device...]                        shell code that takes simulator lanes (below)
    scripts/machine_queue.py hold <fd> <lane> [what] [device fd...]         lock descriptors the calling shell opened

Lanes are flock(2) locks in /tmp, so the kernel releases one however its holder dies. The build lane has three slots
with at least 16 cores and 48 GiB, otherwise two with at least 12 cores, else one. Before heavy work starts, the holder
also waits (up to two minutes) while macOS is short of memory.

The simulator has one lane per device (iphone, ipad, duo), so runs on different devices go at once on a Mac with 32 GB
or more. A run that names several devices, or none, takes all of theirs, always in that order, so none can deadlock.
Each also holds the old single simulator lock, shared: older checkouts hold it exclusively, so they never overlap a
newer run. macOS lets a new shared lock pass a waiting exclusive one, so a run first gives way to the older runs that
are already there (share_gate()).

A shell script takes its devices' lanes until it exits. The locks belong to the open files, which both processes share:

    lanes=$(python3 scripts/machine_queue.py take "what this is" ipad)
    eval "$lanes"

Take the simulator lanes before the build lane, never the reverse: two holders waiting on each other would never finish.
"""
from __future__ import annotations

import contextlib
import fcntl
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import threading
import time

import shared_packages


def build_slots(cores: int, memory_bytes: int) -> int:
    if cores >= 16 and memory_bytes >= 48 << 30:
        return 3
    return 2 if cores >= 12 else 1


# The build and suite names are the ones check.py has always used, so checkouts on older branches share them.
LANES = {"build": "shepherd-swift-build", "suite": "shepherd-swift-suite", "simulator": "shepherd-simulator"}
CORES = os.cpu_count() or 4
MEMORY_BYTES = os.sysconf("SC_PHYS_PAGES") * os.sysconf("SC_PAGE_SIZE")
SLOTS = {"build": build_slots(CORES, MEMORY_BYTES)}
HELD = "SHEPHERD_QUEUE_HELD"  # lanes an ancestor process already holds
DEVICES = ("iphone", "ipad", "duo")  # the order every run takes them in
DEVICE_FD = {"iphone": 6, "ipad": 7, "duo": 8}  # `take`'s descriptors; 9 is the shared lock
# Below this, three booted simulators beside two builds swap, so every run takes every device.
SIDE_BY_SIDE = MEMORY_BYTES >= 32 << 30
VERIFY_DEVICE = "Shepherd Verify "  # simulator_device.py's reusable devices
MEMORY_WAIT = 120
POLL = 0.5


def lock_path(lane: str, slot: int = 1) -> Path:
    """Slot 1 keeps the name that checkouts from before there were slots wait for."""
    name = LANES[lane] if slot == 1 else f"{LANES[lane]}-slot{slot}"
    return Path(os.environ.get("SHEPHERD_QUEUE_DIR", "/tmp")) / f"{name}-{os.getuid()}.lock"


def owner_path(lane: str, slot: int = 1) -> Path:
    return lock_path(lane, slot).with_suffix(".owner")


def device_path(device: str) -> Path:
    gate = lock_path("simulator")
    return gate.with_name(f"{LANES['simulator']}-{device}-{os.getuid()}.lock")


def parse(spec: str) -> tuple[str, tuple[str, ...]]:
    """"simulator:ipad,iphone" is the lane and the devices to take, in DEVICES' order; no devices means all of them."""
    name, _, listed = spec.partition(":")
    named = set(filter(None, listed.split(",")))
    if name not in LANES or named - set(DEVICES) or (named and name != "simulator"):
        raise SystemExit(f"machine_queue: no lane {spec}")
    if name != "simulator":
        return name, ()
    return name, tuple(d for d in DEVICES if d in named) if named and SIDE_BY_SIDE else DEVICES


def held() -> set[str]:
    return set(filter(None, os.environ.get(HELD, "").split(",")))


def covered(name: str, devices: tuple[str, ...]) -> bool:
    """Whether an ancestor holds all of it. One that holds some devices cannot add more: that could deadlock."""
    if name not in held():
        return False
    mine = {entry.partition(":")[2] for entry in held() if entry.startswith(name + ":")}
    if mine and not set(devices) <= mine:
        raise SystemExit(f"machine_queue: this run holds only {', '.join(sorted(mine))}; take every device it needs at once")
    return True


def jobs() -> int:
    """Keep half the cores for a single build or split the existing two-build budget across all slots."""
    slots = SLOTS["build"]
    budget = CORES // 2 if slots == 1 else 2 * (CORES * 3 // 8)
    return max(2, budget // slots)


def capped(command: list[str]) -> list[str]:
    """The command with a cap on compiler jobs, when it is an xcodebuild that names none: Xcode's own default is a job for
    every core, whatever else is building."""
    if Path(command[0]).name != "xcodebuild" or "-jobs" in command:
        return command
    return [command[0], "-jobs", str(jobs()), *command[1:]]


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
    return owned_by(owner_path(lane, slot))


def owned_by(path: Path) -> str:
    try:
        o = json.loads(path.read_text())
        return f"{o['what']} (pid {o['pid']}, {(time.time() - o['since']) / 60:.0f} min, {o['cwd']})"
    except (OSError, ValueError, KeyError):
        return "another Shepherd checkout"  # one whose check.py predates the owner file


def claim(path: Path, what: str, pid: int) -> None:
    path.write_text(json.dumps({"pid": pid, "what": what, "cwd": os.getcwd(), "since": time.time()}))


def refuse_after_build(lane: str) -> None:
    if lane == "simulator" and "build" in held():
        raise SystemExit("machine_queue: take the simulator lane before the build lane (see scripts/machine_queue.py)")


def take_devices(files: dict[str, int], gate: int, what: str, pid: int) -> None:
    """Block until each device's descriptor holds its lane, then until the gate's holds the old simulator lock, shared."""
    refuse_after_build("simulator")
    for device in [d for d in DEVICES if d in files]:
        try:
            fcntl.flock(files[device], fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print(f"Waiting for the {device} simulator: {owned_by(device_path(device).with_suffix('.owner'))}", flush=True)
            fcntl.flock(files[device], fcntl.LOCK_EX)
            print(f"Got the {device} simulator", flush=True)
        claim(device_path(device).with_suffix(".owner"), what, pid)
    share_gate(gate)
    claim(owner_path("simulator"), what, pid)  # who an older checkout says it is waiting for
    shut_down_leftovers(tuple(files))
    wait_for_memory()


def older_runs() -> set[int]:
    """The processes that have the old simulator lock open and no device's lock: older checkouts holding it or waiting."""
    gate = lock_path("simulator")
    paths = [gate, *map(device_path, DEVICES)]
    try:
        listing = subprocess.run(["/usr/sbin/lsof", "-F", "pn", "--", *map(str, paths)], capture_output=True, text=True, timeout=60).stdout
    except (OSError, subprocess.TimeoutExpired):
        return set()
    pid, at_gate, at_device = 0, set(), set()
    for line in listing.splitlines():
        if line.startswith("p"):
            pid = int(line[1:])
        elif line.startswith("n"):
            (at_gate if Path(line[1:]).name == gate.name else at_device).add(pid)
    return at_gate - at_device - {os.getpid()}


def share_gate(gate: int) -> None:
    """Take the old simulator lock shared, after the older runs already there and ahead of any that come later.

    A shared flock blocked in the kernel is no use here: when an exclusive holder lets go, macOS wakes one waiter, and
    the other new runs would sleep until that one finished. So each joins by polling, and only keeps a place in the
    kernel's line, on a descriptor of its own, against the older runs that would otherwise take every turn."""
    ahead = older_runs()

    def join() -> bool:
        if ahead:
            ahead.intersection_update(older_runs())
        return not ahead and shared_now(gate)

    if join():
        return
    print(f"Waiting for the simulator lane: {'an older checkout goes first' if ahead else owner('simulator')}", flush=True)
    joined = threading.Event()
    place = open_lock(lock_path("simulator"))
    threading.Thread(target=stand_in_line, args=(place, joined), daemon=True).start()
    while not join():
        time.sleep(POLL)
    joined.set()
    print("Got the simulator lane", flush=True)


def shared_now(file: int) -> bool:
    try:
        fcntl.flock(file, fcntl.LOCK_SH | fcntl.LOCK_NB)
        return True
    except BlockingIOError:
        return False


def stand_in_line(place: int, joined: threading.Event) -> None:
    """While an older run holds the lock, wait for it in the kernel's line; a turn holds the later ones off long enough
    to join. Closing `place` from outside would block while this waits, so this closes it."""
    while not joined.is_set():
        if not shared_now(place):
            fcntl.flock(place, fcntl.LOCK_SH)
            joined.wait(4 * POLL)
        fcntl.flock(place, fcntl.LOCK_UN)
        joined.wait(POLL)
    os.close(place)


def lock(files: dict[int, int], lane: str, what: str, pid: int) -> int:
    """Block until one of the slots' descriptors holds the lane, saying who has it. Returns that slot; the others are
    closed, or will be."""
    refuse_after_build(lane)
    slot = free_slot(files)
    if slot is None:
        print(f"Waiting for the {lane} lane: {'; '.join(owner(lane, number) for number in sorted(files))}", flush=True)
        slot = first_slot(files)
        print(f"Got the {lane} lane", flush=True)
    claim(owner_path(lane, slot), what, pid)
    if lane == "simulator":  # the old lock taken exclusively: every device is this run's
        shut_down_leftovers(DEVICES)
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


def shut_down_leftovers(devices: tuple[str, ...]) -> None:
    """A killed run (SIGKILL runs no trap) leaves its device booted. Only a lane's holder boots its device, so one that
    is booted when the lane changes hands is a leftover. Devices whose lanes were not taken are not touched."""
    names = {VERIFY_DEVICE + d for d in devices}
    for device in simulators():
        if device["name"] in names and device["state"] != "Shutdown":
            subprocess.run(["xcrun", "simctl", "shutdown", device["udid"]], capture_output=True)


def open_lock(path: Path) -> int:
    return os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)


@contextlib.contextmanager
def lane(spec: str, what: str):
    name, devices = parse(spec)
    if covered(name, devices):
        yield
        return
    before = os.environ.get(HELD)
    if name == "simulator":
        # The devices first: older_runs() tells a run apart by its device files.
        files = {device: open_lock(device_path(device)) for device in devices}
        gate = open_lock(lock_path(name))
        take_devices(files, gate, what, os.getpid())
        taken = [name, *(f"{name}:{device}" for device in devices)]
        owners = [device_path(device).with_suffix(".owner") for device in devices]
        descriptors = [*files.values(), gate]
    else:
        files = {slot: open_lock(lock_path(name, slot)) for slot in range(1, SLOTS.get(name, 1) + 1)}
        slot = lock(files, name, what, os.getpid())
        taken, owners, descriptors = [name], [owner_path(name, slot)], [files[slot]]
    os.environ[HELD] = ",".join(sorted(held() | set(taken)))
    try:
        yield
    finally:
        if before is None:
            os.environ.pop(HELD, None)
        else:
            os.environ[HELD] = before
        for path in owners:
            path.unlink(missing_ok=True)
        for descriptor in descriptors:
            os.close(descriptor)


def shell_take(what: str, devices: tuple[str, ...]) -> str:
    """Shell code that opens the lock files in the calling shell and locks them there."""
    taken = [f"exec {DEVICE_FD[d]}>>{shlex.quote(str(device_path(d)))}" for d in devices]
    hold = [sys.executable, os.path.abspath(__file__), "hold", "9", "simulator:" + ",".join(devices), what]
    taken += [f"exec 9>>{shlex.quote(str(lock_path('simulator')))}", shlex.join(hold + [str(DEVICE_FD[d]) for d in devices])]
    return "\n".join(taken)


def status() -> None:
    def free(path: Path) -> bool:
        with path.open("a") as file:
            try:
                fcntl.flock(file, fcntl.LOCK_SH | fcntl.LOCK_NB)
                return True
            except BlockingIOError:
                return False

    for name, slot in [(name, slot) for name in LANES if name != "simulator" for slot in range(1, SLOTS.get(name, 1) + 1)]:
        print(f"{name:10} {'free' if free(lock_path(name, slot)) else owner(name, slot)}")
    if not free(lock_path("simulator")):
        print(f"simulator  every device: {owner('simulator')}")
    for device in DEVICES:
        path = device_path(device)
        print(f"{device:10} {'free' if free(path) else owned_by(path.with_suffix('.owner'))}")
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
    if len(argv) >= 2 and argv[0] == "take":
        _, devices = parse("simulator:" + ",".join(argv[2:]))
        if not covered("simulator", devices):
            refuse_after_build("simulator")
            print(shell_take(argv[1], devices))
        return 0
    if len(argv) >= 3 and argv[0] == "hold" and argv[2].partition(":")[0] in LANES:
        name, devices = parse(argv[2])
        what = argv[3] if len(argv) > 3 else "a script"
        if ":" in argv[2]:
            descriptors = [int(fd) for fd in argv[4:]]
            if len(descriptors) != len(devices):
                raise SystemExit(f"machine_queue: hold needs one descriptor for each of {', '.join(devices)}")
            take_devices(dict(zip(devices, descriptors)), int(argv[1]), what, os.getppid())
        elif name not in held():
            lock({1: int(argv[1])}, name, what, os.getppid())
        return 0
    if len(argv) > 3 and argv[0] == "run" and argv[1].partition(":")[0] in LANES and argv[2] == "--":
        with lane(argv[1], " ".join(argv[3:])[:120]):
            if argv[1] == "build":
                shared_packages.share()
            return subprocess.run(["nice", "-n", "10", *(capped(argv[3:]) if argv[1] == "build" else argv[3:])]).returncode
    print(__doc__)
    return 64


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except KeyboardInterrupt:
        sys.exit(130)
