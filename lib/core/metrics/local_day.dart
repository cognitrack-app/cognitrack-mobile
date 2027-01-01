import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

/// Locate the first instant with this civil date, then the first later date.
/// The caller supplies the zone. Neither today's offset nor the host zone is used.
Map<String, int> localDayWindow(String date, String timeZone) {
  const day = 86400000;
  if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(date) ||
      timeZone.length > 128 ||
      !RegExp(
        r'^(?:UTC|[A-Za-z_]+(?:/[A-Za-z0-9_+-]+)+)$',
      ).hasMatch(timeZone)) {
    throw const FormatException('Invalid local day');
  }
  final nominalDate = DateTime.parse('${date}T00:00:00Z');
  final nominal = nominalDate.millisecondsSinceEpoch;
  if (nominal < 0 || nominalDate.toIso8601String().substring(0, 10) != date) {
    throw const FormatException('Invalid calendar date');
  }
  if (!tz.timeZoneDatabase.isInitialized) tzdata.initializeTimeZones();
  final zone = tz.getLocation(timeZone);
  int wall(int ms) =>
      ms +
      tz.TZDateTime.fromMillisecondsSinceEpoch(
        zone,
        ms,
      ).timeZoneOffset.inMilliseconds;

  final left = nominal - day, right = nominal + 2 * day;
  final before = wall(left) - left, after = wall(right) - right;
  int boundary(int midnight) {
    // A rollback past midnight splits a date. Repeating the midnight hour
    // without crossing back into yesterday still gives one contiguous day.
    bool crosses(int t) => wall(t - 1) < midnight && wall(t) >= midnight;
    if (crosses(midnight - before)) {
      if (before > after && crosses(midnight - after)) {
        throw const FormatException('Disjoint civil day');
      }
      return midnight - before;
    }
    if (crosses(midnight - after)) return midnight - after;
    // A forward jump may skip midnight. Find the first representable instant.
    var lo = left, hi = right;
    while (lo < hi) {
      final mid = lo + (hi - lo) ~/ 2;
      if (wall(mid) < midnight) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  final start = boundary(nominal), end = boundary(nominal + day);
  if (start < 0 ||
      end > 253402300799999 ||
      end <= start ||
      end - start > 26 * 3600000) {
    throw const FormatException('Skipped or unsupported civil day');
  }
  return {'startMs': start, 'endMs': end};
}
