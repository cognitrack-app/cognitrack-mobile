# Phase 1B — mobile foundation verification

**Status: code implemented, tested, and Android debug builds verified with synthetic Firebase config; iOS Xcode build and physical-device/staging gate remain open. Do not treat this branch as production-ready.**

Base: `f0333a23b994429a5f9d35bc7a2afaeb83cc0f44` (mobile main). Branch: `repair/p01-foundation`.

## Changes

- SDK compatibility: Dart >=3.11.0, Flutter >=3.38.4; removed unused Dart WorkManager dependency; native AndroidX worker retained. Existing `pubspec.lock` unchanged.
- SQLite: correct imports, WAL setup and retry-open behavior; retain schema version 1 and existing live database; transactional metrics + queue snapshot writes and conditional acknowledgement; one-hour retry cap, 20 attempts before retained failed state.
- Sync: canonical payload decoder preserves timezone, version and break events; missing timezone/invalid payloads remain in the queue rather than inventing location data; background/connectivity triggers use the guarded sync path. Successful upload cannot accidentally delete a newer pending snapshot. The test transport is synthetic.
- Startup: one bootstrap; default entrypoint always live; demo uses a separate database and onboarding preference, local auth, disconnected Firestore client and no real usage collection. Native Android demo workers/collectors are guarded. iOS channel uses asynchronous completion rather than blocking its run loop.
- Native fixes: removed invalid `const` from `ExcludedPackages.LAUNCHER_PACKAGES` (`Set<String>`) and disabled Gradle configuration cache (`org.gradle.configuration-cache=false`) for JDK 21 / Flutter `DependencyVersionChecker` compatibility.
- Build docs: clarify prerequisites and ignore flavor-local Firebase configuration.

## Evidence from verification (2026-12-21)

| Check | Result |
|---|---|
| `flutter pub get --enforce-lockfile` | PASS, exit 0, lockfile unchanged |
| `flutter analyze` | PASS, exit 0, no issues |
| `flutter test --reporter expanded` | PASS, exit 0, 45 tests (29 original + 16 additional), default manifest (no SQLite workaround) |
| `flutter build apk --debug --flavor demo -t lib/main_demo.dart` (JDK 21.0.9) | PASS, exit 0, built `app-demo-debug.apk` using a temporary synthetic `google-services.json` (removed after build) |
| `flutter build apk --debug --flavor live -t lib/main_live.dart` (JDK 21.0.9) | PASS, exit 0, built `app-live-debug.apk` using a temporary synthetic `google-services.json` (removed after build) |
| iOS unsigned debug build (`flutter build ios --debug --no-codesign`) | BLOCKED, CocoaPods (`pod`) is not installed on this machine |
| Swift `AppDelegate` + `SceneDelegate` + `NotificationService` (`swiftc -typecheck`) | PASS, exit 0, Swift 5 mode, arm64 iOS 15 target |
| Live Firebase auth, Firestore writes, physical Android/iOS tracking | NOT RUN |

Note: the standalone `CogniTrackMonitorExtension/DeviceActivityMonitorExtension.swift` template (not wired into `Runner.xcodeproj` targets; scheduled for Phase 5) still has a `DeviceActivityEvent` naming shadow in its pre-existing file and was left untouched.

## Required gate before merge/release

Use Flutter 3.41.7 / Dart 3.11.5 (the tested SDK), JDK 21 and configured Xcode/CocoaPods. Supply real local `google-services.json` (for `com.cognitrack.cognitrack_mobile` and `.demo`) and `GoogleService-Info.plist` without committing them. Do not use production accounts or data for integration smoke tests.

```sh
flutter pub get --enforce-lockfile
flutter analyze
flutter test
flutter build apk --debug --flavor live -t lib/main_live.dart
flutter build apk --debug --flavor demo -t lib/main_demo.dart
flutter build ios --debug --no-codesign -t lib/main_live.dart
git diff --check
```

Then use a staging account/device to verify live startup, denied/granted Android usage permission, background/recreation handling, persistence across restart, offline-to-online delivery, and demo startup with no Firebase or usage permission. Do not merge to `main` or ship until CocoaPods/iOS build and staging verification pass.

## Explicitly unresolved (next modules)

- Account isolation and data ownership: the legacy live store and queue still use date-only keys, not UID/device-qualified keys. Do not sign multiple production accounts in to this test build. Historical mock records previously written to the live database cannot be reliably identified by schema alone; no destructive cleanup was attempted.
- Native app-switch intervals, deduplication, Android service restrictions, Apple Screen Time authorization and entitlement, and background execution guarantees need separate validation. iOS uses manual sessions only; local recorded pickups are not equivalent to an observed Screen Time pickup count. The current payload has no explicit unavailable-value encoding.
- Canonical IANA timezone generation, DST, schema validation/range checks, revision-aware multi-device consistency and real Firestore delivery remain separate synchronization work. Preserving a timezone string is not proof of correct timezone generation. No change was made to the cognitive scoring algorithms.
- iOS background method bridge is type-checked but not exercised on a physical device. Existing platform config and signing setup are not release-certified. The Android release signing fallback, iOS native demo scheme, and store readiness are later release work.
