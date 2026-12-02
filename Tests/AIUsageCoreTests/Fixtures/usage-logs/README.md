# Usage-log parity fixture (TASK-015)

Shared by:

* `Tests/AIUsageCoreTests/UsageLogParityTests.swift` — Swift parsers (`ClaudeUsageLogAccumulator`,
  `CodexUsageLogParser`).
* `scripts/tests/test_usage_log_parity.py` — the real collector (`scripts/powernotch-usage-sync.py`), run under a
  fake HOME.

Both sides materialise the SAME bytes from `spec.json`, then compare their per-provider UTC-hour buckets against
`golden.json`. The fixture is generated rather than checked in as raw JSONL because the collector derives its own
50-hour window from the wall clock: absolute timestamps in a checked-in file would silently age out of the window.

## Timestamp placeholders

Every `"timestamp"` value may contain a placeholder of the form

    {T-<hours>[:<minutes>][<zone>][.<fraction>]}

* `T` is the current UTC hour, truncated (`minute=second=0`, like both implementations).
* `{T-1:50}` → the instant `T - 1h + 50min`, formatted in UTC with a trailing `Z`.
* `{T-3:00+02:00}` → the same instant expressed in `+02:00`, i.e. a non-UTC offset.
* `{T-3:00+02:00.500}` → that instant with fractional seconds before the offset.

`golden.json` keys hours the same way (`"hoursAgo": 1` = the bucket for `T - 1h`), so the expectations never
depend on when the suite runs.

## Raw lines

`{"kind": "bytes", "hex": "..."}` writes exact bytes (used for the file carrying an invalid `0xFF` byte and for a
truncated line). A `@@TS<x>@@` token inside those bytes is replaced by the computed timestamp for hours-ago `x`,
so the corrupt line still lands in the window.
