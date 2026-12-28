import 'dart:convert';
import 'dart:io';

import 'package:nuptialflight/controller/flight_index.dart';
import 'package:test/test.dart';

void main() {
  group('FlightIndex (synthetic fixture)', () {
    setUpAll(() {
      // Quantiles: northern January linear 0.0..1.0 across the 21 5%-steps;
      // calibration: p = score / 2.
      final fixture = {
        'quantile_steps': [for (int i = 0; i <= 20; i++) i * 5 / 100],
        'quantiles': {
          'n': {
            for (int m = 1; m <= 12; m++)
              '$m': [for (int i = 0; i <= 20; i++) i / 20],
            'all': [for (int i = 0; i <= 20; i++) i / 20],
          },
          's': {
            for (int m = 1; m <= 12; m++)
              '$m': [for (int i = 0; i <= 20; i++) 0.5 * i / 20],
            'all': [for (int i = 0; i <= 20; i++) 0.5 * i / 20],
          },
        },
        'calibration': {
          'scores': [for (int i = 1; i <= 99; i++) i / 100],
          'probs': [for (int i = 1; i <= 99; i++) i / 200],
        },
        // Base rate 0.05 with p = score/2 puts the band boundaries at
        // scores 0.10 (1x), 0.175 (1.75x) and 0.20 (2x) with no location.
        'base_rate': 0.05,
        // Average 0.05 at the south-west corner, rising to 0.20 north and
        // 0.10 east.
        'local_average': {
          'lat0': -10,
          'lon0': 100,
          'step': 10,
          'values': [
            [0.05, 0.10],
            [0.20, 0.20],
          ],
        },
      };
      FlightIndex.loadFromString(jsonEncode(fixture));
    });

    test('percentile interpolates linearly', () {
      expect(FlightIndex().percentile(0.5, 45, 1), closeTo(50, 0.5));
      expect(FlightIndex().percentile(0.25, 45, 6), closeTo(25, 0.5));
      expect(FlightIndex().percentile(0.0, 45, 1), 0);
      expect(FlightIndex().percentile(1.0, 45, 1), 100);
    });

    test('southern hemisphere uses its own table', () {
      // SH quantiles run 0..0.5, so score 0.25 is the median.
      expect(FlightIndex().percentile(0.25, -35, 1), closeTo(50, 0.5));
      expect(FlightIndex().percentile(0.5, -35, 1), 100);
    });

    test('calibrated probability and oneInN', () {
      expect(FlightIndex().calibratedProbability(0.5), closeTo(0.25, 0.01));
      expect(FlightIndex().oneInN(0.5), 4);
      expect(FlightIndex().oneInN(0.02), closeTo(100, 1));
    });

    test('band boundaries follow calibrated multiples of the average', () {
      // Fixture: p = score/2, base_rate = 0.05.
      expect(bandFor(0.01, null, null), FlightBand.noFly); // hard weather cutoff
      expect(bandFor(0.05, null, null), FlightBand.quiet); // p 0.025 < 1x base
      expect(bandFor(0.15, null, null), FlightBand.watchful); // p 0.075 in [1x, 1.75x)
      expect(bandFor(0.19, null, null), FlightBand.promising); // p 0.095 in [1.75x, 2x)
      expect(bandFor(0.50, null, null), FlightBand.prime); // p 0.25 >= 2x base
    });

    test('the local average is interpolated between grid points', () {
      final FlightIndex fi = FlightIndex();
      expect(fi.localAverage(-10, 100), closeTo(0.05, 1e-9));
      expect(fi.localAverage(-10, 110), closeTo(0.10, 1e-9));
      expect(fi.localAverage(0, 105), closeTo(0.20, 1e-9));
      expect(fi.localAverage(-10, 105), closeTo(0.075, 1e-9));
      expect(fi.localAverage(-5, 105), closeTo(0.1375, 1e-9));
      // Beyond the grid: its nearest edge, never a range error.
      expect(fi.localAverage(-90, -180), closeTo(0.05, 1e-9));
      expect(fi.localAverage(90, 180), closeTo(0.20, 1e-9));
      // No location: the worldwide average.
      expect(fi.localAverage(null, 105), 0.05);
      expect(fi.localAverage(-10, null), 0.05);
    });

    test('the same score is rated against the place it is for', () {
      // p = 0.15 is 3x the average in one place and below it in the other.
      expect(bandFor(0.30, -10, 100), FlightBand.prime);
      expect(bandFor(0.30, 0, 100), FlightBand.quiet);
      // Weather that stops flights does so everywhere.
      expect(bandFor(0.01, -10, 100), FlightBand.noFly);
    });

    test('a below-base-rate day can never escape quiet', () {
      // p < base for every score below 0.10 in this fixture, whatever its
      // seasonal percentile would have been - the anti-overpromise gate.
      for (double s = 0.02; s < 0.10; s += 0.01) {
        expect(bandFor(s, null, null), FlightBand.quiet, reason: 'score $s');
      }
    });

    test('labels are complete', () {
      for (final band in FlightBand.values) {
        expect(bandLabel(band), isNotEmpty);
        expect(bandHeadline(band), isNotEmpty);
        expect(bandAction(band), isNotEmpty);
      }
    });
  });

  group('FlightIndex (shipped asset)', () {
    test('real stats file parses and behaves sanely', () {
      final String json = File('assets/flight_stats.json').readAsStringSync();
      FlightIndex.loadFromString(json);
      // Monotone: better score, never-lower percentile and probability.
      final double p1 = FlightIndex().percentile(0.4, -35, 1);
      final double p2 = FlightIndex().percentile(0.6, -35, 1);
      expect(p2, greaterThanOrEqualTo(p1));
      expect(FlightIndex().calibratedProbability(0.6),
          greaterThanOrEqualTo(FlightIndex().calibratedProbability(0.4)));
      // The old "green" threshold (0.60) should be a genuinely high
      // percentile in the southern-summer table.
      expect(FlightIndex().percentile(0.60, -35, 12), greaterThan(70));
      // Odds are within the plausible range surfaced by the stats run.
      final int n = FlightIndex().oneInN(0.65);
      expect(n, inInclusiveRange(2, 50));
    });

    test('bands cannot overpromise on the shipped calibration', () {
      final String json = File('assets/flight_stats.json').readAsStringSync();
      FlightIndex.loadFromString(json);
      final double base = FlightIndex().baseRate;
      expect(base, inInclusiveRange(0.02, 0.10));
      // The original complaint: ~1-in-35 odds (worse than the ~1-in-21 base
      // rate) used to show "Watchful" + amber. It must read quiet now.
      final double oneIn35Score = 0.42; // calibrates to ~1-in-41..35 odds
      expect(FlightIndex().calibratedProbability(oneIn35Score), lessThan(base));
      expect(bandFor(oneIn35Score, null, null), FlightBand.quiet);
      // And the ladder still opens up for genuinely good days (anchors
      // re-pinned for the 2026-12-27 table, the first fitted on scores for
      // days the forest had not seen).
      expect(bandFor(0.50, null, null), FlightBand.watchful); // ~1.3x base
      expect(bandFor(0.57, null, null), FlightBand.watchful); // ~1.6x base
      expect(bandFor(0.60, null, null), FlightBand.promising); // ~1.8x base
      expect(bandFor(0.70, null, null), FlightBand.prime); // ~3.6x base
      // No score is near certain. The table fitted on training rows ended at
      // 1 in 2; on unseen days Prime ran about 1 in 8.
      expect(FlightIndex().calibratedProbability(0.99), lessThan(0.30));
      expect(FlightIndex().calibratedProbabilityHourly(0.99), lessThan(0.30));
    });

    // Against one worldwide average Australia had almost no Promising days and
    // no Prime ones, while over a third of days in Asia were Promising or
    // better (bead nf-6x0).
    test('every region can reach Prime, and none starts there', () {
      FlightIndex.loadFromString(
          File('assets/flight_stats.json').readAsStringSync());
      const Map<String, (double, double)> places = {
        'Dungog': (-32.4, 151.8),
        'Perth': (-31.9, 115.9),
        'London': (51.5, -0.1),
        'New York': (40.7, -74.0),
        'Manila': (14.6, 121.0),
        'Sao Paulo': (-23.5, -46.6),
        'Johannesburg': (-26.2, 28.0),
        'mid-Pacific': (0.0, -150.0),
      };
      places.forEach((String name, (double, double) at) {
        for (final band in [bandFor, bandForHourly]) {
          expect(band(0.80, at.$1, at.$2), FlightBand.prime, reason: name);
          expect(band(0.35, at.$1, at.$2), FlightBand.quiet, reason: name);
        }
      });
      // A day that is rare in Dungog is an ordinary one in Manila.
      expect(bandFor(0.60, -32.4, 151.8), FlightBand.prime);
      expect(bandFor(0.60, 14.6, 121.0), FlightBand.quiet);
    });

    test('the local average has no jump at the date line', () {
      FlightIndex.loadFromString(
          File('assets/flight_stats.json').readAsStringSync());
      for (int lat = -60; lat <= 80; lat += 10) {
        expect(FlightIndex().localAverage(lat, 180),
            closeTo(FlightIndex().localAverage(lat, -180), 1e-4));
      }
    });
  });

  // bandFor() used to be applied to hourly scores too, against the DAILY
  // calibration - the two models score different distributions, so that
  // banded an hourly score with thresholds that do not describe it
  // (bead nf-k0o).
  group('hourly calibration', () {
    test('the shipped asset carries an hourly block', () {
      FlightIndex.loadFromString(
          File('assets/flight_stats.json').readAsStringSync());
      expect(FlightIndex().hasHourlyStats, isTrue);
      final double hb = FlightIndex().hourlyBaseRate;
      expect(hb, inInclusiveRange(0.02, 0.10));
      // Fitted on its own population, so it need not equal the daily rate.
      expect(hb, isNot(equals(0)));
    });

    test('hourly bands use the hourly table, not the daily one', () {
      FlightIndex.loadFromString(
          File('assets/flight_stats.json').readAsStringSync());
      // On the 2026-12-27 fit, in Dungog, Prime opens at raw 0.56 hourly but
      // 0.57 daily, so a 0.56 hour is Prime while a 0.56 DAY is only
      // Promising. If this ever collapses to one value the two tables have
      // been conflated.
      expect(bandForHourly(0.56, -32.4, 151.8), FlightBand.prime);
      expect(bandFor(0.56, -32.4, 151.8), FlightBand.promising);
    });

    test('a downpour never rates above Fair', () {
      FlightIndex.loadFromString(
          File('assets/flight_stats.json').readAsStringSync());
      FlightBand at(double score, num? rain) =>
          bandForHourly(score, -32.4, 151.8, rainMm: rain);
      expect(at(0.60, null), FlightBand.prime);
      expect(at(0.60, 0), FlightBand.prime);
      // Ordinary rain does not stop flights in the reports, so it is ignored.
      expect(at(0.60, 2.4), FlightBand.prime);
      expect(at(0.60, 2.5), FlightBand.watchful);
      expect(at(0.60, 20), FlightBand.watchful);
      // It only ever lowers a rating.
      expect(at(0.20, 20), FlightBand.quiet);
      expect(at(0.01, 20), FlightBand.noFly);
    });

    test('hourly ladder is monotone and respects its own base rate', () {
      FlightIndex.loadFromString(
          File('assets/flight_stats.json').readAsStringSync());
      final double base = FlightIndex().hourlyBaseRate;
      // Below the hourly base rate can never escape quiet.
      expect(FlightIndex().calibratedProbabilityHourly(0.42), lessThan(base));
      expect(bandForHourly(0.42, null, null), FlightBand.quiet);
      // Hard weather cutoff still wins.
      expect(bandForHourly(0.01, null, null), FlightBand.noFly);
      // Monotone: a better hour never bands lower.
      FlightBand prev = FlightBand.noFly;
      for (double s = 0.02; s <= 0.99; s += 0.01) {
        final FlightBand b = bandForHourly(s, null, null);
        expect(b.index, greaterThanOrEqualTo(prev.index),
            reason: 'band went backwards at score $s');
        prev = b;
      }
      expect(prev, FlightBand.prime);
    });

    test('hourly percentile and odds are sane', () {
      FlightIndex.loadFromString(
          File('assets/flight_stats.json').readAsStringSync());
      expect(FlightIndex().percentileHourly(0.60, -35, 12), greaterThan(70));
      expect(FlightIndex().oneInNHourly(0.65), inInclusiveRange(2, 50));
      // A better hour is never a worse percentile.
      expect(FlightIndex().percentileHourly(0.70, 45, 6),
          greaterThanOrEqualTo(FlightIndex().percentileHourly(0.50, 45, 6)));
    });

    test('falls back to the daily table when no hourly block exists',
        () {
      // Stats assets generated before 2026-09-05 have no `hourly` key. The
      // app must keep working - degrading to exactly the old (wrong but
      // harmless) behaviour rather than throwing.
      final Map<String, dynamic> stats = jsonDecode(
          File('assets/flight_stats.json').readAsStringSync())
          as Map<String, dynamic>;
      stats.remove('hourly');
      FlightIndex.loadFromString(jsonEncode(stats));

      expect(FlightIndex().hasHourlyStats, isFalse);
      expect(FlightIndex().hourlyBaseRate, FlightIndex().baseRate);
      for (final double s in <double>[0.2, 0.42, 0.5, 0.6, 0.72, 0.8]) {
        expect(bandForHourly(s, null, null), bandFor(s, null, null),
            reason: 'at score $s');
        expect(bandForHourly(s, -32.4, 151.8), bandFor(s, -32.4, 151.8),
            reason: 'at score $s in Dungog');
      }
      expect(FlightIndex().percentileHourly(0.6, -35, 12),
          FlightIndex().percentile(0.6, -35, 12));
    });

    test('falls back to the worldwide average on an older asset', () {
      final Map<String, dynamic> stats = jsonDecode(
          File('assets/flight_stats.json').readAsStringSync())
          as Map<String, dynamic>;
      stats.remove('local_average');
      (stats['hourly'] as Map<String, dynamic>).remove('local_average');
      FlightIndex.loadFromString(jsonEncode(stats));
      expect(FlightIndex().localAverage(-32.4, 151.8), FlightIndex().baseRate);
      expect(FlightIndex().localAverageHourly(-32.4, 151.8),
          FlightIndex().hourlyBaseRate);
    });
  });
}
