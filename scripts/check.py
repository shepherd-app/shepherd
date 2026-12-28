#!/usr/bin/env python3
"""Build one Swift test target and run it without taking over the Mac.

    scripts/check.py <TestTarget> [filter] [--build-only] [--rebuild] [--verbose] [--larger-text] [-- <testing-helper args>]
    scripts/check.py --results <folder> <TestTarget> <filter>
    scripts/check.py --tier fast|slow [--build-only] [--rebuild] [--verbose] [--larger-text]

`swift test --filter` still builds every test target; this builds only <TestTarget> and its
dependencies. Builds from every worktree take turns (scripts/machine_queue.py), so another agent waits instead of
competing for cores and memory. A whole integration or preview suite (no filter) takes a second
lock while it runs, so helpers working in parallel run those one at a time. Before an integration or preview
target runs, the pinned pi engine is staged (`scripts/pi_engine.py stage`) if it is missing or stale, as CI does.
Output keeps errors, failing tests and the summary.

Sibling worktrees share one SwiftPM cache directory (the manifest database and whatever else SwiftPM
deems shareable) under /tmp, derived from the worktree family's common git dir; each
worktree's own .build keeps its products, so parallel builds never share those. SHEPHERD_SHARED_CACHE_DIR
overrides the shared directory outright.

When no file that `swift build` reads has changed since the target last built, the tests run at once, without waiting
for the lock (docs, workflows, the iOS app and the Python tests do not count); `--rebuild` builds anyway. With little disk space free, a build first clears idle worktrees' build output
(scripts/build_storage.py). A run starts at most 4 integration or preview tests at a time, or one unit test per core:
Swift Testing's own default is no limit, which times tests out on a busy Mac. SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH
overrides it.

With the display off, AppKit animations never advance and a suite that draws windows hangs, so on a Mac
(not on CI) /usr/bin/caffeinate keeps the display on for as long as such a suite runs.

The tiers are CI's (docs/testing.md#ci). `fast` is every `*UnitTests` target; `slow` is every
`*IntegrationTests` and `*PreviewTests` target. `--tier` runs a tier's targets one after another and exits
non-zero if any failed; it takes no filter. The Python tests (`Tests/Release`), the Node tests
(`scripts/node_tests.py`) and the iOS checks (`Tests/ShepherdIOSChecks/run.sh --fast`) are the rest of the fast tier.

A preview run (`SHEPHERD_PREVIEW_DIR` set, no helper arguments) over many suites builds once and splits the suites across up
to 3 processes, fewer on a small Mac or one short of memory: previews take turns for the main thread within one process.
Each has its own temporary home, preferences and preview folder (its tests make their own scratch directories, as always);
the pictures are then moved into `SHEPHERD_PREVIEW_DIR`. The run fails if a test ran twice or did not finish, if a process
ended without Swift Testing's summary or, unfiltered, if a test did not run.

`--results` is for CI (ci.yml), which has already built every target: it builds nothing, and each process writes its
xUnit results into the folder as `<TestTarget>-part<N>.xml` for scripts/ci_flaky.py. A run in which a process crashed, or a
test ran twice or did not finish, leaves none, so that CI runs the whole selection again, not only the failures it saw.

A test process that prints nothing for 10 minutes is sampled and stopped, and the run fails naming the tests it was
running. Each run records how long its tests took in `.build/check/<TestTarget>.durations.json`.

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
import json
import os
from pathlib import Path
import queue
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time

import build_storage
import ci_plan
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
SAMPLE = "/usr/bin/sample"
SILENCE_LIMIT = 600
CLOSING_WAIT = 5  # for the output of a process that has exited; a child of its own can hold the pipe open for ever
PROCESSES = 3
SPLIT_FROM = 8  # suites: below this, starting more processes saves too little
SOURCE_LOCATION = re.compile(r"/[^/]+\.swift:\d+:\d+$")
SUMMARY = re.compile(r"^(\S+ +)Test run with (\d+) tests?(?: in (\d+) suites?)? (passed|failed) after [\d.]+ seconds?(?: with (\d+))?", re.M)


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


BUILT_FOLDERS = ("Sources/", "Packages/", "Vendor/", "Extensions/")  # everything here can be compiled or bundled, notes included


def build_reads(name):
    """Whether `swift build` could read this file: CI's own list of what it doesn't (ci_plan.py), used more strictly."""
    in_test_target = name.startswith("Tests/") and TARGET.search(name.split("/")[1])  # its fixtures are copied into the bundle
    return name.startswith(BUILT_FOLDERS) or bool(in_test_target) or ci_plan.affects_swift([name])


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
        if not build_reads(os.fsdecode(name)):
            continue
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


def shared_cache_dir():
    """A cache directory shared by every worktree of this repository, or None when it can't be derived.

    Derived from the worktree family's common git dir (stable across siblings), under /tmp
    with the user id in the name (machine-global like the queue locks, multi-user safe;
    reboot-cleared, and caches are regenerable). Never under Shepherd's support dir, ~/.pi,
    ~/.agents or /Applications.
    SHEPHERD_SHARED_CACHE_DIR overrides it outright (escape hatch and hermetic tests).
    Only content SwiftPM itself designed for sharing (--cache-path) ever leaves the worktree:
    each worktree's .build keeps its products, and compiled modules stay there because they embed
    absolute worktree paths. --config-path stays SwiftPM's per-user default, which sibling
    worktrees of one user already share and which may hold credentials."""
    if override := os.environ.get("SHEPHERD_SHARED_CACHE_DIR"):
        return Path(override)
    try:
        common = subprocess.run(["git", "--no-optional-locks", "rev-parse", "--git-common-dir"],
                                cwd=ROOT, capture_output=True, text=True, check=True).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return None
    if not common:
        return None
    identity = hashlib.sha256(os.path.realpath(os.path.join(ROOT, common)).encode()).hexdigest()[:12]
    return Path("/tmp") / f"shepherd-build-cache-{os.getuid()}-{identity}"


def safe_dir(path):
    """Whether path is a real directory the user owns and only the user can write.

    The shared cache name is predictable, so anything planted under it (a symlink, a file, a
    foreign-owned or group-writable directory) fails here and the build falls back to SwiftPM's
    defaults. lstat, so a symlink never passes as the directory it points to."""
    try:
        info = os.lstat(path)
    except OSError:
        return False
    return stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid() and (info.st_mode & 0o022) == 0


def cache_arguments():
    """--cache-path under the shared dir, made and verified first; [] when unsafe or missing.

    SwiftPM designed --cache-path as its shared cache location (SQLite with WAL: concurrent
    builds in the two build slots share it safely, as they already share the per-user default).
    Both levels are created owner-only from the outset (a mode no umask can loosen) and verified
    owned, private and real just before use; nothing preexisting is ever chmodded or otherwise
    mutated, so a planted symlink, a foreign dir or a dir writable by others fails closed to
    SwiftPM's defaults, which is also where a swap past the check lands the next build.
    No -module-cache-path: SwiftPM's own module-cache flags override -Xswiftc's (probed: a silent
    no-op), so only the partial, version-sensitive residue would move."""
    shared = shared_cache_dir()
    if shared is None:
        return []
    for path in (shared, shared / "swiftpm-cache"):
        try:
            path.mkdir(mode=0o700, exist_ok=True)
        except OSError:
            return []
        if not safe_dir(path):
            return []
    return ["--cache-path", str(shared / "swiftpm-cache")]


def build(target, verbose):
    command = ["nice", "-n", "10", "swift", "build", "--target", target,
               "--disable-index-store", "-j", str(machine_queue.jobs()), *cache_arguments()]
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


def keep_display_on(target, suite, announce=True):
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
            if announce:
                print(f"Keeping the display on while {target} runs (caffeinate)", flush=True)
            return awake
        if not awake.returncode:  # the suite had already ended
            return None
    print(f"Cannot keep the display on ({failure}): {target} may hang if the display is off", flush=True)
    return None


def helper(target):
    """The command and environment that run a built test target."""
    toolchain = Path(subprocess.run(["xcrun", "--find", "swift"], capture_output=True, text=True,
                                    check=True).stdout.strip()).parents[1]
    platform = Path(subprocess.run(["xcrun", "--show-sdk-platform-path"], capture_output=True,
                                   text=True, check=True).stdout.strip()) / "Developer"
    # The same helper and framework paths `swift test` uses on macOS.
    command = [str(toolchain / "libexec/swift/pm/swiftpm-testing-helper"),
               "--test-bundle-path", str(bundle(target)),
               "--testing-library", "swift-testing"]
    env = dict(os.environ, DYLD_FRAMEWORK_PATH=str(platform / "Library/Frameworks"),
               DYLD_LIBRARY_PATH=str(platform / "usr/lib"))
    # AttributeGraph works out how to compare a type in the background and calls its values changed until it knows, so a list's first
    # changes redrew every row on some runs and one on others. Worked out in place, the render counts are the same every run.
    env.setdefault("AG_ASYNC_LAYOUTS", "0")
    env.setdefault(WIDTH, "4" if HEAVY.search(target) else str(os.cpu_count() or 8))
    return command, env


class Suite:
    """One test process: its output, a whole event at a time, and Swift Testing's record of what it ran."""

    def __init__(self, target, command, env, events, output, announce=True):
        self.events, self.event, self.hung, self.exited = events, "", False, None
        self.text = []
        command = command + ["--event-stream-output-path", str(events), "--event-stream-version", "0"]
        self.process = subprocess.Popen(command, cwd=ROOT, env=env, text=True, errors="replace",
                                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.heard = time.monotonic()
        self.awake = keep_display_on(target, self.process.pid, announce)
        self.reader = threading.Thread(target=self.read, args=(output,), daemon=True)
        self.reader.start()

    def read(self, output):
        for line in self.process.stdout:
            self.heard = time.monotonic()
            output.put((self, line))
        if hasattr(self.process.stdout, "close"):
            self.process.stdout.close()
        output.put((self, None))

    def take(self, line, verbose):
        """Holds lines until the next event starts, then prints the finished one unless it is noise."""
        line = ANSI.sub("", line)
        if self.event and EVENT_START.match(line):
            self.flush(verbose)
        self.event += line

    def flush(self, verbose):
        if self.event and (verbose or "Test run with" in self.event or not TEST_NOISE.search(self.event)):
            print(self.event, end="", flush=True)
        self.text.append(self.event)
        self.event = ""

    def stop(self):
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()
        if self.awake:
            self.awake.terminate()
            self.awake.wait()


def records(events):
    """The event stream's lines; the last can be half written when the process was stopped."""
    try:
        lines = events.read_text(errors="replace").splitlines()
    except FileNotFoundError:
        return
    for line in lines:
        with contextlib.suppress(ValueError, KeyError, TypeError):
            record = json.loads(line)
            if record["kind"] == "event":
                payload = record["payload"]
                if test := payload.get("testID"):
                    yield payload["kind"], SOURCE_LOCATION.sub("", test), payload


def timings(events):
    """How long each test function took, the tests that ran or were skipped, and the ones still running.
    `seconds` includes waiting for the main thread; `own` counts from the previous test's end, if that was later."""
    started, durations, seen, last = {}, {}, set(), 0.0
    for kind, test, payload in records(events):
        if "(" not in test:  # a suite
            continue
        if kind == "testStarted":
            started[test] = payload["instant"]["absolute"]
        elif kind == "testSkipped":
            seen.add(test)
        elif kind == "testEnded" and test in started:
            end, begin = payload["instant"]["absolute"], started.pop(test)
            durations[test] = {"seconds": round(end - begin, 3), "own": round(end - max(begin, last), 3)}
            seen.add(test)
            last = end
    return durations, seen, sorted(started)


def durations_file(target):
    return BUILD / "check" / f"{target}.durations.json"


def recorded_durations(target):
    try:
        return json.loads(durations_file(target).read_text())
    except (OSError, ValueError):
        return {}


def record_durations(target, durations):
    """A filtered run updates only the tests it ran."""
    if durations:
        path = durations_file(target)
        path.parent.mkdir(parents=True, exist_ok=True)
        temporary = path.with_suffix(f".{os.getpid()}")
        temporary.write_text(json.dumps({**recorded_durations(target), **durations}, indent=1, sort_keys=True))
        temporary.replace(path)


def report_hang(target, suite):
    """Says what a silent process was doing, then stops it and nothing else."""
    pid = suite.process.pid
    print(f"No output from the {target} process {pid} for {SILENCE_LIMIT / 60:g} min: stopping it", flush=True)
    for test in timings(suite.events)[2]:
        print(f"  still running: {test}", flush=True)
    sample = BUILD / "check" / f"{target}.hang-{pid}.txt"
    sample.parent.mkdir(parents=True, exist_ok=True)
    with contextlib.suppress(OSError, subprocess.TimeoutExpired):
        subprocess.run([SAMPLE, str(pid), "5", "-file", str(sample)], capture_output=True, timeout=120)
    if sample.exists():
        print(f"  sample: {sample}", flush=True)
    suite.hung = True
    suite.process.kill()


def follow(target, suites, output, verbose):
    """Prints what the processes say until all have ended, ending any that has gone silent."""
    open_suites = set(suites)
    while open_suites:
        try:
            suite, line = output.get(timeout=min(1, SILENCE_LIMIT / 10))
        except queue.Empty:
            pass
        else:
            if suite in open_suites:
                if line is None:
                    suite.flush(verbose)
                    suite.process.wait()
                    open_suites.remove(suite)
                else:
                    suite.take(line, verbose)
        now = time.monotonic()
        for suite in list(open_suites):
            if suite.process.poll() is not None:
                suite.exited = suite.exited or now
                if now - max(suite.exited, suite.heard) > CLOSING_WAIT:
                    suite.flush(verbose)
                    open_suites.remove(suite)
            elif not suite.hung and now - suite.heard > SILENCE_LIMIT:
                report_hang(target, suite)


def exit_status(suite):
    status = suite.process.returncode
    return 1 if suite.hung else 128 - status if status < 0 else status


@contextlib.contextmanager
def stopping_on_signals(suites):
    """Ctrl-C or a TERM ends every test process before the script goes."""
    def interrupt(*_):
        raise KeyboardInterrupt

    previous = signal.signal(signal.SIGTERM, interrupt)
    try:
        yield
    finally:
        for suite in suites:
            suite.stop()
        signal.signal(signal.SIGTERM, previous)


def part_results(target, results, number=1):
    """The helper arguments that make one process write its xUnit results."""
    if not results:
        return []
    results.mkdir(parents=True, exist_ok=True)
    return ["--xunit-output", str(results / f"{target}-part{number}.xml")]


def drop_results(target, results):
    for path in results.glob(f"{target}-part*.xml") if results else ():
        path.unlink()


def finished(suite, target, results, number=1):
    """Whether a process got to its end, and its results say why if it failed. One can still crash after its summary."""
    if suite.hung or suite.process.returncode < 0 or not SUMMARY.search("".join(suite.text)):
        return False
    part = results / f"{target}-part{number}.xml"
    return part.is_file() and (not suite.process.returncode or "<failure" in part.read_text(errors="replace"))


def run(target, test_filter, extra, verbose, results=None):
    command, env = helper(target)
    drop_results(target, results)
    extra = extra + part_results(target, results)
    command += ["--filter", test_filter] if test_filter else []
    output, suites = queue.Queue(), []
    with tempfile.TemporaryDirectory(prefix="shc-") as scratch, stopping_on_signals(suites):
        events = Path(scratch) / "events.jsonl"
        suites.append(Suite(target, command + extra, env, events, output))
        follow(target, suites, output, verbose)
        record_durations(target, timings(events)[0])
    if results and not finished(suites[0], target, results):
        drop_results(target, results)
        return exit_status(suites[0]) or 1
    return exit_status(suites[0])


def process_count():
    """As many as the Mac has room for, up to PROCESSES: 4 cores and 12 GB each on a Mac someone is using, 3 and 4 GB in CI,
    whose runner does one job at a time (a process that draws previews held about 1.3 GB after a minute)."""
    short = machine_queue.short_of_memory()
    cores, memory = os.cpu_count() or 4, round(os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") / 2**30)
    count = max(1, min(PROCESSES, *((cores // 3, memory // 4) if os.environ.get("CI") else (cores // 4, memory // 12))))
    count = 1 if short else count
    if os.environ.get("CI"):
        print(f"Preview processes: {count} ({cores} cores, {memory} GB{', short of memory' if short else ''})", flush=True)
    return count


def list_tests(target):
    command, env = helper(target)
    listed = subprocess.run(command + ["--list-tests"], cwd=ROOT, env=env, capture_output=True, text=True, timeout=SILENCE_LIMIT)
    return [line for line in listed.stdout.splitlines() if line.startswith(f"{target}.")] if not listed.returncode else []


def suite_of(test):
    return test.split("/")[0]


def matching(tests, test_filter):
    return [test for test in tests if not test_filter or re.search(test_filter, test)]


def split(target, test_filter, extra):
    """The suites each process of a preview run takes, and every test listed; None for a run that stays one process."""
    if not (target.endswith("PreviewTests") and os.environ.get("SHEPHERD_PREVIEW_DIR")) or extra \
            or os.environ.get("SHEPHERD_LIVE_MODEL") or (count := process_count()) < 2:
        return None
    tests = list_tests(target)
    try:
        chosen = matching(tests, test_filter)
    except re.error:
        return None
    if len({suite_of(test) for test in chosen}) < SPLIT_FROM:
        return None
    known = recorded_durations(target)
    typical = sorted(entry["own"] for entry in known.values())[len(known) // 2] if known else 1
    weights = {suite_of(test): 0 for test in tests}
    for test in chosen:
        weights[suite_of(test)] += known.get(test, {}).get("own", typical) + 0.001
    shards = [[0, []] for _ in range(count)]
    for name in sorted(weights, key=lambda name: (-weights[name], name)):
        lightest = min(shards, key=lambda shard: (shard[0], len(shard[1])))
        lightest[0] += weights[name]
        lightest[1].append(name)
    return [sorted(names) for _, names in shards], tests


def skip_others(target, shards, index):
    """A --skip for every other process's suites. Added to --filter it narrows the run; a second --filter would widen it."""
    others = [name.removeprefix(f"{target}.") for number, names in enumerate(shards) if number != index for name in names]
    escaped = "|".join(re.sub(r"([\\.^$*+?()\[\]{}|])", r"\\\1", name) for name in others)
    return ["--skip", f"^{target}\\.(?:{escaped})(?:/|$)"]


def merge_pictures(folders, destination):
    """Moves each process's previews into the run's folder."""
    moved = set()
    for folder in folders:
        for path in sorted(folder.rglob("*")):
            if path.is_file():
                name = path.relative_to(folder)
                if name in moved:
                    print(f"Two suites wrote {name}: one picture replaced the other", flush=True)
                moved.add(name)
                (destination / name).parent.mkdir(parents=True, exist_ok=True)
                shutil.move(path, destination / name)


def run_split(target, test_filter, shards, tests, verbose, results=None):
    try:
        return run_shards(target, test_filter, shards, tests, verbose, results)
    except BaseException:  # stopped or failed partway: what the parts recorded is not what ran
        drop_results(target, results)
        raise


def run_shards(target, test_filter, shards, tests, verbose, results):
    command, env = helper(target)
    drop_results(target, results)
    command += ["--filter", test_filter] if test_filter else []
    pictures = ROOT / os.environ["SHEPHERD_PREVIEW_DIR"]
    output, suites, folders = queue.Queue(), [], []
    started = time.monotonic()
    print(f"Running {len({suite_of(test) for test in matching(tests, test_filter)})} suites of {target} in {len(shards)} processes", flush=True)
    # TMPDIR stays: each test process makes its own root in it, and some previews print their paths.
    with tempfile.TemporaryDirectory(prefix="shc-") as scratch:
        try:
            with stopping_on_signals(suites):
                for index in range(len(shards)):
                    own = Path(scratch) / str(index)
                    for name in ("home", "previews"):
                        (own / name).mkdir(parents=True)
                    folders.append(own / "previews")
                    apart = dict(env, HOME=str(own / "home"), CFFIXED_USER_HOME=str(own / "home"), SHEPHERD_PREVIEW_DIR=str(own / "previews"))
                    suites.append(Suite(target, command + skip_others(target, shards, index) + part_results(target, results, index + 1), apart,
                                        own / "events.jsonl", output, announce=not index))
                follow(target, suites, output, verbose)
        finally:
            merge_pictures(folders, pictures)
        durations, ran, twice, unfinished = {}, set(), set(), set()
        for suite in suites:
            took, seen, running = timings(suite.events)
            durations.update(took)
            unfinished.update(running)
            twice |= ran & seen
            ran |= seen
    record_durations(target, durations)
    status = next((code for code in map(exit_status, suites) if code), 0)
    missing = {test for test in (matching(tests, test_filter) if results or not test_filter else ()) if "(" in test} - ran
    whole = not (twice or missing or unfinished) and (not results or all(finished(suite, target, results, number)
                                                                         for number, suite in enumerate(suites, 1)))
    for problem, found in (("ran in two processes", twice), ("did not run", missing), ("did not finish", unfinished)):
        for test in sorted(found):
            print(f"{test} {problem}", flush=True)
        status = status or int(bool(found))
    summaries = [found for suite in suites for found in SUMMARY.findall("".join(suite.text))]
    if silent := len(suites) - len(summaries):  # exit(0) partway looks like success to everything else
        print(f"{silent} of {len(suites)} processes ended without Swift Testing's summary", flush=True)
        status = status or 1
    if silent or not whole:
        drop_results(target, results)
        status = status or 1
    if summaries:
        count, groups, issues = (sum(int(found[index] or 0) for found in summaries) for index in (1, 2, 4))
        passed = not status
        symbol = next((found[0] for found in summaries if (found[3] == "passed") == passed), summaries[0][0])
        print(f"{symbol}Test run with {count} tests in {groups} suites {'passed' if passed else 'failed'} after "
              f"{time.monotonic() - started:.3f} seconds{f' with {issues} issues' if issues else ''}.", flush=True)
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
    parser.add_argument("--results", type=lambda folder: Path(folder).resolve(), help="CI: run the target as already built and write xUnit results here")
    parser.add_argument("--verbose", action="store_true", help="print every build and test line")
    parser.add_argument("--larger-text", action="store_true", help="previews also render at text scale 1.3")
    args, extra = parser.parse_known_args()
    select_xcode()
    if args.larger_text:
        os.environ["SHEPHERD_PREVIEW_LARGER_TEXT"] = "1"
    extra = [arg for arg in extra if arg != "--"]
    if args.results and (args.tier or not args.target or extra or args.build_only or args.rebuild):
        parser.error("--results runs one target that is already built")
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
    if args.results:
        with build_output_in_use():
            return run_tests(args.target, args.filter, [], args.verbose, args.results)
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
    return run_tests(target, test_filter, extra, verbose)


def run_tests(target, test_filter, extra, verbose, results=None):
    whole = HEAVY.search(target) and test_filter in (None, "", ".*")
    if not whole and not split(target, test_filter, extra):
        return run(target, test_filter, extra, verbose, results)
    with machine_queue.lane("suite", f"the whole {target} suite"):
        # Split once the lane is held: the Mac can run short of memory during the wait.
        shared = split(target, test_filter, extra)
        return (run_split(target, test_filter, *shared, verbose, results) if shared
                else run(target, test_filter, extra, verbose, results))


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
