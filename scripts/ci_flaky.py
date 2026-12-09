#!/usr/bin/env python3
"""Retry a Swift test run's failures once, and say which of them were flaky.

A failing lane is not trusted as it stands, and not forgiven either: the failed tests run once more
by themselves. One that passes on the retry is FLAKY: it is listed in the job summary and in the
lane's artifact. One that fails again is a failure. One that was flaky in this run and in an earlier
run of the same lane (two of the last five) fails the run, because a test that keeps flaking has
stopped telling anyone anything.

    ci_flaky.py modules LIST SELECTION          the test modules with a test ID in LIST that SELECTION matches
    ci_flaky.py retry-filter RESULTS SELECTION   a --filter regex naming the tests RESULTS records as failed,
                                                 and the SELECTION of each module that crashed
    ci_flaky.py settle --first RESULTS --retry RESULTS --lane NAME [--history FILE] [--record] [--out DIR] [--log FILE]
    ci_flaky.py digest DIR                       the flaky tests of every lane's flaky-<lane>.json in DIR, as Markdown

A lane runs `swift test` once per test module (`modules`), because SwiftPM writes no results at all when
one module's process crashes, which would hide every other module's failures. RESULTS is the folder of
those runs: `<Module>.xml` from `--xunit-output`, Swift Testing's `<Module>-swift-testing.xml` beside it,
and `failed-modules`, one line per module whose run exited non-zero. A module listed there with no
failure recorded crashed: its whole selection is retried, and the crash is reported as `<Module> (crashed)`.
Exits 1 when `settle` finds anything that must fail the run.

`settle` also lists the tests skipped because Vision could not read text on the runner (`OCR_SKIP`), so the coverage
a hosted runner loses stays in the summary: a test skipped by its trait is in RESULTS, and one cancelled partway
(which RESULTS records as passed) is in the first run's `--log`.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import sys
import xml.etree.ElementTree as ET

REPEAT_WINDOW = 5  # runs of one lane, this one included
REPEAT_LIMIT = 2   # flaky in this many of them fails the run
# How `TextRecognition.skipReason` (Tests/ShepherdTestSupport/TextRecognition.swift) starts.
OCR_SKIP = "Vision text recognition unavailable"


def result_files(folder: Path, module: str | None = None) -> list[Path]:
    names = ("*.xml",) if module is None else (f"{module}.xml", f"{module}-swift-testing.xml")
    return sorted(path for name in names for path in folder.glob(name) if path.is_file())


def read_results(folder: Path, module: str | None = None) -> tuple[set[str], set[str]]:
    """The IDs that ran, and the IDs that failed, as `swift test list` writes them: Module.Suite/name()."""
    ran, failed = set(), set()
    for path in result_files(folder, module):
        try:
            root = ET.parse(path).getroot()
        except ET.ParseError as error:
            # A run that crashed leaves its file cut off: what it records is not what ran.
            print(f"{path.name} ends early ({error}); the run stopped before it was written", file=sys.stderr)
            continue
        for case in root.iter("testcase"):
            test_id = f"{case.get('classname')}/{case.get('name')}"
            if case.find("skipped") is not None:
                continue
            ran.add(test_id)
            if case.find("failure") is not None or case.find("error") is not None:
                failed.add(test_id)
    return ran, failed


def modules(test_ids: list[str], selection: str) -> list[str]:
    return sorted({test_id.split(".", 1)[0] for test_id in test_ids if re.search(selection, test_id)})


def crashed(folder: Path) -> set[str]:
    """The modules whose run exited non-zero without recording a failure: the process crashed or never reported."""
    listed = folder / "failed-modules"
    names = set(listed.read_text().split()) if listed.is_file() else set()
    return {name for name in names if not read_results(folder, name)[1]}


def retry_filter(failed: set[str], crashes: set[str] = frozenset(), selection: str = "") -> str:
    # Swift Testing matches the filter against the ID followed by "/<file>:<line>:<column>".
    parts = ["^(?:" + "|".join(re.escape(name) for name in sorted(failed)) + ")(?:/|$)"] if failed else []
    # A selection need not start at the ID's start, so it looks ahead from there.
    parts += [f"^(?={re.escape(module)}\\.)(?=.*?(?:{selection}))" for module in sorted(crashes)]
    return "|".join(parts)


def ocr_skips(folder: Path, log: Path | None = None) -> list[str]:
    """The tests skipped, or cancelled partway, because Vision could not read text on this runner."""
    names = set()
    for path in result_files(folder):
        try:
            root = ET.parse(path).getroot()
        except ET.ParseError:
            continue
        for case in root.iter("testcase"):
            skipped = case.find("skipped")
            if skipped is not None and OCR_SKIP in (skipped.text or "") + skipped.get("message", ""):
                names.add(f"{case.get('classname')}/{case.get('name')}")
    if log is not None and log.is_file():
        cancelled = r'Test (\S+) was cancelled after [^:\n]*: "' + re.escape(OCR_SKIP)
        names |= set(re.findall(cancelled, log.read_text(errors="replace")))
    return sorted(names)


def crash_name(module: str) -> str:
    return f"{module} (crashed)"


def settle(first: Path, retry: Path, history: list[list[str]]) -> dict:
    """What the run's failures were worth. `history` is the earlier runs' flaky lists, oldest first."""
    _, failed = read_results(first)
    ran_again, failed_again = read_results(retry)
    crashes, crashed_again = crashed(first), crashed(retry)
    # A test the retry never ran has not passed. A crashed module's retry ran its whole selection: anything that
    # failed there failed, and the crash was flaky only if the retry wrote that module's results.
    still_failing = {name for name in failed if name in failed_again or name not in ran_again} | failed_again
    still_failing |= {crash_name(module) for module in crashes
                      if module in crashed_again or not result_files(retry, module)}
    still_failing |= {crash_name(module) for module in crashed_again}
    flaky = sorted((failed | {crash_name(module) for module in crashes}) - still_failing)
    still_failing = sorted(still_failing)
    recent = history[-(REPEAT_WINDOW - 1):]
    repeated = [name for name in flaky if 1 + sum(name in earlier for earlier in recent) >= REPEAT_LIMIT]
    return {"failed": still_failing, "flaky": flaky, "repeated": repeated}


def report(verdict: dict, lane: str, ocr_skipped: list[str] = ()) -> str:
    lines = [f"### Swift tests, lane `{lane}`"]
    lines += [f"- FAILED (again on retry): `{name}`" for name in verdict["failed"]]
    lines += [f"- FLAKY (passed on retry): `{name}`" + ("; flaky in an earlier run too, so this run fails"
                                                       if name in verdict["repeated"] else "") for name in verdict["flaky"]]
    if len(lines) == 1:
        lines.append("- no failures")
    if ocr_skipped:
        lines.append(f"- SKIPPED, no Vision text recognition on this runner: {len(ocr_skipped)} tests")
        lines += [f"  - `{name}`" for name in ocr_skipped]
    return "\n".join(lines) + "\n"


def digest(folder: Path) -> str:
    """The tests that flaked in any lane, for the nightly run to post. Empty when none did."""
    lines = []
    for path in sorted(folder.rglob("flaky-*.json")):
        found = json.loads(path.read_text())
        lines += [f"- `{name}` (lane `{found['lane']}`)" for name in found["flaky"]]
    return "\n".join(lines) + "\n" if lines else ""


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    commands = parser.add_subparsers(dest="command", required=True)
    listing = commands.add_parser("modules")
    listing.add_argument("tests", type=Path)
    listing.add_argument("selection")
    retrying = commands.add_parser("retry-filter")
    retrying.add_argument("results", type=Path)
    retrying.add_argument("selection")
    commands.add_parser("digest").add_argument("folder", type=Path)
    run = commands.add_parser("settle")
    run.add_argument("--first", type=Path, required=True)
    run.add_argument("--retry", type=Path, required=True)
    run.add_argument("--lane", required=True)
    run.add_argument("--history", type=Path, help="the lane's record of earlier runs (JSON)")
    run.add_argument("--record", action="store_true", help="add this run to --history")
    run.add_argument("--out", type=Path, help="a folder to write flaky-<lane>.json into")
    run.add_argument("--log", type=Path, help="the first run's output, for the tests cancelled without text recognition")
    args = parser.parse_args(argv)

    if args.command == "digest":
        print(digest(args.folder), end="")
        return 0
    if args.command == "modules":
        found = modules(args.tests.read_text().splitlines(), args.selection)
        if not found:
            print(f"no test module has a test matching {args.selection!r}", file=sys.stderr)
            return 1
        print("\n".join(found))
        return 0
    if args.command == "retry-filter":
        _, failed = read_results(args.results)
        crashes = crashed(args.results)
        if not failed and not crashes:
            print("no failed tests recorded", file=sys.stderr)
            return 1
        print(retry_filter(failed, crashes, args.selection))
        return 0

    earlier: list[list[str]] = []
    if args.history and args.history.is_file():
        try:
            earlier = json.loads(args.history.read_text())["runs"]
        except (ValueError, KeyError, TypeError):
            earlier = []
    verdict = settle(args.first, args.retry, earlier)
    text = report(verdict, args.lane, ocr_skips(args.first, args.log))
    print(text, end="")
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
            summary.write(text)
    if args.out:
        args.out.mkdir(parents=True, exist_ok=True)
        (args.out / f"flaky-{args.lane}.json").write_text(json.dumps({"lane": args.lane, **verdict}, indent=1) + "\n")
    if args.history and args.record:
        args.history.parent.mkdir(parents=True, exist_ok=True)
        args.history.write_text(json.dumps({"runs": (earlier + [verdict["flaky"]])[-REPEAT_WINDOW:]}) + "\n")
    return 1 if verdict["failed"] or verdict["repeated"] else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
