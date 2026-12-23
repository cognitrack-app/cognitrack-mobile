# Phase 5B.1 — local activity snapshot journal

Verified 2026-12-23 on mobile main `9b6da30eca4d4b351deb0150a560a8e3648a8736` (merged #12) and core main `33b3a84cdeaff63a06fff8f71f91693dae9730c6` (merged #23).

- `lib/core/database/activity_snapshot_journal.dart`: account-owned local v1 snapshot journal. Fixed UTC-day keys, one latest revision and pending flag in the same row, transactional strictly sequential revision checks, exact-revision acknowledgements, idempotent equivalent retries, bounded pages, and validation of both incoming and stored snapshots. Signed-out, unowned and retired sessions cannot use it.
- `lib/core/database/sqlite_store.dart`: additive schema v5 migration; existing v1–v4 upgrade handling retained. Does not backfill legacy app events, migration data, or manual sessions; the new table is empty until a trusted producer writes.
- `test/activity_journal_test.dart`: real SQLite persistence and migration, two concurrent writers, account retirement, conflicting/stale revisions, delayed acknowledgement, retry after acknowledgement, ordered pending pages, rollback on injected SQL failure and corrupted stored payload. Corruption regression failed before the fix and passed afterwards.
- Analyzer: No issues found. Flutter full suite: 172/172, including 8 new journal tests. Offline testing used an uncommitted native SQLite test hook; pubspec restored byte-for-byte before commit. No dependency changes.
- Paired core workspace build and tests passed (250/250).
- No new native packaging, physical-device, actual clock authority, or live transport verification in this module.

The journal has no production writer, peer reader or cloud transport. No plaintext timeline is uploaded, and existing metrics/capture/sync behavior remains unchanged. The next 5B gate must establish clock and capture provenance, unknown gaps, reliable UTC partitioning and retention, then connect a native producer and prove durable restart/replay behavior. Android epoch-stamped historical usage and iOS Screen Time authorization alone do not prove aligned intervals. The core `docs/PHASE_5B1_VERIFICATION.md` records precise platform constraints, durability limits and integration gates.
