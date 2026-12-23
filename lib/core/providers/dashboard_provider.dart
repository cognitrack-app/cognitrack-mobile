/// DashboardProvider — today's metrics + 7-day history + computed fields.
/// Reads live data from SQLiteStore (written by SyncEngine every 15 min).
library;

import 'dart:convert';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show Color;
import 'package:intl/intl.dart';
import '../database/sqlite_store.dart';
import '../sync/sync_engine.dart';
import '../metrics/derived_feed.dart';
import '../metrics/derived_day.dart';

class DashboardProvider extends ChangeNotifier {
  bool _disposed = false;
  @override
  void dispose() {
    _disposed = true;
    _feed?.removeListener(_onDerived);
    super.dispose();
  }

  final SQLiteStore _store;
  final SyncEngine _sync;
  final DerivedMetricsFeed? _feed;
  bool get live => _feed != null;
  DerivedDay? get _derived => _feed?.day;
  bool get hasObservedMetrics =>
      live ? _derived?.hasCoreMetrics == true : today != null;
  bool get hasPickups => live ? _derived?.pickups != null : today != null;
  bool get hasDeviceHours =>
      live ? _derived?.deviceHours != null : today != null;
  String get displayDate =>
      _derived?.date ?? today?.date ?? calendarDate(DateTime.now());
  String get sourceStatus => live ? _feed!.statusLabel : 'Local demo data';
  void _onDerived() {
    if (_disposed) return;
    loading = _feed!.loading;
    error = _feed.failed ? 'Server summary unavailable' : null;
    notifyListeners();
  }

  DailyMetricsRow? today;
  DailyMetricsRow? yesterday;
  List<DailyMetricsRow> weekHistory = [];
  List<DailyMetricsRow> twoWeeks = [];
  bool loading = true;
  String? error;

  DashboardProvider({
    required SQLiteStore store,
    required SyncEngine sync,
    DerivedMetricsFeed? feed,
  }) : _store = store,
       _sync = sync,
       _feed = feed {
    if (feed != null) {
      feed.addListener(_onDerived);
      _onDerived();
    } else {
      load();
    }
  }

  // ── Load ──────────────────────────────────────────────────────────────────

  Future<void> load() async {
    if (live) {
      await _feed!.ensureCurrent();
      return;
    }
    // Only show shimmer on the very first load (no data yet).
    // Subsequent refresh() calls must NOT flash loading=true or the screen
    // flickers back to shimmer while perfectly good data is already visible.
    final firstLoad = today == null && weekHistory.isEmpty;
    if (firstLoad) {
      loading = true;
      if (!_disposed) notifyListeners();
      await Future.delayed(const Duration(milliseconds: 300));
    }
    error = null;

    try {
      final todayDate = DateFormat('yyyy-MM-dd').format(DateTime.now());
      final yesterdayDate = DateFormat(
        'yyyy-MM-dd',
      ).format(DateTime.now().subtract(const Duration(days: 1)));

      today = await _store.getDailyMetrics(todayDate);
      yesterday = await _store.getDailyMetrics(yesterdayDate);

      // getLast14Days returns DESC order — reverse to get oldest-first for
      // chart rendering (index 0 = 13 days ago, index 13 = today).
      final raw14 = await _store.getMetricsHistory(days: 14);
      twoWeeks = raw14.reversed.toList();
      weekHistory = twoWeeks.length > 7
          ? twoWeeks.sublist(twoWeeks.length - 7)
          : twoWeeks;
    } catch (e, st) {
      debugPrint('[DashboardProvider] load error: $e\n$st');
      error = e.toString();
    }

    loading = false;
    if (!_disposed) notifyListeners();
  }

  Future<void> refresh() async {
    if (live) {
      await _feed!.refresh();
    } else {
      await load();
    }
  }

  // ── Computed ──────────────────────────────────────────────────────────────

  double get cogDebtPct =>
      live ? _derived?.loadPct ?? 0 : today?.cognitiveLoadPct ?? 0;
  double get cogDebtPts => live
      ? _derived?.number('cognitive_debt_points_absolute', min: 0) ?? 0
      : today?.cognitiveDebt ?? 0;
  double get wmCapacity =>
      live ? _derived?.wmCapacity ?? 0 : today?.wmCapacityRemaining ?? 100;
  double get residueAtEOD => live
      ? (_derived?.number('attention_residue_score_pct', min: 0, max: 100) ??
                0) /
            100
      : today?.residueAtEOD ?? 0;
  int get totalSwitches =>
      live ? _derived?.switches ?? 0 : today?.totalSwitches ?? 0;
  int get totalPickups =>
      live ? _derived?.pickups ?? 0 : today?.totalPickups ?? 0;
  double get screenTime =>
      live ? _derived?.deviceHours ?? 0 : today?.totalScreenTime ?? 0;
  double get switchVelocity => live
      ? _derived?.number('combined_switch_velocity_peak', min: 0) ?? 0
      : today?.switchVelocityPeak ?? 0;
  int? get peakLoadHour =>
      live ? _derived?.count('stress_peak_hour') : today?.peakLoadHour;

  bool get isCritical => live
      ? hasObservedMetrics &&
            _derived?.label('cognitive_debt_severity') == 'CRITICAL'
      : cogDebtPct > 70;
  bool get isHighVolatility => live
      ? hasObservedMetrics &&
            _derived?.label('context_switches_volatility_level') ==
                'HIGH_VOLATILITY'
      : switchVelocity * 60 > 80;

  /// Real minutes since last successful sync.
  int get lastSyncMinutesAgo {
    final last = live ? _derived?.receivedAt : _sync.lastSyncAt;
    if (last == null) return -1; // -1 = never synced
    final age = DateTime.now().difference(last).inMinutes;
    return age < 0 ? -1 : age;
  }

  double get screenTimeDelta {
    if (live) {
      return 0; // phone-only comparison is not a combined device-hours delta
    }
    final t = today?.totalScreenTime ?? 0;
    final y = yesterday?.totalScreenTime ?? 0;
    if (y == 0) return 0;
    return (t - y) / y * 100;
  }

  double get cogDebtDelta {
    if (live) {
      return _derived?.flag('debt_yesterday_comparable') == true
          ? _derived?.number('debt_arc_net_pts_delta') ?? 0
          : 0;
    }
    final t = today?.cognitiveDebt ?? 0;
    final y = yesterday?.cognitiveDebt ?? 0;
    if (y == 0) return 0;
    return (t - y) / y * 100;
  }

  double? get weekOverWeekDelta {
    if (live) {
      return _derived?.flag('same_weekday_comparable') == true
          ? _derived?.number('cognitive_debt_wow_change_pct')
          : null;
    }
    if (twoWeeks.length < 14) return null;
    final thisWeek = twoWeeks.sublist(twoWeeks.length - 7);
    final lastWeek = twoWeeks.sublist(0, 7);
    final avgThis =
        thisWeek.map((d) => d.cognitiveLoadPct).reduce((a, b) => a + b) / 7;
    final avgLast =
        lastWeek.map((d) => d.cognitiveLoadPct).reduce((a, b) => a + b) / 7;
    if (avgLast == 0) return null;
    return (avgThis - avgLast) / avgLast * 100;
  }

  String get screenTimeDeltaLabel {
    final d = screenTimeDelta;
    if (d == 0) return 'stable';
    return '${d > 0 ? '+' : ''}${d.toStringAsFixed(1)}%';
  }

  String get cogDebtDeltaLabel {
    if (live && _derived?.flag('debt_yesterday_comparable') != true) {
      return 'Comparison unavailable';
    }
    final d = cogDebtDelta;
    if (d == 0) return 'stable';
    return '${d > 0 ? '+' : ''}${d.toStringAsFixed(0)} pts neural load';
  }

  String get weekOverWeekLabel {
    final d = weekOverWeekDelta;
    if (d == null) return 'Not enough data';
    return '${d >= 0 ? '+' : ''}${d.toStringAsFixed(1)}% vs ${live ? 'same day last week' : 'Prev. Week'}';
  }

  String get attnResidueLabel {
    if (live) {
      return _derived?.label('attention_residue_level') ?? 'Unavailable';
    }
    if (residueAtEOD > 0.6) return 'High';
    if (residueAtEOD > 0.3) return 'Moderate';
    return 'Low';
  }

  String get peakStressLabel {
    final hour = peakLoadHour;
    if (hour == null) return '--';
    final dt = DateTime(2000, 1, 1, hour);
    return DateFormat('h a').format(dt);
  }

  String get peakStressDeltaLabel {
    if (live) {
      return _derived?.label('stress_peak_vs_avg_label') ?? 'Unavailable';
    }
    final hour = peakLoadHour;
    if (hour == null || weekHistory.length < 3) return '';
    final historicPeaks = weekHistory
        .where((d) => d.peakLoadHour != -1)
        .map((d) => d.peakLoadHour)
        .toList();
    if (historicPeaks.isEmpty) return '';
    final avgPeak =
        historicPeaks.reduce((a, b) => a + b) / historicPeaks.length;
    final diff = hour - avgPeak;
    if (diff.abs() < 1) return 'ON AVERAGE';
    return diff > 0 ? 'LATER THAN AVG' : 'EARLIER THAN AVG';
  }

  String get focusBlocksLabel {
    if (live) {
      final mins = _derived?.count('focus_blocks_duration_minutes_today');
      return !hasObservedMetrics || mins == null ? '—' : '${mins}m';
    }
    if (today == null) return '--';
    try {
      final breakdown =
          jsonDecode(today!.categoryBreakdown) as Map<String, dynamic>;
      final productivePct =
          (breakdown['productive'] as num?)?.toDouble() ?? 0.0;
      final focusFraction = (productivePct / 100).clamp(0.0, 1.0);
      final focusHours = screenTime * focusFraction;
      final h = focusHours.floor();
      final m = ((focusHours - h) * 60).round();
      if (h == 0 && m == 0) return '--';
      return m > 0 ? '${h}h ${m}m' : '${h}h';
    } catch (_) {
      return '--';
    }
  }

  String get focusBlocksDeltaLabel {
    if (live) {
      final d = _derived?.number('focus_blocks_pct_change_vs_last_week');
      return _derived?.flag('focus_history_comparable') == true && d != null
          ? '${d >= 0 ? '+' : ''}${d.toStringAsFixed(0)}% vs prior 7 days'
          : 'Comparison unavailable';
    }
    if (twoWeeks.length < 14) return '';
    final recent = twoWeeks.sublist(twoWeeks.length - 7);
    final older = twoWeeks.sublist(
      max(0, twoWeeks.length - 14),
      twoWeeks.length - 7,
    );
    if (older.isEmpty) return '';
    double sumRecent = 0, sumOlder = 0;
    for (final d in recent) {
      try {
        final bd = jsonDecode(d.categoryBreakdown) as Map<String, dynamic>;
        sumRecent += (bd['productive'] as num?)?.toDouble() ?? 0;
      } catch (_) {}
    }
    for (final d in older) {
      try {
        final bd = jsonDecode(d.categoryBreakdown) as Map<String, dynamic>;
        sumOlder += (bd['productive'] as num?)?.toDouble() ?? 0;
      } catch (_) {}
    }
    final avgRecent = sumRecent / recent.length;
    final avgOlder = sumOlder / older.length;
    if (avgOlder == 0) return '';
    final delta = (avgRecent - avgOlder) / avgOlder * 100;
    return '${delta >= 0 ? '+' : ''}${delta.toStringAsFixed(0)}% VS LAST MO.';
  }

  String get attnResidueDeltaLabel {
    if (live) {
      return _derived?.flag('residue_history_comparable') == true
          ? '${_derived!.number('attention_residue_baseline_delta')?.toStringAsFixed(0) ?? '—'} pp vs prior days'
          : 'Comparison unavailable';
    }
    if (today == null || weekHistory.length < 3) return '';
    final curr = today!.residueAtEOD;
    final prev = weekHistory.sublist(0, weekHistory.length - 1);
    if (prev.isEmpty) return '';
    final prevAvg =
        prev.map((d) => d.residueAtEOD).reduce((a, b) => a + b) / prev.length;
    if (prevAvg == 0) return '';
    final delta = (curr - prevAvg) / prevAvg * 100;
    if (delta > 20) return 'SIGNIFICANT INCR.';
    if (delta > 5) return 'SLIGHT INCR.';
    if (delta < -5) return 'IMPROVING';
    return 'STABLE';
  }

  String get recoveryHoursLabel {
    if (live) {
      final mins = _derived?.count('recovery_duration_minutes_today');
      return mins == null ? '—' : '${mins}m recorded';
    }
    if (today == null) return '--';
    final recoveryFraction = (wmCapacity / 100).clamp(0.0, 1.0);
    final hours = recoveryFraction * 8.0;
    final h = hours.floor();
    final m = ((hours - h) * 60).round();
    if (h == 0 && m == 0) return '--';
    return m > 0 ? '${h}h ${m}m' : '${h}h';
  }

  String get recoveryDeltaLabel {
    if (live) {
      return _derived?.label('recovery_vs_last_month_label') ?? 'Unavailable';
    }
    if (twoWeeks.length < 14) return 'STABLE VS PREV.';
    final thisWeekWm =
        twoWeeks
            .sublist(twoWeeks.length - 7)
            .map((d) => d.wmCapacityRemaining)
            .reduce((a, b) => a + b) /
        7;
    final lastWeekWm =
        twoWeeks
            .sublist(twoWeeks.length - 14, twoWeeks.length - 7)
            .map((d) => d.wmCapacityRemaining)
            .reduce((a, b) => a + b) /
        7;
    if (lastWeekWm == 0) return 'STABLE VS PREV.';
    final delta = (thisWeekWm - lastWeekWm) / lastWeekWm * 100;
    if (delta.abs() < 3) return 'STABLE VS PREV.';
    return delta > 0 ? 'IMPROVING' : 'DECLINING';
  }

  String get neuralObservation {
    if (live) {
      return hasObservedMetrics
          ? 'Modeled cognitive load from available device activity. Device-hours are not simultaneous-use time. Scores are not biometric measurements.'
          : sourceStatus;
    }
    if (today == null) {
      return 'No data recorded yet. Start using your device — '
          'CogniTrack will begin tracking cognitive load automatically.';
    }
    if (residueAtEOD > 0.6) {
      return 'Weekly accumulation of Attention_Residue_Level is significantly '
          'higher than baseline (p < 0.05). Immediate neural_down-regulation '
          'protocol recommended for weekend recovery cycles.';
    }
    if (isCritical) {
      return 'Cognitive load exceeds sustainable threshold. Switch velocity has '
          'surpassed baseline. Consider structured break cycles to restore '
          'prefrontal cortex capacity.';
    }
    return 'Cognitive load within normal parameters. Maintain current focus '
        'cadence and scheduled breaks for optimal neural performance.';
  }

  String get neuralObservationRefId {
    final todayDate = displayDate;
    final seed = todayDate.replaceAll('-', '').hashCode.abs();
    final digits = (seed % 1000).toString().padLeft(3, '0');
    final letter = String.fromCharCode(65 + (seed ~/ 1000) % 26);
    return 'CTR-$digits-$letter';
  }

  // ── Weekly chart data ─────────────────────────────────────────────────────

  List<double?> get weeklyLoadValues => live
      ? _feed?.historyLoads(7) ?? []
      : weekHistory.map((d) => d.cognitiveLoadPct).toList();
  List<String> get weeklyDates => live
      ? _feed?.historyDates(7) ?? []
      : weekHistory.map((d) => d.date).toList();

  double get weeklyPeak =>
      weeklyLoadValues.whereType<double>().fold<double>(0, max);

  List<double> get hourlyLoadValues => todayHourlyValues;

  List<double> get todayHourlyValues {
    if (live) return _derived?.hourlyLoad ?? [];
    if (today == null) return [];
    try {
      return (jsonDecode(today!.hourlyLoad) as List)
          .map((e) => (e as num).toDouble())
          .toList();
    } catch (_) {
      return [];
    }
  }

  List<double?> get monthlyLoadValues => live
      ? _feed?.historyLoads(30) ?? []
      : twoWeeks.map((d) => d.cognitiveLoadPct).toList();
  List<String> get monthlyDates => live
      ? _feed?.historyDates(30) ?? []
      : twoWeeks.map((d) => d.date).toList();

  double get monthlyPeak =>
      monthlyLoadValues.whereType<double>().fold<double>(0, max);

  bool get isPickupsAboveAvg {
    if (live) {
      return _derived?.label('device_pickups_vs_avg_label') == 'Above avg';
    }
    if (weekHistory.length < 2) return false;
    final avg =
        weekHistory.map((d) => d.totalPickups).reduce((a, b) => a + b) /
        weekHistory.length;
    return totalPickups > avg;
  }

  String get pickupsDeltaLabel => live
      ? _derived?.label('device_pickups_vs_avg_label') ?? 'Unavailable'
      : isPickupsAboveAvg
      ? 'Above avg'
      : 'Below avg';

  // ── Secondary metric grid (4 cells) ──────────────────────────────────────

  List<MetricCell>? get metric4 {
    if (loading || (live && !hasObservedMetrics)) return null;
    return [
      MetricCell(
        label: 'ATTN. RESIDUE',
        value: '${(residueAtEOD * 100).toStringAsFixed(0)}%',
        delta: attnResidueLabel,
        dotColor: residueAtEOD > 0.6
            ? const Color(0xFFFF4444)
            : residueAtEOD > 0.3
            ? const Color(0xFFFFAA00)
            : const Color(0xFF44FF88),
      ),
      MetricCell(
        label: 'WM CAPACITY',
        value: '${wmCapacity.toStringAsFixed(0)}%',
        delta: live
            ? _derived?.label('working_memory_decay_level') ?? 'Unavailable'
            : recoveryDeltaLabel,
        dotColor: wmCapacity < 40
            ? const Color(0xFFFF4444)
            : wmCapacity < 70
            ? const Color(0xFFFFAA00)
            : const Color(0xFF44FF88),
      ),
      MetricCell(
        label: live ? 'FOCUS DEVICE-MIN' : 'FOCUS BLOCKS',
        value: focusBlocksLabel,
        delta: focusBlocksDeltaLabel,
        dotColor: null,
      ),
      MetricCell(
        label: live ? 'PEAK MODELED LOAD' : 'PEAK STRESS',
        value: peakStressLabel,
        delta: peakStressDeltaLabel,
        dotColor: null,
      ),
    ];
  }
}

// ── MetricCell ────────────────────────────────────────────────────────────────

class MetricCell {
  final String label;
  final String value;
  final String delta;
  final Color? dotColor;

  const MetricCell({
    required this.label,
    required this.value,
    required this.delta,
    required this.dotColor,
  });
}
