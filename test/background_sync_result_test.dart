/// Phase 3D.6 — honest background-sync result contract.
///
/// Verifies that SyncEngine.syncNow() reports a real outcome and that the
/// iOS BGAppRefresh bridge translates it faithfully: the previous contract
/// (void + "no exception means success") let failures masquerade as
/// successful background tasks.
library;

import 'dart:async';
import 'dart:convert';

import 'package:cognitrack_mobile/core/cognitive_engine/models.dart';
import 'package:cognitrack_mobile/core/database/sqlite_store.dart';
import 'package:cognitrack_mobile/core/sync/firestore_client.dart';
import 'package:cognitrack_mobile/core/sync/sync_engine.dart';
import 'package:cognitrack_mobile/platform/ios/background_sync.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'account_isolation_test.dart' show payload;

class _FakeClient implements FirestoreClient {
  _FakeClient({
    this.authenticated = true,
    this.failUpload = false,
    this.failDates = const {},
  });

  final bool authenticated;
  final bool failUpload;
  final Set<String> failDates;
  final delivered = <String>[];

  @override
  bool get isAuthenticated => authenticated;

  @override
  Future<void> writePhoneMetrics(PhoneSyncPayload payload) async {
    if (failUpload || failDates.contains(payload.date)) {
      throw StateError('offline');
    }
    delivered.add(payload.date);
  }

  @override
  Future<void> updateDeviceLastSeen(String deviceId) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late SQLiteStore store;

  SQLiteStore freshStore() =>
      SQLiteStore(dbName: 'bg_${DateTime.now().microsecondsSinceEpoch}.db');

  Future<void> insertSwitchEvent() async {
    await store.insertEvent(
      RawEventInsert(
        timestamp: DateTime.now().millisecondsSinceEpoch,
        appId: 'com.test.app',
        category: 'productive',
        eventType: 'switch',
        durationMs: 60000,
      ),
    );
  }

  tearDown(() async {
    IOSBackgroundSync.dispose();
    await store.close();
  });

  group('SyncEngine.syncNow result contract', () {
    test('demo mode → skippedDemo (never touches transport)', () async {
      store = freshStore();
      final engine = SyncEngine(
        store: store,
        client: _FakeClient(),
        isDemo: true,
      );
      expect(await engine.syncNow(), SyncResult.skippedDemo);
      engine.stop();
    });

    test('no authenticated session → unauthenticated', () async {
      store = freshStore();
      final engine = SyncEngine(
        store: store,
        client: _FakeClient(authenticated: false),
      );
      expect(await engine.syncNow(), SyncResult.unauthenticated);
      engine.stop();
    });

    test('successful delivery → synced', () async {
      store = freshStore();
      final client = _FakeClient();
      final engine = SyncEngine(
        store: store,
        client: client,
        resolveDeviceId: () async => 'test-device',
      );
      await insertSwitchEvent();
      expect(await engine.syncNow(), SyncResult.synced);
      expect(client.delivered, hasLength(1));
      engine.stop();
    });

    test(
      'upload failure with local snapshot → queuedForRetry, row retained',
      () async {
        store = freshStore();
        final client = _FakeClient(failUpload: true);
        final engine = SyncEngine(
          store: store,
          client: client,
          resolveDeviceId: () async => 'test-device',
        );
        await insertSwitchEvent();
        expect(await engine.syncNow(), SyncResult.queuedForRetry);
        // The durable outbox must retain the snapshot for later retry.
        final today = DateTime.now().toIso8601String().split('T').first;
        expect(await store.getPendingSyncForDate(today), isNotNull);
        engine.stop();
      },
    );

    test('partial delivery still reports a retained failed upload', () async {
      store = freshStore();
      final client = _FakeClient(failDates: {'2025-01-01'});
      final engine = SyncEngine(
        store: store,
        client: client,
        resolveDeviceId: () async => 'test-device',
      );
      addTearDown(engine.stop);
      for (final date in ['2025-01-01', '2025-01-02']) {
        final map = payload('test-device').toFirestore()..['date'] = date;
        await store.enqueuePendingSync(
          PendingSyncRow(
            date: date,
            payload: jsonEncode(map),
            retryCount: 0,
            nextRetryAt: 0,
            status: 'pending',
          ),
        );
      }
      expect(await engine.syncNow(), SyncResult.queuedForRetry);
      expect(client.delivered, ['2025-01-02']);
      expect(await store.getPendingSyncForDate('2025-01-01'), isNotNull);
    });

    test('resuming iOS triggers an authenticated sync', () async {
      store = freshStore();
      final engine = SyncEngine(
        store: store,
        client: _FakeClient(),
        isAndroid: false,
        resolveDeviceId: () async => 'test-device',
      );
      addTearDown(engine.stop);
      final finished = engine.metricsStream.firstWhere(
        (m) => !m.isSyncing && m.lastSyncAttemptAt != null,
      );
      engine.didChangeAppLifecycleState(AppLifecycleState.resumed);
      final result = await finished.timeout(const Duration(seconds: 2));
      expect(result.totalSyncsToday, 1);
    });

    test('no activity and empty queue → synced (honest no-op)', () async {
      store = freshStore();
      final engine = SyncEngine(
        store: store,
        client: _FakeClient(),
        resolveDeviceId: () async => 'test-device',
      );
      expect(await engine.syncNow(), SyncResult.synced);
      engine.stop();
    });
  });

  group('IOSBackgroundSync channel contract', () {
    const codec = StandardMethodCodec();

    Future<Object?> invokeNative(String method) {
      final completer = Completer<Object?>();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            'com.cognitrack/sync',
            codec.encodeMethodCall(MethodCall(method)),
            (data) {
              try {
                completer.complete(
                  data == null ? null : codec.decodeEnvelope(data),
                );
              } catch (e) {
                completer.completeError(e);
              }
            },
          );
      return completer.future;
    }

    test('demo engine → returns skippedDemo (task completes)', () async {
      store = freshStore();
      IOSBackgroundSync.initialize(
        SyncEngine(store: store, client: _FakeClient(), isDemo: true),
      );
      expect(await invokeNative('triggerBackgroundSync'), 'skippedDemo');
    });

    test('live engine with failing upload → returns queuedForRetry', () async {
      store = freshStore();
      IOSBackgroundSync.initialize(
        SyncEngine(
          store: store,
          client: _FakeClient(failUpload: true),
          resolveDeviceId: () async => 'test-device',
        ),
      );
      await insertSwitchEvent();
      expect(await invokeNative('triggerBackgroundSync'), 'queuedForRetry');
    });

    test(
      'handler absent (no engine) → null reply; native maps to failure',
      () async {
        // With no handler registered the channel answers method-not-implemented,
        // which arrives as null. AppDelegate maps a non-String result to
        // finish(false) — the BG task is NOT counted as a successful sync.
        // (The 'unavailable' PlatformException in the handler is defense in
        // depth for an engine-less registered handler, unreachable via the
        // public API.)
        IOSBackgroundSync.dispose();
        expect(await invokeNative('triggerBackgroundSync'), isNull);
      },
    );

    test('unknown method → null (no crash)', () async {
      store = freshStore();
      IOSBackgroundSync.initialize(
        SyncEngine(store: store, client: _FakeClient(), isDemo: true),
      );
      expect(await invokeNative('someOtherMethod'), isNull);
    });
  });
}
