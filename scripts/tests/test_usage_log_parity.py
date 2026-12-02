"""TASK-015: Python collector vs the SHARED usage-log fixture.

`Tests/AIUsageCoreTests/Fixtures/usage-logs/spec.json` describes the log bytes and `golden.json` the expected
per-provider UTC-hour buckets. `Tests/AIUsageCoreTests/UsageLogParityTests.swift` asserts the golden against the
SWIFT parsers; this module materialises the SAME bytes and asserts the same golden against the REAL collector
(`scripts/powernotch-usage-sync.py`) run under a fake HOME. A divergence on either side fails one of the two suites.

Timestamps in the spec are relative to the current UTC hour (`{T-1:50}`), because the collector derives a rolling
window from the wall clock.
"""

from __future__ import annotations

import datetime as dt
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[2]
FIXTURE_DIR = REPO_ROOT / "Tests" / "AIUsageCoreTests" / "Fixtures" / "usage-logs"
SCRIPT = REPO_ROOT / "scripts" / "powernotch-usage-sync.py"


def anchor(now: dt.datetime | None = None) -> dt.datetime:
    now = now or dt.datetime.now(dt.timezone.utc)
    return now.astimezone(dt.timezone.utc).replace(minute=0, second=0, microsecond=0)


def expand_timestamp(template: str, base: dt.datetime) -> str:
    """Expands {T-1:50}, {T-3:00+02:00} and {T-3:00+02:00.500}. Mirrors the Swift implementation exactly."""
    if "{" not in template or "}" not in template:
        return template
    start = template.index("{")
    end = template.index("}")
    body = template[start + 1:end]
    if not body.startswith("T"):
        return template
    body = body[1:]
    offset = dt.timedelta(0)
    if body.startswith("-"):
        body = body[1:]
        hours = ""
        while body and body[0].isdigit():
            hours, body = hours + body[0], body[1:]
        offset -= dt.timedelta(hours=int(hours or 0))
    if body.startswith(":"):
        body = body[1:]
        minutes = ""
        while body and body[0].isdigit():
            minutes, body = minutes + body[0], body[1:]
        offset += dt.timedelta(minutes=int(minutes or 0))
    fraction = ""
    while body.startswith("."):
        body = body[1:]
        while body and body[0].isdigit():
            fraction, body = fraction + body[0], body[1:]
    zone = dt.timedelta(0)
    if body[:1] in ("+", "-"):
        sign = -1 if body[0] == "-" else 1
        body = body[1:]
        zone_text = ""
        while body and (body[0].isdigit() or body[0] == ":"):
            zone_text, body = zone_text + body[0], body[1:]
        parts = zone_text.split(":") or ["0"]
        zone = sign * dt.timedelta(hours=int(parts[0] or 0), minutes=int(parts[1] or 0) if len(parts) > 1 else 0)
    instant = (base + offset).astimezone(dt.timezone(zone))
    text = instant.strftime("%Y-%m-%dT%H:%M:%S")
    if fraction:
        text += "." + fraction
    if zone == dt.timedelta(0):
        return text + "Z"
    total_minutes = int(zone.total_seconds() // 60)
    sign = "+" if total_minutes >= 0 else "-"
    total_minutes = abs(total_minutes)
    return f"{text}{sign}{total_minutes // 60:02d}:{total_minutes % 60:02d}"


def materialise(root: Path, base: dt.datetime) -> None:
    spec = json.loads((FIXTURE_DIR / "spec.json").read_text(encoding="utf-8"))
    for entry in spec["files"]:
        target = root / entry["path"]
        target.parent.mkdir(parents=True, exist_ok=True)
        chunk = bytearray()
        for line in entry["lines"]:
            if "template" in line:
                text = line["template"]
                for hours in range(0, 61):
                    text = text.replace(f"@@TS{hours}@@", (base - dt.timedelta(hours=hours)).strftime("%Y-%m-%dT%H:%M:%SZ"))
                chunk += text.replace("@@FF@@", "\ufffd").encode("utf-8", "surrogateescape")
                chunk += b"\n"
                continue
            payload = {k: v for k, v in line.items() if k != "kind"}
            if isinstance(payload.get("timestamp"), str):
                payload["timestamp"] = expand_timestamp(payload["timestamp"], base)
            separator = line.get("separator", "\n")
            chunk += json.dumps(payload, separators=(",", ":")).encode("utf-8") + separator.encode("utf-8")
        target.write_bytes(bytes(chunk))


class UsageLogParityTests(unittest.TestCase):
    maxDiff = 4000

    def setUp(self) -> None:
        self.base = anchor()
        self.golden = json.loads((FIXTURE_DIR / "golden.json").read_text(encoding="utf-8"))
        self.tolerance = float(self.golden.get("tolerance", 1e-9))

    def run_collector(self, root: Path) -> dict:
        completed = subprocess.run(
            [sys.executable, "-I", str(SCRIPT), "--home", str(root), "--days", "2"],
            capture_output=True, text=True, timeout=300, check=False,
            env={"HOME": str(root), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8",
                 "PYTHONDONTWRITEBYTECODE": "1", "TMPDIR": str(root / "tmp")},
        )
        (root / "tmp").mkdir(parents=True, exist_ok=True)
        self.assertEqual(completed.returncode, 0, completed.stderr[-3000:])
        return json.loads(completed.stdout)

    def bucket_key(self, hours_ago: int) -> str:
        return (self.base - dt.timedelta(hours=hours_ago)).strftime("%Y-%m-%dT%H")

    def test_pythonCollectorMatchesTheSharedGolden(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            materialise(root, self.base)
            payload = self.run_collector(root)

        providers = payload["providers"]
        failures = []
        for case in self.golden["cases"]:
            key = self.bucket_key(case["hoursAgo"])
            bucket = providers.get(case["provider"], {}).get(key)
            if bucket is None:
                failures.append(f"{case['provider']} {case['hoursAgo']}h: missing bucket {key} ({case.get('why', '')})")
                continue
            if bucket["tokens"] != case["tokens"]:
                failures.append(f"{case['provider']} {case['hoursAgo']}h tokens: {bucket['tokens']} != {case['tokens']}")
            if bucket["requests"] != case["requests"]:
                failures.append(f"{case['provider']} {case['hoursAgo']}h requests: {bucket['requests']} != {case['requests']}")
            if abs(bucket["costUSD"] - case["costUSD"]) > self.tolerance:
                failures.append(f"{case['provider']} {case['hoursAgo']}h cost: {bucket['costUSD']} != {case['costUSD']}")
        for case in self.golden["absent"]:
            key = self.bucket_key(case["hoursAgo"])
            if providers.get(case["provider"], {}).get(key) is not None:
                failures.append(f"{case['provider']} {case['hoursAgo']}h must be outside the window ({case.get('why', '')})")
        self.assertEqual(failures, [], "\n".join(failures))

    def test_badByteFileKeepsItsGoodLines(self) -> None:
        """F4 on the Python side: the 0xFF line survives a lossy decode and its neighbours are not lost."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            materialise(root, self.base)
            payload = self.run_collector(root)
        key = self.bucket_key(1)
        bucket = payload["providers"].get("claude", {}).get(key)
        self.assertIsNotNone(bucket, "hour -1 missing entirely")
        self.assertGreaterEqual(bucket["requests"], 3, "the bad-byte file lost its parseable lines")

    def test_extremeValuesAreClampedNotCrashed(self) -> None:
        """F1/F7 on the Python side: 1e19 and Int64.max are clamped, and the process exits cleanly."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            materialise(root, self.base)
            payload = self.run_collector(root)
        huge = payload["providers"].get("claude", {}).get(self.bucket_key(46))
        self.assertIsNotNone(huge, "the 1e19 record must still be counted")
        self.assertEqual(huge["tokens"], 1_000_000_000_000, "1e19 must clamp to 1e12")
        maxed = payload["providers"].get("claude", {}).get(self.bucket_key(47))
        self.assertIsNotNone(maxed)
        self.assertEqual(maxed["tokens"], 1_000_000_000_005, "Int64.max input clamps to 1e12, +5 output")


if __name__ == "__main__":
    unittest.main()
