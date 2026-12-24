#!/usr/bin/env python3
"""Verify the current change on every platform it affects, with one command that shares the machine.

    scripts/verify.py                 plan from the diff against origin/nightly (uncommitted work included), then run it
    scripts/verify.py --plan          print the plan and run nothing
    scripts/verify.py --failed        run only what did not pass last time (after a fix)
    scripts/verify.py --no-simulator  the Mac and host checks alone
    scripts/verify.py --full          also every Duo pose, iPad landscape and the default motion flows

    --platforms iphone,ipad,duo   --screens home,thread   --flows TapOpenThread   --base <ref>   --again

The plan runs one check at a time, its devices in turn. Builds and simulators take scripts/machine_queue.py's lanes, so
any number of agents can run this at once and the machine does two builds and one run per simulator device. A check that
passed is not run again until a file changes, so a run that was interrupted (or timed out waiting for its turn) carries on
where it stopped: start it again.

Results, logs and screenshots are in .build/verify/. Exit 0: everything planned passed. 1: something failed.
3: nothing failed, but something could not run. Screenshots prove a screen rendered, not that it looks right: open them.
"""
from __future__ import annotations

import argparse
import collections
import contextlib
from dataclasses import dataclass, field
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

import check as check_py
import machine_queue
from simulator_device import PREFERRED

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / ".build" / "verify"
IOS = Path("Tests/ShepherdIOSChecks")
DERIVED = ROOT / ".build/ios-dd"  # where the simulator scripts build too
PRODUCTS = DERIVED / "Build/Products/Debug-iphonesimulator"
MAC_DERIVED = ROOT / ".build/mac-dd"
FIXTURE = OUT / "ShepherdFixture.app"
# What the 'Shepherd iOS' target compiles from Sources: the modules it links, and the files it builds itself.
IOS_MODULES = ("ShepherdCore", "ShepherdProtocol", "ShepherdRemote", "ShepherdSpeech", "DesignSurfaceKit")
IOS_SOURCES = ("Sources/ShepherdApp/Thread/ComposerMentions.swift",)
PLATFORMS = tuple(PREFERRED)
# These open a real second window, which the shared fixture app (-a) cannot: run-simulator.sh -w, on iPhone Duo open in portrait.
WINDOW_SCREENS = ("windows-fold", "windows-new")
# Their checks read the sidebar, which a phone layout (iPhone, a closed Duo) does not have.
SIDEBAR_SCREENS = ("sidebar-run-groups", "sidebar-groups", "sidebar-automations", "sidebar-automations-none")
MATCHED_SUITES = 6  # integration or preview suites chosen by the types a change declares, per target
MIN_FREE_GB = 15

# What to look at when a folder of App/iOS changes: fixture screens, and the motion flow that drives it (config, flow).
CORE = ("home", "thread", "newthread", "settings")
SCREENS = {
    "Automations": ("automations-list", "automation-detail"), "Browser": ("browser-page",), "Commit": ("commit",),
    "Composer": ("composer", "models"), "DesignPad": ("design-board",), "Designs": ("designs", "design"),
    "Files": ("files-tree", "files-file"), "Fleet": ("fleet",), "Forge": ("forge-pulls", "forge-pr"),
    "Home": ("home", "needsyou", "sidebar-orchestrators"), "NewThread": ("newthread", "newthread-models"),
    "Projects": ("projects", "project"), "Review": ("review", "diff"),
    "Search": ("search", "palette"), "Settings": ("settings", "settings-models"), "SidePane": ("thread",),
    "Subagents": ("subagents", "subagent-run"), "Terminal": ("terminal",), "Thread": ("thread", "running", "question"),
}
PLATFORM_SCREENS = {("DesignPad", "ipad"): ("design-pad",), ("SidePane", "ipad"): ("changes-pad",), ("SidePane", "duo"): ("duo-files",)}
FLOWS = {"Thread": ("iphone", "TapOpenThread"), "Home": ("iphone", "TapOpenThread"), "Composer": ("iphone", "ComposerMenus"),
         "SidePane": ("ipad-landscape", "SidePaneToggle"), "App": ("iphone", "LaunchHome"), "Windows": ("iphone", "LaunchHome")}
FULL_CONFIGS = {"iphone": ("iphone",), "ipad": ("ipad-landscape", "ipad-portrait"), "duo": ("duo-open", "duo-book", "duo-closed")}

TYPE = re.compile(r"^(?:(?:public|package|internal|open|final|nonisolated|indirect|@\w+(?:\([^)]*\))?)\s+)*"
                  r"(?:struct|class|enum|actor|protocol)\s+(\w+)", re.M)
SUITE = re.compile(r"\b(?:struct|class|enum|actor|extension)\s+(\w+Tests)\b")
# A suite declared at the left margin, down to the brace that closes it there.
SUITE_BODY = re.compile(r"^(?![ \t/])[^\n]*?" + SUITE.pattern + r"(?:[^\n]*\{\}$|.*?^\})", re.M | re.S)
SCREEN = re.compile(r'FixtureScreen\(name: "([\w-]+)"')


@dataclass
class Check:
    id: str
    command: list[str]
    lane: str | None = None  # check.py and the simulator scripts take their own
    env: dict[str, str] = field(default_factory=dict)
    needs: tuple[str, ...] = ()
    minutes: int = 60


def python(*arguments: str) -> list[str]:
    return [sys.executable, *arguments]


def read(root: Path, path: str) -> str:
    try:
        return (root / path).read_text(errors="replace")
    except OSError:
        return ""  # deleted by the change


def matching_suites(root: Path, target: str, types: set[str]) -> list[str]:
    """The target's suites that mention a type the change declares, most mentions first. A mention outside every
    suite, as in a shared helper, counts for each suite in the file."""
    counts: collections.Counter[str] = collections.Counter()
    if types:
        pattern = re.compile(r"\b(?:" + "|".join(sorted(map(re.escape, types))) + r")\b")
        for file in sorted((root / "Tests" / target).rglob("*.swift")):
            text = file.read_text(errors="replace")
            bodies = list(SUITE_BODY.finditer(text))
            for body in bodies:
                if found := len(pattern.findall(body[0])):
                    counts[body[1]] += found
            if found := len(pattern.findall(SUITE_BODY.sub("", text))):
                # A suite nested in a namespace has no body at the margin.
                for suite in dict.fromkeys([body[1] for body in bodies] or SUITE.findall(text)):
                    counts[suite] += found
    return [name for name, _ in counts.most_common()]


def suites_named_for(root: Path, target: str, parts: set[str]) -> list[str]:
    """The target's suites named for an extension file's part: Type+Loops.swift has LoopCycleServerTests."""
    if not parts:
        return []
    stems = sorted({stem for part in parts for stem in (part, part.removesuffix("s"))})
    pattern = re.compile("(?:" + "|".join(map(re.escape, stems)) + ")(?![a-z])")
    return sorted({suite for file in (root / "Tests" / target).rglob("*.swift")
                   for suite in SUITE.findall(file.read_text(errors="replace")) if pattern.match(suite)})


def suite_filter(suites: list[str]) -> str:
    """Matches these suites and what is nested in them. An ID is Module.Suite/test()/File.swift:1:2, and the module
    ShepherdPreviewTests ends in the name of its suite PreviewTests."""
    return r"[./](?:" + "|".join(suites) + r")(?:/|$)"


def plan(paths: list[str], root: Path = ROOT, platforms: tuple[str, ...] | None = None, screens: list[str] | None = None,
         flows: list[str] | None = None, full: bool = False, simulator: bool = True) -> tuple[list[Check], list[str]]:
    """The checks for a change, cheapest first, and notes on what they leave out."""
    notes: list[str] = []
    units: set[str] = set()
    suites: dict[str, set[str]] = collections.defaultdict(set)
    types: set[str] = set()
    extended: set[str] = set()  # the types that Type+Part.swift files extend
    file_parts: set[str] = set()
    release: set[str] = set()
    areas: set[str] = set()
    fixture_screens: list[str] = []
    changed_flows: list[str] = []
    named: set[str] = set()  # platforms whose own files changed
    shared_ui = docs = node = ios_logic = ios_app = mac_app = False
    uncovered: list[str] = []
    targets = {p.name for p in (root / "Tests").iterdir() if p.is_dir()}

    for path in paths:
        parts, name = path.split("/"), Path(path).name
        if path.endswith(".md"):
            docs = True
        elif parts[0] == "Sources" and len(parts) > 2:
            module = "ShepherdCLI" if parts[1] == "shepherd-cli" else parts[1]
            if module + "UnitTests" in targets:
                units.add(module + "UnitTests")
            elif module == "ShepherdViews":  # views both apps draw: the Mac app's tests and every device's screens
                units.add("ShepherdAppUnitTests")
            else:
                uncovered.append(path)
            base, plus, part = Path(path).stem.partition("+")
            declared = set(TYPE.findall(read(root, path)))
            if plus:
                types |= declared
                extended.add(base)
                file_parts.add(part)
            else:
                types |= declared or {base}
            ios_logic |= module in ("ShepherdCore", "ShepherdProtocol", "ShepherdRemote")
            ios_app |= module in IOS_MODULES or path in IOS_SOURCES
            shared_ui |= module in ("ShepherdSidebar", "ShepherdViews")
        elif path.startswith("Packages/ShepherdUI/"):
            units.add("ShepherdUIUnitTests")
            types |= set(TYPE.findall(read(root, path)))
            shared_ui = True
        elif parts[0] == "Tests" and len(parts) > 2 and re.search(r"(Unit|Integration|Preview)Tests$", parts[1]):
            found = SUITE.findall(read(root, path))
            if parts[1].endswith("UnitTests"):
                units.add(parts[1])
            elif found:
                suites[parts[1]].update(found)
            else:
                uncovered.append(path)
        elif path.startswith(f"{IOS}/UIFlows/"):
            ios_app = True
            if name.endswith("Flows.swift"):
                changed_flows += [f"{Path(path).stem}/{test}" for test in re.findall(r"func test(\w+)\(", read(root, path))]
        elif path.startswith(f"{IOS}/"):
            ios_logic = ios_app = True
            shared_ui |= name in ("run-simulator.sh", "run-ui-flows.sh", "build-fixture-app.sh")
            fixture_screens += SCREEN.findall(read(root, path))
        elif path.startswith("App/iOS/") and len(parts) > 3:
            ios_logic = ios_app = True
            areas.add(parts[2])
            if re.search(r"Pad", name) or parts[2] == "DesignPad":
                named.add("ipad")
            elif re.search(r"Duo|Fold|Pose", name):
                named.add("duo")
            else:
                named.update(PLATFORMS)
        elif parts[0] == "App" and (len(parts) == 2 or parts[1] == "AppIconNightly.icon"):
            mac_app = True  # the Mac target alone
        elif parts[0] == "Shepherd.xcodeproj" or path.startswith("App/AppIcon.icon/"):
            mac_app = ios_app = True
        elif parts[0] == "App":
            ios_app = True
        elif parts[0] == "Extensions" or path.startswith("Tests/Extensions/"):
            node = True
        elif path.startswith("Tests/Release/test_"):
            release.add(name)
        elif parts[0] == "scripts" and name.endswith(".py"):
            test = {"machine_queue.py": "test_verify.py", "simulator_device.py": "test_verify.py"}.get(name, f"test_{name}")
            if (root / "Tests/Release" / test).exists():
                release.add(test)
            else:
                uncovered.append(path)
        elif parts[0] == ".github":
            release.add("test_ci_workflow.py")
        else:
            uncovered.append(path)

    checks: list[Check] = []
    if docs:
        release.add("test_doc_links.py")
    for test in sorted(release):
        checks.append(Check("python/" + test[5:-3], python("-m", "unittest", "discover", "-s", "Tests/Release", "-p", test)))
    if node or mac_app:  # the Mac target's 'Embed pi engine' phase needs a staged engine
        checks.append(Check("node/stage", python("scripts/pi_engine.py", "stage")))
    if node:
        engine = root / ".build/pi-engine"
        checks.append(Check("node/fast", python("scripts/node_tests.py", "fast"), needs=("node/stage",),
                            env={"PI_PACKAGE_DIR": str(engine / "Resources/pi-engine"), "NODE": str(engine / "Helpers/node")}))
    for target in sorted(units):
        checks.append(Check("mac/" + target, python("scripts/check.py", target)))
    if ios_logic:
        checks.append(Check("ios/logic", ["bash", f"{IOS}/run.sh", "--fast"], lane="build"))
    for target in sorted(t for t in targets if re.search(r"(Integration|Preview)Tests$", t)):
        # Most specific first, because only the first MATCHED_SUITES run.
        matched = list(dict.fromkeys(suites_named_for(root, target, file_parts) + matching_suites(root, target, types)
                                     + matching_suites(root, target, extended)))
        if left := [s for s in matched[MATCHED_SUITES:] if s not in suites[target]]:
            notes.append(f"{target}: {len(left)} more suites mention the changed types ({', '.join(left[:4])}{', …' if len(left) > 4 else ''})")
        chosen = sorted(suites[target] | set(matched[:MATCHED_SUITES]))
        if chosen:
            env = {"SHEPHERD_PREVIEW_DIR": str(OUT / "shots/mac")} if target.endswith("PreviewTests") else {}
            checks.append(Check("mac/" + target, python("scripts/check.py", target, suite_filter(chosen)), env=env))

    if mac_app:
        checks.append(Check("mac/app", ["xcodebuild", "-project", "Shepherd.xcodeproj", "-scheme", "Shepherd (Dev)",
                                        "-destination", "platform=macOS", "-derivedDataPath", str(MAC_DERIVED), "-clonedSourcePackagesDirPath", ".build",
                                        "-skipPackagePluginValidation", "-skipMacroValidation", "-onlyUsePackageVersionsFromResolvedFile",
                                        "-jobs", str(machine_queue.jobs()), "ARCHS=arm64", "CODE_SIGNING_ALLOWED=NO", "build", "-quiet"],
                            lane="build", needs=("node/stage",)))
        notes.append("mac/app is an unsigned build: it does not check what the entitlements or signing allow")

    touch_ui = bool(areas or shared_ui or fixture_screens or changed_flows or screens or flows)
    if not (ios_app or touch_ui):
        if uncovered:
            notes.append("no check covers: " + ", ".join(uncovered))
        return checks, notes
    checks.append(Check("ios/build", ["xcodebuild", "-project", "Shepherd.xcodeproj", "-scheme", "Shepherd iOS",
                                      "-destination", "generic/platform=iOS Simulator", "-derivedDataPath", str(DERIVED), "-clonedSourcePackagesDirPath", ".build",
                                      "-skipPackagePluginValidation", "-skipMacroValidation", "-onlyUsePackageVersionsFromResolvedFile",
                                      "-jobs", str(machine_queue.jobs()), "ARCHS=arm64", "CODE_SIGNING_ALLOWED=NO", "build", "-quiet"], lane="build"))
    if not simulator:
        if touch_ui:
            notes.append("simulators skipped (--no-simulator): iPhone, iPad and Duo were not checked")
    elif touch_ui:
        chosen_platforms = platforms or tuple(p for p in PLATFORMS if shared_ui or fixture_screens or changed_flows or screens or flows or p in named)
        checks.append(Check("ios/fixture", ["bash", f"{IOS}/build-fixture-app.sh", str(PRODUCTS), str(FIXTURE)], lane="build", needs=("ios/build",)))
        known = {s for file in (root / IOS / "Fixtures").glob("*.swift") for s in SCREEN.findall(file.read_text(errors="replace"))}
        if screens and (unknown := set(screens) - known):
            raise SystemExit(f"no fixture screen named {', '.join(sorted(unknown))} (run-simulator.sh --list prints them)")
        requested = screens or fixture_screens
        if windowed := [s for s in WINDOW_SCREENS if s in requested]:
            fixture_screens = [s for s in fixture_screens if s not in windowed]
            if "duo" in chosen_platforms:
                checks.append(Check("duo/screens-windows",
                                    ["bash", f"{IOS}/run-simulator.sh", "-d", "@duo", "-n", "duo", "-o", str(OUT / "shots/duo"),
                                     "-p", str(PRODUCTS), "-w", "-f", "open", "-r", "portrait", *windowed], needs=("ios/build",),
                                    env={"FIXTURE_WAIT_STEPS": "900"}))
            else:
                notes.append(f"not rendered: {', '.join(windowed)} (they need iPhone Duo's multiple windows: --platforms duo)")
        if len(fixture_screens) > 8:
            notes.append(f"fixtures: rendering 8 of {len(fixture_screens)} screens in the changed fixture files (--screens picks others)")
        for platform in chosen_platforms:
            shown = [s for s in screens or [] if s not in WINDOW_SCREENS]
            if not screens:
                for area in sorted(areas):
                    shown += PLATFORM_SCREENS.get((area, platform), ()) or SCREENS.get(area, CORE)
                shown += fixture_screens[:8]
                if shared_ui or not shown:
                    shown += CORE
            shown = list(dict.fromkeys(s for s in shown if s in known))
            if not shown:  # --screens named window screens alone, and run-simulator.sh refuses an empty list
                continue
            variants = {"iphone": [("", [])], "ipad": [("", [])] + ([("-landscape", ["-r", "landscape"])] if full else []),
                        "duo": [("-" + p, ["-f", p]) for p in (("closed", "open", "book") if full else ("closed", "open"))]}[platform]
            for suffix, options in variants:
                drawn = shown
                if platform == "iphone" or suffix == "-closed":
                    drawn = [s for s in shown if s not in SIDEBAR_SCREENS]
                    if left_out := [s for s in shown if s in SIDEBAR_SCREENS]:
                        where = "iPhone" if platform == "iphone" else "a closed Duo"
                        notes.append(f"not rendered on {where}: {', '.join(left_out)} (their checks read the sidebar)")
                if not drawn:
                    continue
                checks.append(Check(f"{platform}/screens{suffix}",
                                    ["bash", f"{IOS}/run-simulator.sh", "-d", f"@{platform}", "-n", platform, "-o", str(OUT / "shots" / platform),
                                     "-p", str(PRODUCTS), "-a", str(FIXTURE), *options, *drawn], needs=("ios/fixture",),
                                    env={"FIXTURE_WAIT_STEPS": "900"}))  # three minutes to draw: one is not enough on a busy machine
        wanted: dict[str, list[str]] = {}
        picked = flows or changed_flows[:6]
        if len(changed_flows) > 6 and not flows:
            notes.append(f"flows: running 6 of {len(changed_flows)} in the changed flow files (--flows picks others)")
        if picked or full:
            for platform in chosen_platforms:
                for config in FULL_CONFIGS[platform] if full else FULL_CONFIGS[platform][:1]:
                    wanted[config] = picked
        else:
            for area in sorted(areas & FLOWS.keys()):
                config, flow = FLOWS[area]
                if config.split("-")[0] in chosen_platforms and flow not in wanted.setdefault(config, []):
                    wanted[config].append(flow)
        together: dict[tuple[str, ...], list[str]] = {}  # devices that run the same flows share one build of them
        for config, names in wanted.items():
            together.setdefault(tuple(names), []).append(config)
        for names, configs in together.items():
            checks.append(Check("flows/" + ",".join(configs),
                                ["bash", f"{IOS}/run-ui-flows.sh", "-c", ",".join(configs), "-s", "both" if full else "light",
                                 "-o", str(OUT / "flows"), "-p", str(PRODUCTS), "-a", str(FIXTURE), *(["-f", ",".join(names)] if names else [])],
                                needs=("ios/fixture",), minutes=30 + 30 * len(configs)))
        if left := [p for p in PLATFORMS if p not in chosen_platforms]:
            notes.append(f"not planned: {', '.join(left)} (--platforms adds them)")
    if uncovered:
        notes.append("no check covers: " + ", ".join(uncovered))
    return checks, notes


def git(*arguments: str, **options) -> str:
    return subprocess.run(["git", *arguments], cwd=ROOT, check=True, capture_output=True, text=True, **options).stdout


def changed_paths(base: str) -> list[str]:
    merge_base = git("merge-base", base, "HEAD").strip()
    tracked = git("diff", "--name-only", "-z", "--no-renames", merge_base).split("\0")
    untracked = git("ls-files", "--others", "--exclude-standard", "-z").split("\0")
    return sorted(set(filter(None, tracked + untracked)))


def tree() -> str:
    """The working tree as a git tree id (uncommitted and untracked files included); the real index is not touched."""
    with tempfile.TemporaryDirectory() as scratch:
        index = Path(scratch) / "index"
        shutil.copy(git("rev-parse", "--path-format=absolute", "--git-path", "index").strip(), index)
        env = dict(os.environ, GIT_INDEX_FILE=str(index))
        git("add", "-A", env=env)
        return git("write-tree", env=env).strip()


def descendants(pid: int) -> list[int]:
    children = collections.defaultdict(list)
    for line in subprocess.run(["ps", "-Ao", "pid=,ppid="], capture_output=True, text=True).stdout.splitlines():
        child, parent = map(int, line.split())
        children[parent].append(child)
    found, queue = [], [pid]
    while queue:
        queue += (next_ := children[queue.pop()])
        found += next_
    return found


def stop(process: subprocess.Popen) -> None:
    """End a check and what it started. bash runs its cleanup trap once its own foreground command has ended."""
    for pid in descendants(process.pid):
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    process.terminate()
    try:
        process.wait(60)
    except subprocess.TimeoutExpired:
        process.kill()


# Swift Testing's closing line. It prints test arguments too, and one can hold a whole summary line of another run.
SUMMARY = re.compile(r'[✔✘\U000F0000-\U0010FFFF] +Test run with (\d+) tests?(?: in \d+ suites?)?'
                     r' (?:passed|failed) after [\d.]+ seconds?(?: with [^"\n]*)?\.')


def ran_nothing(text: str) -> bool:
    """Whether the run matched no test: by the runner's summary when the log ends with one, else by any mention."""
    if summary := SUMMARY.fullmatch(text.rstrip().rpartition("\n")[2]):
        return summary[1] == "0"
    return "Test run with 0 tests" in text


def run(check: Check, log: Path) -> tuple[str, str]:
    """Run one check: (passed | failed | not run, why)."""
    command = list(check.command)
    for index, argument in enumerate(command):
        if argument.startswith("@"):  # the platform's reusable simulator
            device = subprocess.run(python("scripts/simulator_device.py", "ensure", argument[1:]), cwd=ROOT, capture_output=True, text=True)
            if device.returncode:
                return "not run", (device.stderr or device.stdout).strip()
            command[index] = device.stdout.strip()
    if any(folder in " ".join(command) for folder in ("ios-dd", "mac-dd")) and shutil.disk_usage(ROOT).free < MIN_FREE_GB << 30:
        return "not run", f"less than {MIN_FREE_GB} GB free"
    log.parent.mkdir(parents=True, exist_ok=True)
    # No new session: a caller that kills this process group must take the check with it.
    if check.lane:
        command = python("scripts/machine_queue.py", "run", check.lane, "--", *command)
    with log.open("w") as output:
        process = subprocess.Popen(command, cwd=ROOT, env=dict(os.environ, **check.env), text=True, stdin=subprocess.DEVNULL,
                                   stdout=output, stderr=subprocess.STDOUT)
        # Time waiting for a turn is not the check's own: the deadline moves until the log stops saying so.
        deadline, waiting = time.monotonic() + check.minutes * 60, ""
        try:
            while process.poll() is None:
                last = tail(log, 1)
                if last.startswith(("Waiting for the ", "Load is ")):
                    deadline = time.monotonic() + check.minutes * 60
                    if last != waiting:
                        print(f"    {last}", flush=True)
                        waiting = last
                if time.monotonic() > deadline:
                    stop(process)
                    return "failed", f"no result after {check.minutes} min (load {os.getloadavg()[0]:.0f})"
                time.sleep(1)
        except BaseException:
            stop(process)
            raise
    text = log.read_text(errors="replace")
    if check.id.split("/")[0] in (*PLATFORMS, "flows") and (missing := re.findall(r"^not run: (.*)", text, re.M)):
        # One device's skip must not hide another's failure, or a script that stopped before it reported its results.
        failure = re.search(r"^(?:FAIL|FINDINGS|NOT ANALYZED)\b.*", text, re.M)
        stopped = check.id.startswith("flows/") and not re.search(r"^Results in ", text, re.M)
        if process.returncode and (failure or stopped):
            return "failed", f"{failure[0] if failure else f'exit {process.returncode}'}; not run: {', '.join(missing)}"
        return "not run", "; ".join(missing)
    if process.returncode:
        load = os.getloadavg()[0]
        return "failed", f"exit {process.returncode}" + (f", load {load:.0f}: may be the machine" if machine_queue.overloaded() else "")
    # A filter that matches nothing exits 0.
    if check.id.startswith("mac/") and ran_nothing(text):
        return "failed", "no tests ran"
    return "passed", ""


def tail(log: Path, lines: int) -> str:
    try:
        return "\n".join(log.read_text(errors="replace").rstrip().splitlines()[-lines:])
    except OSError:
        return ""


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--plan", action="store_true")
    parser.add_argument("--failed", action="store_true")
    parser.add_argument("--again", action="store_true", help="rerun checks that already passed on these files")
    parser.add_argument("--full", action="store_true")
    parser.add_argument("--no-simulator", action="store_true")
    parser.add_argument("--base", default="origin/nightly")
    split = lambda text: [item for item in text.split(",") if item]
    parser.add_argument("--platforms", type=split)
    parser.add_argument("--screens", type=split)
    parser.add_argument("--flows", type=split)
    args = parser.parse_args()
    if args.platforms and (bad := set(args.platforms) - set(PLATFORMS)):
        parser.error(f"unknown platform {', '.join(sorted(bad))}")
    checks, notes = plan(changed_paths(args.base), platforms=tuple(args.platforms or ()) or None, screens=args.screens,
                         flows=args.flows, full=args.full, simulator=not args.no_simulator)
    if not args.plan:
        OUT.mkdir(parents=True, exist_ok=True)
    results_file = OUT / "results.json"
    if args.plan:
        for check in checks:
            print(f"{check.id:38} {' '.join(check.command).replace(str(ROOT) + '/', '').replace(sys.executable, 'python3')[:150]}")
        print(*(f"note: {note}" for note in notes), sep="\n")
        return 0
    with check_py.build_output_in_use(), (OUT / "lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print("Waiting for this checkout's other verify run; what it passes is not run again", flush=True)
            fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            results = json.loads(results_file.read_text())
        except (OSError, ValueError):
            results = {}
        state = tree()
        outcome: dict[str, str] = {}
        turn = contextlib.ExitStack()  # one place in the build line for build steps in a row, not one each
        for check in checks:
            if check.lane != "build":
                turn.close()
            key = hashlib.sha256(json.dumps([check.command, check.env], sort_keys=True).encode()).hexdigest()[:16]
            last = results.get(check.id, {})
            same = last.get("key") == key and last.get("status") == "passed"
            # A build is a step, not evidence: it is incremental, and what needs it must see this tree's.
            step = check.id in ("mac/app", "ios/build", "ios/fixture", "node/stage")
            if same and not args.again and (last.get("tree") == state or (args.failed and not step)):
                outcome[check.id] = "passed" if last.get("tree") == state else "passed earlier, files changed since"
                print(f"  {outcome[check.id]:8} {check.id} (kept)", flush=True)
                continue
            if blocked := [need for need in check.needs if not outcome.get(need, "").startswith("passed")]:
                status, why, seconds = "not run", f"{blocked[0]} did not pass", 0.0
            else:
                print(f"  running  {check.id}", flush=True)
                if check.lane == "build" and "build" not in machine_queue.held():
                    turn.enter_context(machine_queue.lane("build", "verify.py"))
                started = time.monotonic()
                status, why = run(check, OUT / "logs" / (re.sub(r"[/,]", "-", check.id) + ".log"))
                seconds = time.monotonic() - started
            outcome[check.id] = status
            print(f"  {status:8} {check.id} ({seconds:.0f}s){': ' + why if why else ''}", flush=True)
            if status == "failed":
                print("    " + tail(OUT / "logs" / (re.sub(r"[/,]", "-", check.id) + ".log"), 12).replace("\n", "\n    "), flush=True)
            results[check.id] = {"tree": state, "key": key, "status": status, "why": why, "seconds": round(seconds)}
            results_file.write_text(json.dumps(results, indent=1))
        turn.close()
        if tree() != state:
            print("Files changed while this ran: run it again for a result on the current files.")
            return 1
    counts = collections.Counter(outcome.values())
    print(f"\n{', '.join(f'{n} {status}' for status, n in counts.items()) or 'Nothing to check'} · tree {state[:10]} · {OUT.relative_to(ROOT)}")
    print(*(f"note: {note}" for note in notes), sep="\n")
    return 1 if counts["failed"] else 3 if counts["not run"] else 0


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
