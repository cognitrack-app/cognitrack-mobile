/// Manual session logger (iOS fallback tracking) — Phase 3D separated storage.
///
/// BEFORE: logFocusSession()/logBreakSession() inserted synthetic `switch`
/// and `idle` rows into `app_events`. Those rows were indistinguishable from
/// machine-measured activity, so every manual entry fabricated a context
/// switch (switch counts, velocity, cognitive debt), screen time, and a
/// break/recovery event in the cognitive engine.
///
/// NOW: manual entries are stored in the dedicated `manual_sessions` table
/// (schema v2) and are NEVER read by the cognitive engine, the payload
/// builder, or break extraction. Auto-measured metrics and user-logged
/// sessions are strictly separated.
library;

import 'package:flutter/foundation.dart';
import '../../core/database/sqlite_store.dart';

class ManualSessionLogger {
  final SQLiteStore store;
  ManualSessionLogger({required this.store});

  void start() {
    debugPrint('[ManualSessionLogger] iOS manual logger ready.');
  }

  /// Returns true when the logger is permitted to operate.
  /// Manual entry needs no system permissions (it is not Screen Time
  /// collection), so this always returns true.
  Future<bool> hasPermission() async => true;

  /// Log a manual focus session (e.g. deep-work block tracked on device).
  Future<void> logFocusSession(int durationMinutes) =>
      _log('focus', durationMinutes);

  /// Log a manual break session (user-initiated break).
  Future<void> logBreakSession(int durationMinutes) =>
      _log('break', durationMinutes);

  Future<void> _log(String kind, int durationMinutes) async {
    if (durationMinutes <= 0) return;
    final end = DateTime.now();
    final start = end.subtract(Duration(minutes: durationMinutes));
    final date =
        '${start.year.toString().padLeft(4, '0')}-'
        '${start.month.toString().padLeft(2, '0')}-'
        '${start.day.toString().padLeft(2, '0')}';

    await store.insertManualSession(
      date: date,
      kind: kind,
      startMs: start.millisecondsSinceEpoch,
      endMs: end.millisecondsSinceEpoch,
      durationMinutes: durationMinutes,
    );
  }
}
