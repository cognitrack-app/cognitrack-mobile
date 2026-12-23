/// Break event extraction from a day's idle markers.
/// Dart port of cognitrack-desktop/src/electron/main/breakExtractor.ts
library;

import 'models.dart';
import 'constants.dart';

/// Extracts recorded inactivity spans of at least five minutes.
/// A legacy idle marker is not a measured interval; the duration of a
/// measured interval alone cannot establish sleep or an intentional break.
/// Any efficiency values are coarse hourly-load heuristics, not measurements.
List<BreakEvent> extractBreakEvents(
  List<AppEvent> events,
  List<double> hourlyDebtPct,
) {
  final breaks = <BreakEvent>[];

  for (final e in events) {
    if (e.eventType != EventType.break_ || e.durationMs < minBreakMs) continue;
    final durationMs = e.durationMs;
    final endTs = e.timestamp + durationMs;
    final startHour = DateTime.fromMillisecondsSinceEpoch(e.timestamp).hour;
    // The end boundary itself belongs to the next interval.
    final endHour = DateTime.fromMillisecondsSinceEpoch(endTs - 1).hour;

    final debtBefore = startHour < hourlyDebtPct.length
        ? hourlyDebtPct[startHour]
        : 0.0;
    final debtAfter = endHour < hourlyDebtPct.length
        ? hourlyDebtPct[endHour]
        : 0.0;
    final ptsRecovered = debtBefore > debtAfter ? debtBefore - debtAfter : 0.0;

    final durationMin = (durationMs / 60000).round();

    final efficiencyPct = debtBefore > 0
        ? ((ptsRecovered / debtBefore) * 100).clamp(0, 100).round()
        : 0;

    breaks.add(
      BreakEvent(
        startTime: DateTime.fromMillisecondsSinceEpoch(
          e.timestamp,
        ).toUtc().toIso8601String(),
        endTime: DateTime.fromMillisecondsSinceEpoch(
          endTs,
        ).toUtc().toIso8601String(),
        activityType: 'IDLE',
        durationMinutes: durationMin,
        debtBefore: debtBefore,
        debtAfter: debtAfter,
        ptsRecovered: (ptsRecovered * 10).roundToDouble() / 10,
        efficiencyPct: efficiencyPct,
      ),
    );
  }

  return breaks;
}
