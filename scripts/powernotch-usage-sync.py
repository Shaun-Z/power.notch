#!/usr/bin/env python3
"""Lightweight zero-dependency AI usage collector for PowerNotch multi-machine trend sync.

Scans local CLI/IDE usage logs on Linux or macOS for the trailing 31 days (bucketed by UTC hour)
and prints a device snapshot (schemaVersion 1) to stdout.
The snapshot contains only aggregated counters (`tokens`, `requests`, `costUSD`) and device metadata;
no conversation text, file paths, or credentials leave the machine.
"""

import sys

if __name__ == "__main__":
    sys.dont_write_bytecode = True

import argparse
from datetime import datetime, timedelta, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import socket
import sqlite3
import stat
import subprocess
import uuid
from typing import Any, Dict, Iterable, List, Optional, Set, Tuple
import urllib.parse

SCHEMA_VERSION = 1
SCAN_CACHE_SCHEMA = 1
# Bump when changing the cached parsers or any shared log interpretation rules.
SCAN_CACHE_PARSER_VERSION = 1
SCAN_CACHE_NAME = "scan-cache-v1.json"
SCAN_CACHE_MAX_BYTES = 50 * 1024 * 1024


def sanitize_device_id(raw: str) -> str:
    mapped = "".join(
        ch if (ch.isascii() and (ch.isalnum() or ch in "._-")) else "-"
        for ch in raw
    )
    collapsed = re.sub(r"-+", "-", mapped).strip(".-")
    if len(collapsed) > 64:
        collapsed = collapsed[:64].strip(".-")
    if not collapsed or collapsed in (".", ".."):
        return "device"
    return collapsed


def expand_user_path(raw: str, home_path: str) -> str:
    if raw == "~":
        return home_path
    if raw.startswith("~/"):
        return os.path.join(home_path, raw[2:])
    return raw


def default_device_name() -> str:
    env_name = os.environ.get("POWERNOTCH_DEVICE_NAME", "").strip()
    if env_name:
        return env_name
    host = socket.gethostname().strip()
    return host or "linux-host"


def _state_root(home_path: str, state_home: Optional[str] = None) -> str:
    root = state_home if state_home is not None else os.environ.get("XDG_STATE_HOME", "")
    return root if os.path.isabs(root) else os.path.join(home_path, ".local", "state")


def _open_state_directory(state_home: str, *, create: bool) -> int:
    directory = Path(state_home) / "powernotch"
    if create:
        directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        metadata = os.fstat(fd)
        if metadata.st_uid != os.getuid():
            raise OSError("PowerNotch state directory must belong to the current user")
        if stat.S_IMODE(metadata.st_mode) != 0o700:
            os.fchmod(fd, 0o700)
        return fd
    except OSError:
        os.close(fd)
        raise


def _persistent_linux_device_id(state_home: str) -> str:
    directory_fd = _open_state_directory(state_home, create=True)
    try:
        def read_id() -> str:
            fd = os.open("device-id", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory_fd)
            with os.fdopen(fd, "rb") as file:
                metadata = os.fstat(file.fileno())
                if not stat.S_ISREG(metadata.st_mode) or metadata.st_uid != os.getuid():
                    raise OSError("PowerNotch device ID must be a regular file owned by the current user")
                value = file.read(80).strip().decode("ascii", errors="replace")
                if not re.fullmatch(r"linux-[0-9a-f]{32}", value):
                    raise OSError("Invalid persisted PowerNotch device ID")
                if stat.S_IMODE(metadata.st_mode) != 0o600:
                    os.fchmod(file.fileno(), 0o600)
                return value

        try:
            return read_id()
        except FileNotFoundError:
            pass

        value = "linux-" + uuid.uuid4().hex
        temporary = ".device-id-" + uuid.uuid4().hex
        fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=directory_fd)
        try:
            with os.fdopen(fd, "wb") as file:
                os.fchmod(file.fileno(), 0o600)
                file.write((value + "\n").encode("ascii"))
            try:
                # Publish a complete value without replacing the winner of a concurrent run.
                os.link(temporary, "device-id", src_dir_fd=directory_fd, dst_dir_fd=directory_fd)
            except FileExistsError:
                return read_id()
            return value
        finally:
            os.unlink(temporary, dir_fd=directory_fd)
    finally:
        os.close(directory_fd)


def _mac_device_id() -> str:
    # The SSH command on macOS reads the app export. Match the app for standalone CLI runs.
    output = subprocess.check_output(
        ["/usr/sbin/ioreg", "-rd1", "-c", "IOPlatformExpertDevice"], timeout=5,
        stderr=subprocess.DEVNULL,
    )
    match = re.search(rb'"IOPlatformUUID"\s*=\s*"([^"]+)"', output)
    if not match:
        raise OSError("Could not determine this Mac’s hardware UUID; supply --device-id")
    return "mac-" + hashlib.sha256(match.group(1).strip().lower()).hexdigest()[:32]


def default_device_id(
    home_path: str, machine_id_paths: Optional[Iterable[str]] = None, *, state_home: Optional[str] = None
) -> str:
    env_id = os.environ.get("POWERNOTCH_DEVICE_ID", "").strip()
    if env_id:
        return sanitize_device_id(env_id)
    machine_id_file = os.environ.get("POWERNOTCH_MACHINE_ID_FILE")
    if machine_id_paths is None and machine_id_file:
        machine_id_paths = (machine_id_file,)
    if machine_id_paths is None and sys.platform == "darwin":
        return _mac_device_id()

    candidates = machine_id_paths if machine_id_paths is not None else ("/etc/machine-id", "/var/lib/dbus/machine-id")
    for candidate in candidates:
        try:
            seed = Path(candidate).read_bytes().strip()
        except OSError:
            continue
        if seed:
            return "linux-" + hashlib.sha256(seed).hexdigest()[:16]

    return _persistent_linux_device_id(_state_root(home_path, state_home))


def current_platform_name() -> str:
    if sys.platform == "darwin":
        return "macos"
    if sys.platform.startswith("linux"):
        return "linux"
    return sys.platform


def parse_iso8601(raw: Any) -> Optional[datetime]:
    if not isinstance(raw, str):
        return None
    s = raw.strip()
    if not s:
        return None
    if s.endswith("Z") or s.endswith("z"):
        s = s[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(s)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.astimezone(timezone.utc)


def utc_hour_keys(days: int = 31, now: Optional[datetime] = None) -> List[str]:
    if now is None:
        now = datetime.now(timezone.utc)
    else:
        now = now.astimezone(timezone.utc)
    this_hour = now.replace(minute=0, second=0, microsecond=0)
    total_hours = max(1, days) * 24 + 2
    return [
        (this_hour - timedelta(hours=offset)).strftime("%Y-%m-%dT%H")
        for offset in reversed(range(total_hours))
    ]


TOKEN_FIELD_LIMIT = 1_000_000_000_000
COUNTER_LIMIT = (1 << 63) - 1


def to_int(value: Any) -> int:
    if not isinstance(value, (int, float)) or isinstance(value, bool) or not value > 0:
        return 0
    return int(min(value, TOKEN_FIELD_LIMIT))


def to_float(value: Any) -> float:
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        try:
            v = float(value)
        except OverflowError:
            return 0.0
        return v if v == v and abs(v) != float("inf") else 0.0
    return 0.0


def _reject_json_constant(raw: str) -> Any:
    raise ValueError(f"{raw} is not a JSON number")


def _parse_json_float(raw: str) -> float:
    value = float(raw)
    # Foundation rejects positive exponents beyond the representable range.
    if value == float("inf"):
        raise ValueError("JSON number exceeds the representable range")
    return value


def _load_log_json(line: str) -> Any:
    return json.loads(line, parse_float=_parse_json_float, parse_constant=_reject_json_constant)


def model_rate(model: Optional[str]) -> Tuple[float, float, float, float, float]:
    """Return (input, cached_input, cache_write_5m, cache_write_1h, output) USD per 1M tokens."""
    if not isinstance(model, str) or not model.strip():
        return (3.0, 0.30, 3.75, 6.0, 15.0)
    raw = model.strip().lower()

    # Claude: strip transport prefixes/suffixes, then parse whole version components.
    name = raw.split("@", 1)[0].split(":", 1)[0]
    name = re.sub(r"-v[0-9]+$", "", name)
    name = re.sub(r"^(?:[a-z]{2}\.)?anthropic\.", "", name)
    if name.startswith("claude-"):
        name = name[7:]
    families = r"(fable|mythos|opus|sonnet|haiku)"
    match = re.fullmatch(families + r"-([0-9]+)(?:[-.]([0-9]{1,2}))?(?:-[0-9]{8})?(?:-latest)?", name)
    if match:
        family, major, minor = match.groups()
    else:
        match = re.fullmatch(r"([0-9]+)(?:[-.]([0-9]{1,2}))?-" + families + r"(?:-[0-9]{8})?(?:-latest)?", name)
        if match:
            major, minor, family = match.groups()
    if match:
        major, minor = int(major), int(minor or 0)
        if family in ("fable", "mythos"):
            if (major, minor) == (5, 0):
                return (10, 1, 12.5, 20, 50)
            if (major, minor) == (5, 1):
                return (10, 0.25, 12.5, 20, 50)
            return (8, 0.20, 10, 16, 40)
        if family == "opus":
            if major == 3 or (major == 4 and minor in (0, 1)):
                return (15, 1.5, 18.75, 30, 75)
            if (major, minor) == (5, 0) or (major == 4 and minor in (5, 6, 7, 8)):
                return (5, 0.5, 6.25, 10, 25)
            return (4, 0.2, 5, 8, 20)
        if family == "sonnet":
            if major in (3, 4):
                return (3, 0.3, 3.75, 6, 15)
            if (major, minor) == (5, 0):
                return (2, 0.2, 2.5, 4, 10)
            return (2, 0.1, 2.5, 4, 10)
        if (major, minor) == (3, 0):
            return (0.25, 0.03, 0.30, 0.50, 1.25)
        if (major, minor) == (3, 5):
            return (0.80, 0.08, 1, 1.6, 4)
        if (major, minor) == (4, 5):
            return (1, 0.1, 1.25, 2, 5)
        return (0.1, 0.01, 0.125, 0.2, 0.5)

    # OpenAI / Codex
    if "gpt-5-pro" in raw or "gpt-5.pro" in raw:
        return (15.0, 1.50, 0.0, 0.0, 120.0)
    if "gpt-5-nano" in raw:
        return (0.05, 0.005, 0.0, 0.0, 0.40)
    if "gpt-5-mini" in raw or "codex-mini" in raw:
        return (0.25, 0.025, 0.0, 0.0, 2.0)
    if "gpt-5" in raw:
        return (1.25, 0.125, 0.0, 0.0, 10.0)
    if "o3-mini" in raw or "o4-mini" in raw:
        return (1.10, 0.275, 0.0, 0.0, 4.40)
    if raw == "o3" or raw.startswith("o3-"):
        return (2.0, 0.50, 0.0, 0.0, 8.0)
    if "gpt-4.1-mini" in raw:
        return (0.40, 0.10, 0.0, 0.0, 1.60)
    if "gpt-4.1-nano" in raw:
        return (0.10, 0.025, 0.0, 0.0, 0.40)
    if "gpt-4.1" in raw:
        return (2.0, 0.50, 0.0, 0.0, 8.0)
    if "gpt-4o-mini" in raw:
        return (0.15, 0.075, 0.0, 0.0, 0.60)
    if "gpt-4o" in raw:
        return (2.50, 1.25, 0.0, 0.0, 10.0)

    # Gemini
    if "gemini" in raw and "flash" in raw:
        return (0.30, 0.03, 0.0, 0.0, 2.50)
    if "gemini" in raw and "pro" in raw:
        return (1.25, 0.125, 0.0, 0.0, 10.0)

    return (3.0, 0.30, 3.75, 6.0, 15.0)


def estimate_usd(
    model: Optional[str],
    uncached_input: int,
    cached_input: int,
    cache_write_5m: int = 0,
    cache_write_1h: int = 0,
    output: int = 0,
) -> float:
    r_in, r_cached, r_w5m, r_w1h, r_out = model_rate(model)
    return (
        max(0, uncached_input) * r_in
        + max(0, cached_input) * r_cached
        + max(0, cache_write_5m) * r_w5m
        + max(0, cache_write_1h) * r_w1h
        + max(0, output) * r_out
    ) / 1_000_000.0


def add_bucket(
    buckets: Dict[str, Dict[str, Any]],
    key: str,
    tokens: int,
    requests: int,
    cost_usd: float,
) -> None:
    if tokens <= 0 and requests <= 0 and cost_usd <= 0:
        return
    entry = buckets.get(key)
    if entry is None:
        entry = {"tokens": 0, "requests": 0, "costUSD": 0.0}
        buckets[key] = entry
    entry["tokens"] = min(COUNTER_LIMIT, entry["tokens"] + max(0, tokens))
    entry["requests"] = min(COUNTER_LIMIT, entry["requests"] + max(0, requests))
    if cost_usd == cost_usd and cost_usd > 0:
        entry["costUSD"] = min(sys.float_info.max, entry["costUSD"] + cost_usd)


def merge_buckets(target: Dict[str, Dict[str, Any]], source: Dict[str, Dict[str, Any]]) -> None:
    for key, bucket in source.items():
        add_bucket(target, key, bucket["tokens"], bucket["requests"], bucket["costUSD"])


def scan_cache_version_key() -> str:
    # The collector is piped through stdin, so its source file need not exist.
    # Pricing constants live in model_rate; the digest follows edits to its table and dispatch.
    pricing = model_rate.__code__
    return hashlib.sha256(repr((
        SCAN_CACHE_PARSER_VERSION, pricing.co_code, pricing.co_consts,
    )).encode("utf-8")).hexdigest()


class ScanCache:
    def __init__(self, home_path: str) -> None:
        self.root = _state_root(home_path)
        self.version = scan_cache_version_key()
        self.previous: Dict[str, Dict[str, Any]] = {}
        self.current: Dict[str, Dict[str, Any]] = {}

    def __enter__(self) -> "ScanCache":
        try:
            directory_fd = _open_state_directory(self.root, create=False)
            try:
                fd = os.open(SCAN_CACHE_NAME, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory_fd)
            finally:
                os.close(directory_fd)
            with os.fdopen(fd, "rb") as file:
                info = os.fstat(file.fileno())
                if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or (
                    stat.S_IMODE(info.st_mode) != 0o600 or info.st_size > SCAN_CACHE_MAX_BYTES
                ):
                    return self
                data = file.read(SCAN_CACHE_MAX_BYTES + 1)
            if len(data) <= SCAN_CACHE_MAX_BYTES:
                payload = _load_log_json(data)
                if isinstance(payload, dict) and payload.get("schemaVersion") == SCAN_CACHE_SCHEMA and (
                    payload.get("versionKey") == self.version and isinstance(payload.get("entries"), dict)
                ):
                    entries = payload["entries"]
                    if payload.get("entriesHash") == self._hash_entries(entries):
                        self.previous = entries
        except (OSError, ValueError, RecursionError):
            pass
        return self

    def __exit__(self, error_type: Any, error: Any, traceback: Any) -> None:
        if error_type is None and self.current != self.previous:
            self._save()

    @staticmethod
    def _json(value: Any) -> bytes:
        return json.dumps(value, separators=(",", ":"), ensure_ascii=True, allow_nan=False).encode("ascii")

    @classmethod
    def _hash_entries(cls, entries: Dict[str, Any]) -> str:
        return hashlib.sha256(cls._json(entries)).hexdigest()

    def _save(self) -> None:
        try:
            entries = self._json(self.current)
            if len(entries) > SCAN_CACHE_MAX_BYTES:
                return
            header = self._json({
                "schemaVersion": SCAN_CACHE_SCHEMA,
                "versionKey": self.version,
                "entriesHash": hashlib.sha256(entries).hexdigest(),
            })
            body_start = header[:-1] + b',"entries":'
            if len(body_start) + len(entries) + 1 > SCAN_CACHE_MAX_BYTES:
                return

            directory_fd = _open_state_directory(self.root, create=True)
            temporary = ".scan-cache-" + uuid.uuid4().hex
            try:
                fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                             0o600, dir_fd=directory_fd)
                try:
                    with os.fdopen(fd, "wb") as file:
                        os.fchmod(file.fileno(), 0o600)
                        file.write(body_start)
                        file.write(entries)
                        file.write(b"}")
                    os.replace(temporary, SCAN_CACHE_NAME, src_dir_fd=directory_fd, dst_dir_fd=directory_fd)
                finally:
                    try:
                        os.unlink(temporary, dir_fd=directory_fd)
                    except FileNotFoundError:
                        pass
            finally:
                os.close(directory_fd)
        except (OSError, ValueError, RecursionError):
            # Caching is optional to collection, including on read-only filesystems.
            pass

    @staticmethod
    def file_key(path: str) -> Optional[Tuple[str, List[int]]]:
        realpath = os.path.realpath(path)
        try:
            info = os.stat(realpath)
        except OSError:
            return None
        if not stat.S_ISREG(info.st_mode):
            return None
        return realpath, [info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns]

    def lookup(self, scanner: str, key: Optional[Tuple[str, List[int]]]) -> Any:
        if key is not None:
            path, fingerprint = key
            cache_key = scanner + ":" + path
            entry = self.previous.get(cache_key)
            if isinstance(entry, dict) and entry.get("fingerprint") == fingerprint and isinstance(entry.get("buckets"), dict):
                self.current[cache_key] = entry
                return entry["buckets"]
        return None

    def store(self, scanner: str, path: str, key: Optional[Tuple[str, List[int]]], buckets: Any) -> None:
        # A growing or replaced file may have been read successfully, but it
        # must not be persisted against metadata from before the read.
        if key is not None and self.file_key(path) == key:
            realpath, fingerprint = key
            self.current[scanner + ":" + realpath] = {"fingerprint": fingerprint, "buckets": buckets}


def merge_window(target: Dict[str, Dict[str, Any]], source: Dict[str, Dict[str, Any]], valid_keys: Set[str]) -> None:
    for key, bucket in source.items():
        if key in valid_keys:
            add_bucket(target, key, bucket["tokens"], bucket["requests"], bucket["costUSD"])


def map_provider_id(raw: str) -> Optional[str]:
    lower = raw.lower()
    if "openai" in lower or "codex" in lower:
        return "codex"
    if "anthropic" in lower or "claude" in lower:
        return "claude"
    if "copilot" in lower:
        return "copilot"
    if "cursor" in lower:
        return "cursor"
    if "google" in lower or "gemini" in lower or "antigravity" in lower:
        return "antigravity"
    if "deepseek" in lower:
        return "deepseek"
    if "mimo" in lower or "xiaomi" in lower:
        return "mimo"
    if "openrouter" in lower:
        return "openrouter"
    if "zai" in lower or "zhipu" in lower or "bigmodel" in lower or "glm" in lower:
        return "zai"
    if "kimi" in lower or "moonshot" in lower:
        return "kimi"
    if "opencode" in lower:
        return "opencode"
    return None


def iter_files_by_ext(roots: Iterable[str], ext: str, cutoff_ts: float) -> Iterable[Tuple[str, float]]:
    seen_roots: Set[str] = set()
    seen_files: Set[str] = set()
    for root in roots:
        if not os.path.isdir(root):
            continue
        real_root = os.path.realpath(root)
        if real_root in seen_roots:
            continue
        seen_roots.add(real_root)
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = [d for d in dirnames if not d.startswith(".")]
            for name in filenames:
                if name.startswith(".") or not name.endswith(ext):
                    continue
                full_path = os.path.join(dirpath, name)
                real_file = os.path.realpath(full_path)
                if real_file in seen_files:
                    continue
                seen_files.add(real_file)
                try:
                    mtime = os.path.getmtime(full_path)
                except OSError:
                    continue
                if mtime < cutoff_ts:
                    continue
                yield full_path, mtime


def scan_claude(home_path: str, cutoff_ts: float, valid_keys: Set[str]) -> Dict[str, Dict[str, Any]]:
    roots: List[str] = []
    env_dirs = os.environ.get("CLAUDE_CONFIG_DIR", "").strip()
    if env_dirs:
        for part in re.split(r"[,:]", env_dirs):
            part = part.strip()
            if not part:
                continue
            expanded = expand_user_path(part, home_path)
            if os.path.basename(expanded.rstrip(os.sep)) == "projects":
                roots.append(expanded)
            else:
                roots.append(os.path.join(expanded, "projects"))
    roots.append(os.path.join(home_path, ".claude", "projects"))
    roots.append(os.path.join(home_path, ".config", "claude", "projects"))

    # Deduplicate across all files matching PowerNotch's ClaudeUsageLogAccumulator.
    records: Dict[str, Dict[str, Any]] = {}
    anon_counter = 0

    def keep_preferred(target: Dict[str, Dict[str, Any]], key: str, candidate: Dict[str, Any]) -> None:
        existing = target.get(key)
        if existing is None or (candidate["out"], candidate["total"], candidate["dt"]) > (
            existing["out"], existing["total"], existing["dt"]
        ):
            target[key] = candidate

    for file_path, mtime in iter_files_by_ext(roots, ".jsonl", cutoff_ts):
        file_records: Dict[str, Dict[str, Any]] = {}
        file_anon_counter = anon_counter
        fallback_dt = datetime.fromtimestamp(mtime, tz=timezone.utc)
        try:
            with open(file_path, "r", encoding="utf-8", errors="replace") as f:
                for line in f:
                    if '"usage"' not in line:
                        continue
                    try:
                        obj = _load_log_json(line)
                    except (ValueError, RecursionError):
                        continue
                    if not isinstance(obj, dict):
                        continue
                    msg = obj.get("message") if isinstance(obj.get("message"), dict) else None
                    usage = (msg.get("usage") if msg and isinstance(msg.get("usage"), dict) else None) or (
                        obj.get("usage") if isinstance(obj.get("usage"), dict) else None
                    )
                    if not usage:
                        continue

                    raw_model = (msg.get("model") if msg else None) or obj.get("model")
                    model = raw_model.strip() if isinstance(raw_model, str) else None
                    if model == "<synthetic>":
                        continue

                    in_t = to_int(usage.get("input_tokens"))
                    out_t = to_int(usage.get("output_tokens"))
                    cache_read = to_int(usage.get("cache_read_input_tokens"))
                    cache_create_raw = to_int(usage.get("cache_creation_input_tokens"))

                    cc_obj = usage.get("cache_creation") if isinstance(usage.get("cache_creation"), dict) else {}
                    eph_5m = to_int(cc_obj.get("ephemeral_5m_input_tokens"))
                    eph_1h = to_int(cc_obj.get("ephemeral_1h_input_tokens"))
                    if eph_5m > 0 or eph_1h > 0:
                        w5m = eph_5m
                        w1h = eph_1h
                        cache_create_total = max(cache_create_raw, eph_5m + eph_1h)
                    else:
                        w5m = cache_create_raw
                        w1h = 0
                        cache_create_total = cache_create_raw

                    total = in_t + out_t + cache_read + cache_create_total
                    if total <= 0:
                        continue

                    dt = parse_iso8601(obj.get("timestamp")) or fallback_dt
                    msg_id = (msg.get("id") if msg else None)
                    msg_id = msg_id.strip() if isinstance(msg_id, str) and msg_id.strip() else None
                    req_id = obj.get("requestId")
                    req_id = req_id.strip() if isinstance(req_id, str) and req_id.strip() else None

                    if msg_id and req_id:
                        dedupe_key = f"m:{msg_id}|r:{req_id}"
                    elif msg_id:
                        dedupe_key = f"m:{msg_id}"
                    elif req_id:
                        dedupe_key = f"r:{req_id}"
                    else:
                        dedupe_key = f"u:{file_anon_counter}"
                        file_anon_counter += 1

                    candidate = {
                        "model": model,
                        "in": in_t,
                        "cached": cache_read,
                        "w5m": w5m,
                        "w1h": w1h,
                        "out": out_t,
                        "total": total,
                        "dt": dt,
                    }
                    keep_preferred(file_records, dedupe_key, candidate)
        except OSError:
            continue

        if not records:
            records = file_records
        else:
            for key, candidate in file_records.items():
                keep_preferred(records, key, candidate)
        anon_counter = file_anon_counter

    buckets: Dict[str, Dict[str, Any]] = {}
    for rec in records.values():
        key = rec["dt"].strftime("%Y-%m-%dT%H")
        if key not in valid_keys:
            continue
        cost = estimate_usd(
            rec["model"],
            uncached_input=rec["in"],
            cached_input=rec["cached"],
            cache_write_5m=rec["w5m"],
            cache_write_1h=rec["w1h"],
            output=rec["out"],
        )
        add_bucket(buckets, key, rec["total"], 1, cost)
    return buckets


def _non_empty_model(raw: Any) -> Optional[str]:
    if isinstance(raw, str):
        s = raw.strip()
        if s:
            return s
    return None


def scan_codex(
    home_path: str, cutoff_ts: float, valid_keys: Set[str], cache: Optional[ScanCache] = None,
) -> Dict[str, Dict[str, Any]]:
    roots: List[str] = []
    codex_home = os.environ.get("CODEX_HOME", "").strip()
    if codex_home:
        roots.append(os.path.join(expand_user_path(codex_home, home_path), "sessions"))
    roots.append(os.path.join(home_path, ".codex", "sessions"))

    buckets: Dict[str, Dict[str, Any]] = {}

    for file_path, _ in iter_files_by_ext(roots, ".jsonl", cutoff_ts):
        cache_key = cache.file_key(file_path) if cache is not None else None
        hit = cache.lookup("codex", cache_key) if cache is not None else None
        if hit is not None:
            merge_window(buckets, hit, valid_keys)
            continue
        previous_total = 0
        current_model: Optional[str] = None
        file_buckets: Dict[str, Dict[str, Any]] = {}
        try:
            with open(file_path, "r", encoding="utf-8", errors="replace") as f:
                for line in f:
                    has_tc = "token_count" in line
                    has_model = "turn_context" in line or '"model"' in line
                    if not (has_tc or has_model):
                        continue
                    try:
                        event = _load_log_json(line)
                    except (ValueError, RecursionError):
                        continue
                    if not isinstance(event, dict):
                        continue
                    payload = event.get("payload") if isinstance(event.get("payload"), dict) else None
                    event_type = event.get("type")
                    payload_type = payload.get("type") if payload else None

                    if event_type == "turn_context" or payload_type == "turn_context":
                        p_info = payload.get("info") if payload and isinstance(payload.get("info"), dict) else None
                        cand = (
                            _non_empty_model(payload.get("model") if payload else None)
                            or _non_empty_model(p_info.get("model") if p_info else None)
                            or _non_empty_model(event.get("model"))
                        )
                        if cand:
                            current_model = cand

                    if not has_tc or payload is None or payload_type != "token_count":
                        continue
                    info = payload.get("info") if isinstance(payload.get("info"), dict) else None
                    if info is None:
                        continue

                    ev_model = _non_empty_model(info.get("model")) or _non_empty_model(payload.get("model"))
                    if ev_model:
                        current_model = ev_model

                    last = info.get("last_token_usage") if isinstance(info.get("last_token_usage"), dict) else None
                    in_t = to_int(last.get("input_tokens") if last else 0)
                    cached = min(in_t, to_int(last.get("cached_input_tokens") if last else 0))
                    out_t = to_int(last.get("output_tokens") if last else 0)
                    last_tokens = max(to_int(last.get("total_tokens") if last else 0), in_t + out_t)

                    total_obj = info.get("total_token_usage") if isinstance(info.get("total_token_usage"), dict) else None
                    if total_obj is not None and total_obj.get("total_tokens") is not None:
                        current = to_int(total_obj.get("total_tokens"))
                        if current >= previous_total:
                            delta = current - previous_total
                        else:
                            delta = current if last is None else last_tokens
                        previous_total = current
                    else:
                        delta = last_tokens
                        previous_total = min(COUNTER_LIMIT, previous_total + delta)

                    if delta <= 0:
                        continue
                    dt = parse_iso8601(event.get("timestamp"))
                    if dt is None:
                        continue
                    key = dt.strftime("%Y-%m-%dT%H")

                    if last_tokens > 0:
                        est = estimate_usd(
                            current_model,
                            uncached_input=in_t - cached,
                            cached_input=cached,
                            output=out_t,
                        )
                        cost = est * float(delta) / float(last_tokens)
                    else:
                        cost = float(delta) / 1_000_000.0 * 1.60
                    add_bucket(file_buckets, key, delta, 1, cost)
        except OSError:
            continue
        if cache is not None:
            cache.store("codex", file_path, cache_key, file_buckets)
        merge_window(buckets, file_buckets, valid_keys)

    return buckets


def _iter_protobuf(data: bytes) -> Iterable[Tuple[int, int, Optional[int], Optional[bytes]]]:
    idx = 0
    count = len(data)

    def read_varint() -> Optional[int]:
        nonlocal idx
        result = 0
        shift = 0
        while idx < count and shift < 64:
            b = data[idx]
            idx += 1
            result |= (b & 0x7F) << shift
            if (b & 0x80) == 0:
                return result
            shift += 7
        return None

    while idx < count:
        tag = read_varint()
        if tag is None:
            return
        field_no = tag >> 3
        wire_type = tag & 0x07
        if wire_type == 0:
            v = read_varint()
            if v is None:
                return
            yield (field_no, wire_type, v, None)
        elif wire_type == 1:
            if idx + 8 > count:
                return
            idx += 8
            yield (field_no, wire_type, None, None)
        elif wire_type == 2:
            length = read_varint()
            if length is None or length < 0 or idx + length > count:
                return
            chunk = data[idx : idx + length]
            idx += length
            yield (field_no, wire_type, None, chunk)
        elif wire_type == 5:
            if idx + 4 > count:
                return
            idx += 4
            yield (field_no, wire_type, None, None)
        else:
            return


def _parse_antigravity_metadata(blob: bytes) -> Optional[Tuple[int, int, int, int]]:
    timestamp: Optional[int] = None
    usage_slice: Optional[bytes] = None
    for fno, wtype, _, bval in _iter_protobuf(blob):
        if fno == 1 and wtype == 2 and bval is not None:
            for ts_f, ts_w, ts_v, _ in _iter_protobuf(bval):
                if ts_f == 1 and ts_w == 0 and ts_v is not None:
                    if 1_600_000_000 <= ts_v <= 2_000_000_000:
                        timestamp = ts_v
        elif fno == 9 and wtype == 2 and bval is not None:
            usage_slice = bval

    if timestamp is None or usage_slice is None:
        return None

    uncached_in = 0
    output = 0
    cached_in = 0
    out_a = 0
    out_b = 0
    has_a = False
    has_b = False
    for fno, wtype, vval, _ in _iter_protobuf(usage_slice):
        if wtype != 0 or vval is None:
            continue
        if fno == 2:
            uncached_in = vval
        elif fno == 3:
            output = vval
        elif fno == 5:
            cached_in = vval
        elif fno == 9:
            out_a = vval
            has_a = True
        elif fno == 10:
            out_b = vval
            has_b = True

    if (has_a or has_b) and (out_a + out_b) != output:
        return None
    if uncached_in + cached_in + output <= 0:
        return None
    return (timestamp, to_int(uncached_in), to_int(cached_in), to_int(output))


def _open_sqlite_readonly(path: str) -> Optional[sqlite3.Connection]:
    quoted = urllib.parse.quote(path, safe="/")
    conn = None
    try:
        # Immutable read-only SQLite cannot create WAL or shared-memory sidecars.
        conn = sqlite3.connect(f"file:{quoted}?mode=ro&immutable=1", uri=True, timeout=0.5)
        conn.execute("PRAGMA temp_store = MEMORY")
        conn.execute("SELECT 1 FROM sqlite_master LIMIT 1;").fetchone()
        return conn
    except sqlite3.Error:
        if conn is not None:
            conn.close()
        return None


def scan_antigravity(home_path: str, cutoff_ts: float, valid_keys: Set[str]) -> Dict[str, Dict[str, Any]]:
    dirs = [
        os.path.join(home_path, ".gemini", "antigravity", "conversations"),
        os.path.join(home_path, ".gemini", "antigravity-cli", "conversations"),
        os.path.join(home_path, ".gemini", "antigravity-acp", "conversations"),
        os.path.join(
            home_path,
            "Library",
            "Developer",
            "Xcode",
            "CodingAssistant",
            "antigravity",
            "antigravity-acp",
            "conversations",
        ),
    ]
    cutoff_sec = int(cutoff_ts)
    buckets: Dict[str, Dict[str, Any]] = {}
    seen_files: Set[str] = set()

    for dir_path in dirs:
        if not os.path.isdir(dir_path):
            continue
        try:
            names = os.listdir(dir_path)
        except OSError:
            continue
        for name in names:
            if name.startswith(".") or not name.endswith(".db"):
                continue
            full_path = os.path.join(dir_path, name)
            real_path = os.path.realpath(full_path)
            if real_path in seen_files:
                continue
            seen_files.add(real_path)
            try:
                if os.path.getmtime(full_path) < cutoff_ts:
                    continue
            except OSError:
                continue

            conn = _open_sqlite_readonly(full_path)
            if conn is None:
                continue
            try:
                cur = conn.execute("SELECT metadata FROM steps WHERE metadata IS NOT NULL ORDER BY idx DESC;")
                for (blob,) in cur:
                    if not isinstance(blob, (bytes, bytearray)) or not blob:
                        continue
                    parsed = _parse_antigravity_metadata(bytes(blob))
                    if parsed is None:
                        continue
                    ts, uncached_in, cached_in, output = parsed
                    if ts < cutoff_sec:
                        break
                    key = datetime.fromtimestamp(ts, tz=timezone.utc).strftime("%Y-%m-%dT%H")
                    if key not in valid_keys:
                        continue
                    cost = estimate_usd(
                        None,
                        uncached_input=uncached_in,
                        cached_input=cached_in,
                        cache_write_5m=0,
                        cache_write_1h=0,
                        output=output,
                    )
                    add_bucket(buckets, key, uncached_in + cached_in + output, 1, cost)
            except sqlite3.Error:
                pass
            finally:
                conn.close()

    return buckets


def scan_opencode(home_path: str, cutoff_ts: float, valid_keys: Set[str]) -> Dict[str, Dict[str, Dict[str, Any]]]:
    candidates: List[str] = []
    xdg_data = os.environ.get("XDG_DATA_HOME", "").strip()
    if xdg_data:
        candidates.append(os.path.join(expand_user_path(xdg_data, home_path), "opencode", "opencode.db"))
    candidates.append(os.path.join(home_path, ".local", "share", "opencode", "opencode.db"))

    output: Dict[str, Dict[str, Dict[str, Any]]] = {}
    seen: Set[str] = set()
    cutoff_ms = int(cutoff_ts) * 1000
    sql = """
        SELECT time_created,
               json_extract(data, '$.providerID'),
               COALESCE(json_extract(data, '$.cost'), 0),
               COALESCE(json_extract(data, '$.tokens.input'), 0),
               COALESCE(json_extract(data, '$.tokens.output'), 0),
               COALESCE(json_extract(data, '$.tokens.reasoning'), 0),
               COALESCE(json_extract(data, '$.tokens.cache.read'), 0),
               COALESCE(json_extract(data, '$.tokens.cache.write'), 0)
        FROM message
        WHERE time_created >= ?
          AND json_extract(data, '$.role') = 'assistant';
    """

    for db_path in candidates:
        if not os.path.isfile(db_path):
            continue
        real_path = os.path.realpath(db_path)
        if real_path in seen:
            continue
        seen.add(real_path)
        conn = _open_sqlite_readonly(db_path)
        if conn is None:
            continue
        try:
            for row in conn.execute(sql, (cutoff_ms,)):
                ts_ms, raw_provider, recorded_cost, in_t, out_t, reason_t, cache_read, cache_write = row
                provider = map_provider_id(str(raw_provider or ""))
                if provider is None:
                    continue
                dt = datetime.fromtimestamp(float(ts_ms) / 1000.0, tz=timezone.utc)
                key = dt.strftime("%Y-%m-%dT%H")
                if key not in valid_keys:
                    continue
                in_i = to_int(in_t)
                out_i = to_int(out_t)
                reason_i = to_int(reason_t)
                cr_i = to_int(cache_read)
                cw_i = to_int(cache_write)
                total = in_i + out_i + reason_i + cr_i + cw_i
                rec_c = to_float(recorded_cost)
                if rec_c > 0:
                    cost = rec_c
                elif total > 0:
                    cost = estimate_usd(
                        None,
                        uncached_input=in_i,
                        cached_input=cr_i,
                        cache_write_5m=cw_i,
                        cache_write_1h=0,
                        output=out_i + reason_i,
                    )
                else:
                    cost = 0.0
                prov_map = output.setdefault(provider, {})
                add_bucket(prov_map, key, total, 1, cost)
        except sqlite3.Error:
            pass
        finally:
            conn.close()

    return output


def scan_copilot(
    home_path: str, cutoff_ts: float, valid_keys: Set[str], cache: Optional[ScanCache] = None,
) -> Dict[str, Dict[str, Any]]:
    roots = [os.path.join(home_path, ".copilot", "session-state")]
    buckets: Dict[str, Dict[str, Any]] = {}

    for file_path, mtime in iter_files_by_ext(roots, ".jsonl", cutoff_ts):
        cache_key = cache.file_key(file_path) if cache is not None else None
        hit = cache.lookup("copilot", cache_key) if cache is not None else None
        if hit is not None:
            merge_window(buckets, hit, valid_keys)
            continue
        fallback_dt = datetime.fromtimestamp(mtime, tz=timezone.utc)
        file_buckets: Dict[str, Dict[str, Any]] = {}
        try:
            with open(file_path, "r", encoding="utf-8", errors="replace") as f:
                for line in f:
                    if '"session.usage_record"' not in line:
                        continue
                    try:
                        obj = _load_log_json(line)
                    except (ValueError, RecursionError):
                        continue
                    if not isinstance(obj, dict) or obj.get("type") != "session.usage_record":
                        continue
                    data_dict = obj.get("data") if isinstance(obj.get("data"), dict) else None
                    usage = data_dict.get("usage") if data_dict and isinstance(data_dict.get("usage"), dict) else None
                    if not usage:
                        continue
                    in_t = to_int(usage.get("inputTokens"))
                    out_t = to_int(usage.get("outputTokens"))
                    cache_read = to_int(usage.get("cacheReadTokens"))
                    cache_write = to_int(usage.get("cacheWriteTokens"))
                    reasoning = to_int(usage.get("reasoningTokens"))
                    total = in_t + out_t + cache_read + cache_write
                    if total <= 0:
                        continue
                    dt = parse_iso8601(obj.get("timestamp")) or fallback_dt
                    key = dt.strftime("%Y-%m-%dT%H")
                    uncached_in = max(0, in_t - cache_read - cache_write)
                    cost = estimate_usd(
                        None,
                        uncached_input=uncached_in,
                        cached_input=cache_read,
                        cache_write_5m=cache_write,
                        cache_write_1h=0,
                        output=out_t + reasoning,
                    )
                    add_bucket(file_buckets, key, total, 1, cost)
        except OSError:
            continue
        if cache is not None:
            cache.store("copilot", file_path, cache_key, file_buckets)
        merge_window(buckets, file_buckets, valid_keys)

    return buckets


def scan_pi_sessions(
    home_path: str, cutoff_ts: float, valid_keys: Set[str], cache: Optional[ScanCache] = None,
) -> Dict[str, Dict[str, Dict[str, Any]]]:
    roots = [os.path.join(home_path, ".pi", "agent", "sessions")]
    output: Dict[str, Dict[str, Dict[str, Any]]] = {}

    for file_path, mtime in iter_files_by_ext(roots, ".jsonl", cutoff_ts):
        cache_key = cache.file_key(file_path) if cache is not None else None
        hit = cache.lookup("pi_sessions", cache_key) if cache is not None else None
        if hit is not None:
            for provider, buckets in hit.items():
                merge_window(output.setdefault(provider, {}), buckets, valid_keys)
            continue
        file_buckets: Dict[str, Dict[str, Dict[str, Any]]] = {}
        fallback_dt = datetime.fromtimestamp(mtime, tz=timezone.utc)
        try:
            with open(file_path, "r", encoding="utf-8", errors="replace") as f:
                for line in f:
                    if '"usage"' not in line:
                        continue
                    try:
                        obj = _load_log_json(line)
                    except (ValueError, RecursionError):
                        continue
                    if not isinstance(obj, dict):
                        continue
                    msg = obj.get("message") if isinstance(obj.get("message"), dict) else None
                    usage = (msg.get("usage") if msg and isinstance(msg.get("usage"), dict) else None) or (
                        obj.get("usage") if isinstance(obj.get("usage"), dict) else None
                    )
                    if not usage:
                        continue
                    raw_provider = (msg.get("provider") if msg else None) or obj.get("provider") or ""
                    provider = map_provider_id(str(raw_provider))
                    if provider is None:
                        continue

                    in_t = to_int(usage.get("input"))
                    out_t = to_int(usage.get("output"))
                    cache_read = to_int(usage.get("cacheRead"))
                    cache_write = to_int(usage.get("cacheWrite"))
                    reasoning = to_int(usage.get("reasoning"))
                    explicit_total = to_int(usage.get("totalTokens"))
                    total = max(explicit_total, in_t + out_t + cache_read + cache_write)

                    raw_cost = usage.get("cost")
                    if isinstance(raw_cost, dict):
                        cost_usd = to_float(raw_cost.get("total"))
                    else:
                        cost_usd = to_float(raw_cost)
                    if cost_usd <= 0 and total > 0:
                        cost_usd = estimate_usd(
                            None,
                            uncached_input=in_t,
                            cached_input=cache_read,
                            cache_write_5m=cache_write,
                            cache_write_1h=0,
                            output=out_t + reasoning,
                        )
                    if total <= 0 and cost_usd <= 0:
                        continue

                    dt = parse_iso8601(obj.get("timestamp"))
                    if dt is None and msg is not None:
                        ts_num = msg.get("timestamp")
                        if isinstance(ts_num, (int, float)) and ts_num > 1_000_000_000:
                            try:
                                sec = float(ts_num) / 1000.0 if ts_num > 10_000_000_000 else float(ts_num)
                                dt = datetime.fromtimestamp(sec, tz=timezone.utc)
                            except (OverflowError, OSError, ValueError):
                                continue
                    if dt is None:
                        dt = fallback_dt

                    key = dt.strftime("%Y-%m-%dT%H")
                    prov_map = file_buckets.setdefault(provider, {})
                    add_bucket(prov_map, key, total, 1, cost_usd)
        except OSError:
            continue
        if cache is not None:
            cache.store("pi_sessions", file_path, cache_key, file_buckets)
        for provider, buckets in file_buckets.items():
            merge_window(output.setdefault(provider, {}), buckets, valid_keys)

    return {provider: buckets for provider, buckets in output.items() if buckets}


def collect_all(
    home_path: str,
    device_id: str,
    device_name: str,
    days: int = 31,
    now: Optional[datetime] = None,
    cache: Optional[ScanCache] = None,
) -> Dict[str, Any]:
    if now is None:
        now = datetime.now(timezone.utc)
    else:
        now = now.astimezone(timezone.utc)

    valid_keys = set(utc_hour_keys(days=days, now=now))
    cutoff_ts = now.timestamp() - (max(1, days) + 0.5) * 86400.0

    providers: Dict[str, Dict[str, Dict[str, Any]]] = {}

    def merge_provider(provider: str, source: Dict[str, Dict[str, Any]]) -> None:
        if not source:
            return
        merge_buckets(providers.setdefault(provider, {}), source)

    for prov, buckets in scan_opencode(home_path, cutoff_ts, valid_keys).items():
        merge_provider(prov, buckets)
    merge_provider("antigravity", scan_antigravity(home_path, cutoff_ts, valid_keys))
    merge_provider("codex", scan_codex(home_path, cutoff_ts, valid_keys, cache))
    merge_provider("claude", scan_claude(home_path, cutoff_ts, valid_keys))
    merge_provider("copilot", scan_copilot(home_path, cutoff_ts, valid_keys, cache))
    for prov, buckets in scan_pi_sessions(home_path, cutoff_ts, valid_keys, cache).items():
        merge_provider(prov, buckets)

    # Round cost floats neatly while pruning any zeroed entries.
    cleaned_providers: Dict[str, Dict[str, Dict[str, Any]]] = {}
    for prov, hour_map in providers.items():
        cleaned_hours: Dict[str, Dict[str, Any]] = {}
        for hkey, b in hour_map.items():
            if b["tokens"] > 0 or b["requests"] > 0 or b["costUSD"] > 0:
                cleaned_hours[hkey] = {
                    "tokens": int(b["tokens"]),
                    "requests": int(b["requests"]),
                    "costUSD": round(float(b["costUSD"]), 6),
                }
        if cleaned_hours:
            cleaned_providers[prov] = cleaned_hours

    clean_id = sanitize_device_id(device_id)
    clean_name = device_name.strip() or clean_id

    return {
        "schemaVersion": SCHEMA_VERSION,
        "deviceID": clean_id,
        "deviceName": clean_name,
        "platform": current_platform_name(),
        "updatedAt": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "providers": cleaned_providers,
    }


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Print a PowerNotch device snapshot from local AI CLI usage logs."
    )
    parser.add_argument(
        "--device-id",
        default=None,
        help="Stable device ID (defaults to POWERNOTCH_DEVICE_ID or opaque machine ID).",
    )
    parser.add_argument(
        "--device-name",
        default=None,
        help="Display name for this machine (defaults to POWERNOTCH_DEVICE_NAME or hostname).",
    )
    parser.add_argument(
        "--days",
        type=int,
        default=31,
        help="Trailing days of UTC hour buckets to export (default: 31).",
    )
    parser.add_argument(
        "--home",
        default=None,
        help="Override home directory containing ~/.claude, ~/.codex, ~/.gemini, etc.",
    )
    parser.add_argument("--stdout", action="store_true", help="Print JSON to stdout (the default).")
    return parser


def main(argv: Optional[List[str]] = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)

    home_path = os.path.abspath(args.home) if args.home else str(Path.home())
    device_name = (args.device_name or default_device_name()).strip()
    try:
        device_id = sanitize_device_id(args.device_id or default_device_id(home_path))
    except (OSError, subprocess.SubprocessError) as error:
        parser.exit(70, f"Could not resolve a PowerNotch device ID: {error}\n")

    with ScanCache(home_path) as cache:
        snapshot = collect_all(
            home_path=home_path,
            device_id=device_id,
            device_name=device_name,
            days=max(1, args.days),
            cache=cache,
        )

    print(json.dumps(snapshot, separators=(",", ":"), sort_keys=True, ensure_ascii=True, allow_nan=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
