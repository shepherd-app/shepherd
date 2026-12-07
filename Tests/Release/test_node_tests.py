"""Tests/Extensions is divided into tiers by file name; every test file belongs to exactly one."""
import hermetic_env  # noqa: F401  (must stay first: scrubs ambient SHEPHERD_*/PI_*)
from pathlib import Path
import sys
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

    def test_an_unknown_tier_prints_the_usage(self):
        self.assertEqual(node_tests.main(["slow"]), 2)


if __name__ == "__main__":
    unittest.main()
