"""TASK-007 parity: the Python `model_rate()` must match the SAME golden table as Swift.

The fixture (Tests/AIUsageCoreTests/Fixtures/model-pricing-golden.json) is asserted by both
`scripts/tests/test_model_pricing_parity.py` (here) and
`Tests/AIUsageCoreTests/ModelPricingGoldenParityTests.swift`. Two hand-typed expectation tables
would let the macOS app and the Linux collector drift apart while both suites stayed green, so
neither side owns its own copy of the numbers.
"""

import importlib.util
import json
from pathlib import Path
import unittest

REPO_ROOT = Path(__file__).resolve().parents[2]
FIXTURE_PATH = REPO_ROOT / "Tests" / "AIUsageCoreTests" / "Fixtures" / "model-pricing-golden.json"
SCRIPT_PATH = REPO_ROOT / "scripts" / "powernotch-usage-sync.py"

SPEC = importlib.util.spec_from_file_location("powernotch_usage_sync", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
sync_mod = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(sync_mod)

FIELDS = ("input", "cacheRead", "cacheWrite5m", "cacheWrite1h", "output")


def load_fixture() -> dict:
    with FIXTURE_PATH.open("r", encoding="utf-8") as handle:
        return json.load(handle)


class ModelPricingParityTests(unittest.TestCase):
    def setUp(self) -> None:
        self.fixture = load_fixture()
        self.cases = self.fixture["cases"]

    def test_fixture_is_the_shared_swift_python_table(self) -> None:
        self.assertEqual(self.fixture["fixture"], "powernotch-model-pricing-golden")
        self.assertEqual(self.fixture["version"], 1)
        self.assertIn("1,000,000", self.fixture["unit"])
        self.assertEqual(self.fixture["comparison"], "exact")
        self.assertGreaterEqual(len(self.cases), 30)
        ids = [case["id"] for case in self.cases]
        self.assertEqual(len(ids), len(set(ids)), "duplicate case ids in the fixture")
        for required in (
            "M1", "M2", "M3", "M4", "M5", "M6", "M7", "M8", "M9", "M10",
            "M11", "M12", "M13", "M14", "M15", "M16", "M17",
        ):
            self.assertIn(required, ids, f"missing TASK-007 golden case {required}")
        self.assertTrue(any(case["family"] == "fallback" for case in self.cases))
        self.assertTrue(any(case["family"] == "nonClaude" for case in self.cases))

    def test_model_rate_matches_golden_table_exactly(self) -> None:
        failures = []
        for case in self.cases:
            with self.subTest(case=case["id"], model=case["model"]):
                actual = sync_mod.model_rate(case["model"])
                expected = tuple(float(case["rate"][field]) for field in FIELDS)
                if tuple(float(value) for value in actual) != expected:
                    failures.append(f"[{case['id']}] {case['model']!r}: got {actual}, expected {expected}")
        self.assertEqual(failures, [], "\n".join(failures))

    def test_estimate_usd_applies_each_token_class_separately(self) -> None:
        failures = []
        for case in self.cases:
            if case["family"] == "fallback":
                continue
            expected = sum(float(case["rate"][field]) for field in FIELDS)
            actual = sync_mod.estimate_usd(
                case["model"],
                uncached_input=1_000_000,
                cached_input=1_000_000,
                cache_write_5m=1_000_000,
                cache_write_1h=1_000_000,
                output=1_000_000,
            )
            if actual != expected:
                failures.append(f"[{case['id']}] estimate_usd: got {actual}, expected {expected}")
        self.assertEqual(failures, [], "\n".join(failures))

    def test_estimate_usd_never_returns_negative_or_nan(self) -> None:
        for model in ("claude-opus-5-5", "claude-haiku-5-5", None, "totally-unknown-model"):
            with self.subTest(model=model):
                value = sync_mod.estimate_usd(model, -10, -10, -10, -10, -10)
                self.assertEqual(value, 0.0)
                self.assertFalse(value != value, "estimate_usd produced NaN")

    def test_version_ordering_traps(self) -> None:
        # These are the substring-vs-version traps that a regression would reopen first.
        sonnet55 = sync_mod.model_rate("claude-sonnet-5-5")
        sonnet5 = sync_mod.model_rate("claude-sonnet-5")
        self.assertEqual(sonnet55[0], sonnet5[0])
        self.assertNotEqual(sonnet55[1], sonnet5[1], "Sonnet 5 inherited the 5.5 cache-read rate")

        self.assertEqual(sync_mod.model_rate("claude-opus-4-1")[4], 75.0)
        self.assertEqual(sync_mod.model_rate("claude-opus-4-5")[4], 25.0)
        self.assertEqual(sync_mod.model_rate("claude-opus-5-5")[4], 20.0)

        # Unknown future Opus falls forward to the newest known Opus rate.
        self.assertEqual(sync_mod.model_rate("claude-opus-6"), sync_mod.model_rate("claude-opus-5-5"))

        # Transport prefixes / suffixes must be stripped before version parsing.
        opus45 = sync_mod.model_rate("claude-opus-4-5")
        self.assertEqual(
            sync_mod.model_rate("us.anthropic.claude-opus-4-5-20251101-v1:0"), opus45
        )
        self.assertEqual(sync_mod.model_rate("claude-opus-4-5@20251101"), opus45)
        self.assertEqual(sync_mod.model_rate("CLAUDE-OPUS-4-5"), opus45)


if __name__ == "__main__":
    unittest.main()
