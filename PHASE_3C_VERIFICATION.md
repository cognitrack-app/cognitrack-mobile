# Phase 3C — Android usage capture

Reviewed on 2026-12-23. The mobile branch `repair/p03c-android-capture` starts at `74f02b5f76b0f8fbd8519b351d0fbcd088a031a7`, the merge of mobile PR #7. The compatibility check used core Phase 3B `90d26f786a2682bb11201ec0543f897782579065`. Changes are confined to the mobile repository.

**Status** — Automated verification passed using the local setup below. A physical Android test and staging Firebase round trip remain open. No production service was deployed.

## Defects and repairs

| Prior behavior | Change and location |
| --- | --- |
| A per-query map forgot which app was active after each poll. The original loop returned zero duration for a 64-second visit across three queries. Every resume produced a switch. | `ForegroundService.kt` and `UsageTimeline.kt` maintain one foreground estimate per grant. Each query covers a half-open interval. Positive spans carry time and a separate zero-duration event marks a change of package. |
| App pauses became recovery markers. Uninterrupted sessions had no category duration. | The Android path uses explicit active spans, tracks screen and keyguard edges and closes spans on interruption. The sync engine counts time from measured usage, excludes repeated time samples from scoring and treats legacy Android exit durations as best-effort usage. Historical missed events cannot be reconstructed. |
| A long phone lock could appear as a structured activity, sleep or breathwork. | Only observed lock/off intervals with an end can produce an Android break. The wire activity is IDLE. The recovery provider labels it “Screen locked or off”. |
| Native events were removed before SQLite committed. Retries could duplicate data. | `UsageBatch.kt`, `OwnedUsageBuffer.kt`, `UsageStatsPlugin.kt` and the Dart collector implement read, commit and prefix acknowledgement. Every event has a stable local ID. SQLite v2 adds a unique index and pending capture dates. New permission grants use distinct native buffer keys. |
| Sync could run ahead of capture or miss yesterday after midnight. | Concurrent drains share a future. Android spans split at local calendar boundaries, including daylight-saving changes. Each dirty date has a revision. Enqueueing a summary clears only the revision it actually read. An older sync cannot clear newer data. |
| Phone payloads lacked the shared contract’s millisecond and hourly fields. The old timezone helper generated offset strings. | New phone summaries include exact `totalTimeMs`, `totalScreenTime` in hours and 24 `hourlySwitches` values. Android reads the system time zone ID. Older queued rows without the new fields remain readable. Category rounding distributes remaining points by fractional remainder, keeping unobserved categories at zero. |
| The service used Android 8 notification and service APIs on older OS versions, and did not stop on the background data-sync timeout. | Guarded startup, explicit timeout shutdown and foreground reinitialization. Usage permission is checked during polling, pickup recording and transfer. |

## Counting policy

- Start from the first observed app. Count a switch when a different tracked package resumes directly, or within **five seconds** after the previous package paused. The handoff gap contributes no active time. This five-second choice needs calibration on devices.
- A known launcher, System UI, CogniTrack, a lock, an unknown query interval or a clock discontinuity resets continuity. Returning after a reset establishes a baseline. Duplicate resumes and internal activity transitions do not count as extra switches. This conservative policy can miss indirect switches through Home.
- Native polling defaults to 30 seconds, with a two-second delay to allow recent OS events to appear. The active account normally reads buffered events every minute and before sync. Late OS events outside the query window can still be missed. Android app events cannot identify changes between mobile browser tabs.
- Pickups represent user-present unlock broadcasts. The app cannot detect physical pickups from this signal. The minimum reported inactive interval is five minutes per calendar-day fragment. A lock split across midnight can be excluded if both fragments are shorter. A locked phone can coincide with active desktop use.
- No changes to the scoring formula, desktop agent, Firebase rules, native iOS capture or dashboard layout. Mobile payload fields, category rounding and local database migration are shared by mobile flavors. Desktop category rounding can differ until cross-platform metric validation.

## Evidence

| Check | Result |
| --- | --- |
| Original mobile suite | 58 passing |
| Flutter suite in Europe/Copenhagen | 77 passing, including 19 new Android tests |
| New Android suite in America/Los_Angeles | 19 passing, including local day lengths around DST |
| Static analysis and formatting | No analyzer issues. All nine touched Dart files passed the format check. |
| Native JVM tests against compiled liveDebug classes | Three passing suites for account grants, usage timeline, and buffered delivery. Includes multiple polls, internal app transitions, stale pauses, screen lock, replay, capacity paging, regrant and append during ack. |
| Live and demo debug APKs | Both built. Both signatures verified with apksigner. Manifest inspection found API 24 minimum and API 36 target. Debug signatures do not establish release readiness. |
| Account SQLite migration and offline queue | Version 1 rows and queued retries preserved. A forced SQLite abort retained the native prefix and rolled back the whole transaction. Retrying after a lost acknowledgement preserved exact counts. |
| Cross-repository integration | Passed with synthetic inputs, local Auth and Firestore emulators, core rules and the desktop reader. A repeated mobile write preserved the desktop record. Access by an unrelated account was denied. |
| Physical phone and Android emulator | No Android device connected to ADB. A fresh, isolated API 37 emulator exited before boot with host bootstrap permission errors. No installed Android runtime was validated. |

The initial eight Flutter regression cases all failed before the fixes. A separate run of the previous native event loop reproduced zero measured time and a false initial switch. The later tests also exposed a missing payload field, phantom category time, false recovery labels, an unbounded “today” count and a stranded midnight fragment.

### Cross-repository fixture

A temporary JVM harness used the APK build’s compiled timeline and buffer. The trace contained 64 seconds of Chrome, a 0.5-second handoff, 25.5 seconds of Instagram, a six-minute locked interval and one unlock. Seven generated channel records passed through a simulated Flutter platform channel, the production Dart collector, SQLite, offline retry, payload serialization and the mobile Firestore writer with a recording transport. The local Firebase JS SDK then replayed the recorded merge with the emulator account UID. This harness tested the payload contract and access rules. It did not exercise the Android SDK, an installed extension or deployed Cloud Functions.

The desktop reader returned **89,500 ms**, **one app switch**, **one pickup**, one switch in the expected hour and a six-minute IDLE interval. Tools accounted for 72% and social 28%. An existing desktop summary retained 15,000 ms, three combined switches and two tab switches. This verifies coexistence of the summaries. Chronological phone–desktop ordering and simultaneous-use measurement are separate work.

## Reproduction

The test host used Flutter 3.41.7, Dart 3.11.5 and JDK 21. Dependency resolution used the committed lockfile. Direct downloads of sqlite3 3.3.1 native libraries from GitHub failed with a host lookup error before tests could start. The successful runs used the package’s temporary local precompiled-assets option with cached macOS and Android binaries verified against its published SHA-256 list. The local option and synthetic Firebase configuration were removed. Both dependency files are unchanged.

Use a configured SDK with access to the locked dependencies and native assets. Use matching staging Firebase configuration for live and demo package IDs. The committed test commands below cover the mobile regressions and native suites. The cross-repository replay described above was a separate local experiment.

```sh
flutter pub get --enforce-lockfile
flutter analyze
TZ=Europe/Copenhagen flutter test --reporter expanded
TZ=America/Los_Angeles flutter test test/android_capture_test.dart
flutter build apk --debug --flavor live -t lib/main_live.dart
flutter build apk --debug --flavor demo -t lib/main_demo.dart
bash test/native/run_android_capture.sh
git diff --check
```

The JVM runner uses the repository’s Gradle 8.14 distribution and an org.json JVM jar from the Gradle cache. If unavailable, set JSON_JAR to an existing org.json jar. The runner executes the classes built for liveDebug.

## Remaining device checks

1. On a staging device, sign in, grant Usage Access and verify foreground collection. Keep Chrome active for over two polling windows, then use Recents to move to a second app. Confirm that the first app was a baseline and the transition counted once. Compare durations after the next poll and drain. Repeat with same-app navigation, rapid switches and split screen.
2. Lock for six minutes, unlock, and confirm the gap increased neither screen time nor app switches. Check unlock broadcasts and lock signals on each supported device. Android versions before API 28 have less screen-event history. Multi-window, missing events and manufacturer restrictions can change coverage.
3. Revoke and regrant Usage Access, sign out, switch accounts and reconnect after an offline interval. Confirm the new owner sees none of the other account’s raw data, summaries or queued writes. Verify that a real mobile upload preserves an already synced desktop summary in staging.
4. Exercise process death, reboot, clock changes, battery saver and the Android foreground service timeout. Reopen CogniTrack to restore authenticated capture. An interruption can lose the final unpolled interval. A suspended service leaves a gap. There is no guaranteed continuous background capture.
5. The native queue holds up to 10,000 rows per grant, reads 512 at a time and preserves pending rows at capacity. New rows can be missed if storage fails or fills. Buffers left at grant retirement are inaccessible to later grants and can remain on disk. A separate retention and recovery policy is needed. SQLite’s raw-event cleanup is independent.
6. Verify release signing, service type suitability and store compliance separately. The current Gradle release configuration falls back to debug signing without a keystore path.

Android references used for implementation review are the [usage event definitions](https://developer.android.com/reference/android/app/usage/UsageEvents.Event), [UsageStatsManager](https://developer.android.com/reference/android/app/usage/UsageStatsManager) and [foreground service timeout guidance](https://developer.android.com/develop/background-work/services/fgs/timeout).
