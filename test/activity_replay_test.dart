import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cognitrack_mobile/core/account/account_session.dart';
import 'package:cognitrack_mobile/core/database/activity_replay.dart';
import 'package:cognitrack_mobile/core/database/sqlite_store.dart';
import 'package:cognitrack_mobile/core/database/replay_cipher.dart'
    show ReplayCipher;
import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const dayMs = 86400000;
final day = DateTime.utc(2026, 12, 23).millisecondsSinceEpoch;
const ids = ['phone', 'second', 'third'];
Uint8List key(int n) => Uint8List(32)..fillRange(0, 32, n);
Map<String, Object> snapshot({
  int revision = 1,
  int duration = 100,
  int? start,
  String device = 'phone',
}) {
  final at = start ?? day;
  return {
    'version': 2,
    'deviceId': device,
    'deviceType': 'phone',
    'window': {'startMs': at, 'endMs': at + dayMs},
    'revision': revision,
    'clockUncertaintyMs': 0,
    'spans': [
      if (duration > 0)
        {'startMs': at + 11, 'endMs': at + 11 + duration, 'state': 'active'},
    ],
  };
}

void main() {
  late Directory root;
  late int now;
  late String uid;
  late List<SQLiteStore> stores;
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    now = day;
    uid = 'A';
    stores = [];
    root = await Directory.systemTemp.createTemp('ct-replay-');
    await databaseFactory.setDatabasesPath(root.path);
  });
  tearDown(() async {
    for (final s in stores.reversed) {
      await s.close();
    }
    await root.delete(recursive: true);
  });

  Future<ActivityReplay> open(
    int i, {
    bool create = true,
    int? localKey,
    String? generation,
    bool Function()? valid,
    int floor = 0,
  }) async {
    final session = AccountSession(
      uid: uid,
      deviceId: ids[i],
      currentUid: () => uid,
    );
    final store = SQLiteStore.forAccount(session);
    stores.add(store);
    return store.openActivityReplay(
      ReplayConfig(
        generation: generation ?? '${i + 1}' * 32,
        key: key(localKey ?? i + 1),
        peers: [
          for (var j = 0; j < ids.length; j++)
            if (i != j)
              ReplayDevice(ids[j], 'phone', '${j + 1}' * 32, key(10 + i + j)),
        ],
        nowMs: () => now,
        isCurrent: valid ?? () => true,
        acknowledgedCheckpoint: () => floor,
      ),
      initialize: create,
    );
  }

  Future<Database> inspect() => openDatabase(
    path.join(root.path, stores.first.account!.databaseName),
    singleInstance: false,
  );

  test(
    'lost receipt, restart, duplicate delivery and independent per-peer progress',
    () async {
      final a = await open(0), b = await open(1);
      expect(await a.commit(1, [snapshot()]), isTrue);
      await expectLater(
        a.flush('second', (packet) async {
          expect(latin1.decode(packet), isNot(contains('active')));
          await b.receive('phone', packet);
          throw StateError('lost reply');
        }),
        throwsStateError,
      );
      for (final s in stores) {
        await s.close();
      }
      final sender = await open(0, create: false),
          receiver = await open(1, create: false);
      expect(await sender.checkpoint(), 1);
      expect(await sender.commit(1, [snapshot()]), isFalse);
      expect(
        await sender.flush('second', (p) => receiver.receive('phone', p)),
        1,
      );
      expect(
        await sender.flush('second', (_) async => fail('already sent')),
        0,
      );
      expect(await sender.pending('third'), [(day: day, revision: 1)]);
      expect(await receiver.pending('phone'), isEmpty);
      expect((await receiver.calculate(day, 0))['observed'], isNull);
    },
  );

  test(
    'higher revision replaces, stale packets and late receipts cannot revert, empty correction withdraws coverage',
    () async {
      final a = await open(0), b = await open(1), c = await open(2);
      await b.commit(1, [snapshot(device: 'second', duration: 30)]);
      await c.commit(1, [snapshot(device: 'third', duration: 40)]);
      await c.flush('second', (p) => b.receive('third', p));
      await a.commit(1, [snapshot()]);
      late Uint8List stale;
      expect(
        await a.flush('second', (packet) async {
          stale = packet;
          final reply = await b.receive('phone', packet);
          await a.commit(2, [snapshot(revision: 2, duration: 200)]);
          return reply;
        }),
        0,
      );
      await a.commit(3, [snapshot(revision: 3, duration: 300)]);
      expect(await a.flush('second', (p) => b.receive('phone', p)), 1);
      expect(await b.receive('phone', stale), isNull);
      final result = await b.calculate(day, 100);
      final observed = result['observed'] as Map;
      expect(observed['uniqueActiveTimeMs'], {'lower': 300, 'upper': 300});
      expect(observed['deviceTimeMs'], {'lower': 370, 'upper': 370});
      await stores[1].close();
      final restored = await open(1, create: false);
      expect(await restored.calculate(day, 100), result);
      await a.commit(4, [snapshot(revision: 4, duration: 0)]);
      expect(await a.flush('second', (p) => restored.receive('phone', p)), 1);
      expect((await restored.calculate(day, 100))['observed'], isNull);
    },
  );

  test(
    'multi-day correction rolls back both rows and checkpoint on manifest failure',
    () async {
      final j = await open(0);
      final yesterday = snapshot(start: day - dayMs);
      final db = await inspect();
      try {
        await db.execute(
          "CREATE TRIGGER reject_batch BEFORE UPDATE ON replay_manifest BEGIN SELECT RAISE(ABORT,'injected'); END",
        );
        await expectLater(
          j.commit(1, [snapshot(), yesterday]),
          throwsA(isA<DatabaseException>()),
        );
        expect(await j.checkpoint(), 0);
        expect(await j.pending('second'), isEmpty);
        expect(await db.query('replay_days'), isEmpty);
        await db.execute('DROP TRIGGER reject_batch');
        expect(await j.commit(1, [yesterday, snapshot()]), isTrue);
        expect(await j.commit(1, [snapshot(), yesterday]), isFalse);
        await expectLater(j.commit(1, [snapshot()]), throwsStateError);
        await expectLater(j.commit(3, [snapshot()]), throwsStateError);
        await expectLater(
          j.commit(2, [snapshot(revision: 3)]),
          throwsStateError,
        );
        await expectLater(
          j.commit(2, [snapshot(), snapshot()]),
          throwsStateError,
        );
        await expectLater(
          j.commit(2, [snapshot(duration: 999)]),
          throwsFormatException,
        );
        await expectLater(
          j.commit(2, [
            {...snapshot(), 'url': 'private'},
          ]),
          throwsFormatException,
        );
        await expectLater(
          j.commit(2, [snapshot(device: 'other')]),
          throwsFormatException,
        );
        await expectLater(
          j.commit(2, [snapshot(start: day + dayMs)]),
          throwsStateError,
        );
        expect(await j.checkpoint(), 1);
        expect(await db.query('activity_snapshots'), isEmpty);
        for (final row in await db.query('replay_days')) {
          expect(
            latin1.decode(row['body'] as Uint8List),
            isNot(contains('active')),
          );
        }
        await db.execute('UPDATE replay_days SET body=zeroblob(70)');
        await expectLater(
          j.commit(1, [snapshot(), yesterday]),
          throwsA(isA<SecretBoxAuthenticationError>()),
        );
        await expectLater(
          j.calculate(day, 0),
          throwsA(isA<SecretBoxAuthenticationError>()),
        );
        await expectLater(
          j.commit(2, [snapshot(revision: 2)]),
          throwsA(isA<SecretBoxAuthenticationError>()),
        );
        expect(await j.checkpoint(), 1);
      } finally {
        await db.close();
      }
    },
  );

  test(
    'rejects altered packets, receipts for another attempt, wrong key and retired account',
    () async {
      final a = await open(0), b = await open(1);
      await a.commit(1, [snapshot()]);
      late Uint8List receipt;
      await a.flush('second', (packet) async {
        final damaged = Uint8List.fromList(packet);
        damaged.last ^= 1;
        await expectLater(
          b.receive('phone', damaged),
          throwsA(isA<SecretBoxAuthenticationError>()),
        );
        await expectLater(
          b.receive('third', packet),
          throwsA(isA<SecretBoxAuthenticationError>()),
        );
        receipt = (await b.receive('phone', packet))!;
        return null;
      });
      await expectLater(
        a.flush('second', (_) async => receipt),
        throwsStateError,
      );
      await expectLater(
        open(0, create: false, localKey: 55),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );
      await expectLater(
        a.flush('second', (packet) async {
          final reply = await b.receive('phone', packet);
          uid = 'other';
          return reply;
        }),
        throwsStateError,
      );
      await expectLater(a.checkpoint(), throwsStateError);
      expect(await (await open(0)).pending('second'), isEmpty);
      uid = 'A';
      expect(
        await (await open(0, create: false)).pending('second'),
        hasLength(1),
      );
    },
  );

  test(
    'offline expiry survives clock rollback, disable fences the generation',
    () async {
      final a = await open(0), b = await open(1);
      await a.commit(1, [snapshot()]);
      late Uint8List old;
      await a.flush('second', (p) async {
        old = p;
        return null;
      });
      now += 6 * dayMs;
      expect(await a.pending('second'), hasLength(1));
      now += dayMs;
      expect(await a.pending('second'), isEmpty);
      expect(await b.receive('phone', old), isNull);
      now = day;
      expect(await b.receive('phone', old), isNull);
      await a.commit(2, [snapshot(revision: 2)]);
      expect(await a.pending('second'), isEmpty);
      await a.erase();
      await expectLater(a.checkpoint(), throwsStateError);
      await expectLater(open(0), throwsA(isA<DatabaseException>()));
      final fresh = await open(0, generation: 'a' * 32, localKey: 33);
      expect(await fresh.checkpoint(), 0);
      await a.erase();
      expect(await fresh.checkpoint(), 0);
    },
  );
  test(
    'desktop ciphertext and receipt fixture preserves overlap through correction',
    () async {
      final data =
          jsonDecode(File('test/fixtures/replay-v1.json').readAsStringSync())
              as Map;
      Uint8List bytes(String id) => base64Decode(data[id] as String);
      uid = 'paired.replay';
      final owner = AccountSession(
        uid: uid,
        deviceId: 'phone',
        currentUid: () => uid,
      );
      final store = SQLiteStore.forAccount(owner);
      stores.add(store);
      final peer = ReplayDevice('desk', 'desktop', '1' * 32, key(11));
      final local = ReplayDevice('phone', 'phone', '2' * 32, key(2));
      final journal = await store.openActivityReplay(
        ReplayConfig(
          generation: local.generation,
          key: key(2),
          peers: [peer],
          nowMs: () => day,
          isCurrent: () => true,
          acknowledgedCheckpoint: () => 0,
        ),
        initialize: true,
      );
      final cipher = ReplayCipher(uid, [peer, local]);
      expect(
        await cipher.open(peer, bytes('phoneAck'), 'receipt', peer, local),
        sha256.convert(bytes('phoneRetry')).toString(),
      );
      expect(
        await cipher.open(peer, bytes('correctionAck'), 'receipt', peer, local),
        sha256.convert(bytes('correction')).toString(),
      );
      await expectLater(
        ReplayCipher('other', [
          peer,
          local,
        ]).open(peer, bytes('desk'), 'snapshot', peer, local),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );
      expect(await journal.receive('desk', bytes('desk')), isNotNull);
      for (final n in [1, 2]) {
        await journal.commit(n, [
          {
            ...snapshot(revision: n),
            'spans': [
              {
                'startMs': day + 3100 + 1000 * n,
                'endMs': day + 10100,
                'state': 'active',
              },
            ],
          },
        ]);
        final observed = (await journal.calculate(day, 0))['observed'] as Map;
        expect(
          (observed['phoneDesktopOverlapMs'] as Map)['lower'],
          3000 - n * 1000,
        );
        expect((observed['uniqueActiveTimeMs'] as Map)['upper'], 10000);
      }
    },
  );

  test(
    'overlapping drains share a send and another peer can progress',
    () async {
      final a = await open(0), b = await open(1), c = await open(2);
      await a.commit(1, [snapshot()]);
      var calls = 0;
      final gate = Completer<void>();
      Future<Uint8List?> send(Uint8List p) async {
        calls++;
        await gate.future;
        return b.receive('phone', p);
      }

      final first = a.flush('second', send),
          concurrent = a.flush('second', send);
      expect(await a.flush('third', (p) => c.receive('phone', p)), 1);
      gate.complete();
      await Future.wait([first, concurrent]);
      expect(calls, 1);
      expect(await a.pending('second'), isEmpty);
    },
  );

  test(
    'producer high-water mark prevents resuming an older database copy',
    () async {
      final a = await open(0);
      await a.commit(1, [snapshot()]);
      await stores.first.close();
      final database = File(
        path.join(root.path, stores.first.account!.databaseName),
      );
      final backup = await database.readAsBytes();
      final b = await open(0, create: false);
      await b.commit(2, [snapshot(revision: 2, duration: 200)]);
      await stores.last.close();
      await database.writeAsBytes(backup);
      await expectLater(
        open(0, create: false, floor: 2),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('behind producer'),
          ),
        ),
      );
    },
  );

  test(
    'enrollment revocation during delivery cannot acknowledge pending work',
    () async {
      var valid = true;
      final a = await open(0, valid: () => valid), b = await open(1);
      await a.commit(1, [snapshot()]);
      await expectLater(
        a.flush('second', (packet) async {
          final reply = await b.receive('phone', packet);
          valid = false;
          return reply;
        }),
        throwsStateError,
      );
      await expectLater(a.pending('second'), throwsStateError);
      expect(
        await (await open(0, create: false)).pending('second'),
        hasLength(1),
      );
    },
  );
  test(
    'local day joins UTC revisions, survives restart and widens after withdrawal',
    () async {
      final j = await open(0), a = await open(1), b = await open(2);
      final yesterday = day - dayMs;
      List<Map<String, Object>> rows(String id) => [
        for (final d in [yesterday, day])
          {
            ...snapshot(start: d, device: id),
            'version': 1,
            'spans': [
              {'startMs': d, 'endMs': d + dayMs, 'state': 'active'},
            ],
          },
      ];
      Future<Map> read(ActivityReplay r) async =>
          (await r.calculateLocalDay(
                '2026-12-23',
                'Europe/Copenhagen',
                100,
              ))['integrity']
              as Map;
      await j.commit(1, rows(ids[0]));
      final before = await read(j);
      expect(
        ((before['metrics'] as Map)['uniqueActiveTimeMs'] as Map)['value'],
        isNull,
      );
      await a.commit(1, rows(ids[1]));
      await b.commit(1, rows(ids[2]));
      await a.flush(ids[0], (bytes) => j.receive(ids[1], bytes));
      await b.flush(ids[0], (bytes) => j.receive(ids[2], bytes));
      final r = await read(j), metrics = r['metrics'] as Map;
      expect(r['jointCoverageMs'], {'lower': dayMs, 'upper': dayMs});
      expect((metrics['deviceTimeMs'] as Map)['value'], {
        'lower': 3 * dayMs,
        'upper': 3 * dayMs,
      });
      expect(
        (metrics['handoffCandidates'] as Map)['reason'],
        'partition-boundary',
      );
      await stores.first.close();
      final restored = await open(0, create: false);
      expect(await read(restored), r);
      await restored.commit(2, [
        snapshot(revision: 2, duration: 0, start: yesterday),
      ]);
      final corrected = await read(restored);
      expect(corrected['jointUnknownMs'], {'lower': 3600000, 'upper': 3600000});
      expect(
        ((corrected['metrics'] as Map)['deviceTimeMs'] as Map)['availability'],
        'partial',
      );
      final utc = (await restored.calculate(day, 100))['integrity'] as Map;
      expect((utc['jointUnknownMs'] as Map)['upper'], 0);
    },
  );
}
