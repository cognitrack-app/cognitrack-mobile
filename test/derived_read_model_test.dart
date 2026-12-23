import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:cognitrack_mobile/core/database/sqlite_store.dart';
import 'package:cognitrack_mobile/core/metrics/derived_day.dart';
import 'package:cognitrack_mobile/core/metrics/derived_feed.dart';
import 'package:cognitrack_mobile/core/providers/analytics_provider.dart';
import 'package:cognitrack_mobile/core/providers/dashboard_provider.dart';
import 'package:cognitrack_mobile/core/providers/recovery_provider.dart';
import 'package:cognitrack_mobile/core/sync/firestore_client.dart';
import 'package:cognitrack_mobile/core/sync/sync_engine.dart';
import 'package:flutter_test/flutter_test.dart';

const date = '2026-12-23';
Map<String, dynamic> fixture() =>
    jsonDecode(File('test/fixtures/derived-day-v4b.json').readAsStringSync())
        as Map<String, dynamic>;
Future<void> flush() => Future<void>.delayed(Duration.zero);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('actual server projection preserves units, dates and observed zero', () {
    final day = DerivedDay.parse(fixture(), date)!;
    expect(day.loadPct, 58);
    expect(day.switches, 13);
    expect(day.wmCapacity, 80);
    expect(day.deviceHours, 2);
    expect(day.phoneHours, 1);
    expect(day.desktopDeviceHours, 1);
    expect(day.pickups, 1);
    expect(day.hourlySwitches[9], 13);
    expect(fixture()['metric_model_revision'], '4c.1');
    expect((fixture()['source_coverage'] as Map)['agent_model_versions'], [
      '4c.1',
    ]);
    expect(
      (fixture()['source_coverage'] as Map)['observed_desktop_tab_switches'],
      2,
    );
    expect(day.hourlyLoad[9], 58);
    expect(day.historyDates(30).first, '2026-11-24');
    expect(day.historyLoads(30)[7], 39);
    expect(day.historyLoads(7), [null, null, null, null, 0, null, 58]);
    expect(day.heatmap[4], List.filled(24, 0));
    expect(day.heatmap[5], isEmpty);
    expect(day.receivedAt, DateTime.utc(2026, 12, 23, 9, 5));
  });

  test('version, date, missing sources and malformed bins fail closed', () {
    expect(DerivedDay.parse(fixture(), '2026-12-22'), isNull);
    expect(
      DerivedDay.parse(fixture()..['formula_version'] = '4a.1', date),
      isNull,
    );
    final bad = fixture();
    (bad['source_coverage'] as Map<String, dynamic>)['observed_source_count'] =
        0;
    final unavailable = DerivedDay.parse(bad, date)!;
    expect(unavailable.loadPct, isNull);
    expect(unavailable.switches, isNull);
    expect(unavailable.deviceHours, isNull);
    final zero = fixture()
      ..['context_switches_count_today'] = 0
      ..['cognitive_debt_score_pct'] = 0
      ..['context_switches_velocity_hourly'] = List.filled(24, 0);
    expect(DerivedDay.parse(zero, date)!.switches, 0);
    expect(DerivedDay.parse(zero, date)!.loadPct, 0);
    expect(DerivedDay.parse(zero, date)!.hourlySwitches, List.filled(24, 0));
    expect(
      DerivedDay.parse(
        fixture()..['context_switches_velocity_hourly'] = List.filled(24, 0),
        date,
      )!.hourlySwitches,
      isEmpty,
    );
    final mixed = fixture();
    (mixed['source_coverage'] as Map<String, dynamic>)['hourly_timezone'] =
        null;
    (mixed['source_coverage']
            as Map<String, dynamic>)['hourly_switches_complete'] =
        false;
    expect(DerivedDay.parse(mixed, date)!.hourlyLoad, isEmpty);
    expect(DerivedDay.parse(mixed, date)!.hourlySwitches, isEmpty);
  });

  test(
    'three live providers consume one server stream; history, cache and revocation',
    () async {
      var now = DateTime(2026, 12, 23, 12);
      var current = true;
      final streams = <String, StreamController<DerivedSnapshot>>{};
      final feed = DerivedMetricsFeed(
        watch: (day) =>
            (streams[day] = StreamController<DerivedSnapshot>()).stream,
        isCurrent: () => current,
        now: () => now,
        startTimer: false,
      );
      final store = SQLiteStore.signedOut();
      final sync = SyncEngine(
        store: store,
        client: FirestoreClient.demo(),
        isDemo: true,
      );
      final dashboard = DashboardProvider(store: store, sync: sync, feed: feed);
      final analytics = AnalyticsProvider(store: store, feed: feed);
      final recovery = RecoveryProvider(store: store, feed: feed);
      addTearDown(() async {
        dashboard.dispose();
        analytics.dispose();
        recovery.dispose();
        feed.dispose();
        for (final stream in streams.values) {
          await stream.close();
        }
      });
      await flush();
      expect(feed.loading, isTrue);
      streams[date]!.add(
        DerivedSnapshot(fixture(), documentDate: date, fromCache: true),
      );
      await flush();
      expect(feed.cached, isTrue);
      expect(dashboard.sourceStatus, contains('Cached'));
      expect(dashboard.cogDebtPct, 58);
      expect(dashboard.totalSwitches, 13);
      expect(dashboard.screenTime, 2);
      expect(dashboard.wmCapacity, 80);
      expect(dashboard.monthlyLoadValues[7], 39);
      expect(analytics.todayHourlyBars[9], 13);
      final missing = fixture()
        ..['working_memory_neural_noise_index'] = null
        ..['recovery_coefficient_by_period'] = {'morning': 42, 'noon': null};
      streams[date]!.add(
        DerivedSnapshot(missing, documentDate: date, fromCache: true),
      );
      await flush();
      expect(analytics.neuralNoise, isNull);
      expect(analytics.serverRecoveryCoefficients['morning'], 42);
      expect(analytics.serverRecoveryCoefficients['noon'], isNull);
      expect(recovery.hasObservedMetrics, isTrue);
      expect(
        recovery.debtArcPoints[9],
        (fixture()['debt_arc_hourly_points'] as List<dynamic>)[9],
      );
      streams[date]!.add(DerivedSnapshot(fixture(), documentDate: date));
      await flush();
      expect(feed.cached, isFalse);
      expect(streams.length, 1);
      now = DateTime(2026, 12, 24, 0, 1);
      expect(feed.day, isNull);
      await feed.ensureCurrent();
      streams['2026-12-24']!.add(
        DerivedSnapshot(fixture(), documentDate: date),
      );
      await flush();
      expect(dashboard.hasObservedMetrics, isFalse);
      expect(feed.statusLabel, contains('History only'));
      expect(dashboard.weeklyLoadValues.last, isNull);
      expect(dashboard.weeklyLoadValues[5], 58);
      expect(analytics.heatmapGrid[5][9], 58);
      expect(analytics.heatmapGrid.last, isEmpty);
      expect(recovery.hasObservedMetrics, isFalse);
      current = false;
      expect(feed.day, isNull);
      expect(dashboard.weeklyLoadValues.every((v) => v == null), isTrue);
      expect(analytics.heatmapGrid.every((v) => v.isEmpty), isTrue);
    },
  );

  test(
    'stream failure and completion hide prior metrics; refresh can recover',
    () async {
      final controllers = <StreamController<DerivedSnapshot>>[];
      final feed = DerivedMetricsFeed(
        watch: (_) {
          final c = StreamController<DerivedSnapshot>();
          controllers.add(c);
          return c.stream;
        },
        isCurrent: () => true,
        now: () => DateTime(2026, 12, 23),
        startTimer: false,
      );
      addTearDown(() async {
        feed.dispose();
        for (final c in controllers) {
          if (!c.isClosed) await c.close();
        }
      });
      await flush();
      controllers.last.add(DerivedSnapshot(fixture()));
      await flush();
      expect(feed.day!.switches, 13);
      controllers.last.addError(StateError('offline'));
      await flush();
      expect(feed.failed, isTrue);
      expect(feed.day, isNull);
      await feed.refresh();
      controllers.last.add(DerivedSnapshot(fixture()));
      await flush();
      expect(feed.failed, isFalse);
      expect(feed.day!.switches, 13);
      await controllers.last.close();
      expect(feed.failed, isTrue);
      expect(feed.day, isNull);
    },
  );
}
