"""Tests/Extensions is divided into tiers by file name; every test file belongs to exactly one."""
import hermetic_env  # noqa: F401  (must stay first: scrubs ambient SHEPHERD_*/PI_*)
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import node_tests


class TierTests(unittest.TestCase):
    def test_every_test_file_runs_in_exactly_one_tier(self):
        every = sorted(path.name for path in (ROOT / "Tests/Extensions").glob("*.test.mjs"))
        tiers = [sorted(Path(name).name for name in node_tests.files(tier)) for tier in ("fast", "pi", "canary")]
        self.assertEqual(sorted(name for tier in tiers for name in tier), every)
        self.assertEqual(sorted(Path(name).name for name in node_tests.files("all")), every)

    def test_the_fast_tier_leaves_out_what_launches_a_real_pi_or_checks_upstream_behaviour(self):
        fast = [Path(name).name for name in node_tests.files("fast")]
        self.assertTrue(fast)
        self.assertFalse([name for name in fast if name.endswith((".pi.test.mjs", ".canary.test.mjs"))])

    def test_only_fixtures_using_the_native_mcp_bridge_move_to_mac(self):
        # The context harness starts MCP by default for these thread tests. Other callers
        # disable it. The RPC harness opts in via explicit flags, settings or the mcp CLI.
        native = {"context-mcp.pi.test.mjs", "defer-tools.pi.test.mjs", "one-core.pi.test.mjs"}
        for path in node_tests.FOLDER.glob("*.test.mjs"):
            if re.search(r'''["']\+?builtin:mcp["']|runPiCli\([^,]+,\s*\[["']mcp["']''', path.read_text()):
                native.add(path.name)
        self.assertEqual(node_tests.MCP_HELPER, native)
        for tier in ("fast", "pi", "canary", "all"):
            linux = node_tests.files(tier, mcp=False)
            mac = node_tests.files(tier, mcp=True)
            self.assertTrue(linux and mac, tier)
            self.assertEqual(sorted(linux + mac), node_tests.files(tier))
            self.assertEqual({Path(f).name for f in mac}, native.intersection(Path(f).name for f in node_tests.files(tier)))

    def test_workflow_runs_matching_native_tiers_even_after_a_failure(self):
        workflow = (ROOT / ".github/workflows/ci.yml").read_text()
        ubuntu, mac = workflow.split("\n  tests:\n", 1)
        self.assertCountEqual(re.findall(r"scripts/node_tests.py (\w+) --without-mcp", ubuntu), ["fast", "pi", "canary"])
        step = mac.split("- name: Test extensions with native MCP", 1)[1].split("\n      - name:", 1)[0]
        self.assertIn("matrix.lane == 'other' || matrix.lane == 'selected'", step)
        script = textwrap.dedent(step.split("run: |\n", 1)[1])
        stub = 'python3() { echo "$2 $3"; [ "$2" != fast ]; }\n'
        with tempfile.TemporaryDirectory() as work:
            helper = Path(work) / ".build/debug/shepherd-kestrel-engine"
            helper.parent.mkdir(parents=True)
            helper.touch(mode=0o700)
            for tier in ("fast", "full"):
                for canary in ("true", "false"):
                    expected = ["fast"] + (["pi"] if tier == "full" else []) + (["canary"] if canary == "true" else [])
                    result = subprocess.run(["bash", "-e", "-c", stub + script], cwd=work, text=True,
                                            capture_output=True, env={"TIER": tier, "CANARY": canary})
                    self.assertEqual(result.stdout.splitlines(), [f"{name} --mcp-only" for name in expected], result.stderr)
                    self.assertEqual(result.returncode, 1)

    def test_an_unknown_tier_prints_the_usage(self):
        self.assertEqual(node_tests.main(["slow"]), 2)


if __name__ == "__main__":
    unittest.main()
