import 'dart:convert';

import 'package:cognitrack_mobile/core/account/account_session.dart';
import 'package:cognitrack_mobile/core/database/sqlite_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:path/path.dart' as path;
import 'package:uuid/uuid.dart';

final day = DateTime.utc(2026, 12, 23).millisecondsSinceEpoch;
const dayMs = 86400000;
Map<String, dynamic> snapshot({
  int revision = 1,
  int duration = 100,
  int? start,
}) {
  final from = start ?? day;
  return {
    'version': 1,
    'deviceId': 'phone-A',
    'deviceType': 'phone',
    'window': {'startMs': from, 'endMs': from + dayMs},
    'revision': revision,
    'clockUncertaintyMs': null,
    'spans': [
      {'startMs': from + 10, 'endMs': from + 10 + duration, 'state': 'active'},
    ],
  };
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  late String current;
  late String a;
  late String b;
  late List<SQLiteStore> stores;
  late Set<String> dbNames;
  SQLiteStore open([String? uid]) {
    current = uid ?? a;
    final session = AccountSession(
      uid: current,
      deviceId: 'phone-A',
      currentUid: () => current,
    );
    dbNames.add(session.databaseName);
    final store = SQLiteStore.forAccount(session);
    stores.add(store);
    return store;
  }

  setUp(() {
    a = const Uuid().v4();
    b = const Uuid().v4();
    stores = [];
    dbNames = {};
  });
  tearDown(() async {
    for (final store in stores.reversed) {
      await store.close();
    }
    for (final name in dbNames) {
      await deleteDatabase(path.join(await getDatabasesPath(), name));
    }
  });

  test(
    'pending revision survives restart and acknowledged duplicate never becomes pending',
    () async {
      final s = open();
      await s.activityTimeline.commit(snapshot());
      expect(await s.activityTimeline.pending(), [snapshot()]);
      await s.close();
      final j = open().activityTimeline;
      expect(await j.get(day), snapshot());
      expect(await j.pending(), [snapshot()]);
      expect(await j.acknowledge(day, 1), isTrue);
      await j.commit(snapshot());
      expect(await j.pending(), isEmpty);
    },
  );

  test(
    'stale acknowledgement and writers cannot lose a newer pending revision',
    () async {
      final j = open().activityTimeline;
      await expectLater(j.commit(snapshot(revision: 2)), throwsStateError);
      await j.commit(snapshot());
      await j.commit(snapshot(revision: 2, duration: 200));
      expect(await j.acknowledge(day, 1), isFalse);
      await expectLater(
        j.commit(snapshot(revision: 2, duration: 300)),
        throwsFormatException,
      );
      await expectLater(j.commit(snapshot()), throwsStateError);
      await expectLater(j.commit(snapshot(revision: 4)), throwsStateError);
      expect(await j.pending(), [snapshot(revision: 2, duration: 200)]);
      expect(await j.acknowledge(day, 2), isTrue);
      expect(await j.get(day), snapshot(revision: 2, duration: 200));
    },
  );

  test(
    'invalid snapshots and retired accounts cannot read or modify the journal',
    () async {
      final j = open().activityTimeline;
      await expectLater(
        j.commit({...snapshot(), 'deviceId': 'wrong'}),
        throwsStateError,
      );
      await expectLater(
        j.commit({...snapshot(), 'deviceType': 'desktop'}),
        throwsStateError,
      );
      await expectLater(
        j.commit(snapshot(start: day + 1)),
        throwsFormatException,
      );
      await expectLater(j.pending(limit: 0), throwsArgumentError);
      expect(await j.pending(), isEmpty);
      await j.commit(snapshot());
      final other = open(b).activityTimeline;
      expect(await other.pending(), isEmpty);
      await expectLater(j.get(day), throwsStateError);
      await expectLater(j.commit(snapshot(revision: 2)), throwsStateError);
      await expectLater(j.acknowledge(day, 1), throwsStateError);
      await expectLater(j.pending(), throwsStateError);
      final signedOut = SQLiteStore.signedOut();
      expect(() => signedOut.activityTimeline, throwsStateError);
      await signedOut.close();
    },
  );

  test(
    'concurrent producers cannot allocate the same revision with different content',
    () async {
      final j = open().activityTimeline;
      await j.commit(snapshot());
      final results = await Future.wait([
        j
            .commit(snapshot(revision: 2, duration: 200))
            .then((_) => true, onError: (Object _) => false),
        j
            .commit(snapshot(revision: 2, duration: 300))
            .then((_) => true, onError: (Object _) => false),
      ]);
      expect(results.where((x) => x), hasLength(1));
      expect(await j.pending(), [
        snapshot(revision: 2, duration: results.first ? 200 : 300),
      ]);
    },
  );

  test('pending pages are ordered by canonical UTC day', () async {
    final j = open().activityTimeline;
    await j.commit(snapshot(start: day + dayMs));
    await j.commit(snapshot());
    expect(await j.pending(limit: 1), [snapshot()]);
    expect(await j.acknowledge(day, 1), isTrue);
    expect(await j.pending(limit: 1), [snapshot(start: day + dayMs)]);
  });

  test(
    'v4 account migration preserves manual data and creates empty journal',
    () async {
      final s = open();
      await s.insertManualSession(
        date: '2026-12-23',
        kind: 'focus',
        startMs: day,
        endMs: day + 60000,
        durationMinutes: 1,
      );
      final filename = s.account!.databaseName;
      await s.close();
      final db = await openDatabase(
        path.join(await getDatabasesPath(), filename),
      );
      await db.execute('DROP TABLE IF EXISTS activity_snapshots');
      await db.execute('PRAGMA user_version=4');
      await db.close();
      final migrated = open();
      expect(
        await migrated.getManualSessionsForDate('2026-12-23'),
        hasLength(1),
      );
      expect(await migrated.activityTimeline.pending(), isEmpty);
      await migrated.activityTimeline.commit(snapshot());
      expect(
        await migrated.getManualSessionsForDate('2026-12-23'),
        hasLength(1),
      );
    },
  );
  test('corrupted prior revision is not silently replaced', () async {
    final s = open();
    final j = s.activityTimeline;
    await j.commit(snapshot());
    final db = await openDatabase(
      path.join(await getDatabasesPath(), s.account!.databaseName),
      singleInstance: false,
    );
    try {
      await db.update('activity_snapshots', {
        'payload_json': jsonEncode(snapshot(revision: 2)),
      });
      await expectLater(j.commit(snapshot(revision: 2)), throwsStateError);
      expect((await db.query('activity_snapshots')).single['revision'], 1);
    } finally {
      await db.close();
    }
  });

  test('failed SQL write preserves prior pending payload', () async {
    final s = open();
    final j = s.activityTimeline;
    await j.commit(snapshot());
    final db = await openDatabase(
      path.join(await getDatabasesPath(), s.account!.databaseName),
      singleInstance: false,
    );
    try {
      await db.execute(
        "CREATE TRIGGER reject_revision BEFORE INSERT ON activity_snapshots WHEN NEW.revision=2 BEGIN SELECT RAISE(ABORT, 'fixture failure'); END",
      );
      await expectLater(
        j.commit(snapshot(revision: 2, duration: 200)),
        throwsA(isA<DatabaseException>()),
      );
      expect(await j.pending(), [snapshot()]);
      await db.execute('DROP TRIGGER reject_revision');
      await j.commit(snapshot(revision: 2, duration: 200));
      expect(await j.pending(), [snapshot(revision: 2, duration: 200)]);
    } finally {
      await db.close();
    }
  });

  test('v2 independent brackets survive restart and replay', () async {
    final a = open();
    await a.activityTimeline.commit(snapshot());
    final next = {
      ...snapshot(revision: 2),
      'version': 2,
      'clockUncertaintyMs': 10,
      'spans': [
        {'startMs': day - 20, 'endMs': day, 'state': 'active'},
        {'startMs': day + 10, 'endMs': day + 110, 'state': 'active'},
        {'startMs': day + 110, 'endMs': day + 210, 'state': 'active'},
      ],
    };
    expect(await a.activityTimeline.commit(next), next);
    await a.close();
    final j = open().activityTimeline;
    expect(await j.get(day), next);
    expect(await j.acknowledge(day, 2), isTrue);
    expect(await j.commit(next), next);
    expect(await j.pending(), isEmpty);
    await expectLater(j.commit({...next, 'version': 1}), throwsFormatException);
  });
}
