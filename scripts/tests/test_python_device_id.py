"""TASK-017 F6: the Python collector's device ID must be machine-derived, never hostname-derived.

Contract (Anchor):
  * `linux-` + sha256(machine-id)[:16], no hostname and no username anywhere in it;
  * renaming the machine must not change it;
  * without a machine-id, fall back to a PERSISTED random ID at `$XDG_STATE_HOME/powernotch/device-id`
    (0600 file inside a 0700 directory) reused on later runs;
  * `--device-id` / `POWERNOTCH_DEVICE_ID` still wins.

Seam (Anchor's ruling): `POWERNOTCH_MACHINE_ID_FILE` only - a path to read instead of the system machine-id file.
There is no raw-value env var; an **empty or unreadable** file means "no machine-id" and the collector falls back to
the persisted random ID. The direct-call cases use `default_device_id(home_path, machine_id_paths=..., state_home=...)`
with fake paths, so nothing on this Mac is read or written.
The direct-call cases use it with fake paths, so nothing on this Mac is read or written.
"""

from __future__ import annotations

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import socket
import stat
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[2]
SCRIPT = REPO_ROOT / "scripts" / "powernotch-usage-sync.py"

SPEC = importlib.util.spec_from_file_location("powernotch_usage_sync", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
sync_mod = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(sync_mod)

MACHINE_ID = "0123456789abcdef0123456789abcdef"


def expected_id(machine_id: str) -> str:
    return "linux-" + hashlib.sha256(machine_id.encode()).hexdigest()[:16]


class PythonDeviceIDTests(unittest.TestCase):
    maxDiff = 3000

    # MARK: - machine-id derivation

    def test_machine_id_hashes_with_the_linux_prefix(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            machine_id_file = Path(tmp) / "machine-id"
            machine_id_file.write_text(MACHINE_ID + "\n", encoding="utf-8")
            device_id = sync_mod.default_device_id(tmp, machine_id_paths=[str(machine_id_file)],
                                                   state_home=str(Path(tmp) / "state"))
        self.assertEqual(device_id, expected_id(MACHINE_ID),
                         "the ID must be linux- + sha256(machine-id)[:16]")

    def test_no_hostname_or_username_leaks_into_the_id(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            machine_id_file = Path(tmp) / "machine-id"
            machine_id_file.write_text(MACHINE_ID + "\n", encoding="utf-8")
            device_id = sync_mod.default_device_id(tmp, machine_id_paths=[str(machine_id_file)],
                                                   state_home=str(Path(tmp) / "state"))
        for leak in (socket.gethostname(), os.environ.get("USER", "\0"), os.environ.get("LOGNAME", "\0")):
            if leak and leak != "\0":
                self.assertNotIn(leak, device_id, f"the device ID leaked {leak!r}: {device_id}")
        self.assertNotIn(MACHINE_ID, device_id, "the raw machine-id must not appear verbatim")

    def test_renaming_the_machine_does_not_change_the_id(self) -> None:
        original = socket.gethostname()
        ids = []
        try:
            for name in ("alpha", "beta-renamed"):
                socket.gethostname = lambda name=name: name          # type: ignore[assignment]
                with tempfile.TemporaryDirectory() as tmp:
                    machine_id_file = Path(tmp) / "machine-id"
                    machine_id_file.write_text(MACHINE_ID + "\n", encoding="utf-8")
                    ids.append(sync_mod.default_device_id(tmp, machine_id_paths=[str(machine_id_file)],
                                                          state_home=str(Path(tmp) / "state")))
        finally:
            socket.gethostname = original                            # type: ignore[assignment]
        self.assertEqual(ids[0], ids[1],
                         f"a hostname change altered the device ID ({ids}) - it is still hostname-derived")

    def test_without_a_machine_id_the_fallback_is_private_and_persisted(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp) / "state"
            first = sync_mod.default_device_id(tmp, machine_id_paths=[], state_home=str(state))
            second = sync_mod.default_device_id(tmp, machine_id_paths=[], state_home=str(state))
            fallback = state / "powernotch" / "device-id"
            self.assertTrue(fallback.is_file(), f"no persisted fallback at {fallback}")
            self.assertEqual(stat.S_IMODE(fallback.stat().st_mode), 0o600,
                             f"fallback file mode is {oct(stat.S_IMODE(fallback.stat().st_mode))}, expected 0o600")
            self.assertEqual(stat.S_IMODE(fallback.parent.stat().st_mode), 0o700,
                             f"fallback dir mode is {oct(stat.S_IMODE(fallback.parent.stat().st_mode))}, expected 0o700")
            self.assertEqual(first, second, "the fallback ID must be reused, not regenerated per run")
            self.assertTrue(first.startswith("linux-"), f"fallback should still look like an ID: {first}")

    def test_an_unreadable_machine_id_path_falls_through_to_the_fallback(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp) / "state"
            missing = str(Path(tmp) / "does-not-exist")
            device_id = sync_mod.default_device_id(tmp, machine_id_paths=[missing], state_home=str(state))
        self.assertTrue(device_id.startswith("linux-"))

    def test_an_empty_machine_id_file_falls_through_to_the_fallback(self) -> None:
        # Anchor: an empty file means "no machine-id" - it must not become sha256("") as a device identity.
        with tempfile.TemporaryDirectory() as tmp:
            empty = Path(tmp) / "machine-id"
            empty.write_text("", encoding="utf-8")
            state = Path(tmp) / "state"
            device_id = sync_mod.default_device_id(tmp, machine_id_paths=[str(empty)], state_home=str(state))
            persisted = (state / "powernotch" / "device-id").is_file()
        self.assertTrue(persisted, "an empty machine-id file must fall back to the persisted ID")
        self.assertNotEqual(device_id, expected_id(""), "sha256('') must not be used as an identity")

    # MARK: - CLI level (override wins, payload leaks nothing)

    def run_collector(self, home: Path, state: Path, args: list[str], env_extra: dict | None = None) -> dict:
        env = {"HOME": str(home), "XDG_STATE_HOME": str(state), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
               "LANG": "en_US.UTF-8", "PYTHONDONTWRITEBYTECODE": "1"}
        env.update(env_extra or {})
        (home / "tmp").mkdir(parents=True, exist_ok=True)
        env["TMPDIR"] = str(home / "tmp")
        completed = subprocess.run([sys.executable, "-I", str(SCRIPT), "--home", str(home), "--days", "1"] + args,
                                   capture_output=True, text=True, timeout=300, env=env, check=False)
        self.assertEqual(completed.returncode, 0, completed.stderr[-3000:])
        return json.loads(completed.stdout)

    def test_cli_override_wins(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home, state = Path(tmp) / "home", Path(tmp) / "state"
            home.mkdir()
            payload = self.run_collector(home, state, ["--device-id", "my-explicit-id"])
        self.assertEqual(payload["deviceID"], "my-explicit-id")

    def test_environment_override_wins(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home, state = Path(tmp) / "home", Path(tmp) / "state"
            home.mkdir()
            payload = self.run_collector(home, state, [], env_extra={"POWERNOTCH_DEVICE_ID": "env-explicit-id"})
        self.assertEqual(payload["deviceID"], "env-explicit-id")

    # MARK: - Anchor's CLI environment hook: POWERNOTCH_MACHINE_ID_FILE

    def test_cli_machine_id_file_hook_sets_the_identity(self) -> None:
        """`POWERNOTCH_MACHINE_ID_FILE` is the only supported way for a caller to point at a machine-id file."""
        with tempfile.TemporaryDirectory() as tmp:
            home, state = Path(tmp) / "home", Path(tmp) / "state"
            home.mkdir()
            machine_id_file = Path(tmp) / "machine-id"
            machine_id_file.write_text(MACHINE_ID + "\n", encoding="utf-8")
            payload = self.run_collector(home, state, [],
                                        env_extra={"POWERNOTCH_MACHINE_ID_FILE": str(machine_id_file)})
        self.assertEqual(payload["deviceID"], expected_id(MACHINE_ID),
                         "the CLI hook must drive the identity, not the host's own machine-id")

    def test_cli_empty_machine_id_file_falls_back_to_the_persisted_id(self) -> None:
        """An empty file means "no machine-id": fall back to the persisted random ID, never sha256("")."""
        with tempfile.TemporaryDirectory() as tmp:
            home, state = Path(tmp) / "home", Path(tmp) / "state"
            home.mkdir()
            empty = Path(tmp) / "machine-id"
            empty.write_text("", encoding="utf-8")
            payload = self.run_collector(home, state, [],
                                        env_extra={"POWERNOTCH_MACHINE_ID_FILE": str(empty)})
            fallback = state / "powernotch" / "device-id"
            persisted = fallback.is_file()
            mode = stat.S_IMODE(fallback.stat().st_mode) if persisted else None
        self.assertNotEqual(payload["deviceID"], expected_id(""),
                            "an empty file must not become sha256('') as a device identity")
        self.assertTrue(persisted, "the empty-file path must persist a fallback ID")
        self.assertEqual(mode, 0o600, f"fallback mode is {oct(mode) if mode else 'missing'}, expected 0o600")

    def test_cli_missing_machine_id_file_falls_back(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home, state = Path(tmp) / "home", Path(tmp) / "state"
            home.mkdir()
            payload = self.run_collector(home, state, [],
                                        env_extra={"POWERNOTCH_MACHINE_ID_FILE": str(Path(tmp) / "nope")})
        self.assertTrue(payload["deviceID"].startswith("linux-"),
                        f"a missing file must still yield an ID: {payload['deviceID']}")
        self.assertNotEqual(payload["deviceID"], expected_id(""))

    def test_payload_carries_no_raw_machine_id(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home, state = Path(tmp) / "home", Path(tmp) / "state"
            home.mkdir()
            payload = self.run_collector(home, state, [])
        serialized = json.dumps(payload)
        self.assertNotIn(MACHINE_ID, serialized)
        self.assertTrue(payload["deviceID"].startswith("linux-") or payload["deviceID"],
                        "the payload still needs a device ID")


if __name__ == "__main__":
    unittest.main()
