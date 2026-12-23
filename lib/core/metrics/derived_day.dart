/// Versioned read-only server projection. Null represents unavailable evidence;
/// zero is a valid observation. Never synthesize observations from raw metrics.
library;

import 'package:intl/intl.dart';

String calendarDate(DateTime date) => DateFormat('yyyy-MM-dd').format(date);
String priorCalendarDate(String date, int days) {
  final parsed = DateTime.parse('${date}T00:00:00Z');
  return calendarDate(parsed.subtract(Duration(days: days)));
}

double? finiteNumber(
  Object? value, {
  double min = double.negativeInfinity,
  double max = double.infinity,
}) => value is num && value.isFinite && value >= min && value <= max
    ? value.toDouble()
    : null;

int? observedCount(Object? value) {
  final n = finiteNumber(value, min: 0, max: 9007199254740991);
  return n != null && n == n.truncateToDouble() ? n.toInt() : null;
}

Map<String, dynamic> asRecord(Object? value) {
  if (value is! Map || value.keys.any((key) => key is! String)) return {};
  return Map<String, dynamic>.from(value);
}

List<double> observedBins(
  Object? value, {
  double max = double.infinity,
  bool integers = false,
}) {
  if (value is! List || value.length != 24) return [];
  final result = <double>[];
  for (final item in value) {
    final n = finiteNumber(item, min: 0, max: max);
    if (n == null || (integers && observedCount(item) == null)) return [];
    result.add(n);
  }
  return result;
}

class DerivedDay {
  final String date;
  final int sourceCount;
  final Map<String, dynamic> _data;
  final Map<String, dynamic> _coverage;
  DerivedDay._(this.date, this.sourceCount, this._data, this._coverage);

  static DerivedDay? parse(Object? raw, String date) {
    final data = asRecord(raw);
    final coverage = asRecord(data['source_coverage']);
    final sources = observedCount(coverage['observed_source_count']);
    if (data['formula_version'] != '4b.1' ||
        data['date'] != date ||
        sources == null) {
      return null;
    }
    return DerivedDay._(date, sources, data, coverage);
  }

  bool get observed => sourceCount > 0;
  bool get hasPhone => phoneHours != null;
  bool get hasBreaks => _coverage['recorded_break_events_present'] == true;
  bool flag(String key) => _coverage[key] == true;
  double? number(
    String key, {
    double min = double.negativeInfinity,
    double max = double.infinity,
  }) => finiteNumber(_data[key], min: min, max: max);
  int? count(String key) => observedCount(_data[key]);
  String? label(String key) =>
      _data[key] is String ? _data[key] as String : null;
  Map<String, dynamic> section(String key) => asRecord(_data[key]);
  double? get loadPct =>
      observed ? number('cognitive_debt_score_pct', min: 0, max: 100) : null;
  int? get switches => observed ? count('context_switches_count_today') : null;
  double? get wmCapacity {
    final strain = observed
        ? number('working_memory_strain_pct', min: 0, max: 100)
        : null;
    return strain == null ? null : 100 - strain;
  }

  bool get hasCoreMetrics =>
      loadPct != null && switches != null && wmCapacity != null;
  double? get phoneHours => observed
      ? finiteNumber(_coverage['phone_active_hours'], min: 0, max: 25)
      : null;
  double? get desktopDeviceHours => observed
      ? finiteNumber(_coverage['desktop_active_device_hours'], min: 0)
      : null;
  double? get deviceHours => observed
      ? finiteNumber(_coverage['observed_device_hours'], min: 0)
      : null;
  int? get pickups => hasPhone ? count('device_pickups_count_today') : null;
  DateTime? get receivedAt {
    final ts = label('source_received_at');
    return ts == null ? null : DateTime.tryParse(ts);
  }

  List<double> get hourlyLoad =>
      observed && _coverage['hourly_timezone'] is String
      ? observedBins(_data['combined_hourly_load'], max: 100)
      : [];
  List<double> get hourlySwitches {
    if (!observed || !flag('hourly_switches_complete')) return [];
    final bins = observedBins(
      _data['context_switches_velocity_hourly'],
      integers: true,
    );
    return bins.isNotEmpty && bins.fold<double>(0, (a, b) => a + b) == switches
        ? bins
        : [];
  }

  List<double> get debtArc => hourlyLoad.isNotEmpty
      ? observedBins(_data['debt_arc_hourly_points'], max: 100)
      : [];
  Map<String, double?> get _history {
    final raw = _data['history_daily'];
    if (raw is! List) return {};
    return {
      for (final row in raw.map(asRecord))
        if (row['date'] is String)
          row['date'] as String: finiteNumber(
            row['load_pct'],
            min: 0,
            max: 100,
          ),
    };
  }

  List<String> historyDates(int days) =>
      List.generate(days, (i) => priorCalendarDate(date, days - 1 - i));
  List<double?> historyLoads(int days) {
    final h = _history;
    return historyDates(days).map((day) => h[day]).toList();
  }

  List<List<double>> get heatmap {
    final rows = _data['heatmap_weekly'];
    final map = <String, List<double>>{};
    if (rows is List) {
      for (final row in rows.map(asRecord)) {
        if (row['date'] is String) {
          map[row['date'] as String] = observedBins(
            row['hourly_load'],
            max: 100,
          );
        }
      }
    }
    return historyDates(
      7,
    ).map((d) => d == date ? hourlyLoad : map[d] ?? <double>[]).toList();
  }

  List<Map<String, dynamic>> get breaks {
    final rows = _data['break_events'];
    if (rows is! List) return [];
    return rows
        .map(asRecord)
        .where(
          (b) =>
              b['start_time'] is String &&
              DateTime.tryParse(b['start_time'] as String) != null &&
              b['end_time'] is String &&
              DateTime.tryParse(b['end_time'] as String) != null &&
              finiteNumber(b['debt_before'], min: 0, max: 100) != null &&
              finiteNumber(b['debt_after'], min: 0, max: 100) != null &&
              finiteNumber(b['pts_recovered']) != null &&
              finiteNumber(b['efficiency_pct'], min: 0) != null &&
              b['activity_type'] is String &&
              b['activity_type'] != 'SLEEP',
        )
        .toList();
  }
}

class DerivedSnapshot {
  final Map<String, dynamic>? data;
  final bool fromCache;
  final String? documentDate;
  const DerivedSnapshot(this.data, {this.fromCache = false, this.documentDate});
}
