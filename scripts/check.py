#!/usr/bin/env python3
"""Build one Swift test target and run it without taking over the Mac.

    scripts/check.py <TestTarget> [filter] [--build-only] [--rebuild] [--verbose] [--larger-text] [-- <testing-helper args>]
    scripts/check.py --tier fast|slow [--build-only] [--rebuild] [--verbose] [--larger-text]

`swift test --filter` still builds every test target; this builds only <TestTarget> and its
dependencies. Builds from every worktree take turns (scripts/machine_queue.py), so another agent waits instead of
competing for cores and memory. A whole integration or preview suite (no filter) takes a second
lock while it runs, so helpers working in parallel run those one at a time. Before an integration or preview
target runs, the pinned pi engine is staged (`scripts/pi_engine.py stage`) if it is missing or stale, as CI does.
Output keeps errors, failing tests and the summary.

When no file has changed since the target last built, the tests run at once, without waiting for the lock;
`--rebuild` builds anyway. With little disk space free, a build first clears idle worktrees' build output
(scripts/build_storage.py). A run starts at most 4 integration or preview tests at a time, or one unit test per core:
Swift Testing's own default is no limit, which times tests out on a busy Mac. SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH
overrides it.

With the display off, AppKit animations never advance and a suite that draws windows hangs, so on a Mac
(not on CI) /usr/bin/caffeinate keeps the display on for as long as such a suite runs.

The tiers are CI's (docs/testing.md#ci). `fast` is every `*UnitTests` target; `slow` is every
`*IntegrationTests` and `*PreviewTests` target. `--tier` runs a tier's targets one after another and exits
non-zero if any failed; it takes no filter. The Python tests (`Tests/Release`), the Node tests
(`scripts/node_tests.py`) and the iOS checks (`Tests/ShepherdIOSChecks/run.sh --fast`) are the rest of the fast tier.

Builds with the Xcode CI names for its Swift lanes (the `DEVELOPER_DIR` in ci.yml: the first one installed), not whichever
`xcode-select` has (Swift 6.3 is not CI's compiler; see ci.yml). A `DEVELOPER_DIR` already set wins.

Previews (with `SHEPHERD_PREVIEW_DIR` set) render light and dark at text scale 1. `--larger-text` adds the
larger-text pass (`SHEPHERD_PREVIEW_LARGER_TEXT=1`), which CI runs only on a manual run with `larger_text`.
"""

import argparse
import contextlib
import fcntl
import hashlib
import itertools
import os
from pathlib import Path
import re
import subprocess
import sys
import time

import build_storage
import machine_queue
import shared_packages

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / ".build"
HEAVY = re.compile(r"(Integration|Preview)Tests$")
TARGET = re.compile(r"(Unit|Integration|Preview)Tests$")
ANSI = re.compile(r"\x1b\[[0-9;]*m")
# Swift Testing starts each event with an SF Symbol (Private Use plane); arguments can span lines.
EVENT_START = re.compile("^[\U000F0000-\U0010FFFF]|^\\d{4}-\\d\\d-\\d\\dT")  # or an app log line
TEST_NOISE = re.compile(r"^\d{4}-\d\d-\d\dT.*\[(DEBUG|INFO)\]|(started|passed after [0-9.]+ seconds?|skipped.*)\.?\s*$|Testing Library Version|Target Platform")
SOURCE_FRAME = re.compile(r"^ *\d* \| ")
WIDTH = "SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH"
DRAWS_WINDOWS = {"ShepherdAppIntegrationTests", "ShepherdPreviewTests"}
CAFFEINATE = "/usr/bin/caffeinate"


def select_xcode():
    """Point DEVELOPER_DIR at the first Xcode ci.yml's Swift lanes list that is installed (the mini's, then GitHub's)."""
    if "DEVELOPER_DIR" in os.environ:
        return
    for line in (ROOT / ".github/workflows/ci.yml").read_text().splitlines():
        if line.lstrip().startswith("DEVELOPER_DIR:"):
            for path in re.findall(r"'(/Applications/[^']+)'", line):
                if Path(path).is_dir():
                    os.environ["DEVELOPER_DIR"] = path
                    return


def fingerprint():
    """Every file a build could read, by path, size and time, and the environment that changes what it makes.
    None when git can't list the files: then nothing is ever skipped."""
    listed = subprocess.run(["git", "--no-optional-locks", "ls-files", "-z", "-co", "--exclude-standard"], cwd=ROOT, capture_output=True)
    if listed.returncode:
        return None
    xcode = Path(os.environ.get("DEVELOPER_DIR", "/nonexistent")).parent / "version.plist"  # an update keeps the path
    digest = hashlib.sha256(repr([os.environ.get("DEVELOPER_DIR"), xcode.exists() and xcode.read_bytes(),
                                  os.environ.get("SHEPHERD_MANAGED_ENGINES")]).encode())
    for name in sorted(set(listed.stdout.split(b"\0")) - {b""}):
        try:
            info = os.lstat(os.path.join(os.fsencode(ROOT), name))
            digest.update(b"%s\0%d\0%d\0%d\0" % (name, info.st_size, info.st_mtime_ns, info.st_mode))
        except FileNotFoundError:
            digest.update(name + b"\0gone\0")
    return digest.hexdigest()


def bundle(target):
    return BUILD / f"debug/{target}.xctest/Contents/MacOS/{target}"


def built_record(target):
    return BUILD / "check" / target


def frameworks():
    """The frameworks beside the test bundles, which load them as they start. Building a target that needs none deletes them."""
    return {path.name for path in (BUILD / "debug").glob("*.framework")}


def is_built(target):
    record = built_record(target)
    if not (record.exists() and bundle(target).exists()):
        return False
    built_from, *needed = record.read_text().splitlines()
    return built_from == fingerprint() and frameworks().issuperset(needed)


def build(target, verbose):
    command = ["nice", "-n", "10", "swift", "build", "--target", target,
               "--disable-index-store", "-j", str(machine_queue.jobs())]
    started = time.monotonic()
    result = subprocess.run(command, cwd=ROOT, capture_output=True, text=True)
    lines = ANSI.sub("", result.stdout + result.stderr).splitlines()
    if verbose:
        print("\n".join(lines))
    elif result.returncode:
        # Located diagnostics and their source excerpts, not command lines or progress.
        kept, framing = [], False
        for line in lines:
            framing = bool(re.search(r":\d+:\d+: error:", line)) or (framing and bool(SOURCE_FRAME.match(line)))
            if framing:
                kept.append(line)
        print("\n".join(kept or [line[:300] for line in lines[-40:]]))
    seconds = time.monotonic() - started
    print(f"Build {'failed' if result.returncode else 'complete'}: {target} ({seconds:.0f}s)")
    return result.returncode


def keep_display_on(target, suite):
    """Holds the display on until the process `suite` ends, even if this script is killed first.
    Returns the caffeinate process, or None when the target needs none or it can't run."""
    if target not in DRAWS_WINDOWS or sys.platform != "darwin" or os.environ.get("CI"):
        return None
    # -u turns on a display that is off, which -d alone does not, and lasts 5 s unless -t says longer.
    command = [CAFFEINATE, "-d", "-u", "-t", "14400", "-w", str(suite)]
    try:
        awake = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except OSError as error:
        failure = error.strerror
    else:
        try:
            failure = f"caffeinate exited {awake.wait(0.2)}"
        except subprocess.TimeoutExpired:
            print(f"Keeping the display on while {target} runs (caffeinate)", flush=True)
            return awake
        if not awake.returncode:  # the suite had already ended
            return None
    print(f"Cannot keep the display on ({failure}): {target} may hang if the display is off", flush=True)
    return None


def run(target, test_filter, extra, verbose):
    toolchain = Path(subprocess.run(["xcrun", "--find", "swift"], capture_output=True, text=True,
                                    check=True).stdout.strip()).parents[1]
    platform = Path(subprocess.run(["xcrun", "--show-sdk-platform-path"], capture_output=True,
                                   text=True, check=True).stdout.strip()) / "Developer"
    # The same helper and framework paths `swift test` uses on macOS.
    command = [str(toolchain / "libexec/swift/pm/swiftpm-testing-helper"),
               "--test-bundle-path", str(bundle(target)),
               "--testing-library", "swift-testing"]
    command += ["--filter", test_filter] if test_filter else []
    env = dict(os.environ, DYLD_FRAMEWORK_PATH=str(platform / "Library/Frameworks"),
               DYLD_LIBRARY_PATH=str(platform / "usr/lib"))
    # AttributeGraph works out how to compare a type in the background and calls its values changed until it knows, so a list's first
    # changes redrew every row on some runs and one on others. Worked out in place, the render counts are the same every run.
    env.setdefault("AG_ASYNC_LAYOUTS", "0")
    env.setdefault(WIDTH, "4" if HEAVY.search(target) else str(os.cpu_count() or 8))
    process = subprocess.Popen(command + extra, cwd=ROOT, env=env, text=True,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    awake = keep_display_on(target, process.pid)
    event = ""
    for line in itertools.chain(process.stdout, ["\U000F0000\n"]):  # sentinel flushes the last event
        line = ANSI.sub("", line)
        if event and EVENT_START.match(line):
            if verbose or "Test run with" in event or not TEST_NOISE.search(event):
                print(event, end="", flush=True)
            event = ""
        event += line
    status = process.wait()
    if awake:
        awake.terminate()
        awake.wait()
    return status


def tier_targets(tier):
    """The test targets of a CI tier: every unit target is fast, every integration or preview target slow."""
    names = sorted(path.name for path in (ROOT / "Tests").iterdir() if path.is_dir() and TARGET.search(path.name))
    return [name for name in names if bool(HEAVY.search(name)) == (tier == "slow")]


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("target", nargs="?", help="a test target, e.g. ShepherdCoreUnitTests")
    parser.add_argument("--tier", choices=("fast", "slow"), help="run every target of a CI tier, one after another")
    parser.add_argument("filter", nargs="?", help="Swift Testing filter, e.g. PaneNodeTests")
    parser.add_argument("--build-only", action="store_true")
    parser.add_argument("--rebuild", action="store_true", help="build even when no file has changed since the last build")
    parser.add_argument("--verbose", action="store_true", help="print every build and test line")
    parser.add_argument("--larger-text", action="store_true", help="previews also render at text scale 1.3")
    args, extra = parser.parse_known_args()
    select_xcode()
    if args.larger_text:
        os.environ["SHEPHERD_PREVIEW_LARGER_TEXT"] = "1"
    extra = [arg for arg in extra if arg != "--"]
    if args.tier:
        if args.target or args.filter or extra:
            parser.error("--tier runs whole targets: give it no target, filter or helper arguments")
        statuses = []
        for target in tier_targets(args.tier):
            print(f"== {target}", flush=True)
            statuses.append(check(target, None, [], args.build_only, args.verbose, args.rebuild))
        return 1 if any(statuses) else 0
    if not args.target:
        parser.error("give a test target, or --tier fast|slow")
    return check(args.target, args.filter, extra, args.build_only, args.verbose, args.rebuild)


def stage_engine():
    """Integration and preview tests launch the staged pi engine or check profiles with it, so CI stages it
    before every Swift lane. Do the same here when it is missing or was staged from another pin."""
    staged, pin = BUILD / "pi-engine" / "pin.json", ROOT / "scripts" / "pi-engine-pin.json"
    if staged.exists() and staged.read_bytes() == pin.read_bytes():
        return 0
    print("Staging the pinned pi engine: python3 scripts/pi_engine.py stage", flush=True)
    return subprocess.run([sys.executable, str(ROOT / "scripts" / "pi_engine.py"), "stage"], cwd=ROOT).returncode


def build_if_changed(target, verbose, rebuild):
    if not rebuild and is_built(target):
        print(f"No changes since {target} was last built: skipping the build", flush=True)
        return 0
    with machine_queue.lane("build", f"check.py {target}"):
        free = build_storage.free_gb()
        build_storage.report(build_storage.make_room(), free)
        shared_packages.share()
        before, record = fingerprint(), built_record(target)
        record.unlink(missing_ok=True)
        status = build(target, verbose)
        needed = sorted(frameworks())  # before another target's build in this folder can delete one
    # An edit made while it built may have missed the compiler, so that build doesn't count.
    if not status and before and before == fingerprint():
        record.parent.mkdir(parents=True, exist_ok=True)
        record.write_text("\n".join([before, *needed]))
    return status


@contextlib.contextmanager
def build_output_in_use():
    """Keeps another worktree's build_storage.py away from this one's output, however long a run queues."""
    BUILD.mkdir(exist_ok=True)
    with (ROOT / build_storage.IN_USE).open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_SH)
        os.utime(lock.fileno())  # a run that skips its build still counts as use
        yield


def check(target, test_filter, extra, build_only, verbose, rebuild=False):
    with build_output_in_use():
        return build_and_run(target, test_filter, extra, build_only, verbose, rebuild)


def build_and_run(target, test_filter, extra, build_only, verbose, rebuild):
    status = build_if_changed(target, verbose, rebuild)
    if status or build_only:
        return status
    if HEAVY.search(target) and (status := stage_engine()):
        return status
    if HEAVY.search(target) and test_filter in (None, "", ".*"):
        with machine_queue.lane("suite", f"the whole {target} suite"):
            return run(target, test_filter, extra, verbose)
    return run(target, test_filter, extra, verbose)


if __name__ == "__main__":
    sys.exit(main())
