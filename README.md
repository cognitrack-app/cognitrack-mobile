# CogniTrack Mobile

Flutter client for Android and iOS. The `live` Android flavor tracks foreground app activity (Usage Access) and screen unlocks; the `demo` flavor runs offline against seeded mock data. iOS supports manual session logging (`manual_sessions`) and a Screen Time authorization probe — automated iOS interval capture is not enabled.

> **Status:** Active engineering — physical device and staging acceptance remain pending. Model scores (`4c.1`) are behavioral heuristics, not clinical or physiological measurements.

## Architecture & Data Flow

```mermaid
flowchart LR
  subgraph Android["Android (live)"]
    FS["ForegroundService (30s poll)"] --> UB["OwnedUsageBuffer"]
    SR["ScreenStateReceiver (unlocks)"] --> UB
    UB -->|"read → commit → ack"| DB["SQLite v5 (UID + install scoped)"]
  end

  subgraph iOS["iOS"]
    ML["ManualSessionLogger"] --> MS["manual_sessions (isolated)"]
    ST["ScreenTimeAuthorization"] -->|"status probe only"| UI["Flutter UI"]
  end

  DB --> SE["SyncEngine (backoff queue)"]
  SE -->|"phoneMetricsByDevice.{id} + mirror"| F["Firestore sessions/{date}"]
  F -->|"Cloud Functions"| DV["users/{uid}/derived/{date} (4b.1)"]
  DV --> UI
```

Both clients link by sharing the same Firebase Auth UID. Each mobile installation writes its own entry under `phoneMetricsByDevice.{installationId}` plus a legacy `phoneMetrics` mirror and `updatedAt: FieldValue.serverTimestamp()` (`lib/core/sync/firestore_client.dart`).

## Flavors

| Flavor | Entrypoint | Package ID | Data & Sync |
|---|---|---|---|
| `live` | `lib/main_live.dart` | `com.cognitrack.cognitrack_mobile` | Real Auth, Firestore & Android usage collection |
| `demo` | `lib/main_demo.dart` | `com.cognitrack.cognitrack_mobile.demo` | Offline `cognitrack_demo.db` with seeded data; sync & collection disabled |

## Prerequisites

| Requirement | Version |
|---|---|
| Flutter SDK | `>=3.38.4` (`pubspec.yaml`) |
| Dart SDK | `>=3.11.0 <4.0.0` |
| Java | JDK 21 (JDK 25 fails with Gradle 8.14) |
| Android config | Local `android/app/google-services.json` (gitignored) & `lib/firebase_options.dart` |
| iOS config | macOS + Xcode + CocoaPods (`IPHONEOS_DEPLOYMENT_TARGET = 15.0`) + `GoogleService-Info.plist` |

See [BUILD.md](./BUILD.md), [README-ANDROID.md](./README-ANDROID.md), [README-IOS.md](./README-IOS.md), and [DEVICE_ACTIVITY_SETUP.md](./DEVICE_ACTIVITY_SETUP.md).

## Quick Start

```bash
flutter pub get --enforce-lockfile
flutter analyze
flutter test

# Android demo (offline, no Firebase writes)
flutter run --flavor demo -t lib/main_demo.dart

# Android live
flutter run --flavor live -t lib/main_live.dart
```

## Android Release Build & Signing

`android/app/build.gradle.kts` reads release signing credentials from environment variables (**falls back to debug signing if `KEYSTORE_PATH` is unset** — verify the certificate before distributing):

```bash
export KEYSTORE_PATH=/path/to/cognitrack-release.jks
export KEYSTORE_PASSWORD=...
export KEY_ALIAS=cognitrack
export KEY_PASSWORD=...

flutter build apk --release --flavor live -t lib/main_live.dart
flutter build appbundle --release --flavor live -t lib/main_live.dart
```

Outputs:
- `build/app/outputs/flutter-apk/app-live-release.apk`
- `build/app/outputs/bundle/liveRelease/app-live-release.aab`

Generate a keystore once:

```bash
keytool -genkey -v -keystore cognitrack-release.jks \
  -keyalg RSA -keysize 2048 -validity 10000 -alias cognitrack
```

## Local Persistence (`SQLiteStore`, schema v5)

Account-scoped live databases isolate tables per UID and random installation ID:
- `app_events` (7-day cleanup on open) and `capture_days` (commit watermark)
- `daily_metrics` and `pending_sync`
- `manual_sessions` (isolated from `app_events`, engine, and uploads)
- `activity_snapshots` (Phase 5B.1 UTC-day journal — no production writer connected)

## Troubleshooting

- **`google-services.json` missing:** Place at `android/app/google-services.json`. A shared file for both flavors needs clients for both `.cognitrack_mobile` and `.cognitrack_mobile.demo`.
- **Android tracking stopped:** Reopen the app and verify sign-in, Usage Access permission, and connectivity. Foreground service timeouts, permission revocation, or process death leave gaps.
- **`flutter pub get` fails:** Confirm Flutter `>=3.38.4` and Dart `>=3.11.0 <4.0.0`.
