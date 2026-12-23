# CogniTrack — iOS Guide

> **Status:** Partial — Swift/Dart plumbing compiles, but Xcode signing, entitlements, `CogniTrackMonitorExtension` target wiring, and physical-device verification are **incomplete**. Automated iOS interval tracking is **not available**.

Unlike Android, iOS does not expose continuous per-app switch streams to third-party apps. CogniTrack on iOS currently acts as a **dashboard** (reading synced server-derived summaries) and a **manual session logger** (`manual_sessions`).

## Capability & Component Status

| Component | Status | Actual Implementation |
|---|---|---|
| Dart cognitive engine & derived feed | Implemented | `lib/core/cognitive_engine/`, `lib/core/metrics/derived_feed.dart` |
| Manual focus/break logging | Isolated | `lib/platform/ios/manual_session_logger.dart` → `manual_sessions` table (**never** mixed into `app_events` or cognitive debt) |
| Background sync (`BGAppRefreshTask`) | Wired | `com.cognitrack.sync` (earliest 15 min) in `ios/Runner/AppDelegate.swift` + `SceneDelegate.swift`; returns `SyncResult` outcome |
| Screen Time authorization probe | Implemented | `ios/Runner/ScreenTimeAuthorization.swift` on `com.cognitrack/screen_time` (read-only status + `requestAuthorization`) |
| Interval timeline capability | Unavailable | `lib/platform/ios/ios_timeline_capability.dart` & native probe report `intervalTimelineAvailable: false` |
| `DeviceActivityMonitorExtension` | Source only | `ios/CogniTrackMonitorExtension/DeviceActivityMonitorExtension.swift` exists, **not** wired into `Runner.xcodeproj` |
| `Runner.entitlements` | Unassigned | File exists at `ios/Runner/Runner.entitlements`, **not** assigned via `CODE_SIGN_ENTITLEMENTS` in `project.pbxproj` |
| Screen Time data export (iOS 26.4+) | Not called | Requires physical iOS 26.4+ device, EU-eligible Apple Account & Apple entitlement approval |
| Notification-based screen-on proxy | Removed | Deleted (silent notifications do not reflect screen unlocks) |

## Native ↔ Flutter Bridge

```mermaid
flowchart LR
  subgraph iOS["Runner (iOS 15.0 target)"]
    AD["AppDelegate (FlutterImplicitEngineDelegate)"]
    SD["SceneDelegate"]
    ST["ScreenTimeAuthorization.swift"]
    BG["BGTaskScheduler (com.cognitrack.sync)"]
  end

  subgraph Flutter["Dart"]
    SC["screen_time_authorization.dart"]
    TC["ios_timeline_capability.dart"]
    SE["SyncEngine (SyncResult)"]
    ML["ManualSessionLogger"]
    MS["SQLite v5: manual_sessions"]
  end

  SD -->|"active/background"| BG
  BG -->|"com.cognitrack/sync"| SE
  AD --> ST
  ST -->|"com.cognitrack/screen_time"| SC
  SC --> TC
  ML --> MS
```

- `AppDelegate` registers plugins and both channels inside `didInitializeImplicitFlutterEngine(_:)` for `UIScene` compatibility.
- `BGAppRefreshTask` maps `synced`, `queuedForRetry`, and `skippedDemo` to `setTaskCompleted(success: true)`; all other outcomes fail so iOS reschedules.
- `ScreenTimeAuthorization.swift` reports `notDetermined`, `denied`, `approved`, or `approvedWithDataAccess` (iOS 26.4+), plus `exportSupported` and `intervalTimelineAvailable: false`.

## Requirements

| Requirement | Version |
|---|---|
| macOS + Xcode | Current Xcode with iOS SDK (`IPHONEOS_DEPLOYMENT_TARGET = 15.0`) |
| Flutter SDK | `>=3.38.4` (`pubspec.yaml`) |
| Dart SDK | `>=3.11.0 <4.0.0` |
| CocoaPods | Required (`ios/Podfile` sets `platform :ios, '15.0'`) |
| Apple Developer Account | Required for physical device signing; paid team + provisioning required for App Group / Family Controls |
| Firebase config | Local `ios/Runner/GoogleService-Info.plist` (gitignored) & `lib/firebase_options.dart` |

> **Deployment target note:** `Runner` and `Podfile` target **iOS 15.0**. `DeviceActivity` / `FamilyControls` APIs require **iOS 16.0+**, and `DeviceActivityData.activityData` export requires **iOS 26.4+**.

## Local Build & Run

```bash
flutter pub get --enforce-lockfile
cd ios && pod install && cd ..
open ios/Runner.xcworkspace
```

1. In Xcode, open **Runner → Signing & Capabilities** and select your **Team**.
2. Connect an iPhone (simulator lacks `DeviceActivity`) and run from Xcode or:
   ```bash
   flutter run --flavor live -t lib/main_live.dart
   ```
   (A separate native iOS `demo` scheme is not configured.)
3. For release archive/TestFlight:
   ```bash
   flutter build ipa -t lib/main_live.dart
   ```

For Xcode target wiring, App Groups, and Family Controls prerequisites, see [DEVICE_ACTIVITY_SETUP.md](./DEVICE_ACTIVITY_SETUP.md).

## Data Separation & Privacy

- Manual focus/break logs go solely into `manual_sessions` in account-scoped SQLite (`lib/core/database/sqlite_store.dart`, schema v5). They do **not** create synthetic `app_events` rows or inflate auto-measured switches/debt.
- Dashboard/Analytics/Recovery views read owner-scoped `users/{uid}/derived/{date}` documents synced from other devices (e.g., Android or the desktop agent in `cognitrack/apps/desktop`).
- No microphone, camera, location, or contacts permissions are requested.
