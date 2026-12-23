import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart' show FirebaseAuth, User;
import 'package:google_sign_in/google_sign_in.dart';
import 'package:cognitrack_mobile/core/providers/auth_provider.dart';
import 'package:cognitrack_mobile/core/account/account_session.dart';
import 'package:cognitrack_mobile/platform/android/account_capture.dart';
import 'package:cognitrack_mobile/platform/android/usage_stats_collector.dart';
import 'package:cognitrack_mobile/core/cognitive_engine/models.dart';
import 'package:cognitrack_mobile/core/database/sqlite_store.dart';
import 'package:cognitrack_mobile/core/sync/firestore_client.dart';
import 'package:cognitrack_mobile/core/sync/sync_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// sqflite also exports a `Transaction` type; hide it so the
// cloud_firestore Transaction used by the recording doubles is unambiguous.
import 'package:sqflite_common_ffi/sqflite_ffi.dart' hide Transaction;

PhoneSyncPayload payload(
  String deviceId, {
  String lastUpdated = '2025-01-01T10:00:00Z',
}) => PhoneSyncPayload(
  date: '2025-01-01',
  deviceId: deviceId,
  platform: 'android',
  cognitiveDebt: 5,
  cognitiveLoadPct: 5,
  wmCapacityRemaining: 95,
  residueAtEOD: 0,
  totalScreenTime: 1,
  totalSwitches: 2,
  totalPickups: 1,
  switchVelocityPeak: 1,
  categoryBreakdown: const CategoryBreakdown(
    productive: 100,
    tools: 0,
    entertainment: 0,
    social: 0,
    passiveWaste: 0,
  ),
  peakLoadHour: 10,
  hourlyLoad: List.filled(24, 0),
  lastUpdated: lastUpdated,
  timezone: 'Europe/Copenhagen',
  schemaVersion: 2,
);

class SessionTransport implements FirestoreClient {
  final AccountSession session;
  final List<String> destinations;
  bool offline;
  SessionTransport(this.session, this.destinations, {this.offline = false});
  @override
  bool get isAuthenticated => session.isCurrent;
  @override
  Future<void> writePhoneMetrics(PhoneSyncPayload p) async {
    session.requireCurrent();
    if (p.deviceId != session.deviceId) throw StateError('wrong device');
    if (offline) throw StateError('offline');
    destinations.add('${session.uid}/${p.deviceId}/${p.date}');
  }

  @override
  Future<void> updateDeviceLastSeen(String id) async {
    session.requireCurrent();
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class DelayedTransport extends SessionTransport {
  final entered = Completer<void>();
  final release = Completer<void>();
  DelayedTransport(super.session, super.destinations);
  @override
  Future<void> writePhoneMetrics(PhoneSyncPayload p) async {
    await super.writePhoneMetrics(p);
    entered.complete();
    await release.future;
  }
}

class FakeUser extends Fake implements User {
  @override
  final String uid;
  FakeUser(this.uid);
}

class FakeAuth extends Fake implements FirebaseAuth {
  @override
  User? currentUser;
}

class DelayedAuth extends FakeAuth {
  final events = StreamController<User?>.broadcast();
  final release = Completer<void>();
  @override
  Stream<User?> authStateChanges() => events.stream;
  @override
  Future<void> signOut() async {
    await release.future;
    currentUser = null;
    events.add(null);
  }
}

class StubGoogleSignIn extends Fake implements GoogleSignIn {
  @override
  Future<GoogleSignInAccount?> signOut() async => null;
}

class GuardedFirestore extends Fake implements FirebaseFirestore {
  int collectionCalls = 0;
  @override
  CollectionReference<Map<String, dynamic>> collection(String path) {
    collectionCalls++;
    throw StateError('unexpected Firestore call');
  }
}

class RecordingFirestore extends Fake implements FirebaseFirestore {
  String? writtenPath;
  Map<String, dynamic>? writtenData;
  SetOptions? writtenOptions;

  /// Simulated server-side document state for transaction reads (stale-write
  /// guard tests). Null = document does not exist yet.
  Map<String, dynamic>? existingDocument;

  @override
  CollectionReference<Map<String, dynamic>> collection(String path) =>
      RecordingCollection(this, path);

  @override
  Future<T> runTransaction<T>(
    Future<T> Function(Transaction txn) transactionHandler, {
    Duration timeout = const Duration(seconds: 30),
    int maxAttempts = 5,
  }) async {
    return transactionHandler(RecordingTransaction(this));
  }
}

/// Minimal in-memory [Transaction] double: reads return the configured
/// [RecordingFirestore.existingDocument]; writes record into the same
/// capture fields as [RecordingDocument.set].
// ignore: subtype_of_sealed_class
class RecordingTransaction extends Fake implements Transaction {
  RecordingTransaction(this.firestore);
  final RecordingFirestore firestore;

  @override
  Future<DocumentSnapshot<T>> get<T>(
    DocumentReference<T> documentReference,
  ) async {
    return RecordingSnapshot(firestore.existingDocument) as DocumentSnapshot<T>;
  }

  @override
  Transaction set<T>(
    DocumentReference<T> documentReference,
    T data, [
    SetOptions? options,
  ]) {
    firestore.writtenPath = documentReference.path;
    firestore.writtenData = data as Map<String, dynamic>;
    firestore.writtenOptions = options;
    return this;
  }
}

// ignore: subtype_of_sealed_class
class RecordingSnapshot extends Fake
    implements DocumentSnapshot<Map<String, dynamic>> {
  RecordingSnapshot(this._data);
  final Map<String, dynamic>? _data;
  @override
  bool get exists => _data != null;
  @override
  Map<String, dynamic>? data() => _data;
}

// Test double only; SDK Query is sealed to prevent production substitution.
// ignore: subtype_of_sealed_class
class RecordingCollection extends Fake
    implements CollectionReference<Map<String, dynamic>> {
  @override
  final RecordingFirestore firestore;
  @override
  final String path;
  RecordingCollection(this.firestore, this.path);
  @override
  DocumentReference<Map<String, dynamic>> doc([String? path]) =>
      RecordingDocument(firestore, '${this.path}/$path');
}

// Test double only; SDK DocumentReference is sealed in production.
// ignore: subtype_of_sealed_class
class RecordingDocument extends Fake
    implements DocumentReference<Map<String, dynamic>> {
  @override
  final RecordingFirestore firestore;
  @override
  final String path;
  RecordingDocument(this.firestore, this.path);
  @override
  CollectionReference<Map<String, dynamic>> collection(String path) =>
      RecordingCollection(firestore, '${this.path}/$path');
  @override
  Future<void> set(Map<String, dynamic> data, [SetOptions? options]) async {
    firestore.writtenPath = path;
    firestore.writtenData = data;
    firestore.writtenOptions = options;
  }
}

class ControlledCapture extends UsageStatsCollector {
  final started = <String>[];
  final ended = <String>[];
  final acknowledged = <String>[];
  final pending = Completer<List<AppEvent>>();
  final entered = Completer<void>();
  @override
  Future<bool> hasPermission() async => true;
  @override
  Future<void> beginAccountCapture(AccountSession session) async {
    started.add(session.token);
  }

  @override
  Future<void> endAccountCapture(String token) async {
    ended.add(token);
  }

  @override
  Future<void> acknowledgeAccountEvents(String token, String throughId) async {
    acknowledged.add(throughId);
  }

  @override
  Future<List<AppEvent>> drainAccountEvents(String token) {
    entered.complete();
    return pending.future;
  }
}

AppEvent event(int timestamp, {int durationMs = 0}) => AppEvent(
  id: '$timestamp',
  timestamp: timestamp,
  appId: 'private-app',
  category: Category.productive,
  durationMs: durationMs,
  eventType: EventType.switch_,
  deviceType: DeviceType.phone,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('owner-test');
    await databaseFactory.setDatabasesPath(temp.path);
    SharedPreferences.setMockInitialValues({});
  });
  tearDown(() async {
    await temp.delete(recursive: true);
  });
  test(
    'installation identity persists and is not derived from OS build ID',
    () async {
      final prefs = await SharedPreferences.getInstance();
      final one = await loadInstallationDeviceId(prefs);
      expect(one, hasLength(64));
      expect(await loadInstallationDeviceId(prefs), one);
      SharedPreferences.setMockInitialValues({});
      expect(
        await loadInstallationDeviceId(await SharedPreferences.getInstance()),
        isNot(one),
      );
    },
  );
  test(
    'ownership path separates UID and installation, stale session fails closed',
    () async {
      String? uid = 'A';
      final a = AccountSession(
        uid: 'A',
        deviceId: 'installation-one',
        currentUid: () => uid,
      );
      final aStore = SQLiteStore.forAccount(a);
      final now = DateTime.now().millisecondsSinceEpoch;
      await aStore.insertEvent(
        RawEventInsert(
          timestamp: now,
          appId: 'a-only',
          category: 'productive',
          eventType: 'switch',
          durationMs: 1000,
        ),
      );
      final day = DateTime.now().toIso8601String().substring(0, 10);
      expect(await aStore.getEventsForDate(day), hasLength(1));
      uid = 'B';
      await expectLater(aStore.getEventsForDate(day), throwsStateError);
      final b = AccountSession(
        uid: 'B',
        deviceId: 'installation-one',
        currentUid: () => uid,
      );
      final bStore = SQLiteStore.forAccount(b);
      expect(await bStore.getEventsForDate(day), isEmpty);
      uid = 'A';
      a.revoke();
      final a2 = AccountSession(
        uid: 'A',
        deviceId: 'installation-one',
        currentUid: () => uid,
      );
      final a2Store = SQLiteStore.forAccount(a2);
      expect(await a2Store.getEventsForDate(day), hasLength(1));
      final other = SQLiteStore.forAccount(
        AccountSession(
          uid: 'A',
          deviceId: 'new-installation',
          currentUid: () => uid,
        ),
      );
      expect(await other.getEventsForDate(day), isEmpty);
      expect(a.isCurrent, isFalse);
      await aStore.close();
      await a2Store.close();
      await bStore.close();
      await other.close();
    },
  );
  test(
    'offline A, logout, B reconnect, then A returns: only A can replay A queue and legacy stays untouched',
    () async {
      String? uid = 'A';
      final writes = <String>[];
      final legacy = SQLiteStore();
      final p = payload('installation-one');
      PendingSyncRow queued() => PendingSyncRow(
        date: p.date,
        payload: jsonEncode(p.toFirestore()),
        retryCount: 0,
        nextRetryAt: 0,
        status: 'pending',
      );
      await legacy.enqueuePendingSync(queued());
      final a = AccountSession(
        uid: 'A',
        deviceId: p.deviceId,
        currentUid: () => uid,
      );
      final aStore = SQLiteStore.forAccount(a);
      await aStore.enqueuePendingSync(queued());
      final aEngine = SyncEngine(
        store: aStore,
        client: SessionTransport(a, writes, offline: true),
        resolveDeviceId: () async => a.deviceId,
      );
      await aEngine.syncNow();
      expect(writes, isEmpty);
      uid = null;
      a.revoke();
      aEngine.stop();
      uid = 'B';
      final b = AccountSession(
        uid: 'B',
        deviceId: p.deviceId,
        currentUid: () => uid,
      );
      final bStore = SQLiteStore.forAccount(b);
      final bEngine = SyncEngine(
        store: bStore,
        client: SessionTransport(b, writes),
        resolveDeviceId: () async => b.deviceId,
      );
      await bEngine.syncNow();
      expect(writes, isEmpty);
      expect(await bStore.getAllPendingSyncs(), isEmpty);
      uid = 'A';
      b.revoke();
      bEngine.stop();
      final comeback = AccountSession(
        uid: 'A',
        deviceId: p.deviceId,
        currentUid: () => uid,
      );
      final comebackStore = SQLiteStore.forAccount(comeback);
      await comebackStore.updatePendingSyncRetry(p.date, 1, nextRetryAt: 0);
      final retry = SyncEngine(
        store: comebackStore,
        client: SessionTransport(comeback, writes),
        resolveDeviceId: () async => comeback.deviceId,
      );
      await retry.syncNow();
      expect(writes, ['A/installation-one/2025-01-01']);
      expect(await comebackStore.getAllPendingSyncs(), isEmpty);
      expect(await legacy.getAllPendingSyncs(), hasLength(1));
      retry.stop();
      await aStore.close();
      await bStore.close();
      await comebackStore.close();
      await legacy.close();
    },
  );
  test(
    'late native event is rejected at account transition and pre-session events excluded',
    () {
      String? uid = 'A';
      final account = AccountSession(
        uid: 'A',
        deviceId: 'id',
        currentUid: () => uid,
        startedAtMs: 1000,
      );
      expect(
        account.acceptsCapturedInterval(timestamp: 1100, durationMs: 200),
        isFalse,
      );
      expect(
        account.acceptsCapturedInterval(timestamp: 1200, durationMs: 200),
        isTrue,
      );
      uid = 'B';
      expect(
        account.acceptsCapturedInterval(timestamp: 1500, durationMs: 0),
        isFalse,
      );
    },
  );
  test(
    'actual Firestore client rejects mismatched UID, installation and revoked lease before accessing SDK',
    () async {
      final auth = FakeAuth()..currentUser = FakeUser('A');
      final firestore = GuardedFirestore();
      final session = AccountSession(
        uid: 'A',
        deviceId: 'device-A',
        currentUid: () => 'A',
      );
      final client = FirestoreClient(
        session: session,
        auth: auth,
        firestore: firestore,
      );
      expect(client.isAuthenticated, isTrue);
      await expectLater(
        client.writePhoneMetrics(payload('device-B')),
        throwsStateError,
      );
      auth.currentUser = FakeUser('B');
      expect(client.isAuthenticated, isFalse);
      await expectLater(
        client.writePhoneMetrics(payload('device-A')),
        throwsStateError,
      );
      await expectLater(
        client.registerDevice(
          deviceId: 'device-A',
          platform: 'android',
          displayName: 'phone',
        ),
        throwsStateError,
      );
      await expectLater(
        client.updateDeviceLastSeen('device-A'),
        throwsStateError,
      );
      expect(await client.getUserConfig(), isNull);
      expect((await client.streamDerivedDay('2025-01-01').first).data, isNull);
      auth.currentUser = FakeUser('A');
      session.revoke();
      await expectLater(
        client.writePhoneMetrics(payload('device-A')),
        throwsStateError,
      );
      expect(firestore.collectionCalls, 0);
    },
  );

  test(
    'in-flight A upload acknowledgement cannot modify retired outbox after B login',
    () async {
      String? uid = 'A';
      final a = AccountSession(
        uid: 'A',
        deviceId: 'device',
        currentUid: () => uid,
      );
      final aStore = SQLiteStore.forAccount(a);
      final p = payload('device');
      await aStore.enqueuePendingSync(
        PendingSyncRow(
          date: p.date,
          payload: jsonEncode(p.toFirestore()),
          retryCount: 0,
          nextRetryAt: 0,
          status: 'pending',
        ),
      );
      final writes = <String>[];
      final transport = DelayedTransport(a, writes);
      final aEngine = SyncEngine(store: aStore, client: transport);
      final inFlight = aEngine.syncNow();
      await transport.entered.future;
      uid = 'B';
      a.revoke();
      aEngine.stop();
      final b = AccountSession(
        uid: 'B',
        deviceId: 'device',
        currentUid: () => uid,
      );
      final bStore = SQLiteStore.forAccount(b);
      final bEngine = SyncEngine(
        store: bStore,
        client: SessionTransport(b, writes),
      );
      await bEngine.syncNow();
      transport.release.complete();
      await inFlight;
      expect(await bStore.getAllPendingSyncs(), isEmpty);
      expect(writes, ['A/device/2025-01-01']);
      uid = 'A';
      final returning = SQLiteStore.forAccount(
        AccountSession(uid: 'A', deviceId: 'device', currentUid: () => uid),
      );
      expect(await returning.getAllPendingSyncs(), hasLength(1));
      bEngine.stop();
      await aStore.close();
      await bStore.close();
      await returning.close();
    },
  );

  test(
    'capture controller discards delayed native batch after account change',
    () async {
      String? uid = 'A';
      final a = AccountSession(
        uid: 'A',
        deviceId: 'device',
        currentUid: () => uid,
      );
      final store = SQLiteStore.forAccount(a);
      final bridge = ControlledCapture();
      final capture = AndroidAccountCapture(
        session: a,
        store: store,
        collector: bridge,
      );
      final started = capture.start();
      await bridge.entered.future;
      expect(bridge.started, [a.token]);
      uid = 'B';
      a.revoke();
      await capture.stop();
      bridge.pending.complete([event(a.startedAtMs + 500)]);
      await started;
      expect(bridge.ended, [a.token]);
      expect(bridge.acknowledged, isEmpty);
      final bStore = SQLiteStore.forAccount(
        AccountSession(uid: 'B', deviceId: 'device', currentUid: () => uid),
      );
      final day = DateTime.now().toIso8601String().substring(0, 10);
      expect(await bStore.getEventsForDate(day), isEmpty);
      uid = 'A';
      final returning = SQLiteStore.forAccount(
        AccountSession(uid: 'A', deviceId: 'device', currentUid: () => uid),
      );
      expect(await returning.getEventsForDate(day), isEmpty);
      await store.close();
      await bStore.close();
      await returning.close();
    },
  );

  test(
    'capture controller persists only intervals inside owning session',
    () async {
      final a = AccountSession(
        uid: 'A',
        deviceId: 'device',
        currentUid: () => 'A',
        startedAtMs: DateTime.now().millisecondsSinceEpoch - 1000,
      );
      final store = SQLiteStore.forAccount(a);
      final bridge = ControlledCapture();
      final capture = AndroidAccountCapture(
        session: a,
        store: store,
        collector: bridge,
      );
      final started = capture.start();
      await bridge.entered.future;
      bridge.pending.complete([
        event(a.startedAtMs + 100, durationMs: 200),
        event(a.startedAtMs + 200, durationMs: 100),
      ]);
      await started;
      final day = DateTime.now().toIso8601String().substring(0, 10);
      expect(await store.getEventsForDate(day), hasLength(1));
      expect(bridge.acknowledged, ['${a.startedAtMs + 200}']);
      await capture.stop();
      await store.close();
    },
  );

  test('signed-out databases are empty and independent', () async {
    final one = SQLiteStore.signedOut();
    final two = SQLiteStore.signedOut();
    final now = DateTime.now();
    await one.insertEvent(
      RawEventInsert(
        timestamp: now.millisecondsSinceEpoch,
        appId: 'private',
        category: 'productive',
        eventType: 'switch',
        durationMs: 1,
      ),
    );
    final day = now.toIso8601String().substring(0, 10);
    expect(await two.getEventsForDate(day), isEmpty);
    await one.close();
    expect(await two.getEventsForDate(day), isEmpty);
    await two.close();
  });
  test(
    'actual Firestore client writes the bound UID and date required for a fresh session document',
    () async {
      final auth = FakeAuth()..currentUser = FakeUser('A');
      final firestore = RecordingFirestore();
      final session = AccountSession(
        uid: 'A',
        deviceId: 'device-A',
        currentUid: () => 'A',
      );
      final client = FirestoreClient(
        session: session,
        auth: auth,
        firestore: firestore,
      );
      final p = payload('device-A');
      await client.writePhoneMetrics(p);
      expect(firestore.writtenPath, 'users/A/sessions/2025-01-01');
      expect(firestore.writtenData, {
        'userId': 'A',
        'date': p.date,
        'updatedAt': isA<FieldValue>(),
        // Legacy mirror retained for backward compatibility…
        'phoneMetrics': p.toFirestore(),
        // …plus the Phase 3D.5 device-scoped authoritative entry. Each
        // installation writes only its own key, so two phones on one
        // account no longer overwrite each other's summary.
        'phoneMetricsByDevice': {'device-A': p.toFirestore()},
      });
      expect(
        firestore.writtenOptions?.mergeFields,
        unorderedEquals([
          FieldPath(const ['userId']),
          FieldPath(const ['date']),
          FieldPath(const ['updatedAt']),
          FieldPath(const ['phoneMetrics']),
          FieldPath(const ['phoneMetricsByDevice', 'device-A']),
        ]),
      );
    },
  );

  test(
    'stale replayed snapshot never regresses a newer stored summary',
    () async {
      final auth = FakeAuth()..currentUser = FakeUser('A');
      final session = AccountSession(
        uid: 'A',
        deviceId: 'device-A',
        currentUid: () => 'A',
      );
      final firestore = RecordingFirestore()
        ..existingDocument = {
          'phoneMetricsByDevice': {
            'device-A': payload(
              'device-A',
              lastUpdated: '2025-01-01T09:00:00Z',
            ).toFirestore(),
          },
        };
      final client = FirestoreClient(
        session: session,
        auth: auth,
        firestore: firestore,
      );

      // Older replay (08:00Z) against stored 09:00Z → skipped entirely.
      await client.writePhoneMetrics(
        payload('device-A', lastUpdated: '2025-01-01T08:00:00Z'),
      );
      expect(firestore.writtenData, isNull);

      // Equal timestamp → idempotent replacement proceeds.
      await client.writePhoneMetrics(
        payload('device-A', lastUpdated: '2025-01-01T09:00:00Z'),
      );
      expect(firestore.writtenData, isNotNull);

      // Newer snapshot (10:00Z) → proceeds and would overwrite.
      firestore.writtenData = null;
      await client.writePhoneMetrics(
        payload('device-A', lastUpdated: '2025-01-01T10:00:00Z'),
      );
      expect(firestore.writtenData, isNotNull);

      // A newer same-device legacy mirror must be migrated into its missing slot.
      firestore.writtenData = null;
      firestore.existingDocument = {
        'phoneMetrics': payload(
          'device-A',
          lastUpdated: '2025-01-01T11:00:00Z',
        ).toFirestore(),
      };
      await client.writePhoneMetrics(
        payload('device-A', lastUpdated: '2025-01-01T10:00:00Z'),
      );
      final mapped = firestore.writtenData?['phoneMetricsByDevice'] as Map?;
      final migrated = mapped?['device-A'] as Map?;
      expect(migrated?['lastUpdated'], '2025-01-01T11:00:00Z');
      expect(firestore.writtenData?.containsKey('phoneMetrics'), isFalse);
    },
  );

  test(
    'pickup-only activity is persisted and uploaded under its owner',
    () async {
      final a = AccountSession(
        uid: 'A',
        deviceId: 'device',
        currentUid: () => 'A',
      );
      final store = SQLiteStore.forAccount(a);
      await store.insertEvent(
        RawEventInsert(
          timestamp: DateTime.now().millisecondsSinceEpoch,
          appId: 'pickup',
          category: 'tools',
          eventType: 'pickup',
          durationMs: 0,
        ),
      );
      final writes = <String>[];
      final engine = SyncEngine(
        store: store,
        client: SessionTransport(a, writes),
      );
      await engine.syncNow();
      expect(writes, hasLength(1));
      final day = DateTime.now().toIso8601String().substring(0, 10);
      expect((await store.getDailyMetrics(day))?.totalPickups, 1);
      engine.stop();
      await store.close();
    },
  );
  test(
    'outbox rejects an incorrectly scoped installation payload without uploading it',
    () async {
      final a = AccountSession(
        uid: 'A',
        deviceId: 'owner-device',
        currentUid: () => 'A',
      );
      final store = SQLiteStore.forAccount(a);
      final wrong = payload('other-device');
      await store.enqueuePendingSync(
        PendingSyncRow(
          date: wrong.date,
          payload: jsonEncode(wrong.toFirestore()),
          retryCount: 0,
          nextRetryAt: 0,
          status: 'pending',
        ),
      );
      final writes = <String>[];
      final engine = SyncEngine(
        store: store,
        client: SessionTransport(a, writes),
      );
      await engine.syncNow();
      expect(writes, isEmpty);
      final rows = await store.getAllPendingSyncs();
      expect(rows.single.retryCount, 1);
      engine.stop();
      await store.close();
    },
  );
  test(
    'AuthProvider hides the authenticated owner immediately while native SDK sign-out is pending',
    () async {
      final fakeAuth = DelayedAuth()..currentUser = FakeUser('A');
      final provider = AuthProvider(
        auth: fakeAuth,
        googleSignIn: StubGoogleSignIn(),
      );
      fakeAuth.events.add(fakeAuth.currentUser);
      await Future<void>.delayed(Duration.zero);
      expect(provider.isAuthenticated, isTrue);
      final account = AccountSession(
        uid: 'A',
        deviceId: 'device-A',
        currentUid: () =>
            provider.isAuthenticated ? provider.currentUser?.uid : null,
      );
      final logout = provider.signOut();
      expect(provider.isSigningOut, isTrue);
      expect(provider.isAuthenticated, isFalse);
      expect(account.isCurrent, isFalse);
      expect(fakeAuth.currentUser?.uid, 'A'); // SDK has not completed yet.
      await expectLater(provider.signInWithGoogle(), throwsStateError);
      fakeAuth.release.complete();
      await logout;
      expect(provider.isSigningOut, isFalse);
      expect(provider.isAuthenticated, isFalse);
      provider.dispose();
      await fakeAuth.events.close();
    },
  );
}
