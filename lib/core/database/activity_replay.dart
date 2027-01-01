import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import '../account/account_session.dart';
import '../metrics/activity_timeline.dart';
import 'replay_cipher.dart';

export 'replay_cipher.dart' show ReplayDevice;

const _manifestSchema =
    'CREATE TABLE IF NOT EXISTS replay_manifest (generation TEXT PRIMARY KEY, body BLOB)';
const _day = 86400000;
const _age = 6 * _day; // today and six preceding UTC partitions
typedef _Snapshot = Map<String, dynamic>;
typedef PendingDay = ({int day, int revision});

class ReplayConfig {
  final String generation;
  final Uint8List key;
  final List<ReplayDevice> peers;
  final int Function() nowMs;
  final bool Function() isCurrent;

  /// Last native acknowledgement held independently of the replay database.
  final int Function() acknowledgedCheckpoint;

  ReplayConfig({
    required this.generation,
    required Uint8List key,
    required List<ReplayDevice> peers,
    required this.nowMs,
    required this.isCurrent,
    required this.acknowledgedCheckpoint,
  }) : key = Uint8List.fromList(key),
       peers = List.unmodifiable(peers);
}

Map<String, int> _window(int day) {
  if (day < 0 || day % _day != 0 || day > 253402300799999 - _day) {
    throw const FormatException('Invalid UTC day');
  }
  return {'startMs': day, 'endMs': day + _day};
}

int _start(_Snapshot s) => (s['window'] as Map)['startMs'] as int;
_Snapshot _snapshotFor(ReplayDevice source, Object? value) {
  final s = applyActivitySnapshot(null, value);
  if (s['deviceId'] != source.deviceId ||
      s['deviceType'] != source.deviceType ||
      (s['window'] as Map)['endMs'] != _window(_start(s))['endMs']) {
    throw const FormatException('Unexpected snapshot scope');
  }
  return s;
}

class _Entry {
  final String deviceId;
  final int day;
  final int revision;
  final List<String> acknowledged;

  _Entry(this.deviceId, this.day, this.revision, this.acknowledged);
  _Entry.decode(Map data)
    : this(
        data['deviceId'] as String,
        data['day'] as int,
        data['revision'] as int,
        List<String>.from(data['acknowledged'] as List),
      );
  Map<String, Object> toJson() => {
    'deviceId': deviceId,
    'day': day,
    'revision': revision,
    'acknowledged': acknowledged,
  };
}

class _Manifest {
  int today;
  int checkpoint = 0;
  String batch = '';
  final entries = <_Entry>[];

  _Manifest(this.today);
  _Manifest.decode(Map data) : today = data['today'] as int {
    checkpoint = data['checkpoint'] as int;
    batch = data['batch'] as String;
    for (final e in data['entries'] as List) {
      entries.add(_Entry.decode(e as Map));
    }
  }
  _Entry? find(String id, int day) =>
      entries.where((e) => e.deviceId == id && e.day == day).firstOrNull;
  Map<String, Object> toJson() => {
    'today': today,
    'checkpoint': checkpoint,
    'batch': batch,
    'entries': entries,
  };
}

/// Opt-in account database. The encrypted manifest is the durable producer
/// checkpoint, current revision index and per-peer delivery record.
class ActivityReplay {
  final _inflight = <String, Future<int>>{};
  final Database _db;
  final AccountSession _owner;
  final int Function() _acknowledgedCheckpoint;
  final int Function() _nowMs;
  final bool Function() _isCurrent;
  final ReplayDevice _local;
  final List<ReplayDevice> _devices;
  final ReplayCipher _cipher;

  ActivityReplay._(
    this._db,
    this._owner,
    this._acknowledgedCheckpoint,
    this._nowMs,
    this._isCurrent,
    this._local,
    this._devices,
    this._cipher,
  );

  static Future<ActivityReplay> open(
    Database db,
    AccountSession owner,
    ReplayConfig config, {
    required bool initialize,
    bool provision = false,
  }) async {
    owner.requireCurrent();
    final local = ReplayDevice(
      owner.deviceId,
      'phone',
      config.generation,
      config.key,
    );
    final devices = [local, ...config.peers]
      ..sort((a, b) => a.deviceId.compareTo(b.deviceId));
    aggregateActivityTimeline(
      _window(0),
      [for (final d in devices) d.device],
      const [],
      0,
    );
    final journal = ActivityReplay._(
      db,
      owner,
      config.acknowledgedCheckpoint,
      config.nowMs,
      config.isCurrent,
      local,
      devices,
      ReplayCipher(owner.uid, devices),
    );
    await journal._transaction(
      (txn, m) async => m.checkpoint,
      setup: true,
      initialize: initialize,
      provision: provision,
    );
    return journal;
  }

  void _check() {
    _owner.requireCurrent();
    if (!_isCurrent()) throw StateError('Replay enrollment retired');
  }

  int _today() {
    final now = _nowMs();
    if (now < 0) throw const FormatException('Missing trusted UTC time');
    return _window(now ~/ _day * _day)['startMs']!;
  }

  ReplayDevice _peer(String id) => _devices.firstWhere(
    (d) => d.deviceId == id && d != _local,
    orElse: () => throw StateError('Unexpected replay peer'),
  );

  Future<Uint8List> _seal(_Manifest m) =>
      _cipher.seal(_local, m, 'manifest', _local, _local, _cipher.roster);

  Future<void> _setup(Transaction txn, bool initialize, bool provision) async {
    await txn.execute(_manifestSchema);
    await txn.execute(
      'CREATE TABLE IF NOT EXISTS replay_days (device TEXT NOT NULL, day INTEGER NOT NULL, body BLOB NOT NULL, PRIMARY KEY(device,day))',
    );
    // A crash can leave an encrypted pending enrollment on either side of
    // SQLite setup. Only provision a generation that has never been seen.
    if (!initialize &&
        (!provision ||
            (await txn.rawQuery(
              'SELECT 1 FROM replay_manifest WHERE generation=?',
              [_local.generation],
            )).isNotEmpty)) {
      return;
    }
    if ((await txn.rawQuery(
          'SELECT 1 FROM replay_manifest WHERE body IS NOT NULL LIMIT 1',
        )).isNotEmpty ||
        (await txn.rawQuery('SELECT 1 FROM replay_days LIMIT 1')).isNotEmpty) {
      throw StateError('Replay already initialized');
    }
    await txn.insert('replay_manifest', {
      'generation': _local.generation,
      'body': await _seal(_Manifest(_today())),
    });
  }

  Future<T> _transaction<T>(
    Future<T> Function(Transaction, _Manifest) action, {
    bool setup = false,
    bool initialize = false,
    bool provision = false,
  }) async {
    _check();
    final result = await _db.transaction((txn) async {
      _check();
      if (setup) await _setup(txn, initialize, provision);
      final rows = await txn.query(
        'replay_manifest',
        where: 'generation=?',
        whereArgs: [_local.generation],
      );
      final body = rows.firstOrNull?['body'];
      if (body is! Uint8List) {
        throw StateError('Missing or retired replay generation');
      }
      final m = _Manifest.decode(
        await _cipher.open(
              _local,
              body,
              'manifest',
              _local,
              _local,
              _cipher.roster,
            )
            as Map,
      );
      final floor = _acknowledgedCheckpoint();
      if (floor < 0 || floor > m.checkpoint) {
        throw StateError('Replay database behind producer checkpoint');
      }
      final before = jsonEncode(m);
      final today = _today();
      if (today > m.today) {
        m.today = today;
        m.entries.removeWhere((e) => e.day < today - _age);
        await txn.delete(
          'replay_days',
          where: 'day < ?',
          whereArgs: [today - _age],
        );
      }
      final value = await action(txn, m);
      if (jsonEncode(m) != before) {
        await txn.update(
          'replay_manifest',
          {'body': await _seal(m)},
          where: 'generation=?',
          whereArgs: [_local.generation],
        );
      }
      _check();
      return value;
    });
    _check();
    return result;
  }

  Future<_Snapshot> _load(Transaction txn, _Entry e) async {
    final device = _devices.firstWhere((d) => d.deviceId == e.deviceId);
    final rows = await txn.query(
      'replay_days',
      where: 'device=? AND day=?',
      whereArgs: [e.deviceId, e.day],
    );
    final body = rows.firstOrNull?['body'];
    if (body is! Uint8List) throw StateError('Missing replay row');
    final s = _snapshotFor(
      device,
      await _cipher.open(_local, body, 'day', device, _local, [
        e.day,
        e.revision,
      ]),
    );
    if (s['revision'] != e.revision || _start(s) != e.day) {
      throw StateError('Corrupt replay row');
    }
    return s;
  }

  Future<bool> _replace(
    Transaction txn,
    _Manifest m,
    ReplayDevice device,
    _Snapshot s,
  ) async {
    final day = _start(s);
    final revision = s['revision'] as int;
    if (day > m.today) throw StateError('Future replay day');
    if (day < m.today - _age) return false;
    final previous = m.find(device.deviceId, day);
    if (previous != null) {
      applyActivitySnapshot(await _load(txn, previous), s);
      if (revision <= previous.revision) return revision == previous.revision;
    }
    if (device == _local && revision != (previous?.revision ?? 0) + 1) {
      throw StateError('Skipped local revision');
    }
    final body = await _cipher.seal(_local, s, 'day', device, _local, [
      day,
      revision,
    ]);
    await txn.insert('replay_days', {
      'device': device.deviceId,
      'day': day,
      'body': body,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    m.entries.remove(previous);
    m.entries.add(_Entry(device.deviceId, day, revision, []));
    return true;
  }

  Future<int> checkpoint() => _transaction((txn, m) async => m.checkpoint);

  /// A native producer may acknowledge only after this Future completes.
  /// A lost acknowledgement retries the same complete batch.
  Future<bool> commit(int checkpoint, List<Object?> days) async {
    _check();
    if (checkpoint < 1 ||
        checkpoint > 9007199254740991 ||
        days.isEmpty ||
        days.length > 7) {
      throw const FormatException('Invalid correction batch');
    }
    final snapshots = days.map((v) => _snapshotFor(_local, v)).toList()
      ..sort((a, b) => _start(a).compareTo(_start(b)));
    if (snapshots.map(_start).toSet().length != snapshots.length) {
      throw StateError('Duplicate day');
    }
    final batch = sha256.convert(utf8.encode(jsonEncode(snapshots))).toString();
    return _transaction((txn, m) async {
      final retry = checkpoint == m.checkpoint && m.batch == batch;
      if (!retry && checkpoint != m.checkpoint + 1) {
        throw StateError('Checkpoint conflict');
      }
      // Authenticate retained rows even after a lost producer acknowledgement.
      for (final s in snapshots) {
        if (_start(s) < m.today - _age) continue;
        if (!await _replace(txn, m, _local, s)) {
          throw StateError('Stale local correction');
        }
      }
      m.checkpoint = checkpoint;
      m.batch = batch;
      return !retry;
    });
  }

  Future<Map<String, dynamic>> calculate(int day, int maxGapMs) =>
      _transaction((txn, m) async {
        final snapshots = [
          for (final e in m.entries)
            if (e.day == day) await _load(txn, e),
        ];
        return measureActivityTimeline(
          _window(day),
          [for (final d in _devices) d.device],
          snapshots,
          maxGapMs,
        );
      });

  /// Read all intersecting revisions under a single SQLite snapshot.
  Future<Map<String, dynamic>> calculateLocalDay(
    String date,
    String timeZone,
    int maxGapMs,
  ) async {
    _check();
    final window = localDayWindow(date, timeZone);
    final rows = await _transaction(
      (txn, m) async => [
        for (final e in m.entries)
          if (e.day < window['endMs']! && e.day + _day > window['startMs']!)
            await _load(txn, e),
      ],
    );
    _check();
    return measureLocalDay(
      date,
      timeZone,
      [for (final d in _devices) d.device],
      rows,
      maxGapMs,
    );
  }

  Future<List<PendingDay>> pending(String peerId) {
    _peer(peerId);
    return _transaction(
      (txn, m) async => [
        for (final e in m.entries)
          if (e.deviceId == _local.deviceId && !e.acknowledged.contains(peerId))
            (day: e.day, revision: e.revision),
      ]..sort((a, b) => a.day.compareTo(b.day)),
    );
  }

  /// A receipt authenticates these exact bytes only after a durable commit.
  Future<Uint8List?> receive(String peerId, Uint8List packet) async {
    _check();
    final peer = _peer(peerId);
    ReplayCipher.checkSize(packet);
    final bytes = Uint8List.fromList(packet);
    final s = _snapshotFor(
      peer,
      await _cipher.open(peer, bytes, 'snapshot', peer, _local),
    );
    if (!await _transaction((txn, m) => _replace(txn, m, peer, s))) return null;
    final receipt = await _cipher.seal(
      peer,
      sha256.convert(bytes).toString(),
      'receipt',
      _local,
      peer,
    );
    _check();
    return receipt;
  }

  /// Never wait for connectivity inside a database transaction.
  Future<int> flush(
    String peerId,
    Future<Uint8List?> Function(Uint8List) send,
  ) async {
    _check();
    final active = _inflight[peerId];
    if (active != null) return active;
    final task = _drain(peerId, send).whenComplete(() {
      _inflight.remove(peerId);
    });
    _inflight[peerId] = task;
    return task;
  }

  Future<int> _drain(
    String peerId,
    Future<Uint8List?> Function(Uint8List) send,
  ) async {
    final peer = _peer(peerId);
    var count = 0;
    for (final item in await pending(peerId)) {
      final packet = await _transaction((txn, m) async {
        final e = m.find(_local.deviceId, item.day);
        if (e == null ||
            e.revision != item.revision ||
            e.acknowledged.contains(peerId)) {
          return null;
        }
        return _cipher.seal(
          peer,
          await _load(txn, e),
          'snapshot',
          _local,
          peer,
        );
      });
      if (packet == null) continue;
      final expected = sha256.convert(packet).toString();
      _check();
      final reply = await send(packet);
      _check();
      if (reply == null) continue;
      if (await _cipher.open(peer, reply, 'receipt', peer, _local) !=
          expected) {
        throw StateError('Mismatched replay receipt');
      }
      count += await _transaction((txn, m) async {
        final e = m.find(_local.deviceId, item.day);
        if (e == null ||
            e.revision != item.revision ||
            e.acknowledged.contains(peerId)) {
          return 0;
        }
        e.acknowledged.add(peerId);
        return 1;
      });
    }
    return count;
  }

  /// Keep a retired generation fence after deleting the payloads.
  Future<void> erase() async {
    _check();
    await retire(_db, _owner, _local.generation);
  }

  static Future<void> retire(
    Database db,
    AccountSession owner,
    String generation,
  ) async {
    owner.requireCurrent();
    await db.transaction((txn) async {
      owner.requireCurrent();
      // Even if provisioning stopped before SQLite setup, fence this generation.
      await txn.execute(_manifestSchema);
      await txn.rawInsert(
        'INSERT OR IGNORE INTO replay_manifest(generation) VALUES (?)',
        [generation],
      );
      final changed = await txn.rawUpdate(
        'UPDATE replay_manifest SET body=NULL WHERE generation=? AND body IS NOT NULL',
        [generation],
      );
      if (changed == 1) await txn.delete('replay_days');
      owner.requireCurrent();
    });
  }
}
