// Run with COGNITRACK_CORE pointing to a checkout after pnpm build:core.
import 'dart:convert';
import 'dart:io';
import 'package:cognitrack_mobile/core/metrics/activity_timeline.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('complete reports match the built TypeScript implementation', () async {
    final core = Platform.environment['COGNITRACK_CORE']!;
    for (final name in ['activity-timeline-v1', 'measurement-integrity-v1']) {
      final desktop = File(
        '$core/packages/shared/__tests__/fixtures/$name.json',
      );
      expect(
        await File('test/fixtures/$name.json').readAsString(),
        await desktop.readAsString(),
      );
    }
    final process = await Process.start('node', [
      '$core/scripts/measurement-parity.cjs',
    ]);
    addTearDown(() {
      process.kill();
    });
    final errors = process.stderr.transform(utf8.decoder).join();
    final lines = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    var reports = 0, days = 0;
    await for (final line in lines) {
      final row = jsonDecode(line) as Map;
      if (row.containsKey('date')) {
        expect(
          localDayWindow(row['date'] as String, row['zone'] as String),
          row['window'],
          reason: line,
        );
        days++;
      } else {
        final measured = measureActivityTimeline(
          row['window'],
          row['devices'],
          row['snapshots'],
          row['maxHandoffGapMs'],
        );
        expect(
          measured,
          row['report'],
          reason: 'Report $reports for ${row['snapshots']}',
        );
        reports++;
      }
    }
    expect(await process.exitCode, 0, reason: await errors);
    int count(String file, String key) {
      final fixture =
          jsonDecode(File('test/fixtures/$file.json').readAsStringSync())
              as Map;
      return (fixture[key] as List).length;
    }

    expect(reports, count('activity-timeline-v1', 'cases') + 729 * 4);
    expect(days, count('measurement-integrity-v1', 'days'));
  });
}
