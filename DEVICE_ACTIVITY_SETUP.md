# iOS DeviceActivity & App Group Setup Guide

Manual Xcode and Apple Developer Portal configuration required to wire `DeviceActivity` monitoring on iOS.

> **Current repo state:** `ios/Runner/Runner.entitlements` and `ios/CogniTrackMonitorExtension/DeviceActivityMonitorExtension.swift` exist on disk, but **neither** is wired into `ios/Runner.xcodeproj/project.pbxproj`. Steps involving Apple Developer Portal, provisioning profiles, and physical iOS devices are external manual prerequisites.

## Target & Entitlement Layout

```mermaid
flowchart LR
  subgraph Portal["Apple Developer Portal (manual)"]
    AG["App Group: group.cognitrack"]
    FC["Family Controls Entitlement"]
  end

  subgraph Xcode["Runner.xcodeproj"]
    R["Runner (iOS 15.0) — entitlements UNASSIGNED"]
    M["CogniTrackMonitorExtension (iOS 16.0+) — target NOT CREATED"]
  end

  AG -.-> R
  AG -.-> M
  FC -.-> R
  FC -.-> M
  M -->|"atomic UserDefaults writes"| AG
```

## Prerequisites

- macOS with Xcode & CocoaPods (`Runner` and `ios/Podfile` target **iOS 15.0**; `DeviceActivity` requires **iOS 16.0+**; `DeviceActivityData.activityData` export requires **iOS 26.4+**)
- Paid Apple Developer Account (required for App Groups & Family Controls)
- Physical iPhone (Simulator does not support `DeviceActivity`)

## 1. App Group (Apple Developer Portal + Xcode)

1. In Apple Developer Console (**Identifiers → App Groups**), create `group.cognitrack`.
2. Regenerate/download provisioning profiles for both targets.
3. In `ios/Runner.xcworkspace`, enable **App Groups** → `group.cognitrack` on:
   - `Runner`
   - `CogniTrackMonitorExtension` (once created in §2)

## 2. Create `CogniTrackMonitorExtension` Target

The Swift implementation already exists at `ios/CogniTrackMonitorExtension/DeviceActivityMonitorExtension.swift` (with immediate atomic writes — no dropping throttle).

1. **File → New → Target… → Device Activity Monitor Extension**
2. Product Name: `CogniTrackMonitorExtension`, Language: Swift, Embed in: `Runner`.
3. Replace the generated template with the existing source and entitlements files in `ios/CogniTrackMonitorExtension/`.
4. Set **iOS Deployment Target** to `16.0+`.
5. Under **Signing & Capabilities**, add:
   - **App Groups** → `group.cognitrack`
   - **Family Controls** (`com.apple.developer.family-controls`)
6. Verify the extension `Info.plist` declares:
   ```xml
   <key>NSExtension</key>
   <dict>
     <key>NSExtensionPointIdentifier</key>
     <string>com.apple.deviceactivity.monitor</string>
     <key>NSExtensionPrincipalClass</key>
     <string>$(PRODUCT_MODULE_NAME).DeviceActivityMonitorExtension</string>
   </dict>
   ```

> **API constraint:** `DeviceActivityMonitor` callbacks expose interval boundaries, not continuous per-app switch streams or durations (`duration` stays `0` and `applicationToken` stays `nil` by design). Do not synthesize switch events from monitor callbacks.

## 3. Assign `Runner.entitlements`

`ios/Runner/Runner.entitlements` already contains:

```xml
<dict>
    <key>com.apple.security.application-groups</key>
    <array>
        <string>group.cognitrack</string>
    </array>
    <key>com.apple.developer.family-controls</key>
    <true/>
</dict>
```

Assign it in **Runner → Build Settings → Code Signing Entitlements** (`CODE_SIGN_ENTITLEMENTS = Runner/Runner.entitlements`) for Debug, Profile, and Release. It is **not** currently assigned in `Runner.xcodeproj/project.pbxproj`.

## 4. Removed: `CogniTrackNotificationExtension`

The legacy notification-based screen-on proxy (`ios/CogniTrackNotificationExtension/`, `screen_event_reader.dart`, `foreground_sync.dart`) was **deleted**. Silent notifications do not fire on screen unlock and produced fabricated pickup counts. Do **not** recreate this target.

## 5. Authorization & Channel Surface (Already Implemented)

`ios/Runner/ScreenTimeAuthorization.swift` registers `com.cognitrack/screen_time` inside `AppDelegate.didInitializeImplicitFlutterEngine(_:)`:
- `getStatus` → returns `authorizationStatus` (`notDetermined`, `denied`, `approved`, `approvedWithDataAccess`), `exportSupported` (iOS 26.4+), and `intervalTimelineAvailable: false`.
- `requestAuthorization` → invokes `AuthorizationCenter.shared.requestAuthorization(for: .individual)`.

Dart bridges live in `lib/platform/ios/screen_time_authorization.dart` and `lib/platform/ios/ios_timeline_capability.dart`. `DeviceActivityCenter.startMonitoring(...)` scheduling is **not** yet wired via MethodChannel.

## 6. Files in Repo

| File | State |
|---|---|
| `ios/Runner/Runner.entitlements` | Present, **unassigned** in `project.pbxproj` |
| `ios/Runner/ScreenTimeAuthorization.swift` | Wired into `Runner` target |
| `ios/Runner/AppDelegate.swift` | `BGAppRefreshTask` (`com.cognitrack.sync`) + channel registration |
| `ios/Runner/SceneDelegate.swift` | Schedules background sync on active/background transitions |
| `ios/CogniTrackMonitorExtension/DeviceActivityMonitorExtension.swift` | Present, **not** an Xcode target |
| `ios/CogniTrackMonitorExtension/CogniTrackMonitorExtension.entitlements` | Present, **not** an Xcode target |
| `lib/platform/ios/screen_time_authorization.dart` | Dart probe bridge |
| `lib/platform/ios/ios_timeline_capability.dart` | Keeps interval timeline `unavailable` until proven |
| `lib/platform/ios/manual_session_logger.dart` | Isolated `manual_sessions` logger |

## 7. Checklist

- [x] Implement `DeviceActivityMonitorExtension.swift` (source on disk, lossless writes)
- [x] Remove `CogniTrackNotificationExtension` proxy
- [x] Implement `ScreenTimeAuthorization.swift` probe & `ios_timeline_capability.dart` gate
- [ ] Create `group.cognitrack` App Group & download provisioning profiles (Apple Developer Portal)
- [ ] Assign `Runner/Runner.entitlements` via `CODE_SIGN_ENTITLEMENTS` in `Runner.xcodeproj`
- [ ] Add `CogniTrackMonitorExtension` target to `Runner.xcodeproj` (iOS 16.0+) with App Group + Family Controls
- [ ] Add MethodChannel method to schedule `DeviceActivityCenter.startMonitoring(...)`
- [ ] Obtain Apple Screen Time data-export entitlement & verify iOS 26.4+ EU-eligible device behavior before enabling export ingestion
- [ ] Run end-to-end tests on a physical iPhone (Simulator lacks `DeviceActivity`)
