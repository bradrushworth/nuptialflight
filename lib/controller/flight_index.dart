import 'dart:convert';

import 'package:flutter/services.dart' show rootBundle;

/// The Ant Flight Index: turns the daily model's raw score (an uncalibrated
/// tree-vote fraction) into things a person can act on:
///
///  * a PERCENTILE against ~248k historical days at the same hemisphere and
///    calendar month (rank order is what the forest is actually good at), and
///  * a calibrated probability that a day like this gets a flight REPORTED
///    (isotonic regression fitted offline against the flights DB, on scores
///    for days the scoring forest was not trained on).
///
/// Both come from `assets/flight_stats.json`, regenerated alongside model
/// retrains by the stats pipeline (see docs/model_training_findings.md).
class FlightIndex {
  static final FlightIndex _instance = FlightIndex._internal();
  static Future<void>? _loading;

  Map<String, dynamic>? _stats;

  factory FlightIndex() => _instance;

  FlightIndex._internal();

  /// Parses the stats asset once. MUST complete before the query methods are
  /// used (mirrors Nuptials.ensureLoaded()).
  static Future<void> ensureLoaded() => _loading ??= _load();

  static Future<void> _load() async {
    _instance._stats =
        jsonDecode(await rootBundle.loadString('assets/flight_stats.json'))
            as Map<String, dynamic>;
  }

  /// Test hook: inject stats from a raw JSON string (no rootBundle).
  static void loadFromString(String statsJson) {
    _instance._stats = jsonDecode(statsJson) as Map<String, dynamic>;
    _loading = Future.value();
  }

  bool get isLoaded => _stats != null;

  /// The optional `hourly` sibling block: quantiles + isotonic calibration
  /// fitted on HOURLY scores (see scripts/flight_stats_pipeline.py).
  ///
  /// Null on stats assets generated before 2026-09-05. Everything hourly
  /// falls back to the daily tables in that case, which is what the app did
  /// unconditionally before the hourly fit existed — wrong, but no worse
  /// than it used to be, and it keeps old assets and hand-written test
  /// fixtures working.
  Map<String, dynamic>? get _hourlyStats =>
      _stats!['hourly'] as Map<String, dynamic>?;

  bool get hasHourlyStats => _hourlyStats != null;

  /// The all-days positive rate from the stats build (P(reported flight) on
  /// a random historical day, worldwide). The band ladder is measured against
  /// [localAverage]; this is its fallback when there is no location.
  double get baseRate => (_stats!['base_rate'] as num).toDouble();

  /// The per-hour equivalent of [baseRate]: P(reported flight) on a random
  /// historical hour. Falls back to [baseRate] when no hourly block exists.
  double get hourlyBaseRate =>
      ((_hourlyStats?['base_rate'] ?? _stats!['base_rate']) as num).toDouble();

  /// The average calibrated probability over a whole year of days around
  /// ([lat], [lon]): what an ordinary day there scores, and the anchor the
  /// band ladder is measured against.
  ///
  /// Report rates differ almost threefold between regions, so one worldwide
  /// anchor left Australia with almost no Promising days while more than a
  /// third of days in Asia were. See docs/model_training_findings.md Part 9.
  ///
  /// Falls back to [baseRate] without a location, or on a stats asset built
  /// before 2026-12-27.
  double localAverage(num? lat, num? lon) =>
      _localAverageIn(_stats!, lat, lon) ?? baseRate;

  /// [localAverage] for the HOURLY model's probabilities.
  double localAverageHourly(num? lat, num? lon) =>
      _localAverageIn(_hourlyStats ?? _stats!, lat, lon) ?? hourlyBaseRate;

  /// Bilinear lookup in the `local_average` grid, so a rating never jumps at
  /// a border. The grid's first and last columns are the same meridian.
  double? _localAverageIn(Map<String, dynamic> stats, num? lat, num? lon) {
    final Map<String, dynamic>? grid =
        stats['local_average'] as Map<String, dynamic>?;
    if (grid == null || lat == null || lon == null) return null;
    final List<dynamic> rows = grid['values'] as List<dynamic>;
    final num step = grid['step'] as num;
    final double y = ((lat - (grid['lat0'] as num)) / step)
        .clamp(0.0, rows.length - 1.0)
        .toDouble();
    final double x = ((lon - (grid['lon0'] as num)) / step)
        .clamp(0.0, (rows.first as List<dynamic>).length - 1.0)
        .toDouble();
    double at(int r, int c) =>
        ((rows[r] as List<dynamic>)[c] as num).toDouble();
    final int r0 = y.floor(), r1 = y.ceil(), c0 = x.floor(), c1 = x.ceil();
    final double v = y - r0, u = x - c0;
    return (at(r0, c0) * (1 - u) + at(r0, c1) * u) * (1 - v) +
        (at(r1, c0) * (1 - u) + at(r1, c1) * u) * v;
  }

  /// Percentile (0..100) of [score] among historical days in the same
  /// hemisphere and [month] (1..12). Linear interpolation between the stored
  /// quantile steps.
  double percentile(double score, num lat, int month) => _percentileIn(
      _stats!['quantiles'] as Map<String, dynamic>, score, lat, month);

  /// [percentile] against the HOURLY distribution.
  double percentileHourly(double score, num lat, int month) => _percentileIn(
      (_hourlyStats?['quantiles'] ?? _stats!['quantiles'])
          as Map<String, dynamic>,
      score,
      lat,
      month);

  double _percentileIn(
      Map<String, dynamic> quantiles, double score, num lat, int month) {
    final List<dynamic> steps = _stats!['quantile_steps'] as List<dynamic>;
    final Map<String, dynamic> hemi =
        quantiles[lat > 0 ? 'n' : 's'] as Map<String, dynamic>;
    final List<dynamic> qs =
        (hemi['$month'] ?? hemi['all']) as List<dynamic>;

    if (score <= (qs.first as num)) return 0;
    if (score >= (qs.last as num)) return 100;
    for (int i = 0; i < qs.length - 1; i++) {
      final double lo = (qs[i] as num).toDouble();
      final double hi = (qs[i + 1] as num).toDouble();
      if (score >= lo && score <= hi) {
        final double t = hi == lo ? 1.0 : (score - lo) / (hi - lo);
        final double pLo = (steps[i] as num).toDouble() * 100;
        final double pHi = (steps[i + 1] as num).toDouble() * 100;
        return pLo + t * (pHi - pLo);
      }
    }
    return 100;
  }

  /// Calibrated probability that a day with this [score] gets a flight
  /// reported, from the offline isotonic fit. Piecewise-linear lookup.
  double calibratedProbability(double score) => _calibratedIn(
      _stats!['calibration'] as Map<String, dynamic>, score);

  /// [calibratedProbability] against the HOURLY isotonic fit. A daily 0.55
  /// and an hourly 0.55 do NOT mean the same thing — the two models score
  /// different distributions — so hourly scores must use this one.
  double calibratedProbabilityHourly(double score) => _calibratedIn(
      (_hourlyStats?['calibration'] ?? _stats!['calibration'])
          as Map<String, dynamic>,
      score);

  double _calibratedIn(Map<String, dynamic> cal, double score) {
    final List<dynamic> xs = cal['scores'] as List<dynamic>;
    final List<dynamic> ys = cal['probs'] as List<dynamic>;
    if (score <= (xs.first as num)) return (ys.first as num).toDouble();
    if (score >= (xs.last as num)) return (ys.last as num).toDouble();
    for (int i = 0; i < xs.length - 1; i++) {
      final double lo = (xs[i] as num).toDouble();
      final double hi = (xs[i + 1] as num).toDouble();
      if (score >= lo && score <= hi) {
        final double t = hi == lo ? 1.0 : (score - lo) / (hi - lo);
        final double yLo = (ys[i] as num).toDouble();
        final double yHi = (ys[i + 1] as num).toDouble();
        return yLo + t * (yHi - yLo);
      }
    }
    return (ys.last as num).toDouble();
  }

  /// "1 in N" denominator for the calibrated probability (N >= 1), the
  /// friendliest honest framing of a small probability.
  int oneInN(double score) => _oneIn(calibratedProbability(score));

  /// [oneInN] for an hourly score.
  int oneInNHourly(double score) => _oneIn(calibratedProbabilityHourly(score));

  int _oneIn(double p) {
    if (p <= 0) return 999;
    final int n = (1 / p).round();
    return n < 1 ? 1 : n;
  }
}

/// The five bands of the Ant Flight Index, anchored to CALIBRATED odds
/// (multiples of the LOCAL average, [FlightIndex.localAverage]) rather than
/// seasonal rank.
///
/// Rationale (2026-08 recalibration): the previous percentile-only bands put
/// the 40th-70th percentile in "watchful" — but per the calibration table
/// those days run ~1-in-41 to ~1-in-19 odds, i.e. mostly BELOW the ~1-in-21
/// base rate. Calling a below-average day "worth watching" (with an amber
/// pill and green-leaning chart) overpromised. Now a day only escapes
/// [quiet] when its calibrated probability beats the local average, and:
///
///   quiet      p <  1x local average     (at or below an average day)
///   watchful   p >= 1x                   ("Fair" - modestly better)
///   promising  p >= [promisingMultiple]  (about 1 day in 20)
///   prime      p >= [primeMultiple]      (about 1 day in 25 - rare)
///
/// Until 2.29.10 the anchor was the worldwide base rate and the bars were 2x
/// and 4x. Within one region the model's odds spread far less than they do
/// worldwide, so 4x is never reached against a local average and 2x is about
/// four days a year in Australia. The bars below were chosen on days the
/// forest had not seen: at 1.75x or better, flights really were reported at
/// about twice the local rate (docs/model_training_findings.md Part 9).
///
/// [noFly] still comes from the model's hard weather cutoffs. The mapping is
/// computed from the shipped tables, so it tracks every retrain. The bars are
/// mirrored as BARS in scripts/flight_stats_pipeline.py, which reports on them.
enum FlightBand { noFly, quiet, watchful, promising, prime }

const double promisingMultiple = 1.75;
const double primeMultiple = 2;

/// The band for a DAILY [score] at ([lat], [lon]). The location is required
/// (though it may be null, which means the worldwide average) so that no
/// surface can quietly rate a day against the wrong place.
FlightBand bandFor(double score, num? lat, num? lon) {
  // The runtime scoring floors impossible weather (cold/gale) to 0.01.
  if (score <= 0.011) return FlightBand.noFly;
  final FlightIndex fi = FlightIndex();
  return _bandFrom(fi.calibratedProbability(score), fi.localAverage(lat, lon));
}

/// [bandFor] for a score from the HOURLY model.
///
/// The two models score different distributions, so an hourly score must be
/// interpreted against the hourly calibration and the hourly average. Using
/// [bandFor] here — which is what the app did before 2026-09-05 — bands an
/// hourly score against daily-fitted thresholds and is simply wrong, though
/// it degrades to exactly that when the shipped stats asset predates the
/// hourly fit (see [FlightIndex.hasHourlyStats]).
FlightBand bandForHourly(double score, num? lat, num? lon) {
  if (score <= 0.011) return FlightBand.noFly;
  final FlightIndex fi = FlightIndex();
  return _bandFrom(
      fi.calibratedProbabilityHourly(score), fi.localAverageHourly(lat, lon));
}

FlightBand _bandFrom(double p, double average) {
  if (p < average) return FlightBand.quiet;
  if (p < promisingMultiple * average) return FlightBand.watchful;
  if (p < primeMultiple * average) return FlightBand.promising;
  return FlightBand.prime;
}

/// The lower (least promising) of two bands — used to cap an hour's band at
/// its day's band, so intra-day bars can't out-promise the day they sit in.
///
/// IMPORTANT — the cap is NOT justified by the daily model being better.
/// It isn't. Under the honest protocol (grouped CV by install + dedup +
/// temporal holdout, docs/model_training_findings.md Part 5) the shipped
/// hourly model beats the shipped daily one on every metric:
///
///   daily 28f   AUC 0.660 (holdout 0.639)   AP 0.147 (holdout 0.097)
///   hourly 22f  AUC 0.671 (holdout 0.666)   AP 0.149 (holdout 0.102)
///
/// The reason the cap still earns its place is the hourly model's FEATURE
/// SET, not its accuracy: it has NO rain and NO cloud feature (see
/// `nuptialHourlyPercentageModel` — 22 features, none of them precipitation).
/// It literally cannot see that it is pouring. The daily model carries pop,
/// cloud, rainMm and popNext1/2, so capping at the day stops a downpour
/// reading as a promising afternoon.
///
/// A second reason applied until 2026-09-05: `flight_stats.json` held only a
/// daily-fitted calibration, so [bandFor] banded hourly scores against daily
/// thresholds. That is fixed — hourly scores now go through [bandForHourly]
/// against an hourly-fitted table (bead nf-k0o). Giving the hourly model
/// rain/cloud features is what would let the cap itself be revisited.
FlightBand minBand(FlightBand a, FlightBand b) =>
    a.index <= b.index ? a : b;

String bandLabel(FlightBand band) {
  switch (band) {
    case FlightBand.noFly:
      return 'No-fly';
    case FlightBand.quiet:
      return 'Quiet';
    case FlightBand.watchful:
      return 'Fair';
    case FlightBand.promising:
      return 'Promising';
    case FlightBand.prime:
      return 'Prime';
  }
}

/// The headline phrase for the hero card.
String bandHeadline(FlightBand band) {
  switch (band) {
    case FlightBand.noFly:
      return 'No flights today';
    case FlightBand.quiet:
      return 'Quiet day';
    case FlightBand.watchful:
      return 'Slightly better than average';
    case FlightBand.promising:
      return 'Promising day';
    case FlightBand.prime:
      return 'Prime conditions';
  }
}

/// The action a keeper should take, phrased as a recommendation.
String bandAction(FlightBand band) {
  switch (band) {
    case FlightBand.noFly:
      return 'Ants stay home in this weather';
    case FlightBand.quiet:
      return 'Not worth a special trip';
    case FlightBand.watchful:
      return 'Keep an eye out if you\'re outside';
    case FlightBand.promising:
      return 'Worth a look at the best window';
    case FlightBand.prime:
      return 'Get out there - conditions are rare';
  }
}
