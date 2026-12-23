/// Phase 3D — manual session separation.
///
/// Manual focus/break logs must NEVER fabricate machine-measured activity:
/// no synthetic switch/idle rows in app_events, no impact on cognitive
/// metrics. They live in the dedicated manual_sessions table (schema v2),
/// survive reopening, and migrate correctly from v1 databases.
library;

import 'package:cognitrack_mobile/core/database/sqlite_store.dart';
import 'package:cognitrack_mobile/platform/ios/manual_session_logger.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  String uniqueName(String prefix) =>
      '${prefix}_${DateTime.now().microsecondsSinceEpoch}.db';

  String today() {
    final n = DateTime.now();
    return '${n.year.toString().padLeft(4, '0')}-'
        '${n.month.toString().padLeft(2, '0')}-'
        '${n.day.toString().padLeft(2, '0')}';
  }

  test('logFocusSession stores a manual_sessions row and NO app_events',
      () async {
    final store = SQLiteStore(dbName: uniqueName('focus'));
    addTearDown(store.close);

    await ManualSessionLogger(store: store).logFocusSession(30);

    final sessions = await store.getManualSessionsForDate(today());
    expect(sessions, hasLength(1));
    expect(sessions.single['kind'], 'focus');
    expect(sessions.single['durationMinutes'], 30);
    expect((sessions.single['endMs'] as int) - (sessions.single['startMs'] as int),
        30 * 60 * 1000);

    // The cognitive engine's input must be untouched.
    expect(await store.getEventsForDate(today()), isEmpty);
    expect(await store.getSwitchCountToday(), 0);
  });

  test('logBreakSession stores kind=break without touching metrics', () async {
    final store = SQLiteStore(dbName: uniqueName('break'));
    addTearDown(store.close);

    await ManualSessionLogger(store: store).logBreakSession(15);

    final sessions = await store.getManualSessionsForDate(today());
    expect(sessions.single['kind'], 'break');
    expect(sessions.single['durationMinutes'], 15);
    expect(await store.getEventsForDate(today()), isEmpty);
    expect(await store.getBreaksForDate(today()), isEmpty);
  });

  test('zero/negative durations are ignored', () async {
    final store = SQLiteStore(dbName: uniqueName('zero'));
    addTearDown(store.close);

    final logger = ManualSessionLogger(store: store);
    await logger.logFocusSession(0);
    await logger.logBreakSession(-5);

    expect(await store.getManualSessionsForDate(today()), isEmpty);
  });

  test('manual sessions survive database reopening', () async {
    final name = uniqueName('persist');
    var store = SQLiteStore(dbName: name);
    await ManualSessionLogger(store: store).logFocusSession(45);
    await store.close();

    store = SQLiteStore(dbName: name);
    addTearDown(store.close);
    final sessions = await store.getManualSessionsForDate(today());
    expect(sessions, hasLength(1));
    expect(sessions.single['durationMinutes'], 45);
  });

  test('v1 database is migrated to v2 with manual_sessions', () async {
    final name = uniqueName('migrate');
    final path = p.join(await getDatabasesPath(), name);

    // Build a v1 database with the OLD schema only.
    final legacy = await openDatabase(
      path,
      version: 1,
      onCreate: (db, _) async {
        await db.execute('''
          CREATE TABLE app_events (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            timestamp INTEGER NOT NULL,
            appId TEXT NOT NULL,
            category TEXT NOT NULL,
            eventType TEXT NOT NULL,
            durationMs INTEGER NOT NULL DEFAULT 0,
            deviceType TEXT NOT NULL DEFAULT 'phone'
          )
        ''');
        await db.execute('''
          CREATE TABLE daily_metrics (
            date TEXT PRIMARY KEY,
            cognitiveDebt REAL NOT NULL DEFAULT 0,
            cognitiveLoadPct REAL NOT NULL DEFAULT 0,
            wmCapacityRemaining REAL NOT NULL DEFAULT 100,
            residueAtEOD REAL NOT NULL DEFAULT 0,
            totalSwitches INTEGER NOT NULL DEFAULT 0,
            totalPickups INTEGER NOT NULL DEFAULT 0,
            totalScreenTime REAL NOT NULL DEFAULT 0,
            switchVelocityPeak REAL NOT NULL DEFAULT 0,
            peakLoadHour INTEGER NOT NULL DEFAULT 0,
            hourlyLoad TEXT NOT NULL DEFAULT '[]',
            categoryBreakdown TEXT NOT NULL DEFAULT '{}',
            synced INTEGER NOT NULL DEFAULT 0,
            updatedAt INTEGER NOT NULL
          )
        ''');
        await db.execute('''
          CREATE TABLE pending_sync (
            date TEXT PRIMARY KEY,
            payload TEXT NOT NULL,
            retryCount INTEGER NOT NULL DEFAULT 0,
            nextRetryAt INTEGER NOT NULL,
            status TEXT NOT NULL DEFAULT 'pending'
          )
        ''');
      },
    );
    // Pre-existing user data must be preserved.
    await legacy.insert('app_events', {
      'timestamp': DateTime.now().millisecondsSinceEpoch,
      'appId': 'com.test.app',
      'category': 'productive',
      'eventType': 'switch',
      'durationMs': 1000,
      'deviceType': 'phone',
    });
    await legacy.close();

    // Reopening through SQLiteStore triggers onUpgrade (v1 → v2).
    final store = SQLiteStore(dbName: name);
    addTearDown(store.close);

    await ManualSessionLogger(store: store).logFocusSession(10);
    expect(await store.getManualSessionsForDate(today()), hasLength(1));

    // Old data survived the migration.
    expect(await store.getEventsForDate(today()), hasLength(1));
  });
}
