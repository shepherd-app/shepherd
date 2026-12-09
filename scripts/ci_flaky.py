#!/usr/bin/env python3
"""Retry a Swift test run's failures once, and say which of them were flaky.

A failing lane is not trusted as it stands, and not forgiven either: the failed tests run once more
by themselves. One that passes on the retry is FLAKY: it is listed in the job summary and in the
lane's artifact. One that fails again is a failure. One that was flaky in this run and in an earlier
run of the same lane (two of the last five) fails the run, because a test that keeps flaking has
stopped telling anyone anything.

    ci_flaky.py retry-filter RESULTS             a --filter regex naming the tests RESULTS records as failed
    ci_flaky.py settle --first RESULTS --retry RESULTS --lane NAME [--history FILE] [--record] [--out DIR]
    ci_flaky.py digest DIR                       the flaky tests of every lane's flaky-<lane>.json in DIR, as Markdown

RESULTS is the path given to `swift test --xunit-output`. SwiftPM writes Swift Testing's results
beside it as `<name>-swift-testing.xml`; both are read. Exits 1 when `settle` finds anything that
must fail the run.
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


def result_files(base: Path) -> list[Path]:
    return [path for path in (base, base.with_name(base.stem + "-swift-testing.xml")) if path.is_file()]


def read_results(base: Path) -> tuple[set[str], set[str]]:
    """The IDs that ran, and the IDs that failed, as `swift test list` writes them: Module.Suite/name()."""
    ran, failed = set(), set()
    for path in result_files(base):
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


def retry_filter(failed: set[str]) -> str:
    # Swift Testing matches the filter against the ID followed by "/<file>:<line>:<column>".
    return "^(?:" + "|".join(re.escape(name) for name in sorted(failed)) + ")(?:/|$)"


def settle(first: Path, retry: Path, history: list[list[str]]) -> dict:
    """What the run's failures were worth. `history` is the earlier runs' flaky lists, oldest first."""
    _, failed = read_results(first)
    ran_again, failed_again = read_results(retry)
    # A test the retry never ran has not passed.
    still_failing = sorted(name for name in failed if name in failed_again or name not in ran_again)
    flaky = sorted(failed - set(still_failing))
    recent = history[-(REPEAT_WINDOW - 1):]
    repeated = [name for name in flaky if 1 + sum(name in earlier for earlier in recent) >= REPEAT_LIMIT]
    return {"failed": still_failing, "flaky": flaky, "repeated": repeated}


def report(verdict: dict, lane: str) -> str:
    lines = [f"### Swift tests, lane `{lane}`"]
    lines += [f"- FAILED (again on retry): `{name}`" for name in verdict["failed"]]
    lines += [f"- FLAKY (passed on retry): `{name}`" + ("; flaky in an earlier run too, so this run fails"
                                                       if name in verdict["repeated"] else "") for name in verdict["flaky"]]
    if len(lines) == 1:
        lines.append("- no failures")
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
    commands.add_parser("retry-filter").add_argument("results", type=Path)
    commands.add_parser("digest").add_argument("folder", type=Path)
    run = commands.add_parser("settle")
    run.add_argument("--first", type=Path, required=True)
    run.add_argument("--retry", type=Path, required=True)
    run.add_argument("--lane", required=True)
    run.add_argument("--history", type=Path, help="the lane's record of earlier runs (JSON)")
    run.add_argument("--record", action="store_true", help="add this run to --history")
    run.add_argument("--out", type=Path, help="a folder to write flaky-<lane>.json into")
    args = parser.parse_args(argv)

    if args.command == "digest":
        print(digest(args.folder), end="")
        return 0
    if args.command == "retry-filter":
        _, failed = read_results(args.results)
        if not failed:
            print("no failed tests recorded", file=sys.stderr)
            return 1
        print(retry_filter(failed))
        return 0

    earlier: list[list[str]] = []
    if args.history and args.history.is_file():
        try:
            earlier = json.loads(args.history.read_text())["runs"]
        except (ValueError, KeyError, TypeError):
            earlier = []
    verdict = settle(args.first, args.retry, earlier)
    text = report(verdict, args.lane)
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
