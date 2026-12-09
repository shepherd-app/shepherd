#!/usr/bin/env python3
"""Plan a CI run: which tiers run, and how the full Swift suite splits into lanes.

Tiers (docs/testing.md#ci):
  fast    no CI event (pull requests into `nightly` run no CI); `--tier fast` locally: Swift unit tests, the Python tests, the Node tests that do not
          launch pi, and the deterministic iOS checks.
  full    pull requests into `master`, `master` pushes, manual runs and the `full-ci` label: the fast tier plus the Swift integration suites and previews on four lanes and the
          Node tests that launch a real pi.
  larger-text  a manual run with `larger_text`: the full tier, with the previews' larger-text pass as well.
  canary  the upstream-pi behaviour tests; only when the engine pin or its patches change.

Previews render light and dark at text scale 1 in the full tier; only a manual `larger_text` run adds text scale 1.3.

ci_plan.py changed.txt [--tier fast|full|larger-text | --ui-diagnostics] prints swift, tier, filters, lanes, previews
and canary.
ci_plan.py --validate test-list.txt '<filters JSON>' checks native matches and prints a regex.
ci_plan.py --lane test-list.txt <lane> ['<filters JSON>'] prints the lane's optional selection.
Both validation modes record selected IDs beside the inventory as swift-selected-tests.txt.
"""
from __future__ import annotations

import fnmatch
import json
from pathlib import Path
import re
import sys

# `*` crosses folders: these patterns name whole trees and extensions.
NO_SWIFT = (
    "docs/*", "*.md", "LICENSE",
    ".github/ISSUE_TEMPLATE/*", ".github/pull_request_template.md",
    ".github/workflows/release.yml", ".github/workflows/release-build.yml",
    ".github/CODEOWNERS",
    "App/iOS/*", "Tests/ShepherdIOSChecks/*", "App/Info.plist", "App/*.icon/*", "App/*.entitlements",
    "App/ShepherdLauncher.swift",
    "Tests/Extensions/*.mjs", "Tests/Extensions/fixtures/*", "Tests/Release/*",
    "scripts/release*.py", "scripts/sign-*.sh",
    "scripts/context-budget.json", "scripts/test-browser-persistence.py", "scripts/validate.py",
    "scripts/upload-sentry-symbols.py", "scripts/context_budget.py",
    # The Xcode project and its own resolved packages: the Mac app's build, which `swift test`
    # does not read. The root Package.resolved stays: it pins what `swift build` fetches.
    "Shepherd.xcodeproj/*",
)

# A change to the engine pin or its patches is the one reason to run the pin-canary tier.
CANARY_PATHS = ("scripts/pi-engine-pin.json", "scripts/pi-engine-patches/*")

# The fast tier's Swift selection: every `*UnitTests` target, nothing that starts a process or a window.
UNIT_TESTS = r"^[^.]*UnitTests\."

# Manual diagnostics report a different check name and cannot satisfy the required CI gate.
UI_DIAGNOSTICS = [r"^ShepherdAppIntegrationTests\." + name + r"/" for name in (
    "ComposerMenuTests", "ThreadCodeBlockTests", "PaneControlTests", "ThreadScrollingTests", "IdleCostTests",
    "ThreadCompletionMatrixTests", "ThreadCompletionReproductionTests", "RemoteBrowserDriveTests", "ThreadJumpPressTests",
    "ThreadTailGuardTests",
)]

# Pixel-scanning and performance suites that take minutes each. The full tier runs them with everything
# else; the manual UI diagnostics run them alone.
DEEP = (
    "ShepherdAppIntegrationTests.ThreadCompletionReproductionTests",
    "ShepherdAppIntegrationTests.ThreadCompletionMatrixTests",
    "ShepherdAppIntegrationTests.ThreadTailFlowTests",
    "ShepherdAppIntegrationTests.ThreadSendScrollTests",
    "ShepherdAppIntegrationTests.ThreadBlankScreenTests",
    "ShepherdAppIntegrationTests.DesignPerformanceTests",
)
UI_DIAGNOSTICS += ["^" + re.escape(name) + r"[./]" for name in DEEP
                   if not any(re.search(pattern, name + "/") for pattern in UI_DIAGNOSTICS)]

APP = r"^ShepherdAppIntegrationTests\."

# Fixed groups balanced from a full run's suite times (October 2026: thread 771 s, features 716 s,
# app 684 s, other 580 s). Unknown app suites go to app, everything outside the app target to
# other, so a new suite never disappears. Keep the entire Sessions target together: its
# process-lifetime regressions depend on ordering. Rebalance from completed logs, never adaptively.
_FEATURES = r"(?:Composer|Design|Review|GitDiff|GitWorktree|RemoteWorktree|Worktree|NewThread|ListPerformance|Browser|RemoteBrowser|MCPCallback)"
_THREAD = r"Thread(?!CompletionReproduction)"
FULL_LANES = {
    "thread": APP + _THREAD,
    "features": APP + _FEATURES,
    "app": APP + r"(?!" + _THREAD + "|" + _FEATURES + ")",
    "other": r"^(?!ShepherdAppIntegrationTests\.)",
}


def affects_swift(paths: list[str]) -> bool:
    return any(path.startswith("Extensions/") or not any(fnmatch.fnmatchcase(path, p) for p in NO_SWIFT)
               for path in paths)


def runs_canary(paths: list[str]) -> bool:
    return any(fnmatch.fnmatchcase(path, pattern) for path in paths for pattern in CANARY_PATHS)


def validated_filter(test_ids: list[str], filters: list[str]) -> str:
    """Validate the planner's selection against the runner's actual native test inventory."""
    if not filters:
        raise ValueError("filtered runs require at least one suite pattern")
    for pattern in filters:
        if not any(re.search(pattern, test_id) for test_id in test_ids):
            raise ValueError(f"no native tests matched {pattern!r}")
    return "|".join(f"(?:{pattern})" for pattern in filters)


def validated_lane(test_ids: list[str], lane: str, filters: list[str] | None = None) -> str:
    if lane not in FULL_LANES:
        raise ValueError(f"unknown full-test lane {lane!r}")
    if not test_ids:
        raise ValueError("native test inventory is empty")
    if duplicates := sorted({name for name in test_ids if test_ids.count(name) > 1}):
        raise ValueError(f"native test inventory has duplicate IDs: {duplicates}")
    if unscoped := [name for name in test_ids if "/" not in name]:
        # A free-function @Test lists without a "Suite/" prefix; wrap it in a @Suite type.
        raise ValueError(f"native tests need a Suite/test ID (wrap free-function @Test in a @Suite): {unscoped}")
    counts = dict.fromkeys(FULL_LANES, 0)
    for test_id in test_ids:
        matches = [name for name, pattern in FULL_LANES.items() if re.search(pattern, test_id)]
        if len(matches) != 1:
            raise ValueError(f"native test must belong to exactly one lane: {test_id!r}")
        counts[matches[0]] += 1
    if not all(counts.values()):
        raise ValueError(f"full-test lane matched no native tests: {counts}")
    if filters:
        selection = validated_filter(test_ids, filters)
        return f"(?={FULL_LANES[lane]})(?:{selection})"
    return FULL_LANES[lane]


def main(argv: list[str]) -> int:
    try:
        if (len(argv) in (4, 5) and argv[1] == "--lane") or (len(argv) == 4 and argv[1] == "--validate"):
            inventory = Path(argv[2])
            test_ids = inventory.read_text().splitlines()
            pattern = (validated_lane(test_ids, argv[3], json.loads(argv[4]) if len(argv) == 5 else [])
                       if argv[1] == "--lane" else validated_filter(test_ids, json.loads(argv[3])))
            selected = [name for name in test_ids if re.search(pattern, name)]
            inventory.with_name("swift-selected-tests.txt").write_text("\n".join(selected) + "\n")
            print(f"Native selection: {len(selected)} of {len(test_ids)} IDs", file=sys.stderr)
            print(pattern)
            return 0
        options, tier = argv[2:], "full"
        if len(options) == 2 and options[0] == "--tier" and options[1] in ("fast", "full", "larger-text"):
            tier, options = options[1], []
        if len(argv) < 2 or options not in ([], ["--ui-diagnostics"]):
            sys.stderr.write(__doc__)
            return 2
        paths = [line.strip() for line in Path(argv[1]).read_text().splitlines() if line.strip()]
        swift = affects_swift(paths)
        # Diagnostics and the fast tier name their suites; the full tier runs the whole inventory.
        filters = UI_DIAGNOSTICS if options else [UNIT_TESTS] if tier == "fast" else []
        # The fast tier and the diagnostics run no preview target. The larger-text run is the full tier plus
        # the larger-text pass (SHEPHERD_PREVIEW_LARGER_TEXT), which no other run renders.
        previews = "none" if options or tier == "fast" or not swift else "larger-text" if tier == "larger-text" else "light-dark"
        print("swift=" + str(swift).lower())
        print("tier=" + ("full" if tier == "larger-text" else tier))
        print("previews=" + previews)
        print("canary=" + str(runs_canary(paths)).lower())
        print("filters=" + json.dumps(filters if swift else [], separators=(",", ":")))
        print("lanes=" + json.dumps(list(FULL_LANES) if swift and not filters else ["selected"], separators=(",", ":")))
        return 0
    except (OSError, ValueError, re.error) as error:
        sys.stderr.write(f"CI planning failed: {error}\n")
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
