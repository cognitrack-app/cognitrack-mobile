/// Native event collection is tied to a single authenticated session token.
library;

import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../../core/account/account_session.dart';
import '../../core/database/sqlite_store.dart';
import 'usage_stats_collector.dart';

class AndroidAccountCapture {
  final AccountSession session;
  final SQLiteStore store;
  final UsageStatsCollector collector;
  Timer? _timer;
  bool _running = false;
  Future<void>? _draining;
  Future<void>? _starting;
  int? _startingGeneration;
  int _generation = 0;

  AndroidAccountCapture({
    required this.session,
    required this.store,
    UsageStatsCollector? collector,
  }) : collector = collector ?? UsageStatsCollector();

  Future<void> start() async {
    if (!session.isCurrent) return;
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
      if (!session.isCurrent) return;
      if (!await collector.hasPermission()) {
        if (_running && generation == _generation) await stop();
        return;
      }
      if (!session.isCurrent || generation != _generation) return;
      await collector.beginAccountCapture(session);
      if (!session.isCurrent || generation != _generation) {
        await collector.endAccountCapture(session.token);
        return;
      }
      _running = true;
      _timer ??= Timer.periodic(
        const Duration(minutes: 1),
        (_) => unawaited(drain()),
      );
      await drain();
    } catch (error) {
      debugPrint('[account capture] unavailable: $error');
    }
  }

  Future<void> drain() {
    if (!_running || !session.isCurrent) return Future.value();
    // A concurrent sync must wait until the native read has reached SQLite.
    return _draining ??= _read(
      _generation,
    ).whenComplete(() => _draining = null);
  }

  Future<void> _read(int generation) async {
    bool current() =>
        _running && session.isCurrent && generation == _generation;
    try {
      if (!await collector.hasPermission()) {
        if (current()) await stop();
        return;
      }
      while (current()) {
        final events = await collector.drainAccountEvents(session.token);
        if (!current() || events.isEmpty) return;
        final accepted = events.where(
          (event) => session.acceptsCapturedInterval(
            timestamp: event.timestamp,
            durationMs: event.durationMs,
          ),
        );
        await store.insertCapturedEvents(accepted, current);
        if (!current()) return;
        await collector.acknowledgeAccountEvents(session.token, events.last.id);
        if (events.length < 512) return;
      }
    } on PlatformException catch (error) {
      if (error.code == 'CAPTURE_DENIED' && current()) await stop();
      debugPrint('[account capture] native read stopped: ${error.code}');
    } catch (error) {
      // The unacknowledged prefix remains available for an idempotent retry.
      debugPrint('[account capture] drain stopped: ${error.runtimeType}');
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
