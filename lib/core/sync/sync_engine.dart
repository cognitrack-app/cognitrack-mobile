/// SyncEngine — 15-minute batch sync of computed phone metrics to Firestore.
///
/// Sync triggers:
///   1. Periodic timer (every 15 minutes)
///   2. AppLifecycleState.paused (app goes to background)
///   3. Manual pull-to-refresh
///
/// Offline behaviour:
///   - Failed syncs are written to pending_sync SQLite table
///   - Exponential backoff: 1s → 1h (max 20 retries; retain failed records)
///   - Queue flushes automatically when connectivity is restored
// ignore_for_file: unawaited_futures
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:intl/intl.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../account/account_session.dart';
import '../../platform/android/usage_stats_collector.dart';

import '../cognitive_engine/cognitive_engine.dart';
import '../cognitive_engine/models.dart';
import '../cognitive_engine/break_extractor.dart'; // CRITICAL-1 FIX
import '../cognitive_engine/constants.dart'; // schema version
import '../database/sqlite_store.dart';
import 'firestore_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Outcome of a single [SyncEngine.syncNow] attempt (Phase 3D.6).
///
/// Returned instead of `void` so callers — especially the iOS BGAppRefresh
/// bridge — can report meaningful success/failure to the operating system
/// instead of assuming success. Offline-first semantics: persisting a
/// snapshot for later retry counts as a *completed* background task
/// ([queuedForRetry]), not a failure.
enum SyncResult {
  /// Data was delivered to Firestore, or there was nothing to sync.
  synced,

  /// Snapshot persisted locally; upload deferred — the durable outbox
  /// will retry with backoff. The background task may complete.
  queuedForRetry,

  /// Demo flavor — no cloud writes are performed by design.
  skippedDemo,

  /// No authenticated account session is bound to this engine.
  unauthenticated,

  /// A sync is already in flight, or the engine is stopped.
  busy,

  /// An unexpected error occurred; details in SyncHealthMetrics.lastError.
  error,
}

/// Sync health metrics for observability
class SyncHealthMetrics {
  final DateTime? lastSyncAt;
  final DateTime? lastSyncAttemptAt;
  final int pendingQueueSize;
  final int failedSyncCount;
  final int totalSyncsToday;
  final int successfulSyncsToday;
  final Duration? lastSyncDuration;
  final String? lastError;
  final bool isOnline;
  final bool isSyncing;

  const SyncHealthMetrics({
    this.lastSyncAt,
    this.lastSyncAttemptAt,
    required this.pendingQueueSize,
    required this.failedSyncCount,
    required this.totalSyncsToday,
    required this.successfulSyncsToday,
    this.lastSyncDuration,
    this.lastError,
    required this.isOnline,
    required this.isSyncing,
  });

  Map<String, dynamic> toJson() => {
    'lastSyncAt': lastSyncAt?.toIso8601String(),
    'lastSyncAttemptAt': lastSyncAttemptAt?.toIso8601String(),
    'pendingQueueSize': pendingQueueSize,
    'failedSyncCount': failedSyncCount,
    'totalSyncsToday': totalSyncsToday,
    'successfulSyncsToday': successfulSyncsToday,
    'lastSyncDurationMs': lastSyncDuration?.inMilliseconds,
    'lastError': lastError,
    'isOnline': isOnline,
    'isSyncing': isSyncing,
  };
}

/// SyncEngine — 15-minute batch sync of computed phone metrics to Firestore.
///
/// Sync triggers:
///   1. Periodic timer (every 15 minutes)
///   2. AppLifecycleState.paused (app goes to background)
///   3. Manual pull-to-refresh
///
/// Offline behaviour:
///   - Failed syncs are written to pending_sync SQLite table
///   - Exponential backoff: 1s → 1h (max 20 retries; retain failed records)
///   - Queue flushes automatically when connectivity is restored
class SyncEngine with WidgetsBindingObserver {
  final SQLiteStore _store;
  final FirestoreClient _client;
  final Connectivity _connectivity;
  final Future<String> Function()? _resolveDeviceId;
  final Future<void> Function()? _beforeSync;

  Timer? _periodicTimer;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  DateTime? _lastSyncAt;
  DateTime? _lastSyncAttemptAt;
  Duration? _lastSyncDuration;
  String? _lastError;
  // B2 FIX: debounced sync after event writes (ENG-01).
  // 10s debounce, 30s max wait — flush on event stream calm.
  // Prevents duplicate Firestore writes when events arrive rapidly.
  Timer? _debounceTimer;
  Timer? _maxWaitTimer;
  static const _debounceMs = 10_000; // 10s
  static const _maxWaitMs = 30_000; // 30s

  // MethodChannel for native sync-trigger coordination (Android Worker → Dart)
  static const _triggerChannel = MethodChannel('cognitrack/sync_trigger');
  int _successfulSyncsToday = 0;
  int _totalSyncsToday = 0;
  String? _lastSyncDate;
  // B1 FIX: guard against concurrent syncNow() calls.
  // The 15-min timer, AppLifecycleState.paused, connectivity-restore, and
  // manual refresh() can all fire simultaneously. Without this flag,
  // _flushPendingQueue() is entered concurrently and fires duplicate Firestore
  // writes and races on local queue acknowledgements.
  bool _isSyncing = false;
  bool _started = false;
  bool _stopped = false;

  // demo mode — set to true by main_demo.dart via the isDemo constructor param.
  // When true, syncNow() and _flushPendingQueue() are no-ops so no real data
  // is ever written to Firestore during a demo run.
  final bool _isDemo;
  final bool _isAndroid;

  static const _syncIntervalMinutes = 15;

  // Metrics stream controller for real-time observability
  final _metricsController = StreamController<SyncHealthMetrics>.broadcast();

  SyncEngine({
    required SQLiteStore store,
    required FirestoreClient client,
    Connectivity? connectivity,
    Future<String> Function()? resolveDeviceId,
    Future<void> Function()? beforeSync,
    bool isDemo = false,
    bool? isAndroid,
  }) : _store = store,
       _client = client,
       _connectivity = connectivity ?? Connectivity(),
       _resolveDeviceId = resolveDeviceId,
       _beforeSync = beforeSync,
       _isAndroid = isAndroid ?? io.Platform.isAndroid,
       _isDemo = isDemo;

  /// Stream of sync health metrics for observability / debugging UI
  Stream<SyncHealthMetrics> get metricsStream => _metricsController.stream;

  /// Current sync health snapshot
  Future<SyncHealthMetrics> getMetrics() async {
    final allPending = await _store.getAllPendingSyncs();
    final failedCount = allPending.where((r) => r.status == 'failed').length;

    // Check actual connectivity, not just that _connectivity object exists
    var hasConnection = false;
    if (!_isDemo) {
      try {
        final connectivityResults = await _connectivity.checkConnectivity();
        hasConnection = connectivityResults.any(
          (r) => r != ConnectivityResult.none,
        );
      } on MissingPluginException {
        // A platform without this plugin cannot establish connectivity status.
      }
    }

    return SyncHealthMetrics(
      lastSyncAt: _lastSyncAt,
      lastSyncAttemptAt: _lastSyncAttemptAt,
      pendingQueueSize: allPending.where((r) => r.status == 'pending').length,
      failedSyncCount: failedCount,
      totalSyncsToday: _totalSyncsToday,
      successfulSyncsToday: _successfulSyncsToday,
      lastSyncDuration: _lastSyncDuration,
      lastError: _lastError,
      isOnline: _client.isAuthenticated && hasConnection,
      isSyncing: _isSyncing,
    );
  }

  void _emitMetrics() {
    if (_stopped) return;
    getMetrics()
        .then((metrics) {
          if (!_metricsController.isClosed) _metricsController.add(metrics);
        })
        .catchError((Object e) {
          if (!_stopped) debugPrint('[SyncEngine] Failed to emit metrics: $e');
        });
  }

  // ── Debounced sync ──────────────────────────────────────────────────────

  /// Trigger debounced sync after event writes.
  /// 10s debounce, 30s max wait — flushes when the event stream goes quiet.
  /// Each call resets the debounce timer; the max-wait timer is created once
  /// and fires if the debounce never completes.
  void triggerDebouncedSync() {
    if (_isDemo || _stopped) return;
    _debounceTimer?.cancel();
    _debounceTimer = Timer(const Duration(milliseconds: _debounceMs), () {
      _debounceTimer = null;
      _maxWaitTimer?.cancel();
      _maxWaitTimer = null;
      unawaited(syncNow());
    });
    // Only create the max-wait timer if it doesn't already exist
    _maxWaitTimer ??= Timer(const Duration(milliseconds: _maxWaitMs), () {
      _maxWaitTimer = null;
      _debounceTimer?.cancel();
      _debounceTimer = null;
      unawaited(syncNow());
    });
  }

  /// Cancel any pending debounced sync. Call before shutdown.
  void cancelDebouncedSync() {
    _debounceTimer?.cancel();
    _maxWaitTimer?.cancel();
    _debounceTimer = null;
    _maxWaitTimer = null;
  }

  // ── Lifecycle ──────────────────────────────────────────────────────────────

  void start() {
    if (_isDemo || _started || _stopped) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    // Drain any pending sync trigger from Android Worker (app was closed)
    if (_isAndroid) unawaited(_drainPendingSyncTrigger());
    // 15-minute periodic sync
    _periodicTimer = Timer.periodic(
      const Duration(minutes: _syncIntervalMinutes),
      (_) => syncNow(),
    );

    // Sync when connectivity is restored
    _connectivitySub = _connectivity.onConnectivityChanged.listen((results) {
      final hasConnection = results.any((r) => r != ConnectivityResult.none);
      if (hasConnection) unawaited(syncNow());
    });
  }

  /// Check the native side for a pending sync trigger (written by Android
  /// Worker when the app was closed). If found, drain it and sync now.
  Future<void> _drainPendingSyncTrigger() async {
    try {
      final hasTrigger = await _triggerChannel.invokeMethod<bool>(
        'hasPendingSyncTrigger',
      );
      if (hasTrigger == true) {
        await _triggerChannel.invokeMethod('drainSyncTrigger');
        unawaited(syncNow());
      }
    } catch (e) {
      debugPrint('[SyncEngine] Failed to check sync trigger: $e');
    }
  }

  void stop() {
    if (_stopped) return;
    _stopped = true;
    cancelDebouncedSync();
    if (_started) WidgetsBinding.instance.removeObserver(this);
    _periodicTimer?.cancel();
    _connectivitySub?.cancel();
    _metricsController.close();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        (!_isAndroid && state == AppLifecycleState.resumed)) {
      // didChangeAppLifecycleState cannot be async, so we attach an error
      // handler inline. An unhandled exception inside syncNow() would otherwise
      // become an uncaught zone error crashing the dart:async error handler.
      // The handler must return a SyncResult (Phase 3D.6): a void-returning
      // handler on Future<SyncResult> throws a TypeError at runtime instead
      // of handling the error.
      unawaited(
        syncNow().catchError((Object e, StackTrace st) {
          debugPrint('[SyncEngine] lifecycle sync error: $e\n$st');
          return SyncResult.error;
        }),
      );
    }
  }

  DateTime? get lastSyncAt => _lastSyncAt;

  // ── Main sync flow ────────────────────────────────────────────────────────

  /// Compute today's metrics from local SQLite events and push to Firestore.
  /// Called by timer, lifecycle paused, and manual refresh.
  ///
  /// Returns an honest [SyncResult] (Phase 3D.6) so background callers can
  /// report real outcomes to the OS. Demo mode performs no cloud writes.
  Future<SyncResult> syncNow() async {
    // Demo guard: skip all Firestore writes in demo flavor.
    if (_isDemo) {
      debugPrint('[SyncEngine] demo mode — syncNow() skipped.');
      return SyncResult.skippedDemo;
    }
    if (!_client.isAuthenticated) return SyncResult.unauthenticated;
    // B1 FIX: early-exit if a sync is already in progress.
    if (_isSyncing || _stopped) return SyncResult.busy;
    _isSyncing = true;
    _emitMetrics();

    final today = _todayDate();
    final syncStart = DateTime.now();

    // Reset daily counters on day rollover
    if (_lastSyncDate != null && _lastSyncDate != today) {
      _successfulSyncsToday = 0;
      _totalSyncsToday = 0;
    }
    _totalSyncsToday++;

    _lastSyncDate = today;

    try {
      await _beforeSync?.call();
      final dirty = await _store.pendingCaptureDays();
      for (final date in {...dirty.keys, today}) {
        if (_stopped) return SyncResult.busy;
        if (!_client.isAuthenticated) return SyncResult.unauthenticated;
        final events = await _store.getEventsForDate(date);
        if (events.isEmpty) continue;
        final payload = await _buildPayload(date, events);
        if (payload.totalSwitches != 0 ||
            payload.totalPickups != 0 ||
            payload.totalScreenTime > 0 ||
            payload.breakEvents.isNotEmpty) {
          await _store.persistMetricsAndQueue(
            _payloadToMetricsRow(payload),
            jsonEncode(payload.toFirestore()),
            captureWatermark: dirty[date],
          );
        }
      }
      // Retry older rows even when the new day has no activity yet.
      final delivered = await _flushPendingQueue();
      if (delivered) _successfulSyncsToday++;

      if (_stopped) return SyncResult.busy;
      if (!_client.isAuthenticated) return SyncResult.unauthenticated;
      // A partial upload is not a completed cloud sync. Retried rows must
      // remain visible even if another date was successfully acknowledged.
      final remaining = await _store.getAllPendingSyncs();
      if (remaining.any((row) => row.status == 'failed')) {
        return SyncResult.error;
      }
      return remaining.isEmpty ? SyncResult.synced : SyncResult.queuedForRetry;
    } catch (e) {
      _lastError = e.toString();
      debugPrint('[SyncEngine] sync failed: $e');
      return SyncResult.error;
    } finally {
      _lastSyncAttemptAt = DateTime.now();
      _lastSyncDuration = DateTime.now().difference(syncStart);
      _isSyncing = false;
      _emitMetrics();
    }
  }

  // ── Payload builder ───────────────────────────────────────────────────────

  Future<PhoneSyncPayload> _buildPayload(
    String date,
    List<AppEvent> events,
  ) async {
    // A native active span measures time only. Its polling cadence must
    // never generate debt, sustained-focus rewards, or a recovery reset.
    // Earlier Android versions labelled app exits as idle.
    final cognitiveEvents = events
        .where(
          (e) =>
              e.eventType != EventType.active &&
              !(e.eventType == EventType.idle &&
                  e.appId.startsWith('android.')) &&
              !(e.eventType == EventType.break_ && e.durationMs < minBreakMs),
        )
        .toList();
    final report = calculateCognitiveDebt(cognitiveEvents);

    // Compute phone-specific extras
    final totalSwitches = events
        .where((e) => e.eventType == EventType.switch_)
        .length;
    final totalPickups = events
        .where((event) => event.eventType == EventType.pickup)
        .length;

    // Switch velocity peak (busiest 5-min window)
    final switchEvents = events
        .where((e) => e.eventType == EventType.switch_)
        .toList();

    final hourlySwitches = List.filled(24, 0);
    for (final event in switchEvents) {
      hourlySwitches[DateTime.fromMillisecondsSinceEpoch(
        event.timestamp,
      ).hour]++;
    }

    // Scan all 5-min windows and keep the maximum
    double velocityPeak = 0.0;
    int left = 0;
    for (int right = 0; right < switchEvents.length; right++) {
      while (switchEvents[right].timestamp - switchEvents[left].timestamp >
          fiveMinMs) {
        left++;
      }
      final count = right - left + 1;
      final v = count / 5.0;
      if (v > velocityPeak) velocityPeak = v;
    }

    // Legacy Android exits held the duration of a completed app visit.
    // Manual iOS sessions still carry duration on their switch row.
    final usage = events
        .where(
          (e) =>
              e.eventType == EventType.active ||
              e.eventType == EventType.switch_ ||
              (e.eventType == EventType.idle && e.appId.startsWith('android.')),
        )
        .toList();
    final totalMs = usage.fold<int>(0, (sum, e) => sum + e.durationMs);
    final totalScreenTime = totalMs / 3600000.0;
    final breakdown = _computeCategoryBreakdown(usage, totalMs);
    final breakEvents = extractBreakEvents(cognitiveEvents, report.hourlyDebt);

    final deviceId = await (_resolveDeviceId?.call() ?? _getDeviceId());
    final timezone = await _getDeviceTimezone();

    return PhoneSyncPayload(
      date: date,
      deviceId: deviceId,
      platform: _isAndroid ? 'android' : 'ios',
      cognitiveDebt: report.cognitiveDebt,
      cognitiveLoadPct: report.cognitiveLoadPct,
      wmCapacityRemaining: report.wmCapacityRemaining,
      residueAtEOD: report.residueAtEOD,
      totalScreenTime: totalScreenTime,
      totalTimeMs: totalMs,
      hourlySwitches: hourlySwitches,
      totalSwitches: totalSwitches,
      totalPickups: totalPickups,
      switchVelocityPeak: velocityPeak,
      categoryBreakdown: breakdown,
      peakLoadHour: report.peakLoadHour,
      hourlyLoad: report.hourlyDebt,
      lastUpdated: DateTime.now().toUtc().toIso8601String(),
      timezone: timezone, // ENG-09: IANA timezone for hourly bucket alignment
      breakEvents: breakEvents, // CRITICAL-1 FIX
      schemaVersion: syncPayloadSchemaVersion,
    );
  }

  CategoryBreakdown _computeCategoryBreakdown(
    List<AppEvent> events,
    int activeMs,
  ) {
    if (activeMs == 0) {
      return const CategoryBreakdown(
        productive: 0,
        tools: 0,
        entertainment: 0,
        social: 0,
        passiveWaste: 0,
      );
    }

    final msPerCategory = <Category, int>{};
    for (final e in events) {
      msPerCategory[e.category] =
          (msPerCategory[e.category] ?? 0) + e.durationMs;
    }

    // Largest remainders keep integer percentages at 100 without assigning
    // rounding error to a category with no measured activity.
    final scaled = [
      for (final c in Category.values) 100 * (msPerCategory[c] ?? 0),
    ];
    final percentages = [for (final value in scaled) value ~/ activeMs];
    final order = Category.values.toList()
      ..sort((a, b) {
        final diff =
            (scaled[b.index] % activeMs) - (scaled[a.index] % activeMs);
        return diff != 0 ? diff : a.index.compareTo(b.index);
      });
    final unassigned = 100 - percentages.reduce((a, b) => a + b);
    for (final c in order.take(unassigned)) {
      percentages[c.index]++;
    }
    double percent(Category c) => percentages[c.index].toDouble();
    return CategoryBreakdown(
      productive: percent(Category.productive),
      tools: percent(Category.tools),
      entertainment: percent(Category.entertainment),
      social: percent(Category.social),
      passiveWaste: percent(Category.passiveWaste),
    );
  }

  // ── Pending queue ─────────────────────────────────────────────────────────

  /// Send only due rows. All new snapshots are persisted before this point.
  Future<bool> _flushPendingQueue() async {
    if (_isDemo || _stopped || !_client.isAuthenticated) return false;
    final pending = await _store.getReadyPendingSyncs();
    var delivered = false;
    for (final row in pending) {
      if (_stopped || !_client.isAuthenticated) break;
      try {
        final payload = PhoneSyncPayload.fromFirestore(
          Map<String, dynamic>.from(jsonDecode(row.payload) as Map),
        );
        if (payload.date != row.date) {
          throw const FormatException('Queue date does not match payload date');
        }
        // A queue physically belongs to one installation as well as one UID.
        if (_store.account != null) {
          _store.account!.requireCurrent();
          if (payload.deviceId != _store.account!.deviceId) {
            throw const FormatException(
              'Queue installation does not match owner',
            );
          }
        }
        if (_stopped || !_client.isAuthenticated) break;
        await _client.writePhoneMetrics(payload);
        if (_stopped || !_client.isAuthenticated) break;
        await _store.acknowledgePendingSync(row);
        _lastSyncAt = DateTime.now();
        _lastError = null;
        delivered = true;
        try {
          await _client.updateDeviceLastSeen(payload.deviceId);
        } catch (e) {
          // A heartbeat failure does not invalidate an acknowledged upload.
          debugPrint('[SyncEngine] device heartbeat failed: $e');
        }
      } catch (e, st) {
        _lastError = e.toString();
        debugPrint('[SyncEngine] pending retry failed: $e\n$st');
        if (_stopped || !_client.isAuthenticated) break;
        await _store.updatePendingSyncRetry(row.date, row.retryCount + 1);
      }
    }
    return delivered;
  }

  // ── Device registration ────────────────────────────────────────────────────

  /// Register device on first launch. Safe to call on every launch (idempotent).
  Future<void> registerDevice() async {
    if (_isDemo || _stopped || !_client.isAuthenticated) return;

    final deviceId = await (_resolveDeviceId?.call() ?? _getDeviceId());

    // B6 FIX: Platform.localHostname leaks a user-identifiable string
    // (e.g. "gaurav-galaxy-s24"). Use the model number only — no username.
    String displayName;
    if (_isAndroid) {
      final android = await DeviceInfoPlugin().androidInfo;
      displayName = 'Android ${android.model}';
    } else {
      final ios = await DeviceInfoPlugin().iosInfo;
      displayName = 'iPhone ${ios.utsname.machine}';
    }

    await _client.registerDevice(
      deviceId: deviceId,
      platform: _isAndroid ? 'android' : 'ios',
      displayName: displayName,
    );
  }

  // ── Helpers ───────────────────────────────────────────────────────────────

  String _todayDate() => DateFormat('yyyy-MM-dd').format(DateTime.now());

  Future<String> _getDeviceId() async =>
      _store.account?.deviceId ??
      await loadInstallationDeviceId(await SharedPreferences.getInstance());

  /// Android supplies its actual zone ID. Preserve the existing iOS fallback.
  Future<String> _getDeviceTimezone() async {
    if (_isAndroid) return UsageStatsCollector.timeZoneId();
    try {
      // Dart's Intl doesn't have a direct timezone API in all versions.
      // Use platform channel or compute from date offset.
      // For now, return the system timezone via Intl.DateTimeFormat equivalent.
      // On Flutter, we can use the package:intl or compute from local/UTC offset.
      final now = DateTime.now();
      final offsetMinutes = now.timeZoneOffset.inMinutes;
      final offsetHours = offsetMinutes / 60;

      // Map common offsets to IANA zones (simplified mapping)
      // A production app would use a proper timezone database lookup.
      // For ENG-09, we capture the offset-based identifier.
      final sign = offsetMinutes >= 0 ? '+' : '-';
      final absHours = offsetHours.abs().toInt();
      final absMinutes = (offsetHours.abs() * 60) % 60;
      final tzId =
          'Etc/GMT$sign${absHours.toString().padLeft(2, '0')}:${absMinutes.toString().padLeft(2, '0')}';

      return tzId;
    } catch (e) {
      debugPrint('[SyncEngine] Failed to get timezone: $e');
      return 'UTC';
    }
  }

  DailyMetricsRow _payloadToMetricsRow(PhoneSyncPayload p) => DailyMetricsRow(
    date: p.date,
    cognitiveDebt: p.cognitiveDebt,
    cognitiveLoadPct: p.cognitiveLoadPct,
    wmCapacityRemaining: p.wmCapacityRemaining,
    residueAtEOD: p.residueAtEOD,
    totalSwitches: p.totalSwitches,
    totalPickups: p.totalPickups,
    totalScreenTime: p.totalScreenTime,
    switchVelocityPeak: p.switchVelocityPeak,
    peakLoadHour: p.peakLoadHour,
    hourlyLoad: jsonEncode(p.hourlyLoad),
    categoryBreakdown: jsonEncode(p.categoryBreakdown.toMap()),
    synced: 0,
    updatedAt: DateTime.now().millisecondsSinceEpoch,
  );
}
