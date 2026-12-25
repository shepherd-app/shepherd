#!/usr/bin/env python3
"""Rewrite a validation golden from what the current code produces.

    scripts/regenerate_golden.py c-wire     # Tests/Fixtures/c-wire.json, the codec section
    scripts/regenerate_golden.py c-state    # Tests/Fixtures/c-state.json, every observed row
    scripts/regenerate_golden.py eval-surface  # evals/surface.json, what a Claude Code thread is given

Runs the golden's unit test with SHEPHERD_REGENERATE_GOLDEN=1, which writes the fixture instead of
comparing. Read `git diff -- Tests/Fixtures` before you commit: every changed row must come from a
feature or fix commit you can name. A diff that only reorders or escapes text is a codec bug, not a
golden to bless. c-wire's `sequences` half needs the scratch host and is not regenerated here.
"""
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

GOLDENS = {
    "c-wire": ("ShepherdProtocolUnitTests", "WireCodecTests/wireMatchesGolden", "Tests/Fixtures/c-wire.json"),
    "c-state": ("ShepherdSessionsUnitTests", "StateStoreTests/historicalFilesLoadAndRewriteAsRecorded", "Tests/Fixtures/c-state.json"),
    "eval-surface": ("ShepherdSessionsUnitTests", "EvalSurfaceTests", "evals/surface.json"),
}


def main(argv):
    if len(argv) != 2 or argv[1] not in GOLDENS:
        print(__doc__, file=sys.stderr)
        return 2
    target, filter_, fixture = GOLDENS[argv[1]]
    env = dict(os.environ, SHEPHERD_REGENERATE_GOLDEN="1")
    result = subprocess.run([sys.executable, "scripts/check.py", target, filter_], cwd=ROOT, env=env)
    if result.returncode:
        print(f"regeneration run failed; {fixture} was not written", file=sys.stderr)
        return result.returncode
    subprocess.run(["git", "--no-pager", "diff", "--stat", "--", fixture], cwd=ROOT)
    print(f"Review `git diff -- {fixture}` before committing.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
