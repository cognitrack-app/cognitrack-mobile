/// AnalyticsProvider — switch velocity bars, heatmap grid, brain load metrics.
/// Reads live data from SQLiteStore (written by SyncEngine every 15 min).
library;

import 'dart:convert';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:intl/intl.dart';
import '../database/sqlite_store.dart';
import '../metrics/derived_feed.dart';
import '../metrics/derived_day.dart';

class AnalyticsProvider extends ChangeNotifier {
  bool _disposed = false;
  @override
  void dispose() {
    _disposed = true;
    _feed?.removeListener(_onDerived);
    super.dispose();
  }

  final SQLiteStore _store;
  final DerivedMetricsFeed? _feed;
  bool get live => _feed != null;
  DerivedDay? get _derived => _feed?.day;
  bool get hasObservedMetrics =>
      live ? _derived?.hasCoreMetrics == true : _today != null;
  String get sourceStatus => live ? _feed!.statusLabel : 'Local demo data';
  void _onDerived() {
    if (_disposed) return;
    loading = _feed!.loading;
    error = _feed.failed ? 'Server summary unavailable' : null;
    notifyListeners();
  }

  List<DailyMetricsRow> last7Days = [];
  bool loading = true;
  String? error;

  AnalyticsProvider({required SQLiteStore store, DerivedMetricsFeed? feed})
    : _store = store,
      _feed = feed {
    if (feed != null) {
      feed.addListener(_onDerived);
      _onDerived();
    }
  }

  // ── Load ──────────────────────────────────────────────────────────────────

  Future<void> load() async {
    if (live) {
      await _feed!.ensureCurrent();
      return;
    }
    // Only show shimmer on the very first load (no data yet).
    // Subsequent calls (refresh) must NOT flash loading=true or the screen
    // flickers back to shimmer while perfectly good data is already visible.
    final firstLoad = last7Days.isEmpty;
    if (firstLoad) {
      loading = true;
      if (!_disposed) notifyListeners();
      await Future.delayed(const Duration(milliseconds: 300));
    }
    error = null;

    try {
      // getMetricsHistory returns DESC (newest first) — reverse for oldest-first
      // chart order (index 0 = 6 days ago, index 6 = today).
      final raw = await _store.getMetricsHistory(days: 7);
      last7Days = raw.reversed.toList();
    } catch (e, st) {
      debugPrint('[AnalyticsProvider] load error: $e\n$st');
      error = e.toString();
    }

    loading = false;
    if (!_disposed) notifyListeners();
  }

  // ── Today's hourly bars (24 values) ────────────────────────────────

  DailyMetricsRow? get _today => last7Days.isNotEmpty ? last7Days.last : null;

  List<double> get todayHourlyBars {
    if (live) return _derived?.hourlySwitches ?? [];
    if (_today == null) return List.filled(24, 0);
    try {
      return (jsonDecode(_today!.hourlyLoad) as List)
          .map((e) => (e as num).toDouble())
          .toList();
    } catch (_) {
      return List.filled(24, 0);
    }
  }

  int get breachCount => live
      ? (todayHourlyBars.isEmpty
            ? 0
            : _derived?.count('context_switches_breach_count') ?? 0)
      : todayHourlyBars.where((v) => v > 80).length;
  double get criticalThreshold => live
      ? _derived?.number('context_switches_critical_threshold', min: 1) ?? 80
      : 80;
  double get baseline =>
      live ? _derived?.number('context_switches_baseline', min: 0) ?? 40 : 40;

  // ── Temporal heatmap — 7 × 24 matrix ─────────────────────────────────

  List<List<double>> get heatmapGrid {
    if (live) return _feed?.heatmap ?? [];
    return last7Days.map((row) {
      try {
        return (jsonDecode(row.hourlyLoad) as List)
            .map((e) => (e as num).toDouble())
            .toList();
      } catch (_) {
        return List.filled(24, 0.0);
      }
    }).toList();
  }

  double get heatmapPeak {
    if (heatmapGrid.isEmpty) return 0;
    double peak = 0;
    for (final row in heatmapGrid) {
      for (final v in row) {
        if (v > peak) peak = v;
      }
    }
    return peak;
  }

  (int, int) get heatmapPeakCell {
    int pr = 0, pc = 0;
    double peak = 0;
    for (int r = 0; r < heatmapGrid.length; r++) {
      for (int c = 0; c < heatmapGrid[r].length; c++) {
        if (heatmapGrid[r][c] > peak) {
          peak = heatmapGrid[r][c];
          pr = r;
          pc = c;
        }
      }
    }
    return (pr, pc);
  }

  // ── Brain Load ────────────────────────────────────────────────────────────────

  double get wmStrain => live
      ? _derived?.number('working_memory_strain_pct', min: 0, max: 100) ?? 0
      : 100 - (_today?.wmCapacityRemaining ?? 100);

  String get attentionDecayLabel {
    if (live) {
      return _derived?.label('attention_residue_level') ?? 'Unavailable';
    }
    final r = _today?.residueAtEOD ?? 0;
    if (r > 0.6) return 'High';
    if (r > 0.3) return 'Moderate';
    return 'Low';
  }

  double? get neuralNoise => live
      ? (_derived?.hourlySwitches.isNotEmpty == true
          ? _derived?.number('working_memory_neural_noise_index', min: 0, max: 20)
          : null)
      : ((_today?.switchVelocityPeak ?? 0) * 0.155).clamp(0.0, 100.0);
  Map<String, double?> get serverRecoveryCoefficients {
    final data = _derived?.section('recovery_coefficient_by_period') ?? {};
    return {
      for (final k in ['morning', 'noon', 'afternoon', 'evening'])
        k: (_derived?.hourlyLoad.isNotEmpty == true
            ? finiteNumber(data[k], min: 0, max: 100)
            : null),
    };
  }

  // ── Recovery coefficient ────────────────────────────────────────────────────

  Map<String, Map<String, double>> get recoveryCoeff {
    final bars = todayHourlyBars;

    Map<String, double> period(int from, int to) {
      final mid = (from + to) ~/ 2;
      final safeEnd = min(to, bars.length);
      final safeMid = min(mid, bars.length);

      final preSlice = bars
          .sublist(from < bars.length ? from : bars.length - 1, safeMid)
          .where((v) => v > 0)
          .toList();
      final postSlice = bars
          .sublist(safeMid, safeEnd)
          .where((v) => v > 0)
          .toList();

      final preLoad = preSlice.isEmpty
          ? 50.0
          : preSlice.reduce((a, b) => a + b) / preSlice.length;
      final postLoad = postSlice.isEmpty
          ? 50.0
          : postSlice.reduce((a, b) => a + b) / postSlice.length;

      final preEff = (100 - preLoad).clamp(0.0, 100.0);
      final postEff = (100 - postLoad).clamp(0.0, 100.0);
      final delta = preEff == 0 ? 0.0 : ((postEff - preEff) / preEff * 100);

      return {'pre': preEff, 'post': postEff, 'delta': delta};
    }

    if (_today == null) {
      return {
        for (final k in ['Morning', 'Noon', 'Afternoon', 'Evening'])
          k: {'pre': 0, 'post': 0, 'delta': 0},
      };
    }

    return {
      'Morning': period(6, 12),
      'Noon': period(12, 14),
      'Afternoon': period(14, 18),
      'Evening': period(18, 22),
    };
  }

  // ── Day labels for heatmap ───────────────────────────────────────────────

  List<String> get heatmapDayLabels {
    if (live) {
      return (_feed?.historyDates(7) ?? [])
          .map((date) => DateFormat('EEE').format(DateTime.parse(date)))
          .toList();
    }
    if (last7Days.isEmpty) return List.generate(7, (_) => '');
    return last7Days.map((row) {
      try {
        final dt = DateFormat('yyyy-MM-dd').parse(row.date);
        return DateFormat('EEE').format(dt);
      } catch (_) {
        return '';
      }
    }).toList();
  }
}
