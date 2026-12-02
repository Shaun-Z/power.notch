"""TASK-020: incremental Linux scan cache — correctness, invalidation, hardening, and the warm fast path.

Everything runs under a fake HOME with `XDG_STATE_HOME` pointed at a temp dir, against the SHARED TASK-015 parity
fixture (`Tests/AIUsageCoreTests/Fixtures/usage-logs/spec.json`), so the cache is exercised on the same bytes the
Swift parsers and the Python collector are already pinned to.

Two deliberate design choices:

* **Byte-identical means byte-identical.** `collect_all(..., now=anchor())` is called with an injected fixed `now`,
  so `updatedAt` cannot drift; the comparison is over `json.dumps(..., sort_keys=True)`.
* **A warm run is compared against a COLD run of the same tree**, never against the pristine output. After a file is
  modified, "equal to the pristine output" would be the wrong answer, and a test that asserted it would pass while
  the cache was broken.

The cross-file Claude dedupe case is the adversarial one: the cache stores PER-FILE buckets while the dedupe key is
CROSS-FILE, so a warm run that re-scans one file and trusts the other's cached buckets can double count a shared
record. The fixture already contains that pair, and the assertion is a concrete token count, not merely "matches
cold".
"""

from __future__ import annotations

import builtins
import contextlib
import datetime as dt
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


TESTS_DIR = Path(__file__).resolve().parent
REPO_ROOT = TESTS_DIR.parents[1]
SCRIPT = REPO_ROOT / "scripts" / "powernotch-usage-sync.py"
PARITY_MODULE = TESTS_DIR / "test_usage_log_parity.py"


def _load(module_name: str, path: Path):
    spec = importlib.util.spec_from_file_location(module_name, path)
    assert spec is not None and spec.loader is not None, path
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# Reuse the parity fixture's materialiser so both suites read the same bytes; a fixture change cannot pass one
# suite and fail the other silently.
parity = _load("t20_parity_helpers", PARITY_MODULE)
sync_mod = _load("t20_sync_mod", SCRIPT)

# --------------------------------------------------------------------------------------------------------------
# ADAPTER — the only place that encodes cache geometry. Replace with the landed names at handoff.
CACHE_DIRNAME = "powernotch"
CACHE_FILENAME = "scan-cache-v1.json"
CLAUDE_A = ".claude/projects/p1/claude-a.jsonl"
CLAUDE_B = ".claude/projects/p2/claude-b.jsonl"
# Hours-ago buckets the fixture's golden pins (see Fixtures/usage-logs/golden.json).
CLAUDE_SHARED_HOUR_TOKENS = 3060   # hoursAgo=1: deduped msg_1 (1600) + msg_4 (1100) + bad-byte file's 100+120+140
# --------------------------------------------------------------------------------------------------------------


def cache_path(state_home: Path) -> Path:
    return state_home / CACHE_DIRNAME / CACHE_FILENAME


def canonical(payload: object) -> str:
    return json.dumps(payload, sort_keys=True, separators=(",", ":"))


@contextlib.contextmanager
def state_home(path: Path):
    with mock.patch.dict(os.environ, {"XDG_STATE_HOME": str(path)}, clear=False):
        yield


class ScanCacheTestCase(unittest.TestCase):
    """Shared fake HOME + fake XDG_STATE_HOME, seeded from the parity fixture."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        root = Path(self._tmp.name)
        self.home = root / "home"
        self.home.mkdir()
        self.state = root / "state"
        self.state.mkdir()
        self.base = parity.anchor()
        parity.materialise(self.home, self.base)

    # -- collectors -------------------------------------------------------------------------------------------
    def collect(self, days: int = 31, state: Path | None = None, observed: list[str] | None = None) -> object:
        # MIRROR main(): collect_all only uses the cache when one is passed, so driving collect_all directly would
        # make every warm-cache assertion below vacuously true.
        def run() -> object:
            with state_home(state or self.state):
                with sync_mod.ScanCache(str(self.home)) as cache:
                    return sync_mod.collect_all(
                        str(self.home), "dev", "Dev Box", days=days, now=self.base, cache=cache,
                    )

        return self.record_opens(run, observed) if observed is not None else run()

    def bytes_of(self, days: int = 31, state: Path | None = None) -> str:
        return canonical(self.collect(days, state))

    def cold_bytes(self, days: int = 31) -> str:
        """Cold reference for the CURRENT tree: drop the cache, then collect."""
        path = cache_path(self.state)
        if path.exists() or path.is_symlink():
            path.unlink()
        return self.bytes_of(days)

    # -- helpers ----------------------------------------------------------------------------------------------
    @staticmethod
    def record_opens(action, sink: list[str] | None = None) -> list[str]:
        """Counts opened paths (realpath) while `action` runs. `builtins.open` and `io.open` are separate module
        attributes over the same function, so both are patched."""
        seen: list[str] = sink if sink is not None else []
        real_open = builtins.open

        def counting(file, *args, **kwargs):
            try:
                seen.append(os.path.realpath(os.fspath(file)))
            except TypeError:
                pass
            return real_open(file, *args, **kwargs)

        with mock.patch("builtins.open", counting), mock.patch.object(io, "open", counting):
            action()
        return seen

    @staticmethod
    def logs(paths: list[str]) -> list[str]:
        return [path for path in paths if path.endswith(".jsonl")]

    def claude_hour_tokens(self, payload: object, hours_ago: int) -> int:
        # The collector's bucket keys are "%Y-%m-%dT%H" (see utc_hour_keys), not full ISO timestamps.
        key = (self.base - dt.timedelta(hours=hours_ago)).strftime("%Y-%m-%dT%H")
        buckets = payload["providers"].get("claude", {})
        return int(buckets.get(key, {}).get("tokens", 0))

    def append_line(self, relative: str, record: dict) -> None:
        target = self.home / relative
        with target.open("a", encoding="utf-8") as handle:
            handle.write(json.dumps(record, separators=(",", ":")) + "\n")

    def claude_record(self, *, message_id: str, request_id: str, hours_ago: int, tokens: int) -> dict:
        stamp = (self.base - dt.timedelta(hours=hours_ago)).strftime("%Y-%m-%dT%H:05:00Z")
        return {
            "timestamp": stamp,
            "requestId": request_id,
            "message": {
                "id": message_id,
                "model": "claude-opus-4-5-20251101",
                "usage": {
                    "input_tokens": tokens,
                    "output_tokens": 0,
                    "cache_read_input_tokens": 0,
                    "cache_creation_input_tokens": 0,
                },
            },
        }

    def assertCacheSecurity(self) -> None:
        path = cache_path(self.state)
        info = path.lstat()
        self.assertTrue(stat.S_ISREG(info.st_mode), f"cache must be a regular file, got mode {oct(info.st_mode)}")
        self.assertEqual(stat.S_IMODE(info.st_mode), 0o600, f"cache must be 0600, got {oct(info.st_mode)}")
        self.assertEqual(
            stat.S_IMODE(path.parent.stat().st_mode), 0o700,
            f"cache dir must be 0700, got {oct(stat.S_IMODE(path.parent.stat().st_mode))}",
        )
        json.loads(path.read_text(encoding="utf-8"))  # must remain parseable


class ScanCacheCorrectnessTests(ScanCacheTestCase):
    def test_coldAndWarmOutputsAreByteIdentical(self) -> None:
        self.assertFalse(cache_path(self.state).exists(), "precondition: cold cache")
        cold = self.bytes_of()
        warm = self.bytes_of()
        self.assertEqual(cold, warm, "a warm run diverged from a cold run on an unchanged tree")
        self.assertTrue(cache_path(self.state).exists(), "the second run did not write a cache")
        self.assertCacheSecurity()

    def testModifiedFileMatchesAColdRunOfTheSameTree(self) -> None:
        before = self.bytes_of()
        self.append_line(CLAUDE_A, self.claude_record(message_id="msg_new", request_id="req_new", hours_ago=5, tokens=100))
        warm = self.bytes_of()
        cold = self.cold_bytes()
        self.assertEqual(warm, cold, "a modified file was not re-read correctly")
        self.assertNotEqual(warm, before, "the modification had no effect - the test would be vacuous")

    def testDeletedFileMatchesAColdRunOfTheSameTree(self) -> None:
        self.bytes_of()
        (self.home / ".claude/projects/p3/claude-badbytes.jsonl").unlink()
        warm = self.bytes_of()
        cold = self.cold_bytes()
        self.assertEqual(warm, cold, "a deleted file's cached buckets survived")

    def testAddedFileMatchesAColdRunOfTheSameTree(self) -> None:
        before = self.bytes_of()
        added = self.home / ".claude" / "projects" / "pnew" / "claude-new.jsonl"
        added.parent.mkdir(parents=True, exist_ok=True)
        added.write_text(
            json.dumps(
                self.claude_record(message_id="msg_added", request_id="req_added", hours_ago=4, tokens=77),
                separators=(",", ":"),
            ) + "\n",
            encoding="utf-8",
        )
        warm = self.bytes_of()
        cold = self.cold_bytes()
        self.assertEqual(warm, cold, "a newly added file was missed by the cache")
        self.assertNotEqual(warm, before, "the added file contributed nothing")

    def testShiftedWindowMatchesAColdRunOfThatWindow(self) -> None:
        old = self.home / ".claude" / "projects" / "pold" / "claude-old.jsonl"
        old.parent.mkdir(parents=True, exist_ok=True)
        old.write_text(
            json.dumps(
                self.claude_record(message_id="msg_old", request_id="req_old", hours_ago=20 * 24, tokens=5000),
                separators=(",", ":"),
            ) + "\n",
            encoding="utf-8",
        )
        wide = self.bytes_of(days=31)
        narrow_warm = self.bytes_of(days=7)
        narrow_cold = self.cold_bytes(days=7)
        self.assertEqual(narrow_warm, narrow_cold, "the cached buckets were not filtered to the shifted window")
        self.assertNotEqual(narrow_warm, wide, "the 20-day-old record should be inside 31 days and outside 7")

    def testCrossFileClaudeDedupeStillCountsTheSharedRecordOnce(self) -> None:
        # Claude is uncached by ruling, so this is a plain correctness case: a record shared by two Claude files is
        # counted once, and a warm run with Claude present is byte-identical to a cold run of the same tree.
        pristine = self.collect()
        self.assertEqual(
            self.claude_hour_tokens(pristine, 1), CLAUDE_SHARED_HOUR_TOKENS,
            "precondition: the fixture no longer pins the shared hour the way this test assumes",
        )
        self.append_line(CLAUDE_A, self.claude_record(message_id="msg_other", request_id="req_other", hours_ago=6, tokens=10))
        warm = self.collect()
        self.assertEqual(
            self.claude_hour_tokens(warm, 1), CLAUDE_SHARED_HOUR_TOKENS,
            "the cross-file duplicate was counted twice",
        )
        self.assertEqual(canonical(warm), self.cold_bytes(), "the warm tree diverged from a cold run of the same tree")


class ScanCacheEnvelopeTests(ScanCacheTestCase):
    """The on-disk envelope is a contract: another tool (or a future version) has to be able to distrust it."""

    def testTheEnvelopeMatchesTheDocumentedSchema(self) -> None:
        self.bytes_of()
        payload = json.loads(cache_path(self.state).read_text(encoding="utf-8"))
        self.assertEqual(payload["schemaVersion"], 1)
        for field in ("versionKey", "entriesHash", "entries"):
            self.assertIn(field, payload, f"missing envelope field {field}: {sorted(payload)}")
        self.assertIsInstance(payload["versionKey"], str)
        self.assertEqual(len(payload["versionKey"]), 64, "versionKey is not a SHA-256 hex digest")
        self.assertEqual(len(payload["entriesHash"]), 64, "entriesHash is not a SHA-256 hex digest")

    def testTheCacheIsTheOnlyFileWritten(self) -> None:
        # TASK-020 narrowed the old "writes nothing" contract to "writes only the scan cache". The parity fixture
        # contains a Codex log, so a cache entry must be produced.
        root = Path(self._tmp.name)
        before = {path.relative_to(root) for path in root.rglob("*")}
        self.bytes_of()
        self.bytes_of()  # warm too: an unchanged cache must not be rewritten into extra files
        after = {path.relative_to(root) for path in root.rglob("*")}
        new = {str(path) for path in after - before}
        allowed = {f"state/{CACHE_DIRNAME}", f"state/{CACHE_DIRNAME}/{CACHE_FILENAME}"}
        self.assertEqual(
            new - allowed, set(),
            f"the collector wrote files that are not the scan cache: {sorted(new - allowed)}",
        )
        self.assertTrue(cache_path(self.state).exists(), "no cache was written even though Codex data exists")

    def testAnEmptyCachedFileIsCachedAsAnEmptyBucketSet(self) -> None:
        empty = self.home / ".codex" / "sessions" / "empty.jsonl"
        empty.parent.mkdir(parents=True, exist_ok=True)
        empty.write_text("", encoding="utf-8")
        first = self.bytes_of()
        entries = json.loads(cache_path(self.state).read_text(encoding="utf-8"))["entries"]
        key = "codex:" + os.path.realpath(empty)
        self.assertIn(key, entries, f"an empty file was not cached: {sorted(entries)[:5]}")
        self.assertEqual(entries[key]["buckets"], {}, "an empty file must cache as {}")
        self.assertEqual(self.bytes_of(), first, "caching an empty file changed the output")

    def testNoStateDirectoryIsCreatedWhenNoProviderIsCacheable(self) -> None:
        # The old "writes nothing" contract, narrowed: with only Claude data (intentionally uncached) the collector
        # must not create a state directory at all, rather than leaving an empty envelope behind.
        shutil.rmtree(self.home / ".codex", ignore_errors=True)
        self.assertFalse((self.state / CACHE_DIRNAME).exists(), "precondition: no state dir yet")
        payload = self.collect()
        self.assertIn("claude", payload["providers"], "the point requires Claude data to still be collected")
        self.assertFalse(
            (self.state / CACHE_DIRNAME).exists(),
            "a state directory was created even though no provider could be cached",
        )


class ScanCacheInvalidationTests(ScanCacheTestCase):
    def _version_fields(self, payload: dict) -> list[str]:
        return [key for key in payload if any(token in key.lower() for token in ("version", "schema", "hash"))]

    def testAVersionMismatchInvalidatesTheCache(self) -> None:
        self.bytes_of()
        path = cache_path(self.state)
        payload = json.loads(path.read_text(encoding="utf-8"))
        fields = self._version_fields(payload)
        self.assertTrue(
            fields,
            "the cache carries no schema/version/hash field, so a pricing or parser change could never invalidate "
            f"it - top-level keys were {sorted(payload)}",
        )
        for field in fields:
            payload[field] = "STALE-SENTINEL" if isinstance(payload[field], str) else -1
        path.write_text(json.dumps(payload), encoding="utf-8")
        rebuilt = self.collect()
        self.assertEqual(canonical(rebuilt), self.cold_bytes(), "a stale-version cache changed the output")
        refreshed = json.loads(path.read_text(encoding="utf-8"))
        for field in fields:
            self.assertNotEqual(refreshed[field], "STALE-SENTINEL" if isinstance(refreshed[field], str) else -1,
                                f"the stale {field} was not refreshed - the cache was reused across versions")

    def testEditedEntriesAreRejectedByTheIntegrityHash(self) -> None:
        # Someone (or a crash) changes a bucket without updating entriesHash. Trusting it would ship wrong usage
        # numbers quietly, so the hash must invalidate the whole cache.
        self.bytes_of()
        path = cache_path(self.state)
        payload = json.loads(path.read_text(encoding="utf-8"))
        self.assertTrue(payload["entries"], "precondition: the cache has entries to tamper with")
        first = next(iter(payload["entries"]))
        buckets = payload["entries"][first]["buckets"]
        hour = next(iter(buckets), None)
        if hour is None:
            self.skipTest("the first entry legitimately has empty buckets (empty file); nothing to tamper with")
        buckets[hour]["tokens"] = 999_999_999
        path.write_text(json.dumps(payload), encoding="utf-8")   # entriesHash deliberately left stale
        self.assertEqual(canonical(self.collect()), self.cold_bytes(),
                         "a tampered cache entry was trusted despite a stale entriesHash")
        self.assertCacheSecurity()

    def testBumpingTheParserOrPricingVersionInvalidatesTheCache(self) -> None:
        # A bump that does NOT reach the derived version key would be a silent staleness bug: the cache would keep
        # serving buckets computed by the old parser or the old pricing table.
        self.bytes_of()
        baseline_key = sync_mod.scan_cache_version_key()
        for constant in ("SCAN_CACHE_PARSER_VERSION", "SCAN_CACHE_SCHEMA"):
            self.assertTrue(hasattr(sync_mod, constant), f"{constant} is not exposed by the collector")
            original = getattr(sync_mod, constant)
            with mock.patch.object(sync_mod, constant, original + 1):
                # The expectations must be captured INSIDE the patch: after it exits the module reports the
                # baseline again, and comparing against that would be checking the wrong thing.
                expected_key = sync_mod.scan_cache_version_key()
                expected_schema = sync_mod.SCAN_CACHE_SCHEMA
                if constant == "SCAN_CACHE_PARSER_VERSION":
                    # The pricing/parser digest must move; otherwise a parser or price-table edit would keep
                    # serving stale buckets behind an unchanged key.
                    self.assertNotEqual(
                        expected_key, baseline_key,
                        "bumping SCAN_CACHE_PARSER_VERSION did not change the cache version key",
                    )
                rebuilt = self.collect()
                envelope = json.loads(cache_path(self.state).read_text(encoding="utf-8"))
            self.assertEqual(canonical(rebuilt), self.cold_bytes(), f"a bumped {constant} changed the output")
            # Schema invalidates through the envelope field; the version key through the derived digest. Either way
            # the rebuilt file must carry the values it was built with, never the stale ones.
            self.assertEqual(envelope["schemaVersion"], expected_schema, f"stale schemaVersion after bumping {constant}")
            self.assertEqual(envelope["versionKey"], expected_key, f"stale versionKey after bumping {constant}")
            self.assertCacheSecurity()


class ScanCacheHardeningTests(ScanCacheTestCase):
    def _prime_and_corrupt(self, payload: bytes) -> None:
        self.bytes_of()  # cold run: creates the dir with the right modes
        cache_path(self.state).write_bytes(payload)

    def testCorruptCacheIsIgnoredAndRebuilt(self) -> None:
        self._prime_and_corrupt(b'{"schemaVersion": 1, "files": ')
        self.assertEqual(canonical(self.collect()), self.cold_bytes(), "a corrupt cache changed the output")
        self.assertCacheSecurity()

    def testForeignSchemaCacheIsIgnoredAndRebuilt(self) -> None:
        self._prime_and_corrupt(json.dumps({"schemaVersion": 9999, "files": {"x": 1}}).encode())
        self.assertEqual(canonical(self.collect()), self.cold_bytes(), "a foreign-schema cache changed the output")
        self.assertCacheSecurity()

    def testSymlinkedCacheIsIgnoredAndNotWrittenThrough(self) -> None:
        self.bytes_of()
        path = cache_path(self.state)
        path.unlink()
        outside = Path(self._tmp.name) / "outside.json"
        outside.write_text('{"schemaVersion": 1, "files": {}, "sentinel": true}', encoding="utf-8")
        before = outside.read_bytes()
        path.symlink_to(outside)
        self.assertEqual(canonical(self.collect()), self.cold_bytes(), "a symlinked cache changed the output")
        self.assertFalse(path.is_symlink(), "the collector must replace the symlink, not follow it")
        self.assertEqual(outside.read_bytes(), before, "the collector wrote through the symlink to an outside file")
        self.assertCacheSecurity()

    def testAnOversizedCacheIsIgnoredWithoutBeingParsed(self) -> None:
        self.bytes_of()
        path = cache_path(self.state)
        path.write_bytes(b"{}")  # then grow past the cap cheaply, as a sparse file
        with path.open("r+b") as handle:
            handle.truncate(50 * 1024 * 1024 + 1)
        self.assertEqual(canonical(self.collect()), self.cold_bytes(), "an oversized cache changed the output")
        self.assertCacheSecurity()

    def testAnUnusableStateDirectoryStillCollects(self) -> None:
        # Caching is optional to collection: a read-only state root must not fail the pull.
        self.state.chmod(0o500)
        try:
            payload = self.collect()
        finally:
            self.state.chmod(0o700)
        self.assertEqual(canonical(payload), self.cold_bytes(), "an unusable state dir changed the output")

    def testConcurrentRunsLeaveAValidCache(self) -> None:
        env = {
            "HOME": str(self.home), "XDG_STATE_HOME": str(self.state),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8",
            "PYTHONDONTWRITEBYTECODE": "1", "TMPDIR": str(self.home / "tmp"),
        }
        (self.home / "tmp").mkdir(exist_ok=True)
        processes = [
            subprocess.Popen(
                [sys.executable, "-I", str(SCRIPT), "--home", str(self.home), "--days", "31"],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env,
            )
            for _ in range(2)
        ]
        outputs = []
        for process in processes:
            stdout, stderr = process.communicate(timeout=300)
            self.assertEqual(process.returncode, 0, f"a concurrent run failed: {stderr[-2000:]}")
            outputs.append(json.loads(stdout))
        self.assertEqual(canonical(outputs[0]["providers"]), canonical(outputs[1]["providers"]),
                         "two concurrent runs disagreed about their own input")
        self.assertCacheSecurity()
        # And the cache is still usable afterwards.
        self.assertEqual(canonical(self.collect()), self.cold_bytes(), "the concurrent runs left an unusable cache")


class WarmCacheFastPathTests(ScanCacheTestCase):
    """Warm-cache performance is asserted through file OPEN COUNTS, not timing."""

    def testColdRunReadsTheLogsSoTheCounterIsTrustworthy(self) -> None:
        # Honest negative control: if the counter cannot see the cold opens, the warm assertion below proves
        # nothing at all.
        opened = self.logs(self.record_opens(self.bytes_of))
        self.assertGreaterEqual(len(opened), 3, f"the open counter saw only {len(opened)} log opens: {opened}")

    CACHED_PROVIDERS = (".codex", ".copilot", ".pi")

    def testWarmRunDoesNotReReadCachedProviderLogs(self) -> None:
        self.bytes_of()  # cold: populates the cache
        opened = self.logs(self.record_opens(self.bytes_of))
        reread = [path for path in opened if any(marker in path for marker in self.CACHED_PROVIDERS)]
        self.assertEqual(
            reread, [],
            f"a warm run re-read unchanged logs for a cached provider (codex/pi/copilot): {reread}",
        )

    def testTheCachedProvidersActuallyHitTheCache(self) -> None:
        # Independent of open counting: the persisted entries must name the codex/copilot/pi files that exist,
        # with a full fingerprint, so a "warm" run is provably a cache hit rather than a re-read.
        self.bytes_of()
        entries = json.loads(cache_path(self.state).read_text(encoding="utf-8"))["entries"]
        scanners = {key.split(":", 1)[0] for key in entries}
        self.assertTrue(scanners <= {"codex", "copilot", "pi_sessions"},
                        f"unexpected scanner keys in the cache: {scanners}")
        for key, entry in entries.items():
            self.assertEqual(len(entry["fingerprint"]), 4, f"{key} fingerprint is not [dev, ino, size, mtime_ns]")
            self.assertIsInstance(entry["buckets"], dict, f"{key} has no buckets")
            self.assertTrue(os.path.isabs(key.split(":", 1)[1]), f"{key} is not keyed by an absolute realpath")

if __name__ == "__main__":
    unittest.main()
