"""Builds assets/flight_stats.json (rerun after every model retrain): per-(hemisphere, month) score quantiles
and an isotonic score->probability calibration table, from the live flights
DB scored with the SHIPPED daily model (assets/final_model.json), replicating
lib/controller/nuptials.dart nuptialDailyPercentageModel exactly (including
hard cutoffs and clamping) so distributions match what users see.

The calibration table is fitted on scores for rows the scoring forest never
saw (see unseen_scores). Fitting it on the training rows makes the odds look
about twice as good as they are; docs/model_training_findings.md Part 8."""
import json, math, sys
from datetime import datetime, timezone

import numpy as np
import pandas as pd
from arango import ArangoClient

import os
REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# The shipped forests were fitted on rows before this date.
# UPDATE IT WITH EVERY RETRAIN, or the calibration below is fitted on rows the
# forest has memorised.
MODEL_TRAINED_BEFORE = '2026-08-30'
CAL_FOLDS = 5
# The highest scores are too few to give a rate each (a handful of lucky rows
# would read as "certain"), so at least this many share the top value.
MIN_TOP_ROWS = 300

# The local average the bands are measured against (localAverage() in
# lib/controller/flight_index.dart): a 10-degree grid of the mean calibrated
# probability, smoothed over LOCAL_KM and pulled towards the worldwide mean by
# LOCAL_PRIOR place-days, so a place with no records gets the worldwide value.
GRID_LAT = np.arange(-60, 81, 10)
GRID_LON = np.arange(-180, 181, 10)
LOCAL_KM = 750.0
LOCAL_PRIOR = 200.0
# Fair / Promising / Prime, as multiples of the local average. Mirrors
# promisingMultiple and primeMultiple in flight_index.dart; only used to report.
BARS = (1, 1.75, 2)

# --- 1. fetch (same projection as the training notebook) ---
# Credentials come from the environment only (see AGENTS.md security notes;
# the previously committed password must be treated as rotated):
#   set ARANGO_PASSWORD=...   (required; the training/'notebook' user's)
#   set ARANGO_USER=notebook  (optional overrides below)
ARANGO_URL = os.environ.get('ARANGO_URL', 'https://api.bitbot.com.au:8530')
ARANGO_DB = os.environ.get('ARANGO_DB_NAME', 'nuptialFlight')
ARANGO_USER = os.environ.get('ARANGO_USER', 'notebook')
ARANGO_PASSWORD = os.environ.get('ARANGO_PASSWORD')
if not ARANGO_PASSWORD:
    sys.exit('ARANGO_PASSWORD env var is required (training DB credential)')
client = ArangoClient(hosts=ARANGO_URL)
db = client.db(ARANGO_DB, username=ARANGO_USER, password=ARANGO_PASSWORD)
# Feature engineering is shared verbatim with the training pipeline (2026-08-30
# retrain: 21 base features + 7 derived lead-up features) so the stats reflect
# exactly what the shipped 28-feature model sees.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import train_leadup_experiment as tle  # noqa: E402

print('fetching...', flush=True)
df = tle.engineer(tle.fetch(db))
df, _cov = tle.add_leadup(df)
# NB deliberately NOT deduped: percentiles are "vs historical days as
# recorded", matching the app's original stats semantics.
df['month'] = pd.to_datetime(df['dt'], unit='s', utc=True).dt.month
temp = df['day'].to_numpy(float)
wind = df['windSpeed'].to_numpy(float)
gust = df['windGust'].to_numpy(float)
hemi = df['hemisphere'].to_numpy(float)

X = df[tle.DAILY_BASE + tle.LEADUP_FEATS].astype(float).to_numpy()

# --- 3. score with the shipped forests (vectorised tree walk) ---
def score_all(X, model):
    n = X.shape[0]
    acc = np.zeros(n)
    for t in model['dtrees']:
        cl = np.asarray(t['children_left']); cr = np.asarray(t['children_right'])
        th = np.asarray(t['threshold'], float); fe = np.asarray(t['feature'])
        val = np.asarray(t['value'], float)
        node = np.zeros(n, dtype=int)
        active = fe[node] != -2
        while active.any():
            idx = np.where(active)[0]
            f = fe[node[idx]]
            go_left = X[idx, f] <= th[node[idx]]
            node[idx] = np.where(go_left, cl[node[idx]], cr[node[idx]])
            active = fe[node] != -2
        v = val[node]
        acc += v[:, 1] / v.sum(axis=1)
    return acc / len(model['dtrees'])


daily_model = json.load(open(f"{REPO}/assets/final_model.json"))

print('scoring...', flush=True)
raw = score_all(X, daily_model)
# runtime cutoffs + clamp, as in nuptialDailyPercentageModel
score = np.clip(raw, 0.01, 0.99)
score = np.where((temp < 5) | (wind > 15) | (gust > 20), 0.01, score)
df['score'] = score
print('scored. mean', round(float(score.mean()), 4), flush=True)

# --- 4. per-(hemisphere, month) quantiles ---
qs = np.arange(0, 101, 5) / 100.0
quantiles = {'n': {}, 's': {}}
for h, key in [(1.0, 'n'), (0.0, 's')]:
    for m in range(1, 13):
        sel = df[(hemi == h) & (df['month'] == m)]['score']
        if len(sel) >= 200:
            quantiles[key][str(m)] = [round(float(v), 4) for v in np.quantile(sel, qs)]
        else:
            quantiles[key][str(m)] = None
    # hemisphere-wide fallback for sparse months
    allq = [round(float(v), 4) for v in np.quantile(df[hemi == h]['score'], qs)]
    quantiles[key]['all'] = allq
    for m in range(1, 13):
        if quantiles[key][str(m)] is None:
            quantiles[key][str(m)] = allq

# --- 5. isotonic calibration score -> P(flight) ---
from sklearn.ensemble import RandomForestClassifier
from sklearn.isotonic import IsotonicRegression

TRAINED_BEFORE = int(pd.Timestamp(MODEL_TRAINED_BEFORE, tz='UTC').timestamp())
grid = np.round(np.arange(0.01, 0.9901, 0.01), 2)


def unseen_scores(frame, feats):
    """A score for every row from a forest that never saw that row's install.

    Rows after the training cutoff already have one: the shipped forest's own.
    Earlier rows are scored by a forest of the same recipe fitted on the other
    installs. `frame` needs 'score' (shipped, after cutoffs) and 'blocked'.
    """
    out = frame['score'].to_numpy(float).copy()
    old = (frame['dt'] < TRAINED_BEFORE).to_numpy()
    fold_of = {g: i % CAL_FOLDS for i, g in enumerate(
        np.random.RandomState(42).permutation(
            np.sort(frame.loc[old, 'group'].unique())))}
    fold = frame['group'].map(fold_of).fillna(-1).to_numpy(int)
    train = tle.dedup(frame[old])
    train_fold = train['group'].map(fold_of).to_numpy(int)
    for k in range(CAL_FOLDS):
        fit = train[train_fold != k]
        forest = RandomForestClassifier(**tle.RF).fit(
            fit[feats].astype(float).to_numpy(), fit['target'])
        rows = old & (fold == k)
        raw = forest.predict_proba(
            frame.loc[rows, feats].astype(float).to_numpy())[:, 1]
        out[rows] = np.clip(raw, 0.01, 0.99)
    return np.where(frame['blocked'], 0.01, out)


def fit_calibration(score, target):
    """P(flight) at each grid score, monotone, with a pooled top end."""
    top = np.sort(score)[-min(MIN_TOP_ROWS, len(score))]
    iso = IsotonicRegression(y_min=0.0, y_max=1.0, out_of_bounds='clip')
    iso.fit(np.minimum(score, top), target)
    return np.maximum.accumulate(iso.predict(grid))


def local_average(frame, p):
    """The mean of `p` over a whole year of days around each grid point.

    Averaged over one value per place and day, then over the twelve months:
    people open the app most in flight season, and an average of raw records
    would be an average of good days.
    """
    c = pd.DataFrame({
        'lat': np.floor(frame['lat'].astype(float) * 2) / 2 + 0.25,
        'lon': np.floor(frame['lon'].astype(float) * 2) / 2 + 0.25,
        'day': frame['dt'] // 86400, 'month': frame['month'], 'p': p})
    c = c.groupby(['lat', 'lon', 'day', 'month'])['p'].mean().reset_index()
    world = c.groupby('month')['p'].mean().mean()
    c = c.groupby(['lat', 'lon', 'month'])['p'].agg(['sum', 'size']).reset_index()
    lat, lon = np.radians(c['lat'].to_numpy()), np.radians(c['lon'].to_numpy())
    total, count = c['sum'].to_numpy(), c['size'].to_numpy(float)
    month = c['month'].to_numpy(int)
    values = np.zeros((len(GRID_LAT), len(GRID_LON)))
    for i, la in enumerate(np.radians(GRID_LAT)):
        for j, lo in enumerate(np.radians(GRID_LON)):
            km = 6371 * np.arccos(np.clip(
                np.sin(la) * np.sin(lat)
                + np.cos(la) * np.cos(lat) * np.cos(lon - lo), -1, 1))
            w = np.exp(-0.5 * (km / LOCAL_KM) ** 2)
            overall = (((w * total).sum() + LOCAL_PRIOR * world)
                       / ((w * count).sum() + LOCAL_PRIOR))
            by_month = ((np.bincount(month, w * total, 13)[1:]
                         + LOCAL_PRIOR / 4 * overall)
                        / (np.bincount(month, w * count, 13)[1:]
                           + LOCAL_PRIOR / 4))
            values[i, j] = by_month.mean()
    return values


def average_at(values, lat, lon):
    """Bilinear lookup, as _localAverageIn() in flight_index.dart."""
    y = np.clip((lat - GRID_LAT[0]) / 10, 0, len(GRID_LAT) - 1)
    x = np.clip((lon - GRID_LON[0]) / 10, 0, len(GRID_LON) - 1)
    r0, c0 = np.floor(y).astype(int), np.floor(x).astype(int)
    r1, c1 = np.ceil(y).astype(int), np.ceil(x).astype(int)
    v, u = y - r0, x - c0
    return ((values[r0, c0] * (1 - u) + values[r0, c1] * u) * (1 - v)
            + (values[r1, c0] * (1 - u) + values[r1, c1] * u) * v)


def local_block(values):
    return {'lat0': int(GRID_LAT[0]), 'lon0': int(GRID_LON[0]), 'step': 10,
            'values': [[round(float(v), 4) for v in row] for row in values]}


# Only to print the report by region; the app has no regions.
REGIONS = {
    'Australia+NZ': (-48, -10, 110, 180), 'Europe': (35, 72, -25, 45),
    'North America': (24, 72, -170, -50), 'Asia': (-12, 40, 60, 150),
    'Latin America': (-60, 24, -120, -30)}


def report(name, frame):
    """How tables fitted only on rows before the training cutoff do on the
    rows after it, overall and by region."""
    old = (frame['dt'] < TRAINED_BEFORE).to_numpy()
    y = frame['target'].to_numpy(float)
    if y[~old].sum() < 200:
        print(f'  {name}: too few later flights to check the table yet')
        return
    s = frame['unseen'].to_numpy()
    past = fit_calibration(s[old], y[old])
    lat, lon = (frame[k].to_numpy(float) for k in ('lat', 'lon'))
    local = local_average(frame[old], np.interp(s[old], grid, past))
    local = average_at(local, lat[~old], lon[~old])
    p, s, y = np.interp(s[~old], grid, past), s[~old], y[~old]
    lat, lon = lat[~old], lon[~old]
    print(f'  {name} check on {len(y)} later rows: Brier '
          f'{((p - y) ** 2).mean():.5f} (same odds every day {y.var():.5f})')
    band = np.select([s <= 0.011] + [p < k * local for k in BARS],
                     [0, 1, 2, 3], 4)
    everywhere = np.ones(len(y), bool)
    for region, box in [('everywhere', None), *REGIONS.items()]:
        here = everywhere if box is None else (
            (lat >= box[0]) & (lat <= box[1]) & (lon >= box[2]) & (lon <= box[3]))
        if not y[here].sum():
            continue
        print(f'   {region}')
        for i, label in enumerate(['no-fly', 'quiet', 'fair', 'promising', 'prime']):
            m = here & (band == i)
            if m.any():
                print(f'    {label:9s} {m.sum() / here.sum() * 100:5.1f}% of rows,'
                      f' {int(y[m].sum()):4d} flights: promised {p[m].mean():.3f},'
                      f' happened {y[m].mean():.3f}'
                      f' ({y[m].mean() / y[here].mean():.2f}x its average)')


df['blocked'] = (temp < 5) | (wind > 15) | (gust > 20)
df['unseen'] = unseen_scores(df, tle.DAILY_BASE + tle.LEADUP_FEATS)
probs = fit_calibration(df['unseen'].to_numpy(), df['target'])
cal = {'scores': [float(s) for s in grid], 'probs': [round(float(p), 5) for p in probs]}
local = local_average(df, np.interp(df['unseen'], grid, probs))
report('daily', df)

# --- 7. HOURLY block (bead nf-k0o) -----------------------------------------
# bandFor() is applied to hourly scores too, but until now flight_stats.json
# carried only the DAILY calibration and quantiles - so an hourly score was
# banded against daily-fitted thresholds, which do not describe the same
# distribution. Fit the hourly equivalents from the same snapshot.
#
# Feature order must match nuptialHourlyPercentageModel exactly: HOURLY_BASE
# with UTC `hour` replaced by cyclical solar_sin/solar_cos, then the 7 shared
# lead-up features (22 total).
HOURLY_SHIPPED = ([f for f in tle.HOURLY_BASE if f != 'hour']
                  + ['solar_sin', 'solar_cos'])

dh = df.dropna(subset=['temp', 'h_windSpeed', 'h_humid', 'h_press',
                       'h_dewPoint', 'hour']).copy()
print(f'hourly rows: {len(dh)} ({dh["target"].mean()*100:.2f}% positive)',
      flush=True)

Xh = dh[HOURLY_SHIPPED + tle.LEADUP_FEATS].astype(float).to_numpy()
hourly_model = json.load(open(f"{REPO}/assets/hour_model.json"))
print('scoring hourly...', flush=True)
raw_h = score_all(Xh, hourly_model)
# Same runtime cutoffs and clamp as nuptialHourlyPercentageModel, but on the
# HOURLY temp/wind/gust rather than the daily ones.
h_temp = dh['temp'].to_numpy(float)
h_wind = dh['h_windSpeed'].to_numpy(float)
h_gust = pd.to_numeric(dh['h_windGust'], errors='coerce').fillna(
    dh['h_windSpeed']).to_numpy(float)
score_h = np.clip(raw_h, 0.01, 0.99)
score_h = np.where((h_temp < 5) | (h_wind > 15) | (h_gust > 20), 0.01, score_h)
dh['score'] = score_h
print('hourly scored. mean', round(float(score_h.mean()), 4), flush=True)

h_hemi = dh['hemisphere'].to_numpy(float)
hourly_quantiles = {'n': {}, 's': {}}
for h, key in [(1.0, 'n'), (0.0, 's')]:
    for m in range(1, 13):
        sel = dh[(h_hemi == h) & (dh['month'] == m)]['score']
        hourly_quantiles[key][str(m)] = (
            [round(float(v), 4) for v in np.quantile(sel, qs)]
            if len(sel) >= 200 else None)
    allq = [round(float(v), 4) for v in np.quantile(dh[h_hemi == h]['score'], qs)]
    hourly_quantiles[key]['all'] = allq
    for m in range(1, 13):
        if hourly_quantiles[key][str(m)] is None:
            hourly_quantiles[key][str(m)] = allq

dh['blocked'] = (h_temp < 5) | (h_wind > 15) | (h_gust > 20)
dh['unseen'] = unseen_scores(dh, HOURLY_SHIPPED + tle.LEADUP_FEATS)
probs_h = fit_calibration(dh['unseen'].to_numpy(), dh['target'])
cal_h = {'scores': [float(x) for x in grid],
         'probs': [round(float(p), 5) for p in probs_h]}
h_base = float(dh['target'].mean())
local_h = local_average(dh, np.interp(dh['unseen'], grid, probs_h))
report('hourly', dh)

out = {
    'generated': datetime.now(timezone.utc).strftime('%Y-%m-%d'),
    'rows': int(len(df)),
    'base_rate': round(float(df['target'].mean()), 5),
    'quantile_steps': [round(float(q), 2) for q in qs],
    'quantiles': quantiles,
    'calibration': cal,
    'local_average': local_block(local),
    # Sibling block for the hourly model. The app falls back to the daily
    # tables when this key is absent, so an older asset still works.
    'hourly': {
        'rows': int(len(dh)),
        'base_rate': round(h_base, 5),
        'quantiles': hourly_quantiles,
        'calibration': cal_h,
        'local_average': local_block(local_h),
    },
}
with open(f"{REPO}/assets/flight_stats.json", 'w') as f:
    json.dump(out, f, separators=(',', ':'))
print('wrote assets/flight_stats.json', flush=True)
