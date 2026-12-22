#!/usr/bin/env python3
"""Run one tier of Tests/Extensions with `node --test`.

    node_tests.py fast|pi|canary|all [--mcp-only|--without-mcp] [node --test options]

The tier is in the file name:
  *.test.mjs         fast: loads the extensions in this process against stand-ins; seconds.
  *.pi.test.mjs      slow: launches a real pi (the pinned engine) against a fake provider.
  *.canary.test.mjs  pin canary: pi's own upstream behaviour; run when scripts/pi-engine-pin.json
                     or Extensions/shepherd-pi/ change, not on every pull request.

CI splits each tier by whether the test needs the Swift thread-MCP helper. Without a split
option, run both halves. `all` runs every tier. Needs PI_PACKAGE_DIR (the staged or installed pi package) for any file that
loads pi; `node` is `$NODE` when set, so the staged Node can be used.
"""
import os
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
FOLDER = ROOT / "Tests" / "Extensions"


# These fixtures run Shepherd's native MCP bridge. Tests of the stock SDK's MCP modules
# or an in-process stand-in still run on Linux. Keep the split independent of the tier.
MCP_HELPER = {
    "loop-scope.test.mjs",
    "cli-subprocess.pi.test.mjs",
    "context-mcp.pi.test.mjs",
    "defer-tools.pi.test.mjs",
    "mcp-cleanup.pi.test.mjs",
    "mcp-parent.pi.test.mjs",
    "mcp-project.pi.test.mjs",
    "one-core.pi.test.mjs",
    "pi-mcp-sign-in-trust.pi.test.mjs",
    "pi-mcp.pi.test.mjs",
    "builtin-extensions.canary.test.mjs",
    "pi-mcp.canary.test.mjs",
}


def files(tier: str, *, mcp=None) -> list[str]:
    every = sorted(FOLDER.glob("*.test.mjs"))
    pick = {"pi": lambda f: f.name.endswith(".pi.test.mjs"), "canary": lambda f: f.name.endswith(".canary.test.mjs"),
            "fast": lambda f: not f.name.endswith((".pi.test.mjs", ".canary.test.mjs")), "all": lambda f: True}[tier]
    return [str(f.relative_to(ROOT)) for f in every if pick(f) and (mcp is None or (f.name in MCP_HELPER) == mcp)]


def main(argv: list[str]) -> int:
    if not argv or argv[0] not in ("fast", "pi", "canary", "all"):
        sys.stderr.write(__doc__)
        return 2
    options = argv[1:]
    mcp = None
    if options and options[0] in ("--mcp-only", "--without-mcp"):
        mcp = options.pop(0) == "--mcp-only"
    selected = files(argv[0], mcp=mcp)
    if not selected:  # Bare `node --test` would discover unrelated files.
        sys.stderr.write(f"No Node tests selected for {argv[0]}\n")
        return 1
    node = os.environ.get("NODE", "node")
    os.chdir(ROOT)
    os.execvp(node, [node, "--test", *options, *selected])


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
