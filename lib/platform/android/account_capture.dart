/// Native event collection is tied to a single authenticated session token.
library;

import 'dart:async';
import 'package:flutter/foundation.dart';
import '../../core/account/account_session.dart';
import '../../core/cognitive_engine/models.dart';
import '../../core/database/sqlite_store.dart';
import 'usage_stats_collector.dart';

class AndroidAccountCapture {
  final AccountSession session;
  final SQLiteStore store;
  final UsageStatsCollector collector;
  Timer? _timer;
  bool _running = false;
  bool _draining = false;
  Future<void>? _starting;
  int? _startingGeneration;
  int _generation = 0;

  AndroidAccountCapture({
    required this.session,
    required this.store,
    UsageStatsCollector? collector,
  }) : collector = collector ?? UsageStatsCollector();

  Future<void> start() async {
    if (!session.isCurrent || _running) return;
    final generation = _generation;
    final existing = _starting;
    if (existing != null) {
      if (_startingGeneration == generation) return existing;
      // A permission regrant can arrive while a stopped start is still in
      // flight. Wait for the old grant to be retired before starting again.
      await existing;
      if (session.isCurrent && generation == _generation) await start();
      return;
    }
    final future = _start(generation);
    _starting = future;
    _startingGeneration = generation;
    try {
      await future;
    } finally {
      _starting = null;
      _startingGeneration = null;
    }
  }

  Future<void> _start(int generation) async {
    try {
      if (!session.isCurrent || !await collector.hasPermission()) return;
      if (!session.isCurrent || generation != _generation) return;
      await collector.beginAccountCapture(session);
      if (!session.isCurrent || generation != _generation) {
        await collector.endAccountCapture(session.token);
        return;
      }
      _running = true;
      _timer = Timer.periodic(
        const Duration(minutes: 1),
        (_) => unawaited(drain()),
      );
      await drain();
    } catch (error) {
      debugPrint('[account capture] unavailable: $error');
    }
  }

  Future<void> drain() async {
    if (!_running || !session.isCurrent || _draining) return;
    _draining = true;
    final generation = _generation;
    try {
      final events = await collector.drainAccountEvents(session.token);
      for (final event in events) {
        if (generation != _generation || !session.isCurrent || !_running) break;
        if (!session.acceptsCapturedInterval(
          timestamp: event.timestamp,
          durationMs: event.durationMs,
        )) {
          continue;
        }
        await store.insertEvent(
          RawEventInsert(
            timestamp: event.timestamp,
            appId: event.appId,
            category: event.category.name,
            eventType: event.eventType.value,
            durationMs: event.durationMs,
            deviceType: event.deviceType.name,
          ),
        );
      }
    } catch (error) {
      debugPrint('[account capture] drain stopped: $error');
    } finally {
      _draining = false;
    }
  }

  Future<void> stop() async {
    _generation++;
    _running = false;
    _timer?.cancel();
    _timer = null;
    try {
      await collector.endAccountCapture(session.token);
    } catch (error) {
      debugPrint('[account capture] stop unavailable: $error');
    }
  }
}
