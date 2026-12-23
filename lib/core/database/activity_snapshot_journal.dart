/// Durable local producer journal. No cloud transport is connected to it.
library;

import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../account/account_session.dart';
import '../metrics/activity_timeline.dart';

const _dayMs = 86400000;
const _maxEpochMs = 253402300799999;
const _maxSafeInteger = 9007199254740991;
const _maxPendingPage = 8;

void _windowStart(int start) {
  if (start < 0 || start % _dayMs != 0 || start > _maxEpochMs - _dayMs) {
    throw const FormatException('Expected canonical UTC day');
  }
}

class ActivitySnapshotJournal {
  final Future<Database> Function() _database;
  final AccountSession _owner;

  ActivitySnapshotJournal(this._database, this._owner);

  static Future<void> createTable(Database db) => db.execute('''
    CREATE TABLE IF NOT EXISTS activity_snapshots (
      window_start_ms INTEGER PRIMARY KEY,
      revision INTEGER NOT NULL CHECK(revision > 0),
      payload_json TEXT NOT NULL,
      acknowledged INTEGER NOT NULL DEFAULT 0 CHECK(acknowledged IN (0, 1))
    )
  ''');

  Map<String, dynamic> _validate(Object? value) {
    final s = applyActivitySnapshot(null, value);
    final window = s['window'] as Map<String, dynamic>;
    final start = window['startMs'] as int;
    _windowStart(start);
    if (window['endMs'] != start + _dayMs) {
      throw const FormatException('Expected canonical UTC day');
    }
    if (s['deviceId'] != _owner.deviceId || s['deviceType'] != 'phone') {
      throw StateError('Snapshot belongs to another installation');
    }
    return s;
  }

  Map<String, dynamic> _decode(Map<String, Object?> row) {
    final s = _validate(jsonDecode(row['payload_json'] as String));
    if (s['revision'] != row['revision'] ||
        (s['window'] as Map<String, dynamic>)['startMs'] !=
            row['window_start_ms']) {
      throw StateError('Corrupt timeline journal row');
    }
    return s;
  }

  Future<Map<String, Object?>?> _row(DatabaseExecutor db, int start) async {
    final rows = await db.query(
      'activity_snapshots',
      where: 'window_start_ms = ?',
      whereArgs: [start],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.single;
  }

  Future<Map<String, dynamic>?> get(int start) async {
    _owner.requireCurrent();
    _windowStart(start);
    final row = await _row(await _database(), start);
    _owner.requireCurrent();
    return row == null ? null : _decode(row);
  }

  /// A complete replacement must be the current revision plus one. Equivalent
  /// retries are no-ops, including retries after acknowledgement. A stale
  /// producer must reload instead of silently overwriting newer observations.
  Future<Map<String, dynamic>> commit(Object? value) async {
    _owner.requireCurrent();
    final next = _validate(value);
    final window = next['window'] as Map<String, dynamic>;
    final start = window['startMs'] as int;
    final revision = next['revision'] as int;
    final db = await _database();
    final result = await db.transaction((txn) async {
      _owner.requireCurrent();
      final row = await _row(txn, start);
      _owner.requireCurrent();
      final previous = row == null ? null : _decode(row);
      if (previous != null && previous['revision'] == revision) {
        return applyActivitySnapshot(previous, next);
      }
      if (revision != ((row?['revision'] as int?) ?? 0) + 1) {
        throw StateError('Timeline revision conflict');
      }
      await txn.insert('activity_snapshots', {
        'window_start_ms': start,
        'revision': revision,
        'payload_json': jsonEncode(next),
        'acknowledged': 0,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      _owner.requireCurrent();
      return next;
    });
    _owner.requireCurrent();
    return result;
  }

  Future<List<Map<String, dynamic>>> pending({int limit = 4}) async {
    _owner.requireCurrent();
    if (limit < 1 || limit > _maxPendingPage) {
      throw ArgumentError.value(limit, 'limit', 'Invalid timeline page size');
    }
    final db = await _database();
    final rows = await db.query(
      'activity_snapshots',
      where: 'acknowledged=0',
      orderBy: 'window_start_ms',
      limit: limit,
    );
    _owner.requireCurrent();
    return rows.map(_decode).toList();
  }

  /// Future transport may acknowledge only after authenticated delivery.
  /// A stale acknowledgement cannot clear a newer snapshot.
  Future<bool> acknowledge(int start, int revision) async {
    _owner.requireCurrent();
    _windowStart(start);
    if (revision < 1 || revision > _maxSafeInteger) {
      throw ArgumentError.value(
        revision,
        'revision',
        'Invalid timeline revision',
      );
    }
    final db = await _database();
    final changed = await db.transaction((txn) async {
      _owner.requireCurrent();
      final count = await txn.update(
        'activity_snapshots',
        {'acknowledged': 1},
        where: 'window_start_ms=? AND revision=? AND acknowledged=0',
        whereArgs: [start, revision],
      );
      _owner.requireCurrent();
      return count == 1;
    });
    _owner.requireCurrent();
    return changed;
  }
}
