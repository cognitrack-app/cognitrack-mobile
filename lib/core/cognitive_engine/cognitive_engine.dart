/// Main cognitive state machine — calculates cognitive debt from a day's events.
/// Dart port of @cognitrack/shared/src/cognitiveEngine.ts
library;

import 'models.dart';
import 'constants.dart';
import 'residue_decay.dart';
import 'velocity_multiplier.dart';

// ─── Working Memory helper ───────────────────────────────────────────────────

double updateWorkingMemory(
  double currentWm,
  double switchCost, {
  bool isBreak = false,
  bool isSustainedFocus = false,
}) {
  double wm = currentWm;
  if (isBreak) wm += wmBreakGain;
  if (isSustainedFocus) wm += wmFocusGain;
  if (switchCost > 0) wm -= switchCost * wmSwitchCost;
  return wm.clamp(wmFloor, wmInitial);
}

// ─── Focus Depth helper ──────────────────────────────────────────────────────

double updateFocusDepth(
  double currentDepth,
  int msSinceLastSwitch,
  Category category,
) {
  if (category != Category.productive && category != Category.tools) return 0;
  if (msSinceLastSwitch < focusBuildThresholdMs) return currentDepth;
  return (currentDepth + focusDepthGain).clamp(0, focusDepthMax);
}

// ─── Local hour helper ───────────────────────────────────────────────────────

int _getLocalHour(int timestampMs) {
  return DateTime.fromMillisecondsSinceEpoch(timestampMs).hour;
}

// ─── Main Cognitive Engine ───────────────────────────────────────────────────

/// Run the full cognitive state machine over a day's worth of AppEvents.
///
/// Events MUST be for a single day and single device.
/// Returns a CognitiveReport suitable for Firestore sync.
CognitiveReport calculateCognitiveDebt(List<AppEvent> events) {
  if (events.isEmpty) {
    return CognitiveReport(
      cognitiveDebt: 0,
      cognitiveLoadPct: 0,
      wmCapacityRemaining: wmInitial,
      residueAtEOD: 0,
      hourlyDebt: List.filled(24, 0.0),
      peakLoadHour: 0,
    );
  }

  // Match the TS observation timeline: measured duration advances the
  // residue clock but active samples do not generate focus rewards.
  final observations = <({AppEvent event, int at})>[];
  for (final event in events) {
    if (event.eventType == EventType.switch_ ||
        event.eventType == EventType.pickup) {
      observations.add((event: event, at: event.timestamp));
    } else if ((event.eventType == EventType.break_ &&
            event.durationMs >= minBreakMs) ||
        (event.eventType == EventType.active && event.durationMs > 0)) {
      observations.add((event: event, at: event.timestamp + event.durationMs));
    }
  }
  observations.sort((a, b) {
    final byTime = a.at.compareTo(b.at);
    if (byTime != 0) return byTime;
    final byBreak = (b.event.eventType == EventType.break_ ? 1 : 0).compareTo(
      a.event.eventType == EventType.break_ ? 1 : 0,
    );
    return byBreak != 0 ? byBreak : a.event.id.compareTo(b.event.id);
  });

  var lastResidueTs = observations.isEmpty ? 0 : observations.first.at;
  double residue = 0;
  double wm = wmInitial;
  Category? lastCategory;
  DeviceType? lastDeviceType;
  double totalDebt = 0;
  final hourlyRaw = List<double>.filled(24, 0);
  final recentSwitchTs = <int>[];

  for (final observation in observations) {
    final event = observation.event;
    final at = observation.at;
    residue = decayResidue(residue, (at - lastResidueTs).toDouble());
    lastResidueTs = at;

    if (event.eventType == EventType.switch_) {
      final hour = _getLocalHour(event.timestamp);
      final switchCost = lastCategory == null
          ? 1.0
          : contextDistance[lastCategory]?[event.category] ?? 1.0;
      final windowStart = event.timestamp - fiveMinMs;
      recentSwitchTs.removeWhere((ts) => ts < windowStart);
      recentSwitchTs.add(event.timestamp);
      final velocity = computeVelocityMultiplier(recentSwitchTs.length / 5.0);
      final deviceMult =
          lastDeviceType != null && lastDeviceType != event.deviceType
          ? crossDeviceMultiplier
          : 1.0;
      final cost = switchCost * velocity * deviceMult;
      residue = applySwitch(residue, 0, cost);
      wm = updateWorkingMemory(wm, cost);
      final debt = cost * (1 + residue);
      totalDebt += debt;
      hourlyRaw[hour] += debt;
      lastCategory = event.category;
      lastDeviceType = event.deviceType;
    } else if (event.eventType == EventType.break_) {
      wm = updateWorkingMemory(wm, 0, isBreak: true);
      lastCategory = null;
      lastDeviceType = null;
      recentSwitchTs.clear();
    } else if (event.eventType == EventType.pickup) {
      final hour = _getLocalHour(event.timestamp);
      final cost =
          pickupPenalty *
          (lastDeviceType == DeviceType.desktop ? crossDeviceMultiplier : 1.0);
      totalDebt += cost;
      hourlyRaw[hour] += cost;
      residue = applySwitch(residue, 0, cost);
    }
  }

  // ─── Normalise to 0-100 per hour ─────────────────────────────────────────
  final hourlyDebt = hourlyRaw
      .map(
        (raw) =>
            ((raw / hourlyDebtThreshold) * 100).clamp(0, 100).roundToDouble(),
      )
      .toList();

  // Peak hour = hour with highest normalised load.
  int peakLoadHour = 0;
  for (int i = 1; i < 24; i++) {
    if (hourlyDebt[i] > hourlyDebt[peakLoadHour]) peakLoadHour = i;
  }

  final cognitiveLoadPct = ((totalDebt / dailyDebtThreshold) * 100)
      .clamp(0, 100)
      .roundToDouble();

  return CognitiveReport(
    cognitiveDebt: (totalDebt * 10).roundToDouble() / 10,
    cognitiveLoadPct: cognitiveLoadPct,
    wmCapacityRemaining: wm.roundToDouble(),
    residueAtEOD: (residue * 1000).roundToDouble() / 1000,
    hourlyDebt: hourlyDebt,
    peakLoadHour: peakLoadHour,
  );
}
