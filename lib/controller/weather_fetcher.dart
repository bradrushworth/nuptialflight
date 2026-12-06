import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'package:flutter/foundation.dart' show kDebugMode, kIsWeb, visibleForTesting;
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:geolocator/geolocator.dart';
import 'package:flutter_google_maps_webservices/places.dart';
import 'package:home_widget/home_widget.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:nuptialflight/responses/onecall_response.dart';
import 'package:nuptialflight/responses/reverse_geocoding_response.dart';
import 'package:nuptialflight/responses/served_stale.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:nuptialflight/responses/weather_response.dart';
import 'package:nuptialflight/utils.dart';

class DailySplit {
  final List<Daily> forecast;
  final List<Daily> leadUp;
  DailySplit(this.forecast, this.leadUp);
}

/// Hands out the location permission with at most one request in flight.
///
/// geolocator's Android plugin keeps a single result callback. A request made
/// while another was pending replaced it, so when both results arrived the
/// same reply was sent twice: "Reply already submitted", a crash in Play
/// vitals on 2.29.1. Overlapping callers now share the pending request.
/// [checkFirst] skips the request when the permission is already granted,
/// which also stops the hourly refresh from starting a permission request
/// every time; the web build turns it off because there the request is
/// what raises the browser prompt.
class LocationPermissionGate {
  LocationPermissionGate({
    required this.check,
    required this.request,
    this.checkFirst = true,
  });

  final Future<LocationPermission> Function() check;
  final Future<LocationPermission> Function() request;
  final bool checkFirst;
  Future<LocationPermission>? _pending;

  Future<LocationPermission> permission() async {
    if (checkFirst) {
      final status = await check();
      if (status == LocationPermission.whileInUse ||
          status == LocationPermission.always) {
        return status;
      }
    }
    return _pending ??= request().whenComplete(() => _pending = null);
  }
}

class WeatherFetcher {
  late bool _mockLocation;
  // True only when mock mode was auto-enabled for a debug web launch (as opposed
  // to a caller explicitly passing mockLocation: true, e.g. the test suite).
  late bool _debugWebLocation;
  double? _lat;
  double? _lon;
  final http.Client? _httpClient;
  final Duration _requestTimeout;

  /// How long one OpenWeatherMap request may take. Healthy answers take under
  /// 1.5 s. On 6 Dec 2026 the 4.0 daily timeline took 20 to 40 s and then
  /// usually failed with a 502 or 504, and with no limit the page spun for
  /// all of it. Past the limit the request counts as failed, so the
  /// fallbacks below take over: One Call 3.0, then a recent cached copy.
  static const Duration defaultRequestTimeout = Duration(seconds: 12);

  WeatherFetcher(
      {bool mockLocation = false,
      http.Client? httpClient,
      Duration requestTimeout = defaultRequestTimeout})
      : _httpClient = httpClient,
        _requestTimeout = requestTimeout {
    // In debug WEB builds, default to a hardwired (mock) location so the first
    // page renders without the slow/blocking browser geolocation prompt. Mobile
    // debug builds and all release builds still use real GPS. Callers can also
    // force mock mode explicitly via the constructor argument.
    _debugWebLocation = !mockLocation && kDebugMode && kIsWeb;
    _mockLocation = mockLocation || _debugWebLocation;
  }

  // Shared by every WeatherFetcher: the home page, its hourly refresh and the
  // map each create their own.
  static final LocationPermissionGate _permissionGate = LocationPermissionGate(
    check: Geolocator.checkPermission,
    request: Geolocator.requestPermission,
    checkFirst: !kIsWeb,
  );

  Future<bool> findLocation(bool waitForPosition) async {
    print("findLocation: _mockLocation=$_mockLocation waitForPosition=$waitForPosition ");
    if (!_mockLocation) {
      LocationPermission permission = await _permissionGate.permission();
      if (permission == LocationPermission.whileInUse ||
          permission == LocationPermission.always) {
        Position? position;
        if (kIsWeb || waitForPosition) {
          try {
            // NOTE: geolocator's web backend ignores `timeLimit` inside
            // LocationSettings (it only maps to enableHighAccuracy), so a
            // blocked/dismissed browser geolocation prompt can hang forever
            // and leave the app on a permanent spinner. Enforce a real
            // Dart-level timeout so we always fall through to the error path.
            final Future<Position> positionFuture = Geolocator.getCurrentPosition(
                locationSettings: const LocationSettings(
                    accuracy: LocationAccuracy.low,
                    timeLimit: Duration(seconds: 10)));
            // The timeout below abandons positionFuture. Without its own
            // listener, a late failure (e.g. the browser permission prompt
            // denied after our timeout, which errors inside the geolocator
            // web plugin) surfaces as an unhandled exception in the console.
            positionFuture.then<void>((_) {}, onError: (Object e) {
              developer.log('Late geolocation failure (ignored): $e',
                  name: 'WeatherFetcher');
            });
            position = await positionFuture.timeout(const Duration(seconds: 8));
          } on TimeoutException {
            developer.log(
                "Timed out waiting for current position (web geolocation "
                "may be blocked or requires a user gesture).",
                name: 'WeatherFetcher');
            position = null;
          } catch (exception) {
            developer.log("Can't get current position: exception=$exception",
                name: 'WeatherFetcher', error: exception);
          }
        } else if (!kIsWeb) {
          position = await Geolocator.getLastKnownPosition();
        }
        if (position != null) {
          if (!kIsWeb) {
            try {
              await HomeWidget.saveWidgetData<double>('last_latitude', position.latitude);
              await HomeWidget.saveWidgetData<double>('last_longitude', position.longitude);
            } catch (e) {
              print("Failed to save location to HomeWidget: $e");
            }
          }
          if (_lat == null ||
              _lon == null ||
              _lat!.toStringAsFixed(2) !=
                  position.latitude.toStringAsFixed(2) ||
              _lon!.toStringAsFixed(2) !=
                  position.longitude.toStringAsFixed(2)) {
            // Position has changed
            _lat = position.latitude;
            _lon = position.longitude;
            print("findLocation: return true _lat=$_lat _lon=$_lon ");
            return true;
          }
        }
        if (_lat == null || _lon == null) {
          print("findLocation: _lat=$_lat _lon=$_lon ");
          throw Exception(
              'Failed to get your location!\n\nPlease manually enter your location.');
        }
        return false;
      } else {
        print("findLocation: _lat=$_lat _lon=$_lon ");
        throw Exception(
            'Location permissions are denied!\n\nPlease manually enter your location.');
      }
    } else if (_debugWebLocation) {
      // Debug web launch: hardwire Canberra, ACT and report it as a change so the
      // first page actually fetches weather (instead of spinning forever).
      _lat = -35.2809;
      _lon = 149.1300;
      print('findLocation(debug-web): hardwired Canberra _lat=' + _lat.toString() + ' _lon=' + _lon.toString());
      return true;
    } else {
      // Explicit mock (e.g. the test suite): Batemans Bay fixture.
      _lat = -35.7600;
      _lon = 150.2053;
    }
    print("findLocation: return false _lat=$_lat _lon=$_lon ");
    return false;
  }

  /// Returns the current lat/lon as a [LatLng], or (0,0) before a location has
  /// been resolved.
  LatLng getLocation() {
    if (_lat == null || _lon == null) return LatLng(0, 0);
    print("getLocation: _lat=$_lat _lon=$_lon ");
    return LatLng(_lat!, _lon!);
  }

  /// Sets the location from a raw [LatLng] (e.g. a long-press on the map page)
  /// and caches it to the home widget.
  void setLocation(LatLng latLng) {
    _lat = latLng.latitude;
    _lon = latLng.longitude;
    print('setLocation: _lat=$_lat _lon=$_lon');
    if (!kIsWeb) {
      try {
        HomeWidget.saveWidgetData<double>('last_latitude', _lat!);
        HomeWidget.saveWidgetData<double>('last_longitude', _lon!);
      } catch (e) {
        print("Failed to save location to HomeWidget: $e");
      }
    }
  }

  /// Sets the location from a resolved [Position] and caches it to the home widget.
  void setPosition(Position position) {
    _lat = position.latitude;
    _lon = position.longitude;
    print('setLocation: _lat=$_lat _lon=$_lon');
    if (!kIsWeb) {
      try {
        HomeWidget.saveWidgetData<double>('last_latitude', _lat!);
        HomeWidget.saveWidgetData<double>('last_longitude', _lon!);
      } catch (e) {
        print("Failed to save location to HomeWidget: $e");
      }
    }
  }

  /// Sets the location from a Google Places autocomplete result and caches it to
  /// the home widget (used when the user picks a place from the search dialog).
  void setLocationPlace(PlacesDetailsResponse detail) {
    _lat = detail.result.geometry!.location.lat;
    _lon = detail.result.geometry!.location.lng;
    print('setLocation: _lat=$_lat _lon=$_lon');
    if (!kIsWeb) {
      try {
        HomeWidget.saveWidgetData<double>('last_latitude', _lat!);
        HomeWidget.saveWidgetData<double>('last_longitude', _lon!);
      } catch (e) {
        print("Failed to save location to HomeWidget: $e");
      }
    }
  }

  // --- OpenWeatherMap response caching (shared_preferences) ---
  // Cuts paid OWM API calls: repeat launches and the 15-min background
  // fetch reuse a recent response while it is still fresh. The cache key
  // is scoped to the rounded lat/lon so a real move invalidates it.
  static const Duration _ttlForecast = Duration(minutes: 30);
  static const Duration _ttlReverseGeocode = Duration(hours: 24);
  static const Duration _ttlHistorical = Duration(days: 30);
  // How long past its TTL an entry may still stand in when a refresh fails.
  // On 1 Nov 2026 OpenWeatherMap's daily timeline returned 504s for hours,
  // and every user without a fresh entry got an error screen instead of the
  // forecast they had loaded that morning.
  static const Duration _staleGrace = Duration(hours: 12);

  String _cacheKey(String endpoint, {int? dt}) {
    final lat = (_lat ?? 0).toStringAsFixed(2);
    final lon = (_lon ?? 0).toStringAsFixed(2);
    var key = 'owm_' + endpoint + '_' + lat + '_' + lon;
    if (dt != null) key += '_' + dt.toString();
    return key;
  }

  @visibleForTesting
  String cacheKeyFor(String endpoint, {int? dt}) => _cacheKey(endpoint, dt: dt);

  @visibleForTesting
  void setTestPosition(double lat, double lon) {
    _lat = lat;
    _lon = lon;
  }

  /// GET [url] within the request time limit.
  Future<http.Response> _get(String url) =>
      (_httpClient?.get(Uri.parse(url)) ?? http.get(Uri.parse(url)))
          .timeout(_requestTimeout);

  /// Reads a cache entry: its body, and whether it is still within [ttl].
  /// Null when there is no entry, it is corrupt, or it is past the grace.
  ({String body, bool fresh})? _readCache(
      SharedPreferences? prefs, String key, Duration ttl) {
    final raw = prefs?.getString(key);
    if (raw == null) return null;
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final ts = (map['ts'] as int?) ?? 0;
      final age = DateTime.now().millisecondsSinceEpoch - ts;
      if (age >= (ttl + _staleGrace).inMilliseconds) return null;
      return (body: map['body'] as String, fresh: age < ttl.inMilliseconds);
    } catch (_) {
      return null; // Corrupt entry - treat as absent.
    }
  }

  /// Fetches [url] through the response cache.
  ///
  /// A fresh cache entry is returned as is. Otherwise the request is made, and
  /// if it fails (no answer within the time limit, no connection, or a status
  /// other than 200) the stand-ins are tried in order:
  ///   1. [fallback], a fresh answer from another endpoint (not on a 429:
  ///      the rate limit is per key, so it would only spend another call);
  ///   2. an expired entry still within the grace, under this key or, failing
  ///      that, under [staleDt]'s key. It comes back marked [ServedStale]: it
  ///      may be shown but never recorded.
  /// With neither, the failure is reported as an [Exception] the error screen
  /// can show.
  Future<T> _fetchCached<T>({
    required String url,
    required String endpoint,
    required Duration ttl,
    required String errorPrefix,
    required T Function(String body) parse,
    String? rateLimitMessage,
    int? dt,
    int? staleDt,
    Future<T> Function()? fallback,
  }) async {
    SharedPreferences? prefs;
    try {
      prefs = await SharedPreferences.getInstance();
    } catch (e) {
      // The plugin can be unimplemented on some platforms (e.g. the flutter
      // test runner or web). Degrade gracefully to no caching instead of
      // crashing -- this mirrors how memory_info is guarded elsewhere.
      prefs = null;
    }
    final key = _cacheKey(endpoint, dt: dt);
    final cached = _readCache(prefs, key, ttl);
    if (cached != null && cached.fresh) {
      try {
        return parse(cached.body);
      } catch (_) {
        // Unparseable entry - fall through to a fresh network fetch.
      }
    }

    http.Response? response;
    Object? failure;
    StackTrace? failureStack;
    try {
      response = await _get(url);
    } catch (e, s) {
      failure = e;
      failureStack = s;
    }
    final int? status = response?.statusCode;
    if (response != null && status == 200) {
      final body = response.body;
      try {
        await prefs?.setString(
          key,
          jsonEncode({'ts': DateTime.now().millisecondsSinceEpoch, 'body': body}),
        );
      } catch (_) {
        // Persistence is best-effort; never block the UI on a write failure.
      }
      return parse(body);
    }

    final String reason = status != null
        ? 'HTTP $status'
        : failure is TimeoutException
            ? 'no answer in ${_requestTimeout.inSeconds} s'
            : '$failure';
    if (fallback != null && status != 429) {
      try {
        final T result = await fallback();
        developer.log('$endpoint: $reason; using the fallback',
            name: 'WeatherFetcher');
        return result;
      } catch (e) {
        developer.log('$endpoint: $reason; the fallback failed too: $e',
            name: 'WeatherFetcher');
      }
    }

    for (final stale in [
      cached,
      if (staleDt != null) _readCache(prefs, _cacheKey(endpoint, dt: staleDt), ttl),
    ]) {
      if (stale == null) continue;
      try {
        final T result = parse(stale.body);
        if (result is ServedStale) result.servedStale = true;
        developer.log('$endpoint: $reason; showing the cached response',
            name: 'WeatherFetcher');
        return result;
      } catch (_) {
        // Unparseable entry - try the next one.
      }
    }

    if (status == 429 && rateLimitMessage != null) {
      throw Exception(rateLimitMessage);
    }
    if (status != null) {
      // Never the body: an outage returns the provider's HTML error page.
      throw Exception('$errorPrefix!\n\nHTTP $status');
    }
    if (failure is TimeoutException) {
      throw Exception('$errorPrefix!\n\nThe weather service did not answer. '
          'Please try again in a few minutes.');
    }
    Error.throwWithStackTrace(failure!, failureStack!);
  }

  /// One Call 3.0, the stand-in for a failed 4.0 timeline request. [exclude]
  /// names the blocks NOT wanted, so the answer carries only the one being
  /// replaced. A paid call, made only when the 4.0 request has failed (see
  /// the call budget in AGENTS.md).
  Future<OneCallResponse> _fetchOneCall3({required String exclude}) async {
    final url =
        'https://api.openweathermap.org/data/3.0/onecall?lat=$_lat&lon=$_lon&appid=${dotenv.env['OPENWEATHERMAP_API_KEY']}&units=metric&exclude=$exclude';
    print("fallbackUrl=${redactUrl(url)}");
    final response = await _get(url);
    if (response.statusCode != 200) {
      throw Exception('One Call 3.0: HTTP ${response.statusCode}');
    }
    return OneCallResponse.fromOneCall3Json(jsonDecode(response.body));
  }


  Future<ReverseGeocodingResponse> fetchReverseGeocoding() async {
    if (_lat == null || _lon == null)
      throw Exception(
          'Location is unknown! Perhaps you didn\'t allow location permissions?');

    String url =
        'https://api.openweathermap.org/geo/1.0/reverse?lat=${_lat!.toStringAsFixed(4)}&lon=${_lon!.toStringAsFixed(4)}&appid=${dotenv.env['OPENWEATHERMAP_API_KEY']}&limit=1';
    print("url=${redactUrl(url)}");

    return _fetchCached<ReverseGeocodingResponse>(
      url: url,
      endpoint: 'reverse',
      ttl: _ttlReverseGeocode,
      errorPrefix: 'Failed to load reverse geocoding',
      parse: (b) {
        final json = jsonDecode(b) as List;
        if (json.length != 1) {
          throw Exception('Unexpected reverse geocoding response!');
        }
        return ReverseGeocodingResponse.fromJson(json.first);
      },
    );
  }

  Future<CurrentWeatherResponse> fetchNearestWeatherLocation() async {
    if (_lat == null || _lon == null)
      throw Exception(
          'Location is unknown! Perhaps you didn\'t allow location permissions?');

    String url =
        'https://api.openweathermap.org/data/2.5/weather?lat=$_lat&lon=$_lon&appid=${dotenv.env['OPENWEATHERMAP_API_KEY']}&units=metric&mode=json';
    print("url=${redactUrl(url)}");

    return _fetchCached<CurrentWeatherResponse>(
      url: url,
      endpoint: 'nearest',
      ttl: _ttlForecast,
      errorPrefix: 'Failed to download current weather',
      parse: (b) => CurrentWeatherResponse.fromJson(jsonDecode(b)),
    );
  }

  /// Number of antecedent ("lead-up") days to collect alongside the forecast.
  /// The daily-timeline endpoint caps a single page at 10 records, so this is
  /// sized so leadUpDays + 8 forecast days (today..+7) fits one response ->
  /// one paid call -> zero *extra* One Call calls versus the pre-lead-up path.
  /// Raise beyond 2 and the combined window spills past the 10-record page,
  /// requiring an extra paginated request.
  static const int leadUpDays = 2;

  /// Splits a combined daily-timeline page at the LOCATION-LOCAL "today":
  /// a record belongs to leadUp iff its local day bucket is before now's
  /// local day bucket. One boundary definition; no UTC/local mixing (#20).
  static DailySplit splitDaily(List<Daily> all, int tzOffsetSeconds, int nowUtcSeconds) {
    final today = (nowUtcSeconds + tzOffsetSeconds) ~/ 86400;
    final forecast = <Daily>[];
    final leadUp = <Daily>[];
    for (final d in all) {
      final dt = d.dt;
      if (dt != null && (dt + tzOffsetSeconds) ~/ 86400 < today) {
        leadUp.add(d);
      } else {
        forecast.add(d);
      }
    }
    return DailySplit(forecast, leadUp);
  }

  /// Daily forecast + lead-up only - ONE paid call. Used by the background
  /// service (which never reads hourly, #33) and composed by fetchWeather().
  ///
  /// Split-and-route: the daily timeline is anchored `leadUpDays` into the
  /// past (start = today UTC midnight - leadUpDays) and sized so a single
  /// page holds the antecedent days AND the 8-day forecast (leadUpDays + 8
  /// <= 10 records = the 4.0 page cap). We then split the combined `data`
  /// array at the LOCATION-LOCAL day boundary via splitDaily() (see its doc
  /// comment): records whose local day bucket is before local "today" become
  /// antecedent / "lead-up" days (training features); the rest become the
  /// forecast, in order, so daily[0] is still *local today*.
  /// This collects the lead-up weather that docs/model_training_findings.md
  /// (Part 4 #3) named as the main accuracy lever - at ZERO extra One Call
  /// calls: the daily request the app already makes simply reaches a little
  /// into the past. The legacy `flights.weather.daily` schema is unchanged
  /// (daily[0] == today), so years of stored training history stay valid.
  Future<OneCallResponse> fetchDailyWeather() async {
    if (_lat == null || _lon == null)
      throw Exception('Location is unknown! Perhaps you didn\'t allow location permissions?');
    final nowUtcSeconds = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
    final todayUtcDay = nowUtcSeconds ~/ 86400;
    // Anchor the request window at the LOCAL day floor, not the UTC day floor:
    // in nonzero-offset timezones a UTC-anchored window can straddle the
    // local-day seam, so the split below (which buckets by the response's own
    // timezoneOffset) can hand back a 7- or 9-entry forecast instead of 8. We
    // don't know the fetch location's offset until the response comes back,
    // so use the DEVICE's timezone offset as a proxy to position the window
    // (the recording path fetches at device location, so this proxy is
    // accurate in practice). The device-tz proxy only decides where the
    // window starts; splitDaily()'s use of the response's own timezoneOffset
    // remains the authority for which records are lead-up vs. forecast.
    final tzProxySeconds = DateTime.now().timeZoneOffset.inSeconds;
    final pastStart =
        (((nowUtcSeconds + tzProxySeconds) ~/ 86400) - leadUpDays) * 86400 -
            tzProxySeconds;
    final cnt = leadUpDays + 8; // 10 -> fits one daily-timeline page
    final key = dotenv.env['OPENWEATHERMAP_API_KEY'];
    final dailyUrl =
        'https://api.openweathermap.org/data/4.0/onecall/timeline/1day?lat=$_lat&lon=$_lon&appid=$key&units=metric&start=$pastStart&cnt=$cnt';
    print("dailyUrl=${redactUrl(dailyUrl)}");
    final resp = await _fetchCached<OneCallResponse>(
      url: dailyUrl,
      endpoint: 'onecall_daily',
      dt: todayUtcDay,
      // The key changes at UTC midnight (11:00 in Canberra in summer), which
      // used to hide that morning's forecast from the stale fallback. The
      // split below re-buckets it against now, so daily[0] is still today.
      staleDt: todayUtcDay - 1,
      ttl: _ttlForecast,
      errorPrefix: 'Failed to download daily weather',
      rateLimitMessage: 'The app has exceeded global usage limited. Please try again later!',
      parse: (b) => OneCallResponse.fromTimelineJson(jsonDecode(b), TimelineKind.daily),
      // 3.0's daily block starts at location-local today, so the split
      // below leaves the lead-up empty: no leadup document that time.
      fallback: () => _fetchOneCall3(exclude: 'current,minutely,hourly,alerts'),
    );
    final split = splitDaily(resp.daily ?? const <Daily>[], resp.timezoneOffset ?? 0, nowUtcSeconds);
    // Cap the 9-record convention case (the local-day-floored window can
    // occasionally hand back one extra forecast day depending on how the
    // provider buckets the boundary); never pad a short (7-entry) result.
    resp.daily =
        split.forecast.length > 8 ? split.forecast.take(8).toList() : split.forecast;
    resp.leadUpDaily = split.leadUp;
    return resp;
  }

  Future<OneCallResponse> fetchWeather() async {
    if (_lat == null || _lon == null)
      throw Exception('Location is unknown! Perhaps you didn\'t allow location permissions?');

    // One Call API 4.0 splits the forecast across two timeline endpoints:
    //   - hourly -> /data/4.0/onecall/timeline/1h
    //   - daily  -> /data/4.0/onecall/timeline/1day
    // Each returns a flat `data` array that OneCallResponse parses into the
    // matching list; we fetch both and merge them into a single response so
    // the rest of the app keeps working unchanged. The daily leg (plus the
    // lead-up split) lives in fetchDailyWeather() - see its doc comment.
    final hourlyUrl =
        'https://api.openweathermap.org/data/4.0/onecall/timeline/1h?lat=$_lat&lon=$_lon&appid=${dotenv.env['OPENWEATHERMAP_API_KEY']}&units=metric&cnt=48';
    print("hourlyUrl=${redactUrl(hourlyUrl)}");

    final results = await Future.wait([
      _fetchCached<OneCallResponse>(
        url: hourlyUrl,
        endpoint: 'onecall_hourly',
        ttl: _ttlForecast,
        errorPrefix: 'Failed to download hourly weather',
        rateLimitMessage: 'The app has exceeded global usage limited. Please try again later!',
        parse: (b) => OneCallResponse.fromTimelineJson(jsonDecode(b), TimelineKind.hourly),
        // 3.0's hourly block starts at the current hour, as the 4.0 page does.
        fallback: () => _fetchOneCall3(exclude: 'current,minutely,daily,alerts'),
      ),
      fetchDailyWeather(),
    ]);
    // Merge: keep the hourly list and attach the (split) daily list.
    final merged = results[0];
    final dailyResp = results[1];
    merged.daily = dailyResp.daily;
    merged.leadUpDaily = dailyResp.leadUpDaily;
    // Either leg read from an expired cache makes the whole forecast unfit
    // to record.
    merged.servedStale = merged.servedStale || dailyResp.servedStale;
    return merged;
  }

  Future<OneCallResponse> fetchHistoricalWeather(int dt) async {
    if (_lat == null || _lon == null)
      throw Exception(
          'Location is unknown! Perhaps you didn\'t allow location permissions?');

    // One Call API 4.0 removed the dedicated /timemachine endpoint. Historical
    // data is now served by the same hourly timeline: anchor `start` at the
    // requested timestamp (today's UTC midnight) and pull enough hourly steps
    // to cover the diurnal (11AM) / nocturnal (7PM) lookups done in main.dart.
    final key = dotenv.env['OPENWEATHERMAP_API_KEY'];
    final url =
        'https://api.openweathermap.org/data/4.0/onecall/timeline/1h?lat=$_lat&lon=$_lon&appid=$key&units=metric&start=$dt&cnt=24';
    print("url=${redactUrl(url)}");

    return _fetchCached<OneCallResponse>(
      url: url,
      endpoint: 'timemachine4',
      ttl: _ttlHistorical,
      dt: dt,
      errorPrefix: 'Failed to download historical weather',
      parse: (b) => OneCallResponse.fromTimelineJson(jsonDecode(b), TimelineKind.hourly),
    );
  }
}
