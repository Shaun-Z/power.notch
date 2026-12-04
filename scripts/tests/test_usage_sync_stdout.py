"""TASK-010: Python collector stdout mode, piped execution and "writes nothing" contract.

The sync folder is gone; the hub pulls this script over SSH and feeds it to `python3 -` on the remote
side, so stdout is now the payload channel. These tests pin that contract:

  * stdout is exactly one valid schema-1 JSON document (nothing else may be printed there);
  * the script runs when piped via `python3 -` (no `__file__`, no argv[0] path) under a fake HOME;
  * it writes NO files anywhere in the fake HOME;
  * `--output-dir` is gone.

Run with the rest of the suite: `python3 -I -m unittest discover -s scripts/tests`.
"""

from __future__ import annotations

import json
import os
from datetime import datetime, timezone
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[2]
SCRIPT_PATH = REPO_ROOT / "scripts" / "powernotch-usage-sync.py"


def snapshot_tree(root: Path) -> list[tuple[str, int, int]]:
    """Every path under `root` with size and mtime, so "wrote no files" is provable, not assumed."""
    entries: list[tuple[str, int, int]] = []
    for base, dirs, files in os.walk(root):
        dirs.sort()
        for name in sorted(dirs) + sorted(files):
            path = Path(base) / name
            try:
                stat = path.lstat()
            except OSError:
                continue
            entries.append((str(path.relative_to(root)), stat.st_size, int(stat.st_mtime)))
    return entries


class PowerNotchUsageSyncStdoutTests(unittest.TestCase):
    @staticmethod
    def prepare_home(fake_home: Path) -> None:
        """Create everything the run needs BEFORE any tree snapshot is taken.

        The fixture's TMPDIR lives inside the fake HOME, so creating it lazily inside `run_piped` used to show up
        as a "newly written file" in the after-snapshot. Anchor requires strict tree equality, so preparation is
        explicit and happens first."""
        (fake_home / "tmp").mkdir(parents=True, exist_ok=True)
        # TASK-020: the collector now writes an incremental scan cache under $XDG_STATE_HOME. Pointing it inside the
        # fake HOME keeps the tree snapshot meaningful AND keeps the real ~/.local/state untouched.
        (fake_home / "xdg-state").mkdir(parents=True, exist_ok=True)

    def run_piped(self, fake_home: Path, extra_args: list[str] | None = None) -> subprocess.CompletedProcess:
        """Run the collector the way the hub does: script on stdin, no `__file__`."""
        self.prepare_home(fake_home)
        env = {
            "HOME": str(fake_home),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": str(fake_home / "tmp"),
            "LANG": "en_US.UTF-8",
            # Mirror the real remote invocation (AIUsageSSH.remoteCommand exports this before the
            # interpreter starts). Without it Xcode/CLT Python 3.9 writes __pycache__ bytecode and the
            # "no files written" assertion would fail for a reason that cannot happen over SSH.
            # The Swift suite pins this same export on the production constant.
            "PYTHONDONTWRITEBYTECODE": "1",
            "XDG_STATE_HOME": str(fake_home / "xdg-state"),
        }
        with SCRIPT_PATH.open("rb") as handle:
            return subprocess.run(
                [sys.executable, "-"] + (extra_args or []),
                stdin=handle,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=env,
                timeout=180,
                check=False,
            )

    def test_stdout_is_exactly_one_schema_one_document(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            result = self.run_piped(home, ["--days", "3"])
            self.assertEqual(result.returncode, 0, result.stderr.decode("utf-8", "replace")[-2000:])
            payload = json.loads(result.stdout.decode("utf-8"))
            self.assertEqual(payload["schemaVersion"], 1)
            for key in ("deviceID", "deviceName", "platform", "updatedAt", "providers"):
                self.assertIn(key, payload, f"missing {key} in stdout payload")
            self.assertIsInstance(payload["providers"], dict)
            # Only one JSON document: no trailing banner, no status lines.
            self.assertEqual(result.stdout.decode("utf-8").strip()[0], "{")

    def test_runs_piped_without_file_dunder(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            result = self.run_piped(home, ["--days", "1"])
            stderr = result.stderr.decode("utf-8", "replace")
            self.assertNotIn("NameError", stderr, "script still depends on __file__ when piped")
            self.assertNotIn("Traceback", stderr, stderr[-2000:])
            self.assertEqual(result.returncode, 0, stderr[-2000:])

    def test_writes_no_files_when_no_provider_is_cacheable(self) -> None:
        """TASK-020 narrowed this contract: the scan cache is the only permitted write.

        This home holds a single Claude transcript, and Claude is intentionally uncached, so no cache entry can be
        produced and the tree must be byte-for-byte unchanged. `test_scan_cache.py` covers the other half -- that
        with a cacheable provider present the cache is the ONLY new file."""
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            (home / ".claude" / "projects" / "demo").mkdir(parents=True)
            transcript = home / ".claude" / "projects" / "demo" / "session.jsonl"
            transcript.write_text(
                json.dumps({
                    "timestamp": datetime.now(timezone.utc).isoformat(timespec="seconds"),
                    "requestId": "req_1",
                    "message": {
                        "id": "msg_1",
                        "model": "claude-opus-4-5-20251101",
                        "usage": {"input_tokens": 1000, "output_tokens": 100},
                    },
                }) + "\n",
                encoding="utf-8",
            )

            self.prepare_home(home)
            before = snapshot_tree(home)
            result = self.run_piped(home, ["--days", "3"])
            after = snapshot_tree(home)

            self.assertEqual(result.returncode, 0, result.stderr.decode("utf-8", "replace")[-2000:])
            self.assertEqual(before, after, f"the collector wrote files: {set(after) - set(before)}")
            payload = json.loads(result.stdout.decode("utf-8"))
            self.assertIn("claude", payload["providers"], "the seeded transcript was not collected")

    def test_output_dir_flag_is_gone(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            result = self.run_piped(home, ["--output-dir", str(home), "--days", "1"])
            self.assertNotEqual(result.returncode, 0, "removed --output-dir still accepted")
            stderr = result.stderr.decode("utf-8", "replace")
            self.assertIn("output-dir", stderr, "the failure should name the removed flag")
            self.assertFalse(
                any(p.name.startswith("device-") for p in home.rglob("*")),
                "a file was written despite the flag being rejected",
            )

    def test_removed_flags_are_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            for flag in (["--dry-run"], ["--quiet"]):
                result = self.run_piped(home, flag + ["--days", "1"])
                self.assertNotEqual(result.returncode, 0, f"removed flag still accepted: {flag}")
                stderr = result.stderr.decode("utf-8", "replace")
                self.assertIn(flag[0].lstrip("-"), stderr, f"the failure should name the removed flag {flag}")

    def test_status_output_never_pollutes_stdout(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            # No --quiet: any human-facing status must go to stderr, stdout stays pure JSON.
            result = self.run_piped(home, ["--days", "1"])
            self.assertEqual(result.returncode, 0)
            json.loads(result.stdout.decode("utf-8"))  # raises if stdout is polluted

    def test_explicit_stdout_flag_is_accepted(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            result = self.run_piped(home, ["--stdout", "--days", "1"])
            self.assertEqual(result.returncode, 0, result.stderr.decode("utf-8", "replace")[-2000:])
            self.assertEqual(json.loads(result.stdout.decode("utf-8"))["schemaVersion"], 1)

    def test_re_expressed_snapshot_fields(self) -> None:
        """Re-expressed from the retired folder-writer test: schema-1 fields, device identity passthrough
        and the `Z` timestamp format. The atomic write + symlink refusal are removed code (the Darwin
        export lives in the Swift app now), so only these field invariants still apply here."""
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            result = self.run_piped(home, ["--days", "2", "--device-id", "node-1", "--device-name", "Node One"])
            self.assertEqual(result.returncode, 0, result.stderr.decode("utf-8", "replace")[-2000:])
            payload = json.loads(result.stdout.decode("utf-8"))
            self.assertEqual(payload["schemaVersion"], 1)
            self.assertEqual(payload["deviceID"], "node-1")
            self.assertEqual(payload["deviceName"], "Node One")
            self.assertTrue(payload["updatedAt"].endswith("Z"), payload["updatedAt"])

    def test_empty_home_yields_valid_empty_payload(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            result = self.run_piped(home, ["--days", "1"])
            self.assertEqual(result.returncode, 0, result.stderr.decode("utf-8", "replace")[-2000:])
            payload = json.loads(result.stdout.decode("utf-8"))
            self.assertEqual(payload["providers"], {}, "an empty home must produce an empty provider map")
            self.assertTrue(payload["deviceID"], "deviceID must still be derived")


if __name__ == "__main__":
    unittest.main()
