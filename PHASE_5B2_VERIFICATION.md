# Phase 5B.2 — reviewed mobile clock and capture provenance

2026-12-24. Branch `repair/p05b2-capture-clock`, based on merged mobile main `c30076613560a880d29737a26bf9931c0f46fe41` (#14); paired core main `b2ccf5d60ced0b413b951c666c9a09e704bf7fc9` (#25).

## Review corrections

- `clock_provenance.dart` uses Phase 5A alignment and a privately constructed immutable validated anchor. Accepted expiry and drift bounds cannot be weakened by later callers. Request and response must belong to one non-reused era; stale calibration responses cannot replace newer ones. This is local structural/policy validation, not live cryptographic authentication.
- `activity_timeline.dart` and `observation_qualification.dart` mirror the core v2 independent-bracket contract. Preserve original nominal endpoints and project each bracket before union and clipping, including uncertainty-only evidence in adjacent reporting days. v1 retains its coherent-span compatibility semantics. v2 asserts no proven handoff candidates until correlated transition evidence is available. Nominal contradictory states fail closed, wall-only activity is unaligned, and strict enumerated reason codes cannot echo package names.
- `ClockProvenance.kt` remains a pure-Kotlin local mapper. Query continuity is checked against the prior processed query, not poll time. Skips reset carry-over activity; delayed or changed overlapping queries invalidate the era and require complete reconstruction (no append to prior history); exact poll replay emits nothing. Mismatched OS state clears stale lock/foreground state. Endpoint offset agreement and configured bounds do not prove event timestamps or publication accuracy: projected candidates remain WALL_ONLY and no monotonic endpoints are emitted to the wire. No native mapper is wired to production capture. Legacy `UsageTimeline.kt` and `OwnedUsageBuffer.kt` unchanged.
- `ScreenTimeAuthorization.swift` exposes an unavailable interval capability. The Dart bridge decodes only the bounded unavailable reason and cannot grant interval access; the qualifier rejects iOS interval claims irrespective of the incoming evidence label.
- Journal v2 regression tests confirm that separate brackets are persisted/replayed without merging. No schema/table migration or dependencies changed. Neither cloud transport nor UI is enabled.

## Verified evidence

- Full project `dart analyze --fatal-infos`: no issues (Dart 3.11.5).
- Offline Dart VM verification: **43 fixture/regression assertions passed**, including both reporting-boundary directions, independent adjacent intervals, expiry/immutability, stale anchors, iOS and reason validation. Flutter test suite rerun was blocked by the local environment security reviewer; **not counted as passed**. Mobile CI added to analyze and test with Flutter 3.41.7 and the committed dependency lockfile, without secrets or deployment.
- Fresh pure Kotlin/Java compilation using JDK 21 and Gradle 8.14's K2JVMCompiler, not previously built APK classes: all four native JVM smoke suites passed (`CaptureBoundarySmoke`, `UsageTimelineSmokeKt`, `UsageBatchSmokeKt`, `ClockProvenanceSmokeKt`), including skip/late/overlap/replay/lock and fail-closed wall-only regression checks. This is source-level validation, not APK compilation.
- Swift `swiftc -typecheck -target arm64-apple-ios15.0` using real Flutter framework/iPhoneOS SDK 27.2: exited 0.
- Identical cross-language fixture SHA-256 `106dea6c937643a328f3a7209bb7edaf1000b26bb4dcd7efc5ac6bf4e4298b6a`.
- Core full build and 300/300 tests passed under Node 22.18.0. See paired core `docs/PHASE_5B2_VERIFICATION.md`.

## Remaining gates

No network authority choice has been approved or activated. No signed APK/IPA, physical-device behavior, production capture, peer transport or live calibration is verified by these checks. A verified native timing source and durable correction/replay protocol are required before Android intervals can qualify; iOS remains unavailable until entitlement and hardware evidence. The existing journal remains local-only. Full mobile CI must pass before merge.
