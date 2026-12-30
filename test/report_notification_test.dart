import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:nuptialflight/controller/services.dart';

void main() {
  group('shouldNotifyReports', () {
    test('stays silent on the first pass after install, even with reports', () {
      // A fresh install has no stored check time, so the first pass looks back
      // 30 minutes and can find reports the user has no context for.
      expect(shouldNotifyReports(firstRun: true, numFlights: 3), isFalse);
    });

    test('notifies on later passes when flights were reported', () {
      expect(shouldNotifyReports(firstRun: false, numFlights: 1), isTrue);
    });

    test('stays silent when nothing was reported', () {
      expect(shouldNotifyReports(firstRun: false, numFlights: 0), isFalse);
      expect(shouldNotifyReports(firstRun: true, numFlights: 0), isFalse);
    });
  });

  group('checkNearbyReports', () {
    final start = DateTime.utc(2026, 12, 23, 12, 0);
    late String? stored;
    late List<(int, int)> alerts;

    setUp(() {
      stored = null;
      alerts = [];
    });

    Map<String, dynamic> report(String key, [int distance = 10]) =>
        {'key': key, 'distance': distance};

    /// One background pass [after] the start, with the API answering [rows]
    /// (null: the lookup failed). Returns the window that was asked for.
    Future<int> pass(List? rows, {Duration after = Duration.zero}) async {
      late int asked;
      await checkNearbyReports(
        lookUp: (minutes) async {
          asked = minutes;
          return rows;
        },
        load: () async => stored,
        save: (value) async => stored = value,
        alert: (numFlights, closestKm) async =>
            alerts.add((numFlights, closestKm)),
        now: start.add(after),
      );
      return asked;
    }

    test('the first pass after install is silent and records what is there',
        () async {
      await pass([report('old')]);
      expect(alerts, isEmpty);
      await pass([report('old')], after: const Duration(minutes: 30));
      expect(alerts, isEmpty);
    });

    test('an empty first pass still counts, so the next sighting alerts',
        () async {
      await pass([]);
      await pass([report('a', 12)], after: const Duration(minutes: 30));
      expect(alerts, [(1, 12)]);
    });

    test('a sighting too far off to be local is not announced', () async {
      await pass([]);
      await pass([report('far', reportAlertRadiusKm + 1)]);
      expect(alerts, isEmpty);
      await pass([
        report('far', reportAlertRadiusKm + 1),
        report('edge', reportAlertRadiusKm),
      ]);
      expect(alerts, [(1, reportAlertRadiusKm)]);
    });

    test('a distant sighting is announced once the phone comes closer',
        () async {
      await pass([]);
      await pass([report('a', 448)]);
      await pass([report('a', 65)], after: const Duration(minutes: 30));
      await pass([report('a', 65)], after: const Duration(minutes: 45));
      expect(alerts, [(1, 65)]);
    });

    test('a failed check loses nothing', () async {
      // The regression: the check time was saved before the lookup, and a
      // failed lookup looked like "no flights", so everything reported while
      // the phone was offline was never announced.
      await pass([]);
      final before = stored;
      await pass(null, after: const Duration(minutes: 30));
      expect(stored, before);
      expect(alerts, isEmpty);
      await pass([report('a')], after: const Duration(minutes: 60));
      expect(alerts, [(1, 10)]);
    });

    test('a failed first pass does not use up the silent one', () async {
      await pass(null);
      await pass([report('old')], after: const Duration(minutes: 30));
      expect(alerts, isEmpty);
    });

    test('a second check seconds later does not repeat the alert', () async {
      // The regression: under a minute since the last check fell back to a
      // 30-minute window, which announced the same sighting again.
      await pass([]);
      await pass([report('a')], after: const Duration(minutes: 30));
      await pass([report('a')], after: const Duration(minutes: 30, seconds: 9));
      expect(alerts, hasLength(1));
    });

    test('only new sightings count towards the number and the distance',
        () async {
      await pass([]);
      await pass([report('near', 3)], after: const Duration(minutes: 30));
      await pass([report('near', 3), report('b', 90), report('c', 40)],
          after: const Duration(minutes: 60));
      expect(alerts, [(1, 3), (2, 40)]);
    });

    test('every check looks back the full window', () async {
      // The server dates a sighting by when the reporter opened the app, so
      // one reported later can predate the previous check.
      expect(await pass([]), reportWindowMinutes);
      expect(await pass([], after: const Duration(minutes: 1)),
          reportWindowMinutes);
      // The alert says "current": never further back than three hours.
      expect(reportWindowMinutes, lessThanOrEqualTo(180));
    });

    test('forgets sightings once they are outside the window', () async {
      await pass([report('a')]);
      await pass([], after: const Duration(minutes: reportWindowMinutes));
      expect(decodeSeenReports(stored), contains('a'));
      await pass([], after: const Duration(minutes: reportWindowMinutes + 1));
      expect(decodeSeenReports(stored), isEmpty);
    });

    test('an unreadable record is treated as a first pass', () async {
      for (final bad in ['', 'not json', '[]', '{"a":"b"}']) {
        stored = bad;
        alerts.clear();
        await pass([report('a')]);
        expect(alerts, isEmpty, reason: bad);
        expect(decodeSeenReports(stored), contains('a'), reason: bad);
      }
    });
  });

  group('closestReportDistanceKm', () {
    test('is the smallest distance, whatever order the rows arrive in', () {
      // The regression: the alert says "with the nearest N km away" but was
      // given the largest distance in range, so flights at 3 km and 480 km
      // were announced as "nearest 480 km".
      expect(
          closestReportDistanceKm([
            {'distance': 480},
            {'distance': 3},
            {'distance': 120},
          ]),
          3);
      expect(
          closestReportDistanceKm([
            {'distance': 3},
            {'distance': 480},
          ]),
          3);
    });

    test('is the single distance when only one flight was reported', () {
      expect(closestReportDistanceKm([{'distance': 42}]), 42);
    });

    test('is zero when nothing was reported', () {
      expect(closestReportDistanceKm([]), 0);
    });
  });

  group('runBackgroundSteps', () {
    test('a stalled step does not hold up the others', () async {
      // The regression: the forecast refresh waited behind the nearby-reports
      // lookup, so a stalled reporting API used up the background window and
      // the widget was never updated.
      final stalled = Completer<void>();
      var forecastRan = false;
      final all = runBackgroundSteps([
        () => stalled.future,
        () async => forecastRan = true,
      ]);
      await Future<void>.delayed(Duration.zero);
      expect(forecastRan, isTrue);
      stalled.complete();
      await all;
    });

    test('a failing step does not stop the others or escape', () async {
      var forecastRan = false;
      await runBackgroundSteps([
        () async => throw StateError('reporting lookup failed'),
        () => throw StateError('failed before its first await'),
        () async => forecastRan = true,
      ]);
      expect(forecastRan, isTrue);
    });
  });
}
