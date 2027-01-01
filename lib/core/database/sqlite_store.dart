/// SQLite store — local-first storage for CogniTrack mobile.
/// Android capture spans are stored with their start timestamp.
library;

import '../account/account_session.dart';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart';
import '../cognitive_engine/models.dart';
import '../cognitive_engine/constants.dart';
import 'activity_snapshot_journal.dart';
import 'activity_replay.dart';

// ─── Row types ───────────────────────────────────────────────────────────────

class RawEventInsert {
  final int timestamp;
  final String appId;
  final String category;
  final String eventType;
  final int durationMs;
  final String deviceType;

  const RawEventInsert({
    required this.timestamp,
    required this.appId,
    required this.category,
    required this.eventType,
    required this.durationMs,
    this.deviceType = 'phone',
  });

  Map<String, dynamic> toMap() => {
    'timestamp': timestamp,
    'appId': appId,
    'category': category,
    'eventType': eventType,
    'durationMs': durationMs,
    'deviceType': deviceType,
  };
}

class DailyMetricsRow {
  final String date;
  final double cognitiveDebt;
  final double cognitiveLoadPct;
  final double wmCapacityRemaining;
  final double residueAtEOD;
  final int totalSwitches;
  final int totalPickups;
  final double totalScreenTime; // hours
  final double switchVelocityPeak;
  // Peak hour defaults to 0 to match desktop parity.
  final int peakLoadHour;
  final String hourlyLoad; // JSON array [24 numbers]
  final String categoryBreakdown; // JSON object
  final int synced; // 0 = pending, 1 = synced
  final int updatedAt;

  const DailyMetricsRow({
    required this.date,
    required this.cognitiveDebt,
    required this.cognitiveLoadPct,
    required this.wmCapacityRemaining,
    required this.residueAtEOD,
    required this.totalSwitches,
    required this.totalPickups,
    required this.totalScreenTime,
    required this.switchVelocityPeak,
    required this.peakLoadHour,
    required this.hourlyLoad,
    required this.categoryBreakdown,
    required this.synced,
    required this.updatedAt,
  });

  factory DailyMetricsRow.fromMap(Map<String, dynamic> m) => DailyMetricsRow(
    date: m['date'] as String,
    cognitiveDebt: (m['cognitiveDebt'] as num).toDouble(),
    cognitiveLoadPct: (m['cognitiveLoadPct'] as num).toDouble(),
    wmCapacityRemaining: (m['wmCapacityRemaining'] as num).toDouble(),
    residueAtEOD: (m['residueAtEOD'] as num).toDouble(),
    totalSwitches: m['totalSwitches'] as int,
    totalPickups: m['totalPickups'] as int? ?? 0,
    totalScreenTime: (m['totalScreenTime'] as num?)?.toDouble() ?? 0,
    switchVelocityPeak: (m['switchVelocityPeak'] as num).toDouble(),
    peakLoadHour: m['peakLoadHour'] as int,
    hourlyLoad: m['hourlyLoad'] as String,
    categoryBreakdown: m['categoryBreakdown'] as String,
    synced: m['synced'] as int,
    updatedAt: m['updatedAt'] as int,
  );

  Map<String, dynamic> toMap() => {
    'date': date,
    'cognitiveDebt': cognitiveDebt,
    'cognitiveLoadPct': cognitiveLoadPct,
    'wmCapacityRemaining': wmCapacityRemaining,
    'residueAtEOD': residueAtEOD,
    'totalSwitches': totalSwitches,
    'totalPickups': totalPickups,
    'totalScreenTime': totalScreenTime,
    'switchVelocityPeak': switchVelocityPeak,
    'peakLoadHour': peakLoadHour,
    'hourlyLoad': hourlyLoad,
    'categoryBreakdown': categoryBreakdown,
    'synced': synced,
    'updatedAt': updatedAt,
  };

  List<double> get hourlyLoadList => (jsonDecode(hourlyLoad) as List)
      .map((e) => (e as num).toDouble())
      .toList();

  CategoryBreakdown get categoryBreakdownObj => CategoryBreakdown.fromMap(
    jsonDecode(categoryBreakdown) as Map<String, dynamic>,
  );
}

class PendingSyncRow {
  final String date; // Primary key - one row per day within this database
  final String payload; // JSON PhoneSyncPayload
  final int retryCount;
  final int
  nextRetryAt; // Unix ms, exponential backoff cap at 1hr, max 20 retries
  final String status; // pending/synced/failed

  const PendingSyncRow({
    required this.date,
    required this.payload,
    required this.retryCount,
    required this.nextRetryAt,
    required this.status,
  });

  factory PendingSyncRow.fromMap(Map<String, dynamic> m) => PendingSyncRow(
    date: m['date'] as String,
    payload: m['payload'] as String,
    retryCount: m['retryCount'] as int,
    nextRetryAt: m['nextRetryAt'] as int,
    status: m['status'] as String,
  );

  Map<String, dynamic> toMap() => {
    'date': date,
    'payload': payload,
    'retryCount': retryCount,
    'nextRetryAt': nextRetryAt,
    'status': status,
  };
}

// ─── SQLiteStore ─────────────────────────────────────────────────────────────

/// Crash-safe local storage for CogniTrack mobile agent.
/// Uses sqflite with WAL journal mode for power-loss safety.
///
/// Tables:
///   app_events       — raw tracking events; 7-day TTL
///   daily_metrics    — computed 11-scalar summaries ready for Firestore sync
///   pending_sync     — offline sync queue with date PK, exponential backoff, max 20 retries, no deletion on exhaustion
class SQLiteStore {
  final String _dbName;
  final AccountSession? account;

  /// v2 (Phase 3C): `app_events.captureId` + `capture_days` watermark table
  ///   for verified Android capture spans.
  /// v3 (Phase 3D): `manual_sessions` — user-logged focus/break sessions
  ///   stored separately from auto-measured `app_events` so manual entries
  ///   can never distort cognitive metrics (switch counts, screen time,
  ///   break extraction).
  /// v4 repairs either pre-merge v2 lineage and a partially migrated v3.
  /// v5 adds the local activity snapshot journal, independent of legacy sync.
  static const _dbVersion = 5;

  Database? _db;
  Future<Database>? _opening;

  SQLiteStore({String dbName = 'cognitrack.db'})
    : _dbName = dbName,
      account = null;

  SQLiteStore.signedOut() : _dbName = inMemoryDatabasePath, account = null;

  SQLiteStore.forAccount(AccountSession owner)
    : _dbName = owner.databaseName,
      account = owner;

  Future<void> retireReplay(String generation) async {
    final owner = account;
    if (owner == null) throw StateError('No account');
    await ActivityReplay.retire(await _database, owner, generation);
  }

  Future<ActivityReplay> openActivityReplay(
    ReplayConfig config, {
    bool initialize = false,
    bool provision = false,
  }) async {
    final owner = account;
    if (owner == null) {
      throw StateError('Replay requires an authenticated account');
    }
    owner.requireCurrent();
    return ActivityReplay.open(
      await _database,
      owner,
      config,
      initialize: initialize,
      provision: provision,
    );
  }

  ActivitySnapshotJournal get activityTimeline {
    final owner = account;
    if (owner == null) {
      throw StateError('Timeline journal requires an authenticated account');
    }
    owner.requireCurrent();
    return ActivitySnapshotJournal(() => _database, owner);
  }

  VoidCallback? onEventInserted;

  /// Async-safe singleton: if two callers race, both await the same Future
  /// instead of calling _open() twice. The second open attempt was triggering
  /// PRAGMA journal_mode=WAL on an already-locked DB, causing the SQLite
  /// "Queries can be performed using query or rawQuery methods only" crash.
  Future<Database> get _database async {
    account?.requireCurrent();
    if (_db != null) return _db!;
    _opening ??= _open()
        .then((db) {
          _db = db;
          return db;
        })
        .whenComplete(() => _opening = null);
    final db = await _opening!;
    account?.requireCurrent();
    return db;
  }

  Future<Database> _open() async {
    final dbPath = _dbName == inMemoryDatabasePath
        ? inMemoryDatabasePath
        : join(await getDatabasesPath(), _dbName);
    return openDatabase(
      dbPath,
      version: _dbVersion,
      // Account switches may reopen the same owner while an older handle closes.
      singleInstance: account == null && _dbName != inMemoryDatabasePath,
      onCreate: _onCreate,
      onUpgrade: _onUpgrade,
      // onConfigure fires BEFORE onCreate/onUpgrade and outside any transaction,
      // which is the ONLY safe place to run PRAGMA statements in sqflite.
      // Running PRAGMA journal_mode=WAL inside onCreate or onOpen throws:
      // "Queries can be performed using SQLiteDatabase query or rawQuery methods only"
      // because those callbacks run inside a write transaction on newer sqflite.
      onConfigure: (db) async {
        await db.rawQuery('PRAGMA journal_mode=WAL');
        await db.execute('PRAGMA foreign_keys=ON');
        await db.execute('PRAGMA synchronous=NORMAL');
      },
      onOpen: (db) async {
        // TTL cleanup: delete events older than 7 days. Safe here (no PRAGMAs).
        // ttlSevenDaysMs = 604800000 ms (defined in @cognitrack/shared)
        await db.delete(
          'app_events',
          where: 'timestamp < ?',
          whereArgs: [DateTime.now().millisecondsSinceEpoch - ttlSevenDaysMs],
        );
        await db.execute(
          'DELETE FROM capture_days WHERE lastId NOT IN (SELECT id FROM app_events)',
        );
      },
    );
  }

  Future<void> _onCreate(Database db, int version) async {
    // ── Raw events (local-only, 7-day TTL) ──────────────────────────────────
    await db.execute('''
      CREATE TABLE IF NOT EXISTS app_events (
        id          INTEGER PRIMARY KEY AUTOINCREMENT,
        timestamp   INTEGER NOT NULL,
        appId       TEXT    NOT NULL,
        category    TEXT    NOT NULL,
        eventType   TEXT    NOT NULL,
        durationMs  INTEGER NOT NULL DEFAULT 0,
        deviceType  TEXT    NOT NULL DEFAULT 'phone'
      )
    ''');

    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_events_timestamp
        ON app_events(timestamp)
    ''');

    await _addCaptureTables(db);

    // ── Daily metrics (synced to Firestore as 11 scalars) ───────────────────
    await db.execute('''
      CREATE TABLE IF NOT EXISTS daily_metrics (
        date                TEXT    PRIMARY KEY,
        cognitiveDebt       REAL    NOT NULL DEFAULT 0,
        cognitiveLoadPct    REAL    NOT NULL DEFAULT 0,
        wmCapacityRemaining REAL    NOT NULL DEFAULT 100,
        residueAtEOD        REAL    NOT NULL DEFAULT 0,
        totalSwitches       INTEGER NOT NULL DEFAULT 0,
        totalPickups        INTEGER NOT NULL DEFAULT 0,
        totalScreenTime     REAL    NOT NULL DEFAULT 0,
        switchVelocityPeak  REAL    NOT NULL DEFAULT 0,
        peakLoadHour        INTEGER NOT NULL DEFAULT 0,
        hourlyLoad          TEXT    NOT NULL DEFAULT '[]',
        categoryBreakdown   TEXT    NOT NULL DEFAULT '{}',
        synced              INTEGER NOT NULL DEFAULT 0,
        updatedAt           INTEGER NOT NULL
      )
    ''');

    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_daily_metrics_date
        ON daily_metrics(date DESC)
    ''');

    // ── Offline sync queue with composite PK (date) and backoff ──────────────
    // The existing schema uses a date-only primary key. Account isolation
    // requires a separate migration; do not treat this as user-scoped storage.
    // Exponential backoff: base 1s, max 1hr, max 20 retries.
    // Does NOT delete on max retries exceeded — retains in 'failed' state for manual recovery.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS pending_sync (
        date          TEXT    PRIMARY KEY,          -- one row per date
        payload       TEXT    NOT NULL,             -- JSON PhoneSyncPayload
        retryCount    INTEGER NOT NULL DEFAULT 0,   -- exponential backoff counter
        nextRetryAt   INTEGER NOT NULL,           -- Unix ms, backoff cap at 1hr
        status        TEXT    NOT NULL DEFAULT 'pending' -- pending/synced/failed
      )
    ''');

    await _createManualSessionsTable(db);
    await ActivitySnapshotJournal.createTable(db);
  }

  /// Two development branches previously used v2 for different schemas.
  /// Inspect actual columns/tables, not the version number, to converge
  /// both lineages (and an already attempted v3) without losing user data.
  Future<void> _onUpgrade(Database db, int oldVersion, int newVersion) async {
    if (oldVersion < 4) {
      await _addCaptureTables(db);
      await _createManualSessionsTable(db);
    }
    if (oldVersion < 5) {
      await ActivitySnapshotJournal.createTable(db);
    }
  }

  static Future<void> _createManualSessionsTable(Database db) async {
    // ── Manual sessions (user-logged; NEVER mixed into app_events) ────────
    // Phase 3D: previously ManualSessionLogger inserted synthetic 'switch'
    // and 'idle' rows into app_events, which fabricated context switches,
    // screen time, and break/recovery events in the cognitive engine.
    // Manual entries now live here and are excluded from auto metrics.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS manual_sessions (
        id              INTEGER PRIMARY KEY AUTOINCREMENT,
        date            TEXT    NOT NULL,             -- YYYY-MM-DD (local)
        kind            TEXT    NOT NULL,             -- 'focus' | 'break'
        startMs         INTEGER NOT NULL,             -- Unix ms
        endMs           INTEGER NOT NULL,             -- Unix ms
        durationMinutes INTEGER NOT NULL,
        createdAt       INTEGER NOT NULL              -- Unix ms
      )
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_manual_sessions_date
        ON manual_sessions(date)
    ''');
  }

  // ── Manual Sessions ────────────────────────────────────────────────────────

  /// Insert a user-logged session. Never touches app_events or daily_metrics.
  Future<void> insertManualSession({
    required String date,
    required String kind,
    required int startMs,
    required int endMs,
    required int durationMinutes,
  }) async {
    final db = await _database;
    await db.insert('manual_sessions', {
      'date': date,
      'kind': kind,
      'startMs': startMs,
      'endMs': endMs,
      'durationMinutes': durationMinutes,
      'createdAt': DateTime.now().millisecondsSinceEpoch,
    });
  }

  /// All manual sessions for a local date (YYYY-MM-DD), oldest first.
  Future<List<Map<String, Object?>>> getManualSessionsForDate(
    String date,
  ) async {
    final db = await _database;
    final rows = await db.query(
      'manual_sessions',
      where: 'date = ?',
      whereArgs: [date],
      orderBy: 'startMs ASC',
    );
    return rows;
  }

  // ── Raw Events ─────────────────────────────────────────────────────────────

  Future<void> _addCaptureTables(Database db) async {
    final columns = await db.rawQuery('PRAGMA table_info(app_events)');
    if (!columns.any((c) => c['name'] == 'captureId')) {
      await db.execute('ALTER TABLE app_events ADD COLUMN captureId TEXT');
    }
    await db.execute(
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_capture_id ON app_events(captureId)',
    );
    await db.execute(
      'CREATE TABLE IF NOT EXISTS capture_days (date TEXT PRIMARY KEY, lastId INTEGER NOT NULL)',
    );
  }

  /// Native durations end at timestamp. Store non-overlapping start-based
  /// fragments by local calendar day. A retried prefix is safe after a lost ack.
  Future<void> insertCapturedEvents(
    Iterable<AppEvent> events,
    bool Function() current,
  ) async {
    final db = await _database;
    final changed = await db.transaction((txn) async {
      final dirty = <String, int>{};
      for (final event in events) {
        if (!current()) throw StateError('Capture grant changed');
        final span =
            event.eventType == EventType.active ||
            event.eventType == EventType.break_;
        var from = span ? event.timestamp - event.durationMs : event.timestamp;
        var part = 0;
        do {
          final local = DateTime.fromMillisecondsSinceEpoch(from);
          final nextDay = DateTime(
            local.year,
            local.month,
            local.day + 1,
          ).millisecondsSinceEpoch;
          final end = math.min(event.timestamp, nextDay);
          // Apply the same minimum as the daily recovery calculation. A
          // sub-threshold midnight fragment cannot generate a daily report.
          if (event.eventType == EventType.break_ && end - from < minBreakMs) {
            from = end;
            part++;
            continue;
          }
          final date = local.toIso8601String().substring(0, 10);
          final row = RawEventInsert(
            timestamp: from,
            appId: event.appId,
            category: event.category.name,
            eventType: event.eventType.value,
            durationMs: span ? end - from : event.durationMs,
          );
          final id = await txn.insert('app_events', {
            ...row.toMap(),
            'captureId': '${event.id}:${part++}',
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
          if (id > 0) dirty[date] = id;
          from = end;
        } while (from < event.timestamp);
      }
      for (final entry in dirty.entries) {
        await txn.insert('capture_days', {
          'date': entry.key,
          'lastId': entry.value,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      if (!current()) throw StateError('Capture grant changed');
      return dirty.isNotEmpty;
    });
    if (changed) onEventInserted?.call();
  }

  Future<Map<String, int>> pendingCaptureDays() async {
    final rows = await (await _database).query('capture_days', orderBy: 'date');
    return {
      for (final row in rows) row['date'] as String: row['lastId'] as int,
    };
  }

  /// Insert a single raw app event.
  /// TTL enforcement (7-day cleanup) is handled once at DB open, not per insert.
  Future<void> insertEvent(RawEventInsert event) async {
    final db = await _database;
    await db.insert('app_events', event.toMap());
    onEventInserted?.call();
  }

  /// Fetch all raw events for a given date (local midnight → next midnight).
  Future<List<AppEvent>> getEventsForDate(String date) async {
    final db = await _database;
    final start = DateTime.parse(
      date,
    ).copyWith(hour: 0, minute: 0, second: 0, millisecond: 0);
    final end = DateTime(start.year, start.month, start.day + 1);

    final rows = await db.query(
      'app_events',
      where: 'timestamp >= ? AND timestamp < ?',
      whereArgs: [start.millisecondsSinceEpoch, end.millisecondsSinceEpoch],
      orderBy: 'timestamp ASC, id ASC',
    );

    return rows
        .map(
          (r) => AppEvent(
            id: r['id'].toString(),
            timestamp: r['timestamp'] as int,
            appId: r['appId'] as String,
            category: Category.fromString(r['category'] as String),
            durationMs: r['durationMs'] as int,
            eventType: EventTypeExt.fromString(r['eventType'] as String),
            deviceType: DeviceType.values.firstWhere(
              (d) => d.name == (r['deviceType'] as String),
              orElse: () => DeviceType.phone,
            ),
          ),
        )
        .toList();
  }

  Future<int> getSwitchCountToday() => _countToday(EventType.switch_);

  Future<int> getPickupCountToday() => _countToday(EventType.pickup);

  Future<int> _countToday(EventType type) async {
    final db = await _database;
    final now = DateTime.now();
    final start = DateTime(now.year, now.month, now.day);
    final end = DateTime(now.year, now.month, now.day + 1);
    final result = await db.rawQuery(
      'SELECT COUNT(*) AS count FROM app_events WHERE timestamp >= ? AND timestamp < ? AND eventType = ?',
      [start.millisecondsSinceEpoch, end.millisecondsSinceEpoch, type.value],
    );
    return (result.first['count'] as int?) ?? 0;
  }

  // ── Daily Metrics ──────────────────────────────────────────────────────────

  /// Upsert computed daily metrics for a given date.
  /// Uses INSERT OR REPLACE on date (primary key) — one row per date.
  /// Preserves the caller-supplied [synced] value — the mock seeder sets
  /// synced=1 so the sync engine does NOT overwrite historical rows with empty
  /// recomputed values on the next tick.
  Future<void> upsertDailyMetrics(DailyMetricsRow metrics) async {
    final db = await _database;
    await _writeDailyMetrics(db, metrics);
  }

  Future<void> _writeDailyMetrics(
    DatabaseExecutor db,
    DailyMetricsRow metrics,
  ) async {
    await db.insert('daily_metrics', {
      ...metrics.toMap(),
      // Preserve caller-supplied synced flag instead of forcing 0.
      // MockDataSeeder passes synced:1 — forcing 0 here was making the
      // SyncEngine immediately overwrite seeded historical rows on the
      // next 15-min tick, wiping all demo data silently.
      'updatedAt': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Persist metrics and the exact upload snapshot in one transaction.
  /// An existing row keeps its retry state, including exhausted failures.
  Future<void> persistMetricsAndQueue(
    DailyMetricsRow metrics,
    String payload, {
    int? captureWatermark,
  }) async {
    final db = await _database;
    await db.transaction((txn) async {
      await _writeDailyMetrics(txn, metrics);
      await txn.insert(
        'pending_sync',
        PendingSyncRow(
          date: metrics.date,
          payload: payload,
          retryCount: 0,
          nextRetryAt: 0,
          status: 'pending',
        ).toMap(),
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      await txn.update(
        'pending_sync',
        {'payload': payload},
        where: 'date = ?',
        whereArgs: [metrics.date],
      );
      // Later native inserts must survive a sync that already read this day.
      if (captureWatermark != null) {
        await txn.delete(
          'capture_days',
          where: 'date = ? AND lastId = ?',
          whereArgs: [metrics.date, captureWatermark],
        );
      }
    });
  }

  /// Acknowledge only the snapshot that was sent; leave a newer row intact.
  Future<void> acknowledgePendingSync(PendingSyncRow row) async {
    final db = await _database;
    await db.transaction((txn) async {
      final removed = await txn.delete(
        'pending_sync',
        where: 'date = ? AND payload = ?',
        whereArgs: [row.date, row.payload],
      );
      if (removed == 1) {
        await txn.update(
          'daily_metrics',
          {'synced': 1, 'updatedAt': DateTime.now().millisecondsSinceEpoch},
          where: 'date = ?',
          whereArgs: [row.date],
        );
      }
    });
  }

  /// Fetch daily metrics row for a specific date. Null if not yet computed.
  Future<DailyMetricsRow?> getDailyMetrics(String date) async {
    final db = await _database;
    final rows = await db.query(
      'daily_metrics',
      where: 'date = ?',
      whereArgs: [date],
    );
    if (rows.isEmpty) return null;
    return DailyMetricsRow.fromMap(rows.first);
  }

  /// Fetch all unsynced daily metrics (synced = 0).
  Future<List<DailyMetricsRow>> getUnsyncedMetrics() async {
    final db = await _database;
    final rows = await db.query(
      'daily_metrics',
      where: 'synced = 0',
      orderBy: 'date DESC',
    );
    return rows.map(DailyMetricsRow.fromMap).toList();
  }

  /// Mark a date's metrics as successfully synced to Firestore.
  Future<void> markSynced(String date) async {
    final db = await _database;
    await db.update(
      'daily_metrics',
      {'synced': 1, 'updatedAt': DateTime.now().millisecondsSinceEpoch},
      where: 'date = ?',
      whereArgs: [date],
    );
  }

  /// Fetch last N days of daily metrics for history chart.
  Future<List<DailyMetricsRow>> getMetricsHistory({int days = 7}) async {
    final db = await _database;
    final rows = await db.query(
      'daily_metrics',
      orderBy: 'date DESC',
      limit: days,
    );
    return rows.map(DailyMetricsRow.fromMap).toList();
  }

  // ── Pending Sync Queue ─────────────────────────────────────────────────────

  /// Enqueue a sync payload for retry.
  /// Uses INSERT OR REPLACE on date (primary key) — one row per date.
  /// Replaces the supplied row. Use persistMetricsAndQueue for new snapshots
  /// that must preserve an existing retry schedule.
  Future<void> enqueuePendingSync(PendingSyncRow row) async {
    final db = await _database;
    await db.insert(
      'pending_sync',
      row.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// Fetch all pending syncs ready to retry (nextRetryAt <= now).
  Future<List<PendingSyncRow>> getReadyPendingSyncs() async {
    final db = await _database;
    final now = DateTime.now().millisecondsSinceEpoch;
    final rows = await db.query(
      'pending_sync',
      where: 'nextRetryAt <= ? AND status = ?',
      whereArgs: [now, 'pending'],
      orderBy: 'nextRetryAt ASC',
    );
    return rows.map(PendingSyncRow.fromMap).toList();
  }

  /// Fetch all pending syncs (for metrics/observability).
  Future<List<PendingSyncRow>> getAllPendingSyncs() async {
    final db = await _database;
    final rows = await db.query('pending_sync', orderBy: 'nextRetryAt ASC');
    return rows.map(PendingSyncRow.fromMap).toList();
  }

  /// Fetch a pending sync entry by date.
  Future<PendingSyncRow?> getPendingSyncForDate(String date) async {
    final db = await _database;
    final rows = await db.query(
      'pending_sync',
      where: 'date = ?',
      whereArgs: [date],
    );
    if (rows.isEmpty) return null;
    return PendingSyncRow.fromMap(rows.first);
  }

  /// Remove a pending sync entry after successful delivery.
  Future<void> deletePendingSync(String date) async {
    final db = await _database;
    await db.delete('pending_sync', where: 'date = ?', whereArgs: [date]);
  }

  /// Update retry count and next retry time for a failed sync.
  /// ENG-03, ENG-04: Exponential backoff capped at max 1hr, max 20 retries.
  /// Does NOT delete on max retries exceeded — retains in 'failed' state for manual recovery.
  Future<void> updatePendingSyncRetry(
    String date,
    int retryCount, {
    int? nextRetryAt,
  }) async {
    final db = await _database;
    // Exponential backoff: base 1s, max 1hr (3_600_000ms), max 20 retries
    const baseBackoffMs = backoffBaseMs;
    const maxBackoffMs = 3_600_000;
    const maxRetries = 20;

    // Calculate backoff: base * 2^(retryCount-1), capped at maxBackoffMs
    final backoffMs = math.min(
      baseBackoffMs * (1 << math.min(12, math.max(0, retryCount - 1))),
      maxBackoffMs,
    );
    final calculatedNextRetryAt =
        nextRetryAt ?? DateTime.now().millisecondsSinceEpoch + backoffMs;

    // Clamp to max 1hr backoff max
    final clampedNextRetryAt = math.min(
      calculatedNextRetryAt,
      DateTime.now().millisecondsSinceEpoch + maxBackoffMs,
    );

    await db.update(
      'pending_sync',
      {
        'retryCount': retryCount,
        'nextRetryAt': clampedNextRetryAt,
        // If retryCount exceeds max, keep status as 'failed' for manual recovery
        if (retryCount >= maxRetries) 'status': 'failed',
      },
      where: 'date = ?',
      whereArgs: [date],
    );
  }

  /// B2 FIX: Replace the payload of an existing pending-sync row with a
  /// fresher one, while preserving the existing retryCount and backoff
  /// schedule. Called by _enqueuePendingSync() when the device stays offline
  /// across multiple 15-min sync cycles so the final reconnect push sends
  /// end-of-day data rather than the stale 09:00 snapshot.
  Future<void> updatePendingSyncPayload(String date, String payload) async {
    final db = await _database;
    await db.update(
      'pending_sync',
      {'payload': payload},
      where: 'date = ?',
      whereArgs: [date],
    );
  }

  /// Fetch break events for a specific date from app_events.
  Future<List<AppEvent>> getBreaksForDate(String date) async {
    final db = await _database;
    final start = DateTime.parse(
      date,
    ).copyWith(hour: 0, minute: 0, second: 0, millisecond: 0);
    final end = DateTime(start.year, start.month, start.day + 1);

    final rows = await db.query(
      'app_events',
      where:
          "timestamp >= ? AND timestamp < ? AND eventType = 'break'", // ignore: prefer_single_quotes
      whereArgs: [start.millisecondsSinceEpoch, end.millisecondsSinceEpoch],
      orderBy: 'timestamp ASC, id ASC',
    );

    return rows
        .map(
          (r) => AppEvent(
            id: r['id'].toString(),
            timestamp: r['timestamp'] as int,
            appId: r['appId'] as String,
            category: Category.fromString(r['category'] as String),
            durationMs: r['durationMs'] as int,
            eventType: EventTypeExt.fromString(r['eventType'] as String),
            deviceType: DeviceType.values.firstWhere(
              (d) => d.name == (r['deviceType'] as String),
              orElse: () => DeviceType.phone,
            ),
          ),
        )
        .toList();
  }

  /// Fetch metrics for a date range (inclusive) — for week-over-week comparison.
  Future<List<DailyMetricsRow>> getMetricsRange(String from, String to) async {
    final db = await _database;
    final rows = await db.query(
      'daily_metrics',
      where: 'date >= ? AND date <= ?',
      whereArgs: [from, to],
      orderBy: 'date ASC',
    );
    return rows.map(DailyMetricsRow.fromMap).toList();
  }

  Future<void> close() async {
    final opening = _opening;
    if (opening != null) await opening;
    await _db?.close();
    _db = null;
  }
}
