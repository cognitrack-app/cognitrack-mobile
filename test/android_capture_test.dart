import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:cognitrack_mobile/core/account/account_session.dart';
import 'package:cognitrack_mobile/core/cognitive_engine/models.dart';
import 'package:cognitrack_mobile/core/database/sqlite_store.dart';
import 'package:cognitrack_mobile/core/sync/sync_engine.dart';
import 'package:cognitrack_mobile/core/providers/recovery_provider.dart';
import 'package:cognitrack_mobile/platform/android/account_capture.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'sync_queue_test.dart' show RecordingClient;

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const channel = MethodChannel('com.cognitrack/usage_stats');
  final today = DateTime.now();
  final midnight = DateTime(today.year, today.month, today.day);
  final day = midnight.toIso8601String().substring(0, 10);
  final yesterday = DateTime(
    today.year,
    today.month,
    today.day - 1,
  ).toIso8601String().substring(0, 10);
  final start = midnight.millisecondsSinceEpoch;
  late Directory temp;
  late SQLiteStore store;
  late AccountSession session;
  late AndroidAccountCapture capture;
  late SyncEngine sync;
  late RecordingClient writer;
  late List<Map<String, Object>> queue;
  late List<String> acks;
  late bool permission;
  late bool failAck;
  Future<void> Function()? onRead;
  Future<void> Function()? onAck;
  Map<String, Object> row(
    String id,
    String type,
    int end,
    int duration, [
    String pkg = 'com.android.chrome',
  ]) => {
    'eventId': id,
    'packageName': pkg,
    'timestamp': start + end,
    'durationMs': duration,
    'eventType': type,
  };

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('usage-');
    await databaseFactory.setDatabasesPath(temp.path);
    session = AccountSession(
      uid: 'A',
      deviceId: 'phone',
      currentUid: () => 'A',
      startedAtMs: start - 3600000,
    );
    store = SQLiteStore.forAccount(session);
    capture = AndroidAccountCapture(session: session, store: store);
    writer = RecordingClient();
    sync = SyncEngine(
      store: store,
      client: writer,
      isAndroid: true,
      resolveDeviceId: () async => 'phone',
      beforeSync: capture.drain,
    );
    queue = [];
    acks = [];
    permission = true;
    failAck = false;
    onRead = null;
    onAck = null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'hasPermission':
          return permission;
        case 'timeZoneId':
          return 'Europe/Copenhagen';
        case 'beginAccountCapture':
        case 'endAccountCapture':
          return null;
        case 'drainAccountEvents':
          await onRead?.call();
          return List.of(queue);
        case 'ackAccountEvents':
          await onAck?.call();
          final id = (call.arguments as Map)['throughId'] as String;
          acks.add(id);
          if (failAck) throw PlatformException(code: 'ACK_FAILED');
          queue.removeRange(0, queue.indexWhere((e) => e['eventId'] == id) + 1);
          return null;
        default:
          throw MissingPluginException();
      }
    });
  });
  tearDown(() async {
    sync.stop();
    await capture.stop();
    await store.close();
    messenger.setMockMethodCallHandler(channel, null);
    await temp.delete(recursive: true);
  });

  test(
    'active app time and categories survive the channel, SQL and offline retry without a false break',
    () async {
      queue.addAll([
        row('a', 'active', 30000, 30000),
        row('b', 'active', 60000, 30000),
        row('c', 'switch', 60000, 0, 'com.instagram.android'),
        row('d', 'active', 120000, 60000, 'com.instagram.android'),
        row('e', 'break', 480000, 360000, 'cognitrack_locked'),
        row('f', 'pickup', 480000, 0, 'cognitrack_pickup'),
      ]);
      await capture.start();
      writer.fail = true;
      await sync.syncNow();
      final pending = (await store.getPendingSyncForDate(day))!;
      final p = PhoneSyncPayload.fromFirestore(jsonDecode(pending.payload));
      expect(p.totalScreenTime, closeTo(120000 / 3600000, 1e-10));
      expect(p.totalSwitches, 1);
      expect(p.cognitiveModelVersion, '4c.1');
      expect(p.totalPickups, 1);
      expect(p.switchVelocityPeak, 0.2);
      expect(p.categoryBreakdown.tools, 50);
      expect(p.categoryBreakdown.social, 50);
      expect(p.breakEvents.single.durationMinutes, 6);
      expect(
        p.breakEvents.single.startTime,
        DateTime.fromMillisecondsSinceEpoch(
          start + 120000,
        ).toUtc().toIso8601String(),
      );
      expect(pending.payload, isNot(contains('instagram')));
      expect(pending.payload, isNot(contains('eventId')));
      await store.updatePendingSyncRetry(day, 1, nextRetryAt: 0);
      writer.fail = false;
      await sync.syncNow();
      expect(writer.delivered.single.totalSwitches, 1);
      expect(writer.delivered.single.cognitiveModelVersion, '4c.1');
      expect(await store.getPendingSyncForDate(day), isNull);
    },
  );
  test(
    'commit precedes acknowledgement and a lost acknowledgement is idempotent',
    () async {
      queue.addAll([row('1', 'switch', 1000, 0), row('2', 'pickup', 1000, 0)]);
      final counts = <int>[];
      onAck = () async {
        counts.add((await store.getEventsForDate(day)).length);
      };
      failAck = true;
      await capture.start();
      failAck = false;
      await capture.drain();
      expect((await store.getEventsForDate(day)).length, 2);
      expect(acks, ['2', '2']);
      expect(counts, [2, 2]);
      expect(queue, isEmpty);
    },
  );
  test(
    'a later event appended during acknowledgement is not dropped',
    () async {
      queue.add(row('1', 'pickup', 1000, 0));
      onAck = () async {
        onAck = null;
        queue.add(row('2', 'switch', 1500, 0));
      };
      await capture.start();
      await capture.drain();
      expect(
        (await store.getEventsForDate(day)).map((e) => e.eventType.value),
        ['pickup', 'switch'],
      );
    },
  );
  test(
    'subsecond active-only day is recorded without adding a switch or debt',
    () async {
      queue.add(row('s', 'active', 500, 500));
      await capture.start();
      await sync.syncNow();
      final p = writer.delivered.single;
      expect(p.totalSwitches, 0);
      expect(p.totalScreenTime, closeTo(500 / 3600000, 1e-10));
      expect(p.cognitiveDebt, 0);
      expect(p.categoryBreakdown.tools, 100);
    },
  );
  test(
    'midnight splits active time and republishes only the affected previous day',
    () async {
      queue.add(row('over', 'active', 20000, 30000));
      await capture.start();
      await sync.syncNow();
      final byDate = {for (final p in writer.delivered) p.date: p};
      expect(byDate.keys, unorderedEquals([yesterday, day]));
      expect(
        byDate[yesterday]!.totalScreenTime,
        closeTo(10000 / 3600000, 1e-10),
      );
      expect(byDate[day]!.totalScreenTime, closeTo(20000 / 3600000, 1e-10));
      await sync.syncNow();
      expect(writer.delivered.where((p) => p.date == yesterday), hasLength(1));
    },
  );
  test(
    'revocation stops native pickup import and the existing grant cannot be drained',
    () async {
      await capture.start();
      permission = false;
      queue.add(row('x', 'pickup', 100, 0));
      await capture.drain();
      expect(await store.getEventsForDate(day), isEmpty);
      expect(acks, isEmpty);
    },
  );
  test(
    'sync joins a native read already in flight and sees its committed events',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      onRead = () async {
        if (!entered.isCompleted) entered.complete();
        await release.future;
      };
      queue.add(row('1', 'switch', 100, 0));
      final starting = capture.start();
      await entered.future;
      final syncing = sync.syncNow();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      release.complete();
      await Future.wait([starting, syncing]);
      expect(writer.delivered.single.totalSwitches, 1);
      expect(acks, ['1']);
    },
  );
  test('unknown native event kinds do not become recovery or usage', () async {
    queue.add(row('unknown', 'unrecognized', 30000, 30000));
    await capture.start();
    expect(await store.getEventsForDate(day), isEmpty);
    expect(acks, isEmpty);
  });

  test(
    'phone payload keeps exact milliseconds and 24 switch counts across queue serialization',
    () async {
      queue.addAll([
        row('1', 'active', 12123, 12123),
        row('2', 'switch', 12123, 0),
        row('3', 'switch', 3600001, 0),
      ]);
      await capture.start();
      await sync.syncNow();
      final json = writer.delivered.single.toFirestore();
      expect(json['totalTimeMs'], 12123);
      expect(json['hourlySwitches'], [1, 1, ...List.filled(22, 0)]);
      expect(json['timezone'], 'Europe/Copenhagen');
      expect(json['platform'], 'android');
    },
  );
  test(
    'an app exit never becomes a recovery session or a breathwork label',
    () async {
      await store.insertEvent(
        RawEventInsert(
          timestamp: start + 10,
          appId: 'android.chrome',
          category: 'tools',
          eventType: 'idle',
          durationMs: 600000,
        ),
      );
      queue.addAll([
        for (int i = 1; i <= 8; i++) row('s$i', 'switch', 100 * i, 0),
        row('locked', 'break', 370000, 360000, 'cognitrack_locked'),
      ]);
      await capture.start();
      await sync.syncNow();
      final provider = RecoveryProvider(store: store);
      addTearDown(provider.dispose);
      await provider.load();
      expect(provider.todayBreaks, hasLength(1));
      expect(
        provider.breakQualityReport.single.breakType,
        'Screen locked or off',
      );
    },
  );
  test(
    'lost acknowledgement does not republish a previously queued historical day',
    () async {
      failAck = true;
      queue.add(row('early', 'active', -1000, 2000));
      await capture.start();
      await sync.syncNow();
      failAck = false;
      await sync.syncNow();
      expect(writer.delivered.where((p) => p.date == yesterday), hasLength(1));
    },
  );
  test(
    'SQLite abort during ingestion retains the native prefix and rolls back all inserts',
    () async {
      final path = '${temp.path}/${session.databaseName}';
      await store.getEventsForDate(day);
      final db = await openDatabase(path, singleInstance: false);
      await db.execute(
        "CREATE TRIGGER simulate_full BEFORE INSERT ON app_events WHEN NEW.eventType='pickup' BEGIN SELECT RAISE(ABORT, 'disk full'); END",
      );
      queue.addAll([row('a', 'switch', 1000, 0), row('b', 'pickup', 2000, 0)]);
      await capture.start();
      expect(acks, isEmpty);
      expect(await store.getEventsForDate(day), isEmpty);
      await db.execute('DROP TRIGGER simulate_full');
      await db.close();
      await capture.drain();
      expect(acks, ['b']);
      expect(await store.getEventsForDate(day), hasLength(2));
    },
  );
  test(
    'a version 1 database upgrades without losing old switches or an existing outbox',
    () async {
      final db = await openDatabase(
        '${temp.path}/${session.databaseName}',
        version: 1,
        onCreate: (db, _) async {
          await db.execute(
            'CREATE TABLE app_events(id INTEGER PRIMARY KEY AUTOINCREMENT, timestamp INTEGER, appId TEXT, category TEXT, eventType TEXT, durationMs INTEGER, deviceType TEXT)',
          );
          await db.execute(
            'CREATE TABLE pending_sync(date TEXT PRIMARY KEY,payload TEXT,retryCount INTEGER,nextRetryAt INTEGER,status TEXT)',
          );
          await db.execute(
            "INSERT INTO pending_sync VALUES (?, 'legacy', 3, 0, 'pending')",
            [yesterday],
          );
          await db.execute(
            "INSERT INTO app_events VALUES (1,?,'android.chrome','tools','switch',0,'phone')",
            [start],
          );
        },
      );
      await db.close();
      queue.add(row('x', 'active', 5000, 5000));
      await capture.start();
      expect(
        (await store.getEventsForDate(day)).map((e) => e.eventType.value),
        ['switch', 'active'],
      );
      expect((await store.getPendingSyncForDate(yesterday))!.retryCount, 3);
    },
  );

  test('midnight switch and pickup count in local today counters', () async {
    final tomorrow =
        DateTime(
          today.year,
          today.month,
          today.day + 1,
        ).millisecondsSinceEpoch -
        start;
    queue.addAll([
      row('s', 'switch', 0, 0),
      row('p', 'pickup', 0, 0),
      row('s2', 'switch', tomorrow, 0),
      row('p2', 'pickup', tomorrow, 0),
    ]);
    await capture.start();
    expect(await store.getSwitchCountToday(), 1);
    expect(await store.getPickupCountToday(), 1);
  });

  test(
    'app duration rounding does not invent time in an unobserved category',
    () async {
      queue.addAll([
        row('a', 'active', 64000, 64000),
        row('b', 'active', 90000, 25500, 'com.instagram.android'),
      ]);
      await capture.start();
      await sync.syncNow();
      final categories = writer.delivered.single.categoryBreakdown;
      expect(categories.passiveWaste, 0);
      expect(categories.tools, 72);
      expect(categories.social, 28);
    },
  );

  test(
    'a long phone lock records inactivity without inferring sleep or a structured activity',
    () async {
      queue.add(row('off', 'break', 1800000, 1800000, 'cognitrack_locked'));
      await capture.start();
      await sync.syncNow();
      expect(writer.delivered.single.breakEvents.single.activityType, 'IDLE');
      expect(writer.delivered.single.totalScreenTime, 0);
    },
  );

  test(
    'local calendar days include the final second and exclude the next day on DST transitions',
    () async {
      for (final date in [
        DateTime(2026, 3, 29),
        DateTime(2026, 10, 25),
        DateTime(2026, 3, 8),
        DateTime(2026, 11, 1),
      ]) {
        final next = DateTime(
          date.year,
          date.month,
          date.day + 1,
        ).millisecondsSinceEpoch;
        for (final at in [next - 1000, next]) {
          await store.insertEvent(
            RawEventInsert(
              timestamp: at,
              appId: 'android.chrome',
              category: 'tools',
              eventType: 'switch',
              durationMs: 0,
            ),
          );
        }
        final rows = await store.getEventsForDate(
          date.toIso8601String().substring(0, 10),
        );
        expect(rows.map((e) => e.timestamp), [next - 1000]);
      }
    },
  );

  test(
    'a late insert during sync leaves the newer previous-day snapshot pending',
    () async {
      queue.add(row('x', 'active', -1000, 5000));
      await capture.start();
      final racing = SyncEngine(
        store: store,
        client: writer,
        isAndroid: true,
        resolveDeviceId: () async {
          queue.add(row('y', 'switch', -500, 0));
          await capture.drain();
          return 'phone';
        },
      );
      addTearDown(racing.stop);
      await racing.syncNow();
      expect(writer.delivered.single.totalSwitches, 0);
      await sync.syncNow();
      expect(writer.delivered.last.totalSwitches, 1);
      expect(await store.pendingCaptureDays(), isEmpty);
    },
  );

  test(
    'a short midnight fragment cannot leave a permanently dirty historical day',
    () async {
      queue.add(row('off', 'break', 360000, 420000, 'cognitrack_locked'));
      await capture.start();
      await sync.syncNow();
      expect(writer.delivered.single.breakEvents.single.durationMinutes, 6);
      expect(await store.pendingCaptureDays(), isEmpty);
    },
  );
}
