# lib/controller/ — data, scoring, interpretation, services

The logic layer. Nothing here builds widgets; nothing in `view/` should
duplicate what lives here.

## Files

| File | Role |
|---|---|
| `weather_fetcher.dart` | Location + OpenWeatherMap calls, `splitDaily`, response cache |
| `scoring.dart` | Length-safe hourly/daily scoring; forest runs once per slot |
| `nuptials.dart` | Feature-vector construction, PD-curve gauges, size seasonal prior |
| `flight_index.dart` | Percentiles, calibrated odds, the five bands |
| `leadup_features.dart` | The 7 antecedent-weather features (shared by both models) |
| `services.dart` | Background fetch, notifications, widget/tile updates |
| `report_api.dart` | Reporting facade (`ReportApi`, renamed from `ArangoSingleton` in nf-c83) and injectable scoped REST `ApiClient` |
| `units.dart` | Metric/imperial display preference |
| `geo.dart` | `syntheticPosition()` and `hasMovedFrom()` helpers |
| `saved_place.dart` | Position and place name the background work uses |
| `foreground_refresh.dart` | When the page on screen reloads |
| `install_id.dart` | Anonymous per-install UUID |
| `screenshots_*.dart`, `widgets_*.dart` | Conditional-import platform shims |

## The three things most likely to trip you up

### 1. `splitDaily` is time-zone logic, and it is pure on purpose

One paid daily request is anchored `leadUpDays` (=2) local days in the past
with `cnt = leadUpDays + 8`, so a single call carries both the antecedent
days and the 8-day forecast. It splits at the **location-local** day
boundary, which is what guarantees `daily[0]` is local today and not UTC
today.

It is pure and unit-tested (`test/daily_split_test.dart`) because time-zone
bugs here are invisible in the UI until someone in UTC+13 reports a
one-day-shifted forecast. Keep it pure; don't reach for `DateTime.now()`
inside it.

### 2. Short pages are normal, not exceptional

The One Call 4.0 timeline endpoints page. Hourly/daily lists routinely arrive
shorter than the UI's fixed slot counts. `scoring.dart` zero-fills rather
than throwing — preserve that. Similarly, live 4.0 responses omit fields the
docs imply are always present:

- `/timeline/1day` **never** sends `dew_point` → estimated via
  `estimateDewPoint()` (Magnus-Tetens). A flat `0.0` would blow out `dew_dep`
  on every scored day.
- `pop` is missing on today/past daily records → defaults to `0`, matching
  the training pipeline's `fillna(0)`.
- Integer-typed fields can arrive as doubles → coerced via `_asInt`.

If you see a suspiciously flat score across all days, check for a field that
silently defaulted before suspecting the model.

### 3. `flight_index.dart` decides what users see, more than the model does

The model emits an uncalibrated tree-vote fraction. Everything a user reads —
the band, the "1 in N", the percentile — comes from `flight_stats.json` via
this file. **A UI that looks wrong is more often a calibration issue than a
model issue.**

Two facts that surprise people:

- **`quiet` is the majority band** (~53–79% of days, ~70% typical). That is
  intended honesty, not a bug. Any visual encoding that collapses on a quiet
  day is broken — test with a quiet day.
- **Hourly scores must be banded with `bandForHourly()`, not `bandFor()`.**
  `flight_stats.json` carries a daily block and a sibling `hourly` block
  (quantiles + isotonic), because the two models score different
  distributions — on the 2026-09-05 fit Prime opens at raw 0.70 hourly vs
  0.76 daily. `FlightIndex.hasHourlyStats` is false for assets generated
  before that, in which case everything hourly degrades to the daily tables
  rather than throwing.

- **Hourly bars are NOT capped at the day's band** (they were until 2.29.11).
  The hourly model cannot see rain or cloud, but measured on past reports that
  costs nothing, and the cap hid half of the good hours. Only a downpour
  (`isDownpour()`, 2.5 mm in the hour) limits an hour, to Fair. See
  [docs/model_training_findings.md](../../docs/model_training_findings.md)
  Part 10 before bringing a cap back.

## Reporting client (`report_api.dart`)

`ReportApi` is the facade the UI and the background task call;
`ApiClient` is the REST transport underneath. Despite the names, the app has
had no database access since 2.29.0.

- **`updateWeather` returns whether the server stored the report.** Only
  thank the user when it is true (`reportOutcomeMessage()` in
  `view/report_sheet.dart`). It makes a snapshot itself when the passive one
  at weather load failed, and forgets a snapshot the server refused, so
  calling it again is the right recovery. A sighting is a training label:
  never drop one quietly.
- **Server limits, per install:** 12 snapshots an hour, 5 sightings a day
  (no-flight reports count too), 30 nearby lookups an hour, and a snapshot
  handle lasts 24 h. The client treats 4xx and 429 as final and does not
  retry them.
- **Time budgets:** 8 s for one attempt (send and body read together), 10 s
  for a whole read, 20 s for a whole write. An attempt that is given up on is
  aborted on the wire. Reads run inside the background task, alongside the
  forecast refresh (`runBackgroundSteps` in `services.dart`), never in front
  of it.
- **Rows are validated one by one.** The server returns documents as stored,
  so a document that fails `_validRow` costs one marker, not the whole list.
- **Nearby lookups send coordinates rounded to two decimals.** Do not put
  full GPS precision into a URL.

## Where the alerts are for (`saved_place.dart`)

The app only asks for while-in-use location, so in the background Android and
iOS often give it no position. The background task then uses the one saved when
the app was last open. Three rules follow:

- **Only the phone's own location moves it.** A search or a map long-press
  must not, unless the phone has never given a location (permission refused);
  then the place the user picked is all there is.
- **Alerts name the place** (`reportAlertBody`, `primeAlertBody`), because it
  can be a town the user has left. The name is stored with its own coordinates
  and dropped when it no longer fits the position.
- **Coming back to the app looks the location up** (`ForegroundRefresh.show`).
  The forecast reloads when the phone is over 5 km away (`movedMetres`) or the
  page is an hour old. Nothing refreshes while the page is hidden: a plain
  timer kept fetching paid weather and recording it all night.

The nearby alert covers 150 km (`reportAlertRadiusKm`), although the API
answers for 500 km. The measurements are in the comment on that constant.

## Paid API calls

Only the One Call 4.0 timeline requests are billed. The budget table is in
the root [AGENTS.md](../../AGENTS.md) — **update it in the same change** if
you add a call to a hot path. Caching is 30-minute TTL with keys including
rounded lat/lon (the daily key is also day-anchored).

## Security

- Never log a URL containing `appid=`. Use `redactUrl()` from
  `lib/utils.dart`. These are bare `print` calls that run in **release**
  builds, so a leak reaches real users' device logs.
- Never commit credentials; `assets/.env` is gitignored.
- `report_api.dart` degrades gracefully when `NF_API_KEY` is unset. New clients
  never read `ARANGO_*`, send AQL or fall back to 8530. The server owns DB access;
  see `docs/api-transition.md`. Keep anonymous install UUIDs on every platform.
