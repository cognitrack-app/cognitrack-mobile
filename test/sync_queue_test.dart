import 'dart:convert';

import 'package:cognitrack_mobile/core/cognitive_engine/models.dart';
import 'package:cognitrack_mobile/core/database/sqlite_store.dart';
import 'package:cognitrack_mobile/core/sync/firestore_client.dart';
import 'package:cognitrack_mobile/core/sync/sync_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class RecordingClient implements FirestoreClient {
  bool fail = false;
  int attempts = 0;
  Future<void> Function(PhoneSyncPayload)? beforeWrite;
  final delivered = <PhoneSyncPayload>[];
  @override
  bool get isAuthenticated => true;
  @override
  Future<void> writePhoneMetrics(PhoneSyncPayload payload) async {
    attempts++;
    await beforeWrite?.call(payload);
    if (fail) throw StateError('offline');
    delivered.add(payload);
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
  late RecordingClient client;
  late SyncEngine engine;
  const date = '2024-12-01';
  final payload = PhoneSyncPayload(
    date: date,
    deviceId: 'test-device',
    platform: 'android',
    cognitiveDebt: 12,
    cognitiveLoadPct: 20,
    wmCapacityRemaining: 80,
    residueAtEOD: 0.1,
    totalScreenTime: 2,
    totalSwitches: 3,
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
    lastUpdated: '2024-12-01T10:00:00Z',
    timezone: 'Europe/Copenhagen',
    schemaVersion: 2,
    breakEvents: const [
      BreakEvent(
        startTime: '2024-12-01T10:00:00Z',
        endTime: '2024-12-01T10:10:00Z',
        activityType: 'IDLE',
        durationMinutes: 10,
        debtBefore: 12,
        debtAfter: 10,
        ptsRecovered: 2,
        efficiencyPct: 17,
      ),
    ],
  );
  Future<void> enqueue(String data) => store.enqueuePendingSync(
    PendingSyncRow(
      date: date,
      payload: data,
      retryCount: 0,
      nextRetryAt: 0,
      status: 'pending',
    ),
  );
  setUp(() async {
    store = SQLiteStore(
      dbName: 'queue_${DateTime.now().microsecondsSinceEpoch}.db',
    );
    client = RecordingClient();
    engine = SyncEngine(
      store: store,
      client: client,
      resolveDeviceId: () async => 'test-device',
    );
  });
  tearDown(() async {
    engine.stop();
    await store.close();
  });
  test(
    'fresh payload is durable before transport and removed only on acknowledgement',
    () async {
      final today = DateFormat('yyyy-MM-dd').format(DateTime.now());
      await store.insertEvent(
        RawEventInsert(
          timestamp: DateTime.now().millisecondsSinceEpoch,
          appId: 'manual.focus',
          category: 'productive',
          eventType: 'switch',
          durationMs: 60000,
        ),
      );
      client.beforeWrite = (sent) async {
        final row = (await store.getPendingSyncForDate(today))!;
        expect(jsonDecode(row.payload), sent.toFirestore());
        expect((await store.getDailyMetrics(today))!.synced, 0);
      };
      await engine.syncNow();
      expect(client.delivered.single.totalSwitches, 1);
    expect(client.delivered.single.categoryBreakdown.productive, 100);
      expect(client.delivered.single.totalScreenTime, closeTo(1 / 60, 0.00001));
      expect(await store.getPendingSyncForDate(today), isNull);
      expect((await store.getDailyMetrics(today))!.synced, 1);
    },
  );
  test(
    'new same-day activity updates queued snapshot without bypassing backoff',
    () async {
      final today = DateFormat('yyyy-MM-dd').format(DateTime.now());
      Future<void> event() => store.insertEvent(
        RawEventInsert(
          timestamp: DateTime.now().millisecondsSinceEpoch,
          appId: 'manual.focus',
          category: 'productive',
          eventType: 'switch',
          durationMs: 60000,
        ),
      );
      await event();
      client.fail = true;
      await engine.syncNow();
      final initial = (await store.getPendingSyncForDate(today))!;
      await store.updatePendingSyncRetry(
        today,
        initial.retryCount,
        nextRetryAt: DateTime.now().millisecondsSinceEpoch + 60000,
      );
      await event();
      client.fail = false;
      await engine.syncNow();
      final latest = (await store.getPendingSyncForDate(today))!;
      expect(client.attempts, 1);
      expect(
        PhoneSyncPayload.fromFirestore(
          Map<String, dynamic>.from(jsonDecode(latest.payload) as Map),
        ).totalSwitches,
        2,
      );
      expect(latest.retryCount, initial.retryCount);
      await store.updatePendingSyncRetry(
        today,
        latest.retryCount,
        nextRetryAt: 0,
      );
      await engine.syncNow();
      expect(client.delivered.single.totalSwitches, 2);
      expect(await store.getPendingSyncForDate(today), isNull);
    },
  );
  test(
    'acknowledging a prior snapshot preserves a newer pending payload',
    () async {
      final today = DateFormat('yyyy-MM-dd').format(DateTime.now());
      await store.insertEvent(
        RawEventInsert(
          timestamp: DateTime.now().millisecondsSinceEpoch,
          appId: 'manual.focus',
          category: 'productive',
          eventType: 'switch',
          durationMs: 60000,
        ),
      );
      client.beforeWrite = (sent) async {
        final newer = sent.toFirestore()..['totalSwitches'] = 2;
        await store.updatePendingSyncPayload(today, jsonEncode(newer));
      };
      await engine.syncNow();
      expect(client.delivered, hasLength(1));
      final retained = (await store.getPendingSyncForDate(today))!;
      expect(
        PhoneSyncPayload.fromFirestore(
          Map<String, dynamic>.from(jsonDecode(retained.payload) as Map),
        ).totalSwitches,
        2,
      );
      expect((await store.getDailyMetrics(today))!.synced, 0);
    },
  );
  test('ready legacy historical queue flushes without relabeling its model', () async {
    await enqueue(jsonEncode(payload.toFirestore()));
    await engine.syncNow();
    expect(client.delivered.single.toFirestore(), payload.toFirestore());
    expect(client.delivered.single.cognitiveModelVersion, isNull);
    expect(await store.getAllPendingSyncs(), isEmpty);
  });
  test('failed upload retains the exact payload and schedules retry', () async {
    final serialized = jsonEncode(payload.toFirestore());
    await enqueue(serialized);
    client.fail = true;
    await engine.syncNow();
    final row = (await store.getAllPendingSyncs()).single;
    expect(row.payload, serialized);
    expect(row.retryCount, 1);
    expect(row.nextRetryAt, greaterThan(0));
    expect(client.attempts, 1);
    client.fail = false;
    await store.updatePendingSyncRetry(date, row.retryCount, nextRetryAt: 0);
    await engine.syncNow();
    expect(client.delivered.single.toFirestore(), payload.toFirestore());
    expect(await store.getAllPendingSyncs(), isEmpty);
  });
  test(
    'malformed or timezone-less payload is retained without upload',
    () async {
      await enqueue(jsonEncode(payload.toFirestore()..remove('timezone')));
      await engine.syncNow();
      expect(client.attempts, 0);
      expect((await store.getAllPendingSyncs()).single.payload, isNotEmpty);
    },
  );
  test(
    'demo sync and device registration do not access the transport',
    () async {
      final demo = SyncEngine(store: store, client: client, isDemo: true);
      await enqueue(jsonEncode(payload.toFirestore()));
      demo.start();
      await demo.syncNow();
      await demo.registerDevice();
      demo.stop();
      expect(client.attempts, 0);
      expect(await store.getAllPendingSyncs(), hasLength(1));
    },
  );
}
