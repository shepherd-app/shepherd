#!/usr/bin/env python3
"""Run the Python tests (Tests/Release), several files at once.

    release_tests.py [--jobs N] [-v]

The same tests as `python3 -m unittest discover -s Tests/Release`, one process per file, the file with the most to do
first: two files take most of the time. A file's output is printed when it ends. Exits 1 when a test failed, a file ended
without unittest's summary, or a file ran no test. For one file, use `discover -p <file>`.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
FOLDER = ROOT / "Tests" / "Release"
SLOWEST = ("test_publication.py", "test_verify.py", "test_release_pipeline.py")  # started first; the order changes no result
SUMMARY = re.compile(r"^Ran (\d+) tests? in [\d.]+s\n\n(OK|FAILED|NO TESTS RAN)\b(?:.*?skipped=(\d+))?", re.M)


def ordered(files: list[Path]) -> list[Path]:
    return sorted(files, key=lambda file: (SLOWEST.index(file.name) if file.name in SLOWEST else len(SLOWEST), file.name))


def run(file: Path, verbose: bool) -> tuple[int, int, int, float, str]:
    """The file's tests: exit status, how many ran, how many of those were skipped, seconds and output."""
    started = time.monotonic()
    done = subprocess.run([sys.executable, "-m", "unittest", "discover", "-s", str(file.parent), "-p", file.name, *(["-v"] if verbose else [])],
                          cwd=ROOT, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
    summaries = SUMMARY.findall(done.stdout)
    # A process that ends early can still exit 0, so only the summary says that every test ran.
    ran, skipped = (int(summaries[-1][0]), int(summaries[-1][2] or 0)) if summaries else (0, 0)
    return done.returncode or (0 if ran and summaries[-1][1] == "OK" else 1), ran, skipped, time.monotonic() - started, done.stdout


def main(argv: list[str], folder: Path = FOLDER) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--jobs", type=int, default=min(4, os.cpu_count() or 1), help="files at once (default: 4, or one per core)")
    parser.add_argument("-v", "--verbose", action="store_true")
    args = parser.parse_args(argv)
    files = ordered(list(folder.glob("test*.py")))
    if not files:
        print(f"no tests in {folder}", file=sys.stderr)
        return 1
    started, total, total_skipped, failed = time.monotonic(), 0, 0, []
    with ThreadPoolExecutor(max(1, args.jobs)) as pool:
        pending = {pool.submit(run, file, args.verbose): file.name for file in files}
        for future in as_completed(pending):
            status, ran, skipped, seconds, text = future.result()
            total, total_skipped = total + ran, total_skipped + skipped
            print(f"{'FAILED' if status else 'ok':6} {pending[future]} ({ran} tests{f', {skipped} skipped' if skipped else ''}, {seconds:.1f}s)", flush=True)
            if status or args.verbose:
                print(text, flush=True)
            if status:
                failed.append(pending[future])
    print(f"\nRan {total} tests in {len(files)} files in {time.monotonic() - started:.1f}s: "
          + (f"FAILED ({', '.join(sorted(failed))})" if failed else "OK") + (f" (skipped={total_skipped})" if total_skipped else ""))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
