# CogniTrack mobile

The Android live app measures foreground app activity and unlocks with Usage Access enabled. The demo flavor uses offline fixtures. The iOS capture path is separate.

**Release status** — Android capture has automated coverage. Physical device and staging acceptance are pending. See [Phase 3C verification](PHASE_3C_VERIFICATION.md) and the [Android guide](README-ANDROID.md).

## How it connects to desktop

Sign into the same Firebase account on mobile and desktop. The mobile app writes the daily phone summary into the `phoneMetrics` field of `users/{uid}/sessions/{date}`. A desktop agent can read this summary and write its own device summary alongside it. Merging summaries does not establish exact event ordering or simultaneous use.

## Prerequisites

| Requirement | Version | Notes |
|---|---|---|
| Flutter SDK | **≥ 3.38.4** | See `pubspec.yaml` |
| Dart | ≥ 3.11.0 and < 4.0.0 | — |
| Java | **JDK 21 tested** | `compileOptions { sourceCompatibility = JavaVersion.VERSION_17 }` |
| Android Studio | **Hedgehog or later** | Or VS Code with Flutter extension |
| Android device or emulator | API 24+ (debug manifest) | Verify behavior on each supported Android version |
| Firebase project | — | Requires `google-services.json` (see step 3) |

---

Verify your environment:

```bash
flutter doctor
```

All items under **Android toolchain** and **Flutter** should show a green checkmark.

---

## 1 — Clone the repository

```bash
git clone https://github.com/cognitrack-app/cognitrack-mobile.git
cd cognitrack-mobile
```

---

## 2 — Install Flutter dependencies

```bash
flutter pub get
```

---

## 3 — Firebase configuration

The app uses `firebase_core`, `firebase_auth`, and `cloud_firestore`. A valid `google-services.json` must be placed in the Android app directory before building.

1. Open **Firebase Console → Project Settings → Your apps**
2. Select the Android app (`com.cognitrack.cognitrack_mobile`) or add it if it does not exist yet
3. Download `google-services.json`
4. Place it at:

```
cognitrack-mobile/
  android/
    app/
      google-services.json   ← here
```

> Supply matching staging Firebase options in `lib/firebase_options.dart` for the live build. A shared Android configuration for both flavors needs clients for the base package and its `.demo` suffix. Keep local credentials out of Git.

---

## 4 — Run in development

Connect an Android device via USB with **USB debugging enabled**, or start an emulator from Android Studio.

```bash
# List connected devices
flutter devices

# Run on the connected device
flutter run --flavor live -t lib/main_live.dart
```

For release-mode performance testing on a physical device:

```bash
flutter run --release --flavor live -t lib/main_live.dart
```

---

## 5 — Build for production

### Option A — APK (sideload / direct install)

```bash
flutter build apk --release --flavor live -t lib/main_live.dart
```

Output: `build/app/outputs/flutter-apk/app-live-release.apk`

### Option B — App Bundle (Play Store submission)

```bash
flutter build appbundle --release --flavor live -t lib/main_live.dart
```

Output: `build/app/outputs/bundle/liveRelease/app-live-release.aab`

### Signing (required for release builds)

The `android/app/build.gradle.kts` reads signing credentials from environment variables. Set these before building:

```bash
export KEYSTORE_PATH=/path/to/your/keystore.jks
export KEYSTORE_PASSWORD=your_keystore_password
export KEY_ALIAS=your_key_alias
export KEY_PASSWORD=your_key_password
```

Then run `flutter build apk --release --flavor live -t lib/main_live.dart` or `flutter build appbundle --release --flavor live -t lib/main_live.dart` as above.

> The current Gradle configuration falls back to debug signing without a keystore path. Verify the signing certificate before distribution.

#### Generating a keystore (first time only)

```bash
keytool -genkey -v -keystore cognitrack-release.jks \
  -keyalg RSA -keysize 2048 -validity 10000 \
  -alias cognitrack
```

Store the `.jks` file securely. If it is lost, you cannot update the app on any device that has it installed.

---

## 6 — Install the APK on an Android device

### Via ADB

```bash
adb install build/app/outputs/flutter-apk/app-live-release.apk
```

### Via file transfer

1. Copy `app-live-release.apk` to the device (USB, cloud, or any transfer method)
2. On the device, open the APK in Files → tap **Install**
3. If prompted, enable **Install from unknown sources** in Settings → Security

---

## 7 — First launch

Sign into a staging account, grant Usage Access in Android settings and return to the app. A new authenticated grant establishes the start of capture. Reopen CogniTrack after process termination or reboot.

## 8 — Android capture and sync

- The foreground service normally queries Android usage events every 30 seconds. The screen receiver records user-present unlocks.
- The active account reads a native event batch. SQLite commits events and affected dates together before the app acknowledges the batch.
- The sync engine computes summaries from local calendar days. It writes each summary and its pending upload together. Queued retries use backoff and preserve failed entries.
- Periodic sync, pause, connectivity and debounced writes can trigger uploads. Delivery depends on application lifecycle, available connectivity and permissions.

## 9 — Troubleshooting

**`flutter pub get` fails with workspace resolution errors**
Check Flutter and Dart against the requirements in `pubspec.yaml`.

**`google-services.json` not found build error**
Verify the file is at `android/app/google-services.json`, not in the project root or `android/` directory.

**Tracking or sync has stopped**

Reopen the app and check sign-in, Usage Access and connectivity. Inspect the owning account’s pending queue and latest successful sync. A background service timeout, revoked permission or process death can leave gaps.

**Build error: `Execution failed for task ':app:signReleaseApk'`**
The `KEYSTORE_PATH` environment variable is not set or points to a file that does not exist. Verify all four signing environment variables are exported in the current shell session.

---

## License

MIT
