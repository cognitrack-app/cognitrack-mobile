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
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';

import '../cognitive_engine/cognitive_engine.dart';
import '../cognitive_engine/models.dart';
import '../cognitive_engine/break_extractor.dart'; // CRITICAL-1 FIX
import '../cognitive_engine/constants.dart'; // schema version
import '../database/sqlite_store.dart';
import '../device_id.dart';
import 'firestore_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import '../../platform/android/screen_on_receiver.dart';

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
  // BUG-05 / BUG-16: inject singleton — not constructed per-sync
  final ScreenOnReceiver _screenOnReceiver;
  final Future<String> Function()? _resolveDeviceId;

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

  static const _syncIntervalMinutes = 15;

  // Metrics stream controller for real-time observability
  final _metricsController = StreamController<SyncHealthMetrics>.broadcast();

  SyncEngine({
    required SQLiteStore store,
    required FirestoreClient client,
    Connectivity? connectivity,
    ScreenOnReceiver? screenOnReceiver,
    Future<String> Function()? resolveDeviceId,
    bool isDemo = false,
  }) : _store = store,
       _client = client,
       _connectivity = connectivity ?? Connectivity(),
       _screenOnReceiver = screenOnReceiver ?? ScreenOnReceiver(),
       _resolveDeviceId = resolveDeviceId,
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
    getMetrics()
        .then((metrics) {
          if (!_metricsController.isClosed) _metricsController.add(metrics);
        })
        .catchError((Object e) {
          debugPrint('[SyncEngine] Failed to emit metrics: $e');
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
    if (io.Platform.isAndroid) unawaited(_drainPendingSyncTrigger());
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
    if (state == AppLifecycleState.paused) {
      // didChangeAppLifecycleState cannot be async, so we attach an error
      // handler inline. An unhandled exception inside syncNow() would otherwise
      // become an uncaught zone error crashing the dart:async error handler.
      unawaited(
        syncNow().catchError(
          (Object e, StackTrace st) =>
              debugPrint('[SyncEngine] paused sync error: $e\n$st'),
        ),
      );
    }
  }

  DateTime? get lastSyncAt => _lastSyncAt;

  // ── Main sync flow ────────────────────────────────────────────────────────

  /// Compute today's metrics from local SQLite events and push to Firestore.
  /// Called by timer, lifecycle paused, and manual refresh.
  /// No-op in demo mode — metrics are pre-seeded, no Firestore writes needed.
  Future<void> syncNow() async {
    // Demo guard: skip all Firestore writes in demo flavor.
    if (_isDemo) {
      debugPrint('[SyncEngine] demo mode — syncNow() skipped.');
      return;
    }
    // B1 FIX: early-exit if a sync is already in progress.
    if (!_client.isAuthenticated || _isSyncing || _stopped) return;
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

    // DAY ROLLOVER FIX: Reset pickup counter at midnight regardless of sync success.
    // The Kotlin BroadcastReceiver increments pickups continuously; if the device
    // is offline at midnight, the counter would never reset, causing next day's
    // pickups to be counted under the previous day. Check and reset here before
    // building the payload so the correct daily count is used.
    if (io.Platform.isAndroid &&
        _lastSyncDate != null &&
        _lastSyncDate != today) {
      debugPrint(
        '[SyncEngine] Day rollover detected: $_lastSyncDate → $today, resetting pickup counter',
      );
      await _screenOnReceiver.resetCounter().catchError(
        (Object e) => debugPrint('[SyncEngine] resetCounter failed: $e'),
      );
    }
    _lastSyncDate = today;

    try {
      final events = await _store.getEventsForDate(today);
      if (events.isNotEmpty) {
        final payload = await _buildPayload(today, events);
        // Never overwrite existing cloud data with a fresh-install zero row.
        if (payload.totalSwitches != 0 || payload.totalScreenTime >= 0.001) {
          await _store.persistMetricsAndQueue(
            _payloadToMetricsRow(payload),
            jsonEncode(payload.toFirestore()),
          );
        }
      }
      // Retry older rows even when the new day has no activity yet.
      if (await _flushPendingQueue()) _successfulSyncsToday++;
    } catch (e) {
      _lastError = e.toString();
      debugPrint('[SyncEngine] sync failed: $e');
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
    final report = calculateCognitiveDebt(events);

    // Compute phone-specific extras
    final totalSwitches = events
        .where((e) => e.eventType == EventType.switch_)
        .length;
    // BUG-05: reuse injected singleton — no new channel handle per sync
    final totalPickups = io.Platform.isAndroid
        ? await _screenOnReceiver.getTodayPickupCount()
        : events.where((event) => event.eventType == EventType.pickup).length;

    // Switch velocity peak (busiest 5-min window)
    final switchEvents = events
        .where((e) => e.eventType == EventType.switch_)
        .toList();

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

    // Total screen time (sum of durationMs for all events → hours)
    final totalMs = events.fold<int>(0, (sum, e) => sum + e.durationMs);
    final totalScreenTime = totalMs / 3600000.0;

    // Category breakdown denominator: only switch events (active intent), matching desktop batchProcessor.ts
    final switchMs = events
        .where((e) => e.eventType == EventType.switch_)
        .fold<int>(0, (sum, e) => sum + e.durationMs);
    final breakdown = _computeCategoryBreakdown(events, switchMs);

    // CRITICAL-1 FIX: extract break events from idle markers so the Cloud
    // Function can compute recovery_verified_break_minutes and recovery radar.
    final breakEvents = extractBreakEvents(events, report.hourlyDebt);

    final deviceId = await (_resolveDeviceId?.call() ?? _getDeviceId());
    final timezone = await _getDeviceTimezone();

    return PhoneSyncPayload(
      date: date,
      deviceId: deviceId,
      platform: io.Platform.isAndroid ? 'android' : 'ios',
      cognitiveDebt: report.cognitiveDebt,
      cognitiveLoadPct: report.cognitiveLoadPct,
      wmCapacityRemaining: report.wmCapacityRemaining,
      residueAtEOD: report.residueAtEOD,
      totalScreenTime: totalScreenTime,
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
    int switchMs,
  ) {
    if (switchMs == 0) {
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
      if (e.eventType != EventType.switch_) continue;
      msPerCategory[e.category] =
          (msPerCategory[e.category] ?? 0) + e.durationMs;
    }

    // Tools apps (Terminal, Settings, IDE) are cognitively active.
    // Keep tools as a separate category to match desktop DesktopCategoryBreakdown (5 categories).
    // This ensures cross-platform parity for fragmentation and category analysis.
    // Only switch events are counted (active intent), matching desktop batchProcessor.ts.
    final toolsMs = msPerCategory[Category.tools] ?? 0;
    final productiveMs = msPerCategory[Category.productive] ?? 0;

    // Compute raw percentages
    double rawPct(int ms) => (ms / switchMs * 100);

    final rawProductive = rawPct(productiveMs);
    final rawTools = rawPct(toolsMs);
    final rawEntertainment = rawPct(msPerCategory[Category.entertainment] ?? 0);
    final rawSocial = rawPct(msPerCategory[Category.social] ?? 0);

    // ROUNDING FIX: Use floor for first four categories, let passiveWaste absorb remainder
    // so the sum is always exactly 100. Matches desktop batchProcessor.ts logic.
    final productive = rawProductive.floor();
    final tools = rawTools.floor();
    final entertainment = rawEntertainment.floor();
    final social = rawSocial.floor();
    final passiveWaste = 100 - productive - tools - entertainment - social;

    return CategoryBreakdown(
      productive: productive.toDouble(),
      tools: tools.toDouble(),
      entertainment: entertainment.toDouble(),
      social: social.toDouble(),
      passiveWaste: passiveWaste.toDouble(),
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
        await _client.writePhoneMetrics(payload);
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
    if (io.Platform.isAndroid) {
      final android = await DeviceInfoPlugin().androidInfo;
      displayName = 'Android ${android.model}';
    } else {
      final ios = await DeviceInfoPlugin().iosInfo;
      displayName = 'iPhone ${ios.utsname.machine}';
    }

    await _client.registerDevice(
      deviceId: deviceId,
      platform: io.Platform.isAndroid ? 'android' : 'ios',
      displayName: displayName,
    );
  }

  // ── Helpers ───────────────────────────────────────────────────────────────

  String _todayDate() => DateFormat('yyyy-MM-dd').format(DateTime.now());

  String? _cachedDeviceId;

  // Secure storage for iOS fallback device ID (survives app reinstall, backup/restore)
  static const _secureStorage = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
    // ENG-15: App Group for cross-extension data sharing (iOS DeviceActivityMonitorExtension)
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
      groupId: 'group.cognitrack',
    ),
  );
  static const _fallbackKey = 'cognitrack_fallback_device_uuid';
  // App Group identifier for cross-extension data sharing (iOS)
  // Must match the App Group configured in Xcode (e.g., "group.cognitrack")
  static const _fallbackKeyAppGroup =
      'cognitrack_fallback_device_uuid_appgroup';

  Future<String> _getDeviceId() async {
    if (_cachedDeviceId != null) return _cachedDeviceId!;
    final info = DeviceInfoPlugin();
    String rawId;
    if (io.Platform.isAndroid) {
      final android = await info.androidInfo;
      rawId = android.id; // Android Settings.Secure.ANDROID_ID
    } else {
      final ios = await info.iosInfo;
      // BUG-03: identifierForVendor is null after factory reset / MDM.
      // Fall back to a persistent random UUID stored in Keychain so every
      // device gets a unique ID rather than all colliding on the same
      // SHA-256('unknown-ios'). Keychain survives app reinstall and backup/restore.
      final idfv = ios.identifierForVendor;
      if (idfv != null && idfv.isNotEmpty) {
        rawId = idfv;
      } else {
        // Try App Group first (shared with DeviceActivityMonitorExtension)
        var stored = await _secureStorage.read(
          key: _fallbackKeyAppGroup,
          aOptions: const AndroidOptions(encryptedSharedPreferences: true),
          iOptions: const IOSOptions(
            accessibility: KeychainAccessibility.first_unlock_this_device,
          ),
        );
        stored ??= await _secureStorage.read(key: _fallbackKey);
        if (stored == null) {
          stored = const Uuid().v4();
          // Write to both App Group (for extension access) and main Keychain
          await _secureStorage.write(
            key: _fallbackKeyAppGroup,
            value: stored,
            aOptions: const AndroidOptions(encryptedSharedPreferences: true),
            iOptions: const IOSOptions(
              accessibility: KeychainAccessibility.first_unlock_this_device,
            ),
          );
          await _secureStorage.write(key: _fallbackKey, value: stored);
        }
        rawId = stored;
      }
    }
    _cachedDeviceId = computeDeviceId(rawId);
    return _cachedDeviceId!;
  }

  /// ENG-09: Get IANA timezone from the device.
  /// Uses Intl API (available on both Android and iOS via Dart).
  static Future<String> _getDeviceTimezone() async {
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
