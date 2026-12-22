# Phase 2A — Mobile authenticated account isolation

**Status (2026-12-22): Dart tests, static analysis, and Android debug APK builds verified; iOS unsigned build (CocoaPods) and staging-device gates remain open. Not approved for production deployment.**

Baseline: `3ea4b79` (PR #6 merge of Phase 1B foundation `bdcd8a46b0c4aba3faa684464420d6af85f2683d` on `main`). Scope is `cognitrack-mobile` only; desktop/core/cloud architecture is Phase 2B onward.

## What changed

| Problem | Implementation |
| --- | --- |
| Shared live SQLite DB, metrics, and pending queue | `AccountSession`, `SQLiteStore.forAccount`: database name derived from a structured hash of UID and persistent random installation identifier. Returning to the same owner opens the same DB. Signed-out data uses a separate memory DB; demo maintains its own original DB. |
| Hardware/build-based device IDs | Persist a random UUID in SharedPreferences and hash it into the device ID. No raw UUID or UID in the filename. A new installation identifier does not delete or migrate prior registrations. |
| Old sync callbacks could use whichever Firebase user was logged in | `FirestoreClient` binds an immutable UID/device lease and requires matching Firebase UID and installation before any write, registration or heartbeat. Reads are fenced by the same UID. `SyncEngine` verifies the outbox device ID and does not acknowledge or retry rows after retirement. The phone writer includes the bound root `userId` required by the repository's Firestore create rule. Existing document merge semantics are retained. |
| Long-lived providers and listeners on account change | `LiveAccountHost` revokes the old lease before replacing the SQLite, sync engine, router and providers. Sign-out immediately hides authentication before asynchronous SDK calls; another sign-in cannot start while sign-out is pending. Revocation cancels timers/listeners and closes the old handle. |
| Device-wide Android buffered activity could be assigned to the next user | `CaptureBoundary`, `OwnedUsageBuffer`, `AndroidAccountCapture`: collection starts only after authentication and permission, uses a grant token and owner key, discards intervals crossing the grant boundary, and rejects late callbacks. Unlock/pickup events are scoped raw events; pickup-only days can sync. The old global usage/pickup APIs are removed; WorkManager stores a separate data-free wake-up marker. |
| Legacy unowned SQLite/native activity | Never automatically opened, drained, reassigned or deleted by the new live path. Preserve the files/preferences for later reviewed migration. |

## Verification evidence

All tests use fixtures or local data; no real user accounts, live Firestore writes or production credentials were used.

| Check | Result |
| --- | --- |
| `flutter pub get --enforce-lockfile` | PASS (locked dependencies; no manifest/lockfile dependency changes) |
| `flutter analyze` | PASS, no issues |
| `flutter test --reporter expanded` | PASS, 58 tests (45 prior + 13 account-isolation regressions) without any local `sqlite3` hook override |
| `git diff --check` | PASS |
| Android debug APK builds (`--flavor demo` & `--flavor live`) using JDK 21 and temporary synthetic local `google-services.json` | PASS (`app-demo-debug.apk` and `app-live-debug.apk` built; temporary config removed afterward) |
| Native JVM smoke `test/native/CaptureBoundarySmoke.java` against compiled `liveDebug` `CaptureBoundary` | PASS: initial absent grant, timestamp fence, owner/token binding, duplicate begin, late old-token end, active-token end, invalid owner rejection |
| iOS Swift type-check (`xcrun swiftc -typecheck` on `AppDelegate.swift` & `SceneDelegate.swift` against iOS SDK + `Flutter.framework`) | PASS |
| iOS unsigned debug build (`flutter build ios --debug --no-codesign -t lib/main_live.dart`) | BLOCKED: CocoaPods (`pod`) is not installed on this machine |
| Firebase emulator/staging sign-in, actual rule enforcement, physical Android/iOS device collection | NOT RUN (requires real staging Firebase configs and physical devices) |

The 13 new regression tests verify: stable installation identity; separation by UID and installation; offline A → logout → B → A replay and legacy queue preservation; pre-session capture interval rejection; actual Firestore client rejection before SDK access; delayed upload acknowledgement; delayed native batch; valid native intervals; separate signed-out databases; exact UID/date/merge write contract; pickup-only upload; incompatible installation queue row retention; immediate auth invalidation during SDK sign-out. Firestore SDK path tests use test doubles, not an emulator or the network.

## Required validation on the developer machine before merge/release

Use the locked Flutter/Dart dependencies, JDK 21, a working CocoaPods/Xcode setup, and **staging** Firebase configuration (`firebase_options.dart`, `google-services.json`, `GoogleService-Info.plist`) matching the app IDs. Do not commit credentials or test against production. Run:

```sh
flutter pub get --enforce-lockfile
flutter analyze
flutter test
flutter build apk --debug --flavor live -t lib/main_live.dart
flutter build apk --debug --flavor demo -t lib/main_demo.dart
flutter build ios --debug --no-codesign -t lib/main_live.dart
git diff --check
```

Then use two disposable staging accounts A and B on one Android device:

1. Sign in as A, grant Usage Access, generate app switches/unlocks, and verify device registration, local events and `users/A/sessions/YYYY-MM-DD` cloud writes.
2. Disable connectivity, generate unique A activity and trigger sync. Confirm the local owned outbox remains pending. Log out (including an in-flight sync), and restore connectivity.
3. Sign in as B. Verify B starts with an empty local dashboard/outbox, no A events or pickup counts, and only B writes to `users/B/...`. Confirm an account B credential cannot read/write A's cloud data. Repeat changing permissions and rapid switching while the native service is active.
4. Return to A. Confirm persisted A history/outbox is accessible only under A and the due queued payload is delivered only to A's cloud document. Neither login should import the old `cognitrack.db` or legacy native buffer.
5. With a first-ever account/day, verify the root `userId` matches the authenticated UID and actual Firestore rules allow creation. Verify demo stays offline and requires no authentication or app usage permission.
6. Repeat A/B and restart checks on physical iOS using manual focus/break sessions. This module does not implement Apple Screen Time capture.
7. Test permission revoke/regrant, app background/resume, process death, reboot, same-owner relogin. Inspect scoped queues and missing intervals; treat unexpected loss or leakage as a blocker.

## Explicit limitations and follow-on work

- Privacy-first boundary: native capture is process-local and starts only when authentication and permission are restored; no claim of uninterrupted capture after process death or reboot. Boundary-crossing intervals and delayed results after revocation are deliberately rejected. Undrained old grant buffers are retained locally but not automatically replayed even on same-owner login. The 10k-event per-grant cap, total retention policy and drain-before-SQLite acknowledgement need capture durability/deduplication work; a crash or logout mid-drain can leave gaps. No automatic migration or ownership inference from legacy data was attempted.
- The random identifier is stable within local app preferences, not guaranteed unique across OS backup/restore or device transfer; verify platform backup policy. Old registration records remain. Local SQLite isolation is application-level, not encrypted per user.
- The `phoneMetrics` daily document is still a single map; two phones under one UID can overwrite one another's snapshot. Multi-device data/schema/aggregation changes, correct IANA timezone and DST, clock ordering, interval duration correctness across polling windows, end-to-end mobile/desktop compatibility, and metric validation are separate modules. No cognitive scoring formula was changed.
- Firebase client guards and repository rule inspection are not proof of deployed security rules or emulator behavior. Physical device staging gates and iOS native build remain mandatory.
