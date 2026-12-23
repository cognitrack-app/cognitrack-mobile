# CogniTrack — Android installation and user guide

**Release status** — Physical device verification is pending. See [Phase 3C verification](PHASE_3C_VERIFICATION.md) for the automated evidence and staging checks.

## Requirements

Use Flutter 3.38.4 or newer with Dart 3.11 or newer in the 3.x series. Validation used Flutter 3.41.7, JDK 21 and Android compile SDK 36. The debug APK declares API 24 as the minimum. Device behavior varies by Android version. Set up a staging project as described in the [mobile build guide](README.md).

## Installation (Developer / Sideload)

### Step 1 — Install Flutter

1. Follow the official guide for your OS: [https://flutter.dev/docs/get-started/install](https://flutter.dev/docs/get-started/install)
2. After installation, run the doctor to confirm everything is set up:
   ```bash
   flutter doctor
   ```
   All items under **Android toolchain** should show a green checkmark.

### Step 2 — Clone the repository

```bash
git clone https://github.com/cognitrack-app/cognitrack-mobile.git
cd cognitrack-mobile
```

### Step 3 — Get Flutter dependencies

```bash
flutter pub get
```

### Step 4 — Connect your Android device

1. On your Android phone, go to **Settings → About Phone**.
2. Tap **Build Number** 7 times until you see "Developer mode enabled".
3. Go to **Settings → Developer Options** and enable **USB Debugging**.
4. Connect your phone to your computer via USB.
5. Confirm the connection:
   ```bash
   flutter devices
   ```
   Your phone should appear in the list.

### Step 5 — Run the app

```bash
flutter run --flavor live -t lib/main_live.dart
```

For the offline demo, use `flutter run --flavor demo -t lib/main_demo.dart`. The demo does not collect usage events.

### Step 6 — Build a release APK (optional)

```bash
flutter build apk --release --flavor live -t lib/main_live.dart
```

The APK will be at `build/app/outputs/flutter-apk/app-live-release.apk`. Transfer it to your phone and install it (you may need to enable **Install unknown apps** for your file manager in phone settings).

---

## First Launch Setup

### 1. Sign In

1. Open CogniTrack on your phone.
2. On the sign-in screen, enter your **CogniTrack account email and password**.
3. Tap **Sign In**.

### 2. Grant Usage Access (Critical)

This is the most important permission. Without it, CogniTrack cannot see which apps you use.

1. After sign-in, CogniTrack will detect that Usage Access is not granted and prompt you.
2. Tap **Grant Permission**. Your phone will open **Settings → Usage Access** (or **Apps with Usage Access**).
3. Find **CogniTrack** in the list and toggle it **ON**.
4. Press the back button to return to CogniTrack.
5. The app will now start the background tracking service automatically.

> **Why this permission?** Android restricts which apps can read app usage data. This permission is required for the app to know you switched from Chrome to YouTube, for example. CogniTrack never uploads raw app names — only aggregated metrics.

### 3. Notifications

Enable notifications to see the tracking notification where supported. Reopen the app after reboot, process termination or service timeout and check Usage Access.

## Daily usage

The cognitive scores are estimates derived from observed behavior. Gaps in capture can affect totals. A phone lock alone cannot establish recovery or what you did on another device.

### Dashboard Screen

The main screen shows today’s cognitive snapshot:

- **Cognitive Load %** — how mentally taxed you are right now (0–100%)
- **Context Switches** — total app switches since midnight
- **WM Capacity** — remaining working memory capacity (%)
- **Screen Time** — total active screen time today
- **Switch Velocity** — how fast you’re switching apps (per 5-minute window)
- **Peak Load Hour** — the hour today with highest cognitive demand
- **Neural Observation** — AI-generated recommendation based on your current state

Pull down on the Dashboard to request a refresh. The desktop agent needs to have published its metrics for them to be available.

### Analytics Screen

- **Hourly Load Bars** — 24-hour breakdown of cognitive load
- **7-Day Heatmap** — colour grid showing which days and hours are most intense
- **Brain Load Panel** — WM strain, attention decay level, neural noise score
- **Recovery Coefficients** — morning / noon / afternoon / evening efficiency

### Recovery Screen

- **Neural Radar** — pentagon chart of Dopamine, Focus, Recovery, WM Strain, Sleep
- **Countdown to Reset** — time until your neural load resets (8h after peak)
- **Debt Arc** — hourly cognitive debt curve for today
- **Break Quality** — analysis of breaks taken today
- **Tomorrow’s Readiness** — predicted readiness score for the next day

### Sanctuary Screen

Guided recovery protocols to reduce cognitive debt:

- **Box Breathing** (5 min, −12 pts) — tap **Start Protocol** to begin
- **NSDR / Yoga Nidra** (15 min, −35 pts)
- **Visual Defocus** (2 min, −8 pts)

Follow the breathing orb animation: expand on INHALE, contract on EXHALE.

---

## Background tracking

The live Android app normally polls every 30 seconds. One app session can span several polls. The first observed app is a baseline. A transition to another tracked app counts once. Reopening the same app, switching activities inside it, visiting a known launcher, and returning from lock start or continue a baseline. Android browser tabs are outside this capture source.

Foreground service timeouts, permission changes and process death can interrupt capture. Reopen the app and verify Usage Access. Revoke Usage Access in Android settings to stop tracking.

## Sync and privacy

Use the same account on desktop and phone. Local usage records feed the daily phone summary, including aggregate category times, hourly switch counts, pickup counts and break intervals. The upload excludes individual package and activity names. Pending writes retry while the app can run. Check the last successful sync and the correct account if metrics look stale.

Unlock broadcasts are a pickup proxy. Activity records use account-scoped SQLite with a seven-day raw-event cleanup at database open. The native buffer has a separate lifetime and cannot be replayed automatically across grants. See the [verification report](PHASE_3C_VERIFICATION.md) for limitations.
