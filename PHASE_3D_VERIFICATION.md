# Phase 3D (mobile) — iOS tracking foundation, honest state, device-scoped sync

**Status (2026-12-23): Dart tests, static analysis, iOS Swift type-check, and a full in-project Xcode build (arm64 simulator, signing disabled) verified. Physical-device Screen Time gates, entitlement provisioning, and the iOS 26.4 export ingestion (3D.3) remain open. Not approved for production deployment.**

Baseline: this branch was created from `74f02b5` (`origin/main` at fetch time, PR #7 / Phase 2A) and has since **merged `origin/main` `91a887b`** (PR #8 / Phase 3C Android capture). Branch: `repair/p03d-ios-capture`. Scope: `cognitrack-mobile` only; the Firestore schema/rules/Cloud-Functions side is the coordinated core PR `cognitrack-app/cognitrack` branch `repair/p03d-sync-schema`.

> **Baseline correction (recorded after external review):** the Phase 3D planning doc referenced a "Phase 3C usage-event pipeline" and commit `54c338f`. At the time of this branch's initial fetch (2026-12-23 ~03:00 UTC) those refs did not exist in the remote — `origin/main` was `74f02b5` and no `repair/p03c-*` branch was listed. Phase 3C was subsequently pushed and merged as PR #8 (`91a887b`, containing `54c338f`); this branch now merges it. The original claim that the refs "do not exist in any local or remote branch" was accurate at fetch time but is superseded. The doc's *problem list* was verified claim-by-claim against the code and is accurate — every "confirmed problem" it listed was reproduced in source except two already-fixed items (the AppDelegate BG-task handler and the `registerDevice` demo guard were repaired in Phase 1B/2A).
>
> **Schema convergence:** Phase 3C introduced SQLite schema v2 (`app_events.captureId` + `capture_days`); Phase 3D introduced v2 (`manual_sessions`) independently. Resolved by merging: **v3** with an ordered migration chain v1→v2 (capture tables, Phase 3C) →v3 (`manual_sessions`, Phase 3D), so databases from either lineage converge.

## What changed

| Problem (verified in baseline) | Implementation |
| --- | --- |
| `PermissionsProvider` returned `hasPermission = true` unconditionally on iOS — a fabricated grant | Native probe `ios/Runner/ScreenTimeAuthorization.swift` (wired into the Runner target via 4 standard `project.pbxproj` insertions) reports the real FamilyControls state: `notDetermined / denied / approved / approvedWithDataAccess` (iOS 26.4+), `exportSupported` (iOS 26.4+), `deviceActivityAuthorized` + `sharingEnabled` (iOS 17+), plus a real `requestAuthorization(for: .individual)` path. Dart bridge degrades to `unsupported`/`unknown` — never `granted` — on `MissingPluginException`/`PlatformException`. The app stays fully usable without authorization (router gates Android only); iOS falls back to manual logging. Denial vs revocation is indistinguishable in the FamilyControls API and is documented as such. |
| Notification-based "screen-on" tracking fabricated pickups (silent notifications don't fire on unlock); Dart reader used macOS-style App Group paths and re-emitted events; extension was never an Xcode target | Deleted `ios/CogniTrackNotificationExtension/`, `lib/platform/ios/screen_event_reader.dart`, `lib/platform/ios/foreground_sync.dart` (all dead or fabricated; zero references verified by grep). `DEVICE_ACTIVITY_SETUP.md` and `README-IOS.md` corrected — the false "full parity with Android" promise is replaced with Apple's actual aggregate-data model. |
| BGAppRefresh bridge couldn't distinguish success from silent failure (`syncNow()` returned `void`) | `SyncResult` enum { synced, queuedForRetry, skippedDemo, unauthenticated, busy, error }. Dart returns the outcome to native; `AppDelegate` maps synced/queuedForRetry/skippedDemo → `setTaskCompleted(success: true)`, everything else → failure (iOS reschedules). Offline-first semantics preserved: `queuedForRetry` is a completed task — the durable outbox owns the retry. |
| `ManualSessionLogger` inserted synthetic `switch`/`idle` rows into `app_events`, fabricating context switches, screen time, and break/recovery events | SQLite schema **v2**: dedicated `manual_sessions` table (date, kind focus\|break, startMs, endMs, durationMinutes, createdAt) with v1→v2 `onUpgrade` migration preserving legacy data. Engine, payload builder, and break extraction never see manual entries. |
| Two phones on one account overwrote each other via the single `phoneMetrics` field | Writes now carry BOTH the legacy `phoneMetrics` mirror (backward compat — desktop tray and pre-migration docs keep working) and `phoneMetricsByDevice.{installationId}` (authoritative, per-installation). Pure `buildPhoneMetricsWrite()` builder + Firestore-key sanitisation, unit-tested without Firebase. Core readers consume the map in the coordinated PR. |
| `DeviceActivityMonitorExtension` 30-second write throttle silently DROPPED callbacks | Throttle removed — every callback is persisted with an immediate atomic write (callbacks are low-frequency). Documented that `duration=0`/`applicationToken=nil` are inherent to the DeviceActivityMonitor API; durations must be derived from intervalStart/intervalEnd pairs. |
| Runner deployment target 13.0 vs Xcode 27 (rejects < 15.0 — "Target Integrity" failures) | Runner target 13.0 → 15.0 (3 build configurations); Podfile `post_install` raises pod targets declaring 11.0–13.0 to the 15.0 project minimum. The Podfile already declared `platform :ios, '15.0'`; project settings lagged behind. |

## The claimed iOS 26.4 export API is REAL — verified two ways

1. **SDK swiftinterface inspection** (iOS 27.2 SDK, `DeviceActivity.framework`): `public static func activityData(filteredBy filter: DeviceActivityFilter = .init(), using policy: DeviceActivityData.Policy = .cached) -> some AsyncSequence<DeviceActivityData, any Error>`, marked `@available(iOS 26.4, *)`. Supporting types confirmed: `Policy.cached/.live`, `Error.unavailable/.unauthorized/.missingData`, `DeviceActivityFilter` (hourly/daily/weekly segments, `Devices([.iPhone])` model-set restriction, users filter), `ActivitySegment` (dateInterval, totalActivityDuration, longestActivity, firstPickup, totalPickupsWithoutApplicationActivity), `ApplicationActivity` (application, totalActivityDuration, numberOfPickups, numberOfNotifications), `CategoryActivity`, `DeviceActivityAuthorization` (iOS 17+), `AuthorizationStatus.approvedWithDataAccess` (iOS 26.4+), `AuthorizationCenter.requestAuthorization(for: .individual)` (iOS 16+).
2. **Compile probe**: a standalone Swift file exercising the exact call shapes passed `xcrun -sdk iphoneos swiftc -typecheck` against the iOS 27.2 SDK.

The export API itself is intentionally **not called** in this PR: ingestion (3D.3) requires a signed physical iPhone on iOS 26.4+ with an EU-eligible Apple Account and Apple's App/Website Usage entitlement approval. The probe reports availability honestly in the meantime.

## Verification evidence

All tests use fixtures or local data; no real user accounts, live Firestore writes, or production credentials were used.

| Check | Result |
| --- | --- |
| `flutter pub get` | PASS |
| `flutter analyze` | PASS — no errors/warnings from tracked code. Pre-existing INFO-level findings only from untracked iCloud " 2" duplicate files (`lib/bootstrap 2.dart`, `test/bootstrap_test 2.dart`, `test/sync_queue_test 2.dart`, `PHASE_1B_VERIFICATION 2.md`, `android/app/src/demo/AndroidManifest 2.xml`) which are NOT committed. **Recommend deleting these locally** — the same sync artifact plagues all three repos and breaks `tsc`/analyzer runs that glob directories. |
| `flutter test` | PASS, **88 tests** (58 baseline + 30 new: 12 authorization mapping/degradation/provider-honesty, 9 SyncResult contract + channel mapping, 5 manual-session separation incl. v1→v2 migration with data preservation, 4 per-device write map) |
| Swift type-check (`xcrun -sdk iphoneos swiftc -typecheck` on `ScreenTimeAuthorization.swift` against iOS 27.2 SDK + real `Flutter.framework`) | PASS, zero warnings |
| Full Xcode build — `xcodebuild -workspace Runner.xcworkspace -scheme Runner -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO` | **BUILD SUCCEEDED**. Linked `Runner.debug.dylib` (Xcode 27 debug-dylib split; the 40KB `Runner` is the entry stub) contains **27 `ScreenTimeAuthorization` Swift symbols**, the `com.cognitrack/screen_time` channel string, the `com.cognitrack.sync` BG identifier, and the `approvedWithDataAccess` mapping — proving the pbxproj wiring, native probe, and AppDelegate changes compile and link in-project. |
| `git diff --check` | PASS |
| Android debug APK builds (post-review, JDK 21 + temporary synthetic gitignored `google-services.json`, removed afterwards) | PASS — `app-live-debug.apk` (`--flavor live -t lib/main_live.dart`) and `app-demo-debug.apk` (`--flavor demo -t lib/main_demo.dart`) both built with the v3 schema, SyncResult, and transaction-guard changes |
| Native Android capture smokes (`test/native/run_android_capture.sh` against compiled `liveDebug` classes) | PASS ×3 — CaptureBoundary (fences, owner/token binding, revocation), cross-poll spans/transitions/gaps/clock changes, grant fencing/durable IDs/prefix acknowledgement |
| iOS device `.ipa` packaging | BLOCKED (environment, not code): requires a Development Team + provisioning profile selected in Xcode (Apple ID sign-in). Unsigned device compilation reached the same packaging gate; all source compiled. |
| Screen Time authorization flow, export ingestion (3D.3), mixed-device scenarios, physical iPhone validation, Firebase emulator rules tests | NOT RUN — device-gated / coordinated-with-core-PR gates, listed below. |

### Environment blockers encountered and resolved/documented (this machine, Flutter 3.41.7 + Xcode 27.2)

1. **FirebaseAuth/FirebaseFirestore phantom compile failure** — `error: the following command failed with exit code 0 but produced no further output` inside Pods. Cause: corrupted shared module cache. Fix (one-time): clear `~/Library/Developer/Xcode/DerivedData/ModuleCache.noindex` + `com.apple.DeveloperTools/*/Xcode/ModuleCache.noindex`. After clearing, all Pods compiled.
2. **Simulator fat-binary path bug (Flutter tool ↔ Xcode 27 lipo)** — `xcode_backend.sh embed_and_thin` → Flutter tool `thinFramework(archs: "arm64 x86_64")` → `lipo FILE -verify_arch arm64 x86_64`. Xcode 27.2's lipo rejects multi-arch `-verify_arch` in every argument order ("requires exactly one input file"); single-arch calls succeed. Workaround used for verification: direct `xcodebuild` with `ARCHS=arm64`. **Upstream Flutter bug — candidate for a flutter issue report; not fixable from this repo.**
3. **Native-assets codesign failure on the Desktop path** — `install_code_assets` codesigns freshly generated `objective_c.framework`/`sqlite3.framework` and fails with "resource fork, Finder information, or similar detritus not allowed". Cause: the project lives on **iCloud-managed Desktop**; the file provider re-stamps `com.apple.FinderInfo`/`com.apple.fileprovider.fpfs#P` xattrs that `codesign` rejects (the Flutter tool always ad-hoc-signs native assets — no bypass flag). The same iCloud sync explains the " 2" duplicate files across all three repos. Verification build therefore ran from a mirror outside iCloud (`~/ct-ios-verify`, deleted afterwards) — it succeeded. **Recommendation: move the workspace off iCloud-synced Desktop, or exclude these folders from iCloud Desktop sync.**
4. **Stale `Generated.xcconfig` in mirrors** — copied `FLUTTER_APPLICATION_PATH` must be regenerated (`flutter pub get` after deleting `ios/Flutter/Generated.xcconfig`) or the build reaches back into the original path.

## Required validation before merge/release (device- and infra-gated)

1. Sign in with an Apple ID in Xcode; select a Development Team for Runner; grant the App Group + Family Controls entitlements; **assign `Runner/Runner.entitlements` via `CODE_SIGN_ENTITLEMENTS`** (the file exists but is unassigned — signing decision owned by the repo owner).
2. Create the `CogniTrackMonitorExtension` target in Xcode (source exists, never wired into `Runner.xcodeproj`) with Family Controls + App Group.
3. Physical iPhone on iOS 26.4+ with an EU-eligible Apple Account: request Apple's App/Website Usage entitlement; confirm `exportSupported`/`authorizationStatus` transitions end-to-end; then implement 3D.3 ingestion behind the probe's availability flags.
4. Staging Firebase config (`google-services.json`, `GoogleService-Info.plist` — currently gitignored and absent) for on-device auth/sync runs.
5. Coordinated core PR (`repair/p03d-sync-schema`) merged first or simultaneously; Firebase emulator rules test for `phoneMetricsByDevice` (listed in the planning doc's 3D.7 gate).
6. Mixed-device scenario (iPhone + Android + Mac, same account): verify neither phone's summary is overwritten, desktop sessions preserved, and no legacy/map double counting.

## Out of scope (deliberately, per planning doc)

Cognitive-load calculation changes and scientific validation (3D.4 engine work beyond manual-session separation), full sync conflict resolution (3D.5 server semantics beyond the resolver), iOS Screen Time entitlement integration beyond availability reporting, UI redesign, App Store/Play Store release preparation, and the FlutterFire/Firebase-SDK-12 upgrade that the Xcode 27 ecosystem will eventually require (dependency-upgrade decision belongs to the repo owner; Phase 1B charter defers unnecessary upgrades).

## Commits in this branch

| Commit | Scope |
| --- | --- |
| `f2dee8f` | Remove fabricated notification-based screen-unlock tracking + docs |
| `6bec820` | Real Screen Time authorization state (native probe, bridge, provider, tests) |
| `2e9fa0f` | Honest background-sync outcome reporting (SyncResult + native mapping + tests) |
| `9689884` | Manual sessions separated from auto-measured metrics (schema v2 + migration + tests) |
| `5829910` | Device-scoped `phoneMetricsByDevice` writes (mobile side + tests) |
| `e93c750` | Xcode 27 deployment targets + lossless DeviceActivity monitor extension |
| `6d636eb` | Exhaustive authorization-status switch (warning-free probe) |
| `fa1f4b3` | Phase 3D verification log |
| (merge) | Merge `origin/main` `91a887b` (Phase 3C): SQLite v1→v2→v3 migration chain, capture-watermark sync loop |
| (review fixes) | Post-review repairs: `catchError` returning `SyncResult` (runtime TypeError fix), transaction-guarded stale-write protection in `writePhoneMetrics`, bare-`return` compile fix in the capture loop, `ios/Podfile.lock` committed, analyzer info fixes, doc corrections |

## 23 December — final review repairs

The preceding tables describe earlier revisions. The schema is now **v4**, not v3:
the repair checks actual SQLite columns/tables and preserves Phase 3C v2, the
pre-merge manual-only v2 and a partially migrated v3. No stored capture rows,
manual rows or queued snapshots are deleted by the migration.

The phone upload transaction now scopes staleness to the installation.
A newer different-device mirror never suppresses an offline upload. A newer
same-device legacy snapshot is copied into its device slot if necessary.
Explicit field masks replace only the complete device entry (and mirror when
appropriate), retaining desktop and server-owned protocol data. Malformed
timestamp-only/invalid numeric snapshots cannot act as an acknowledgement.
Partial syncs report queued/failed work, and iOS resume triggers a real sync.

Runner uses FlutterImplicitEngineDelegate to register plugins and both channels,
SceneDelegate schedules background refresh, and RunnerTests includes a hosted
test of actual channel registration. This is authorization and sync plumbing,
not iOS Screen Time ingestion.

### Fresh verification of the repair

- Flutter analyze: **no issues found**; full Flutter test suite **114/114 passed**.
  New migration, cross-device outbox, field-mask and lifecycle/outcome failures
  were reproduced on the preceding code and then passed on the repair.
- Flutter 3.41.7 / Xcode 27.2: Runner Swift sources type-checked with warnings
  treated as errors for the iPhone SDK. Runner module and hosted RunnerTests
  source compiled against the simulator SDK. CocoaPods locked install passed.
  Full Xcode simulator build and runtime testing remain blocked locally:
  CoreSimulatorService connection refused; Xcode failed to open the existing
  workspace. A Swift type-check is not a simulator launch or an entitlement test.
- Coordinated core PR #19: local real Firebase emulator validated the exact
  nested field masks, two phones retained with desktop + protocol fields,
  replacement of stale optional fields, and denial of cross-account/server-only
  field writes. No live Firebase account was used.
- Android live/demo APK builds from this exact repair were attempted; the newly
  isolated local Gradle invocation did not complete during the review. The previous
  APK evidence above does not prove a build of this revision.

### Outstanding release/merge gates

Run the full native builds and hosted iOS test on a working Mac/Xcode simulator.
Physical iPhone authorization, signing, Apple entitlements, the actual 3D.3
ingestion path and simultaneous mixed-device tests remain necessary before
calling capture/release complete. Newest-phone resolution is deliberately not
two-phone fusion. Existing timestamps still reflect device clocks; a future
true multi-device fusion contract must address clock skew and overlap.

Merge and deploy the core schema/rules before shipping the mobile writer.
