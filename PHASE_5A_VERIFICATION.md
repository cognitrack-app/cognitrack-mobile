# Phase 5A — mobile observed activity timeline

Verified 2026-12-23 on mobile main baseline `efb8f54fb055a9583a6601fc1f3b1d14c4340520` (merged PR #11), paired with core baseline `242ddb69b1d4203c9a2d81ce2fb5fe80cf8b59ad` (merged PR #22).

## Changes

- `lib/core/metrics/activity_timeline.dart`: local pure Dart implementation of the strict v1 activity snapshot and timeline arithmetic. Half-open UTC millisecond intervals, explicit active/inactive evidence with unknown gaps, latest revision replacement, bounded time alignment, device-minutes vs deduplicated time, simultaneous phone/desktop overlap, conservative observed handoff candidates, and per-device coverage. The result is unavailable when any required source is missing or unaligned. Bounds concern observed intervals only, not unobserved activity. Identifiers are pseudonymous, not guaranteed anonymous.
- `test/activity_timeline_test.dart` and `test/fixtures/activity-timeline-v1.json`: mirrored golden scenarios, clock/refusal tests and independent per-millisecond oracle on 64 generated timelines with enumerated clock offsets. The fixture is byte-identical to core (SHA-256 `c5d39c65c7c5dc74c42c1b368e953ab247f1b4773091906979489fbd85b9daa2`).
- Limits and precise semantics are specified in core `docs/PHASE_5A_TIMELINE_CONTRACT.md`. Snapshots must have a coherent clock basis and conservatively bounded endpoints; no cross-clock-era joining, fabricated coverage, inferred overlap from hourly load, or assumption of actual attention.

## Results

- `flutter --no-version-check analyze --no-pub`: No issues found.
- `flutter --no-version-check test --no-pub --reporter expanded`: 164/164 passed, including 39 new timeline tests.
- Offline testing used a temporary local native SQLite hook in pubspec for the existing database tests. The original pubspec was restored byte-for-byte against HEAD; no lockfile or dependency change is included.
- No production capture, database, sync, network, authorization or UI path was changed. No new native build, entitlement check, physical-device test or real cloud transfer was performed in this phase.

## Gates for subsequent modules

5B: clock-qualified native evidence, durable local snapshots/revisions and offline outbox/replay. Android wall-clock events and iOS Screen Time aggregates cannot be presumed to have clock-qualified interval evidence. Keep unsupported devices unavailable until proven.

5C: the user selected local-first end-to-end encrypted interval exchange. Establish authenticated pairing, reviewed encryption, key lifecycle, account/device/window/revision authentication, metadata minimization, retention/deletion, opt-in and cloud rules before enabling any new transfer. The cloud may still see routing/timing/size metadata. **Phase 5A contains no crypto or upload implementation.**

5D: decrypt and fuse on devices; exercise real offline, multi-account, replay, tampering, clock and physical-device tests. Maintain existing metrics until new semantics are independently validated. UI and behavioral score integration follow the core gates.
