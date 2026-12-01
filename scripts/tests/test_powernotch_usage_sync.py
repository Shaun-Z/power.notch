import importlib.util
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import unittest
from datetime import datetime, timezone


SCRIPT_PATH = Path(__file__).resolve().parents[1] / "powernotch-usage-sync.py"
SPEC = importlib.util.spec_from_file_location("powernotch_usage_sync", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
sync_mod = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(sync_mod)


def _encode_varint(value: int) -> bytes:
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        if value:
            out.append(byte | 0x80)
        else:
            out.append(byte)
            return bytes(out)


def _encode_field_varint(field_no: int, value: int) -> bytes:
    return _encode_varint((field_no << 3) | 0) + _encode_varint(value)


def _encode_field_bytes(field_no: int, payload: bytes) -> bytes:
    return _encode_varint((field_no << 3) | 2) + _encode_varint(len(payload)) + payload


class PowerNotchUsageSyncTests(unittest.TestCase):
    def test_sanitize_device_id(self) -> None:
        self.assertEqual(sync_mod.sanitize_device_id("../etc/passwd"), "etc-passwd")
        self.assertEqual(sync_mod.sanitize_device_id(".."), "device")
        self.assertEqual(sync_mod.sanitize_device_id("   "), "device")
        self.assertEqual(
            sync_mod.sanitize_device_id("Linux Node #1 (GPU)"),
            "Linux-Node-1-GPU",
        )

    def test_claude_dedup_pricing_and_synthetic_filter(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            proj = Path(tmp) / ".claude" / "projects" / "demo"
            proj.mkdir(parents=True)
            lines = [
                {
                    "timestamp": "2026-11-30T10:00:01Z",
                    "requestId": "req_1",
                    "message": {
                        "id": "msg_1",
                        "model": "claude-opus-4-6",
                        "usage": {
                            "input_tokens": 1000,
                            "output_tokens": 50,
                            "cache_read_input_tokens": 500,
                            "cache_creation_input_tokens": 0,
                        },
                    },
                },
                {
                    "timestamp": "2026-11-30T10:00:05Z",
                    "requestId": "req_1",
                    "message": {
                        "id": "msg_1",
                        "model": "claude-opus-4-6",
                        "usage": {
                            "input_tokens": 1000,
                            "output_tokens": 400,
                            "cache_read_input_tokens": 500,
                            "cache_creation_input_tokens": 0,
                        },
                    },
                },
                {
                    "timestamp": "2026-11-30T10:01:00Z",
                    "requestId": "req_syn",
                    "message": {
                        "id": "msg_syn",
                        "model": "<synthetic>",
                        "usage": {"input_tokens": 9999, "output_tokens": 9999},
                    },
                },
                {
                    "timestamp": "2026-11-30T11:30:00.250Z",
                    "requestId": "req_2",
                    "message": {
                        "id": "msg_2",
                        "model": "claude-haiku-4-5",
                        "usage": {
                            "input_tokens": 2000,
                            "output_tokens": 500,
                            "cache_read_input_tokens": 0,
                            "cache_creation_input_tokens": 1000,
                            "cache_creation": {
                                "ephemeral_5m_input_tokens": 400,
                                "ephemeral_1h_input_tokens": 600,
                            },
                        },
                    },
                },
            ]
            (proj / "session.jsonl").write_text(
                "\n".join(json.dumps(item) for item in lines) + "\n", encoding="utf-8"
            )

            now = datetime(2026, 11, 30, 12, 0, tzinfo=timezone.utc)
            snap = sync_mod.collect_all(
                home_path=tmp,
                device_id="linux-test",
                device_name="Linux Test",
                days=31,
                now=now,
            )
            claude = snap["providers"]["claude"]
            self.assertEqual(claude["2026-11-30T10"]["tokens"], 1900)
            self.assertEqual(claude["2026-11-30T10"]["requests"], 1)
            self.assertAlmostEqual(claude["2026-11-30T10"]["costUSD"], 0.01525, places=6)

            self.assertEqual(claude["2026-11-30T11"]["tokens"], 3500)
            self.assertEqual(claude["2026-11-30T11"]["requests"], 1)
            self.assertAlmostEqual(claude["2026-11-30T11"]["costUSD"], 0.0062, places=6)

    def test_codex_turn_context_and_counter_reset(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            sess = Path(tmp) / ".codex" / "sessions" / "2026"
            sess.mkdir(parents=True)
            events = [
                {
                    "timestamp": "2026-11-30T08:00:00Z",
                    "type": "turn_context",
                    "payload": {"model": "gpt-5-mini"},
                },
                {
                    "timestamp": "2026-11-30T08:01:00Z",
                    "payload": {
                        "type": "token_count",
                        "info": {
                            "total_token_usage": {"total_tokens": 1_500_000},
                            "last_token_usage": {
                                "input_tokens": 1_000_000,
                                "cached_input_tokens": 0,
                                "output_tokens": 500_000,
                                "total_tokens": 1_500_000,
                            },
                        },
                    },
                },
                {
                    "timestamp": "2026-11-30T09:00:00Z",
                    "payload": {
                        "type": "token_count",
                        "info": {
                            "total_token_usage": {"total_tokens": 200},
                            "last_token_usage": {
                                "input_tokens": 100,
                                "cached_input_tokens": 0,
                                "output_tokens": 100,
                                "total_tokens": 200,
                            },
                        },
                    },
                },
            ]
            (sess / "rollout.jsonl").write_text(
                "\n".join(json.dumps(e) for e in events) + "\n", encoding="utf-8"
            )

            now = datetime(2026, 11, 30, 12, 0, tzinfo=timezone.utc)
            snap = sync_mod.collect_all(
                home_path=tmp,
                device_id="linux-codex",
                device_name="Codex Host",
                days=31,
                now=now,
            )
            codex = snap["providers"]["codex"]
            self.assertEqual(codex["2026-11-30T08"]["tokens"], 1_500_000)
            self.assertAlmostEqual(codex["2026-11-30T08"]["costUSD"], 1.25, places=6)
            self.assertEqual(codex["2026-11-30T09"]["tokens"], 200)
            self.assertEqual(codex["2026-11-30T09"]["requests"], 1)

    def test_antigravity_cli_sqlite_protobuf(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            conv_dir = Path(tmp) / ".gemini" / "antigravity-cli" / "conversations"
            conv_dir.mkdir(parents=True)
            db_path = conv_dir / "conv1.db"

            ts = int(datetime(2026, 11, 30, 10, 15, tzinfo=timezone.utc).timestamp())
            ts_msg = _encode_field_varint(1, ts)
            usage_msg = (
                _encode_field_varint(2, 1000)
                + _encode_field_varint(3, 500)
                + _encode_field_varint(5, 200)
            )
            metadata = _encode_field_bytes(1, ts_msg) + _encode_field_bytes(9, usage_msg)

            conn = sqlite3.connect(str(db_path))
            conn.execute("CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB);")
            conn.execute("INSERT INTO steps (idx, metadata) VALUES (?, ?);", (1, metadata))
            conn.commit()
            conn.close()

            now = datetime(2026, 11, 30, 12, 0, tzinfo=timezone.utc)
            snap = sync_mod.collect_all(
                home_path=tmp,
                device_id="linux-agy",
                device_name="AGY Host",
                days=31,
                now=now,
            )
            ag = snap["providers"]["antigravity"]["2026-11-30T10"]
            self.assertEqual(ag["tokens"], 1700)
            self.assertEqual(ag["requests"], 1)


if __name__ == "__main__":
    unittest.main()
