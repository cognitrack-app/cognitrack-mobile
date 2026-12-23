# CogniTrack — Android Guide

> **Status:** Automated tests cover capture, isolation, and sync. Physical-device and staging Firebase acceptance remain pending.

## Requirements

- Flutter `>=3.38.4`, Dart `>=3.11.0 <4.0.0`
- JDK 21 (Gradle 8.14)
- Android device or emulator (debug manifest minimum API 24)
- Local `android/app/google-services.json` and matching `lib/firebase_options.dart` (see [README.md](./README.md) and [BUILD.md](./BUILD.md))

## Install & Run

```bash
flutter pub get --enforce-lockfile
flutter devices

# Live (requires Usage Access & staging Firebase config)
flutter run --flavor live -t lib/main_live.dart

# Offline demo (no Usage Access, no Firestore writes)
flutter run --flavor demo -t lib/main_demo.dart

# Release APK
flutter build apk --release --flavor live -t lib/main_live.dart
adb install build/app/outputs/flutter-apk/app-live-release.apk
```

Native JVM capture checks:

```bash
bash test/native/run_android_capture.sh
```

## First Launch (`live`)

1. Sign in with your CogniTrack email/password (or create an account). Use the same Firebase UID on desktop to combine daily summaries.
2. Grant **Usage Access** (`Settings → Apps → Special app access → Usage access → CogniTrack`).
3. Enable notifications if you want the persistent foreground-service notification visible.
4. Reopen CogniTrack after reboot, force-stop, or service timeout to resume authenticated capture.

## Capture & Sync Pipeline

```mermaid
flowchart LR
  US["UsageStatsManager (30s poll)"] --> UT["UsageTimeline.kt"]
  SS["ScreenStateReceiver (unlocks)"] --> OB["OwnedUsageBuffer.kt"]
  UT --> OB
  CB["CaptureBoundary.kt (UID + grant)"] -.->|"fences"| OB
  OB -->|"1. read batch"| DC["Dart collector"]
  DC -->|"2. commit tx"| SQ["SQLite v5 (app_events + capture_days)"]
  SQ -->|"3. ack prefix"| OB
  SQ --> SE["SyncEngine (backoff queue)"]
  SE -->|"phoneMetricsByDevice.{id} + mirror"| FS["Firestore"]
```

- **Transition policy:** Foreground polls run every 30 seconds. First observed app starts a baseline; switching to another tracked package counts once (including short handoff gaps). Duplicate resumes, internal activities, launchers, and post-lock returns reset or keep the baseline. Mobile browser tabs are not tracked.
- **Pickups:** Derived from user-present unlock broadcasts (not physical accelerometer pickups).
- **Delivery guarantees:** Batches commit to SQLite (`app_events` + `capture_days`) before acknowledging the native buffer prefix. Pending Firestore writes carry `phoneMetricsByDevice.{installationId}`, a legacy `phoneMetrics` mirror, and `updatedAt: FieldValue.serverTimestamp()`.
- **Retention & privacy:** Package and activity names stay local in account-scoped SQLite (7-day raw cleanup on open). Only daily aggregates leave the device.
- **Known gaps:** Process death, OS service timeouts, manufacturer battery limits, and revoked Usage Access pause capture and leave unrecovered gaps. A locked phone does not prove user recovery or inactivity on other devices.

## Screens

- **Dashboard:** Today's server-derived (`4b.1`) cognitive load %, switches, working memory estimate, device-hours (summed, not union screen time), pickups, and dated history. Missing values display as unavailable rather than `0`.
- **Analytics:** Hourly switch counts, 7-day heatmap, load breakdown, and inverse-load efficiency coefficients (heuristics).
- **Recovery (`recovery_screen.dart`):**
  - **Cognitive Radar** — model values only; explicitly notes *"Sleep and dopamine are not measured."*
  - **Countdown** — heuristic timer display.
  - **Efficiency Log** — 7-day hourly load pattern.
  - **Cognitive Debt Arc — Today** — hourly debt curve.
  - **Recorded device inactivity** — observed qualifying inactivity intervals (live mode; demo shows *Break Quality Report*).
  - **Projected Baseline** — model readiness estimate & sleep target display.
- **Sanctuary:** Guided recovery protocol timers.
