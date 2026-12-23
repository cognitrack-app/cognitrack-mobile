/// A single, revocable subscription for all live metric screens.
library;

import 'dart:async';
import 'package:flutter/foundation.dart';
import 'derived_day.dart';

typedef WatchDerivedDay = Stream<DerivedSnapshot> Function(String date);

class DerivedMetricsFeed extends ChangeNotifier {
  final WatchDerivedDay _watch;
  final bool Function() _isCurrent;
  final DateTime Function() _now;
  StreamSubscription<DerivedSnapshot>? _subscription;
  Timer? _timer;
  int _generation = 0;
  bool _disposed = false;
  String? _date;
  DerivedDay? _day;
  DerivedDay? _anchor;
  bool _loading = true;
  bool _cached = false;
  bool _failed = false;

  DerivedMetricsFeed({
    required WatchDerivedDay watch,
    required bool Function() isCurrent,
    DateTime Function()? now,
    bool startTimer = true,
  }) : _watch = watch,
       _isCurrent = isCurrent,
       _now = now ?? DateTime.now {
    unawaited(refresh());
    if (startTimer) {
      _timer = Timer.periodic(const Duration(minutes: 1), (_) {
        if (!_disposed && _isCurrent()) {
          if (_date != calendarDate(_now())) {
            unawaited(refresh());
          } else {
            notifyListeners(); // receipt age can change even without new documents
          }
        }
      });
    }
  }

  bool get current =>
      !_disposed && _isCurrent() && _date == calendarDate(_now());
  DerivedDay? get day => current ? _day : null;
  bool get loading => current && _loading;
  bool get cached => current && _cached && _anchor != null;
  List<String> historyDates(int days) => List.generate(
    days,
    (i) => priorCalendarDate(calendarDate(_now()), days - 1 - i),
  );
  List<double?> historyLoads(int days) {
    final anchor = current ? _anchor : null;
    final values = anchor == null
        ? <String, double?>{}
        : Map.fromIterables(anchor.historyDates(30), anchor.historyLoads(30));
    return historyDates(days).map((date) => values[date]).toList();
  }

  List<List<double>> get heatmap {
    final anchor = current ? _anchor : null;
    final rows = anchor == null
        ? <String, List<double>>{}
        : Map.fromIterables(anchor.historyDates(7), anchor.heatmap);
    return historyDates(7).map((date) => rows[date] ?? <double>[]).toList();
  }

  bool get failed => current && _failed;
  String get statusLabel {
    if (loading) return 'Loading server summary';
    if (failed) return 'Server summary unavailable';
    if (day == null) {
      if (_anchor != null) {
        return cached
            ? 'Cached history; no summary today'
            : 'History only; no summary today';
      }
      return 'Waiting for updated server summary';
    }
    if (cached) return 'Cached server summary';
    return day!.observed ? 'Server summary' : 'No observed device data';
  }

  Future<void> ensureCurrent() async {
    if (_date != calendarDate(_now())) await refresh();
  }

  Future<void> refresh() async {
    if (_disposed || !_isCurrent()) return;
    final g = ++_generation;
    final date = calendarDate(_now());
    if (_date != date) {
      _day = null;
      _anchor = null;
      _cached = false;
    }
    _date = date;
    _loading = _day == null;
    _failed = false;
    final previous = _subscription;
    _subscription = null;
    notifyListeners();
    await previous?.cancel();
    if (_disposed || !_isCurrent() || g != _generation) return;
    try {
      _subscription = _watch(date).listen(
        (snapshot) {
          if (!current || g != _generation) return;
          final docDate = snapshot.documentDate ?? date;
          _anchor =
              docDate.compareTo(date) <= 0 &&
                  docDate.compareTo(priorCalendarDate(date, 29)) >= 0
              ? DerivedDay.parse(snapshot.data, docDate)
              : null;
          _day = _anchor?.date == date ? _anchor : null;
          _cached = snapshot.fromCache;
          _loading = false;
          _failed = false;
          notifyListeners();
        },
        onDone: () {
          if (!current || g != _generation) return;
          _day = null;
          _anchor = null;
          _cached = false;
          _loading = false;
          _failed = true;
          notifyListeners();
        },
        onError: (Object _) {
          if (!current || g != _generation) return;
          _day = null;
          _anchor = null;
          _cached = false;
          _loading = false;
          _failed = true;
          notifyListeners();
        },
      );
    } catch (_) {
      if (!current || g != _generation) return;
      _day = null;
      _anchor = null;
      _cached = false;
      _loading = false;
      _failed = true;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    ++_generation;
    _timer?.cancel();
    unawaited(_subscription?.cancel() ?? Future<void>.value());
    _day = null;
    _anchor = null;
    super.dispose();
  }
}
