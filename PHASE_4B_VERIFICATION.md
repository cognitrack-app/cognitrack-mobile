# Phase 4B — mobile canonical server read model

Baseline: mobile main 2cd1c73ef76b08358e14c66149349f56688187bc, paired core main 155a4cc8455deef6e6b771fa3b4b15c3b8ac939a. Isolated branch; Desktop clone not edited.

## Changes

- One authenticated and revocable feed shared by Dashboard, Analytics and Recovery, using Firestore's owner-only derived collection. A bounded ascending date query observes at most 30 daily documents. It selects the latest date within that window for history; only an exact current-date v4b.1 document can populate today's cards. It clears on error/completion, guards asynchronous refresh generation and account ownership, marks cached snapshots, checks date rollover, refreshes on app resume, and disposes with the account.
- Dashboard uses server load, switch count, WM estimate, device-hours, phone pickups, dated 7/30-day history and server comparisons. Null is not zero. Device-hours are summed observed durations, **not** screen-time union or simultaneous use. Inactive day shows history without claiming today's activity. Local calculations are retained for offline **demo** only.
- Analytics uses server hourly switch counts (not local load percentage), actual thresholds, aligned heatmap, and model coefficients (no fabricated before/after series). Recovery uses server debt arc, dated history, recorded breaks, and explicitly labeled model values. No live countdown or claims of measured sleep/dopamine. No fake live latency/sensor IDs. Existing screen structure is retained; UI redesign is out of scope.
- Accepted phone transaction writes include `updatedAt: FieldValue.serverTimestamp()` and explicit field mask; stale replay guard, account boundary and other device entries remain intact. A skipped stale write does not advance receipt.

## Verification

- Flutter analyzer **No issues found** (unfiltered).
- Full Flutter suite **118/118** passing, including existing SQLite capture, queue, account and permission tests; four additional tests: actual server fixture with 58% modeled load, 13 switches, 80% WM capacity, 2 observed device-hours; null vs zero, missing/malformed/mixed-zone projection; shared provider feed, cached state, rollover, past history and revoked ownership; failure, closed stream and recovery.
- Byte-identical backend-generated fixture: test/fixtures/derived-day-v4b.json (SHA-256 f9876ae5b351276345c1ebca312164b30e6030dc1f8f804c24e8ef515c124837).
- The first full run caught two tests asserting the old write field mask; updated them to assert the newly required timestamp without weakening device-key/legacy-mirror assertions and reran all tests. Offline testing used a temporary, local SQLite hook (not committed; pubspec restored), with existing Flutter SDK and package cache.
- Paired core Auth/Firestore emulator verified actual persistence, rules and bounded query. Flutter tests use deterministic transport fixtures rather than a physical phone connected to the Functions emulator.
- No native source was changed. Android/iOS builds and actual rendering/live-device QA were not repeated as part of this phase; physical iPhone Family Controls entitlement and real capture constraints remain, as do cross-platform packaging gates. This is not a production release certification.

## Rollout dependency

Core Phase 4B rules and Functions must be deployed to staging first. Until a v4b.1 document is recomputed, legacy derived values are intentionally unavailable to the new client; historical backfill and device/account smoke testing are release gates. Do not interpret cache or source receipt as proof of all devices being current. No UI redesign, model validation, multi-phone fusion, or true simultaneous-use measurement is introduced here.
