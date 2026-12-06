import 'dart:async';
import 'dart:convert';

import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nuptialflight/controller/weather_fetcher.dart';
import 'package:shared_preferences/shared_preferences.dart';

// On 1 Nov 2026 OpenWeatherMap's daily timeline answered 504 Gateway Time-out.
// The app showed "Failed to download daily weather!" followed by the raw HTML
// of the error page, even for users who had a forecast cached a few hours
// earlier.
const _gatewayTimeout =
    '<html><head><title>504 Gateway Time-out</title></head></html>';
const _place =
    '[{"name":"Canberra","lat":-35.28,"lon":149.13,"country":"AU","state":"ACT"}]';

WeatherFetcher _fetcher(http.Client client,
        {Duration timeout = WeatherFetcher.defaultRequestTimeout}) =>
    WeatherFetcher(mockLocation: true, httpClient: client, requestTimeout: timeout)
      ..setTestPosition(-35.28, 149.13);

// A request that never answers: a stalled connection, or a gateway that holds
// it open. On 6 Dec 2026 OpenWeatherMap's daily timeline took 20 to 40 s to
// answer, usually with a 502 or 504.
Future<http.Response> _never(http.Request _) => Completer<http.Response>().future;

const _short = Duration(milliseconds: 50);

// Canberra in summer, as the live responses on 6 Dec 2026.
const _tz = 39600;
int _nowUtc() => DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
int _localDay(int dt) => (dt + _tz) ~/ 86400;
int _localNoon(int day) => day * 86400 + 43200 - _tz;

Map<String, dynamic> _day(int dt) => {
      'dt': dt,
      'temp': {'day': 25.0, 'min': 15.0, 'max': 28.0, 'night': 18.0, 'eve': 22.0, 'morn': 16.0},
      'pressure': 1015,
      'humidity': 40,
      'wind_speed': 3.0,
      'clouds': 10,
      'uvi': 9.0,
      'pop': 0.1,
    };

Map<String, dynamic> _hour(int dt) =>
    {'dt': dt, 'temp': 24.0, 'pressure': 1015, 'humidity': 40, 'wind_speed': 2.0};

Map<String, dynamic> _located(Map<String, dynamic> body) => {
      'lat': -35.28,
      'lon': 149.13,
      'timezone': 'Australia/Sydney',
      'timezone_offset': _tz,
      ...body,
    };

/// A One Call 4.0 daily timeline page whose first record is local day [first].
String _dailyTimeline(int first, int count) => jsonEncode(_located({
      'data': [for (var i = 0; i < count; i++) _day(_localNoon(first + i))],
    }));

String _hourlyTimeline() {
  final hour = _nowUtc() ~/ 3600 * 3600;
  return jsonEncode(_located({
    'data': [for (var i = 0; i < 20; i++) _hour(hour + i * 3600)],
  }));
}

/// One Call 3.0 with `exclude=...,hourly,...`: eight days from local today.
String _oneCall3Daily() {
  final today = _localDay(_nowUtc());
  return jsonEncode(_located({
    'daily': [for (var i = 0; i < 8; i++) _day(_localNoon(today + i))],
  }));
}

/// One Call 3.0 with `exclude=...,daily,...`: 48 hours from this hour.
String _oneCall3Hourly() {
  final hour = _nowUtc() ~/ 3600 * 3600;
  return jsonEncode(_located({
    'hourly': [for (var i = 0; i < 48; i++) _hour(hour + i * 3600)],
  }));
}

bool _isDaily4(http.Request r) => r.url.path.endsWith('/data/4.0/onecall/timeline/1day');
bool _isHourly4(http.Request r) => r.url.path.endsWith('/data/4.0/onecall/timeline/1h');
bool _isOneCall3(http.Request r) => r.url.path.endsWith('/data/3.0/onecall');

Future<void> _cacheReverse(WeatherFetcher f, Duration age) async {
  final ts = DateTime.now().subtract(age).millisecondsSinceEpoch;
  SharedPreferences.setMockInitialValues({
    f.cacheKeyFor('reverse'): jsonEncode({'ts': ts, 'body': _place}),
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  dotenv.loadFromString(envString: 'OPENWEATHERMAP_API_KEY=test');

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('an error page is reported by status, not shown to the user', () async {
    final f = _fetcher(MockClient((_) async => http.Response(_gatewayTimeout, 504)));
    await expectLater(
      f.fetchReverseGeocoding(),
      throwsA(isA<Exception>()
          .having((e) => e.toString(), 'message', contains('HTTP 504'))
          .having((e) => e.toString(), 'message', isNot(contains('<html>')))),
    );
  });

  test('a failed refresh falls back to a recently expired response', () async {
    final f = _fetcher(MockClient((_) async => http.Response(_gatewayTimeout, 504)));
    // The reverse-geocode TTL is 24 h; this entry expired 6 h ago.
    await _cacheReverse(f, const Duration(hours: 30));
    expect((await f.fetchReverseGeocoding()).name, 'Canberra');
  });

  test('a network exception also falls back to the expired response', () async {
    final f = _fetcher(MockClient((_) async => throw http.ClientException('offline')));
    await _cacheReverse(f, const Duration(hours: 30));
    expect((await f.fetchReverseGeocoding()).name, 'Canberra');
  });

  test('a rate-limited refresh falls back to the expired response', () async {
    final f = _fetcher(MockClient((_) async => http.Response('limit', 429)));
    await _cacheReverse(f, const Duration(hours: 30));
    expect((await f.fetchReverseGeocoding()).name, 'Canberra');
  });

  test('a response older than the grace period is not used', () async {
    final f = _fetcher(MockClient((_) async => http.Response(_gatewayTimeout, 504)));
    // TTL 24 h plus 12 h of grace: 40 h is too old.
    await _cacheReverse(f, const Duration(hours: 40));
    await expectLater(f.fetchReverseGeocoding(), throwsException);
  });

  test('a successful refresh still replaces the expired response', () async {
    const fresh =
        '[{"name":"Queanbeyan","lat":-35.35,"lon":149.23,"country":"AU","state":"NSW"}]';
    final f = _fetcher(MockClient((_) async => http.Response(fresh, 200)));
    await _cacheReverse(f, const Duration(hours: 30));
    expect((await f.fetchReverseGeocoding()).name, 'Queanbeyan');
  });

  group('a request that does not answer', () {
    test('ends in an error the user can act on, not an endless spinner', () async {
      final f = _fetcher(MockClient(_never), timeout: _short);
      await expectLater(
        f.fetchReverseGeocoding(),
        throwsA(isA<Exception>()
            .having((e) => e.toString(), 'message', contains('did not answer'))),
      );
    });

    test('falls back to the recently expired response', () async {
      final f = _fetcher(MockClient(_never), timeout: _short);
      await _cacheReverse(f, const Duration(hours: 30));
      expect((await f.fetchReverseGeocoding()).name, 'Canberra');
    });
  });

  group('One Call 3.0 stands in for a failed 4.0 forecast', () {
    test('daily: a gateway error is replaced by a fresh 3.0 forecast', () async {
      final requests = <http.Request>[];
      final f = _fetcher(MockClient((r) async {
        requests.add(r);
        if (_isDaily4(r)) return http.Response(_gatewayTimeout, 504);
        if (_isOneCall3(r)) return http.Response(_oneCall3Daily(), 200);
        return http.Response('unexpected', 404);
      }));

      final weather = await f.fetchDailyWeather();

      expect(weather.daily, hasLength(8));
      expect(_localDay(weather.daily!.first.dt!), _localDay(_nowUtc()),
          reason: 'daily[0] must be the location-local today');
      expect(weather.leadUpDaily, isEmpty,
          reason: '3.0 has no past days, so no lead-up is recorded');
      expect(weather.servedStale, isFalse);
      final v3 = requests.singleWhere(_isOneCall3);
      expect(v3.url.queryParameters['exclude']!.split(','),
          containsAll(['current', 'minutely', 'hourly', 'alerts']));
      expect(v3.url.queryParameters['units'], 'metric');
    });

    test('daily: a request that never answers is replaced the same way', () async {
      final f = _fetcher(MockClient((r) async {
        if (_isDaily4(r)) return _never(r);
        if (_isOneCall3(r)) return http.Response(_oneCall3Daily(), 200);
        return http.Response('unexpected', 404);
      }), timeout: _short);

      final weather = await f.fetchDailyWeather();

      expect(weather.daily, hasLength(8));
      expect(weather.servedStale, isFalse);
    });

    test('hourly: a gateway error is replaced by a fresh 3.0 forecast', () async {
      final requests = <http.Request>[];
      final f = _fetcher(MockClient((r) async {
        requests.add(r);
        if (_isHourly4(r)) return http.Response(_gatewayTimeout, 502);
        if (_isDaily4(r)) return http.Response(_dailyTimeline(_localDay(_nowUtc()) - 2, 10), 200);
        if (_isOneCall3(r)) return http.Response(_oneCall3Hourly(), 200);
        return http.Response('unexpected', 404);
      }));

      final weather = await f.fetchWeather();

      expect(weather.hourly, hasLength(48));
      expect(weather.hourly!.first.dt, _nowUtc() ~/ 3600 * 3600,
          reason: 'hourly[0] must be the current hour');
      expect(weather.daily, hasLength(8));
      expect(weather.leadUpDaily, hasLength(2));
      expect(weather.servedStale, isFalse);
      final v3 = requests.singleWhere(_isOneCall3);
      expect(v3.url.queryParameters['exclude']!.split(','),
          containsAll(['current', 'minutely', 'daily', 'alerts']));
    });

    test('a rate limit does not spend a 3.0 call', () async {
      final requests = <http.Request>[];
      final f = _fetcher(MockClient((r) async {
        requests.add(r);
        return http.Response('limit', 429);
      }));

      await expectLater(f.fetchDailyWeather(), throwsException);
      expect(requests.where(_isOneCall3), isEmpty);
    });
  });

  group('a forecast kept from before the refresh failed', () {
    test("yesterday's daily forecast stands in after midnight UTC", () async {
      // The daily cache key carries the UTC day, so at 11:00 in Canberra a
      // forecast cached that morning was no longer found and the 12-hour
      // grace never applied.
      final f = _fetcher(MockClient((_) async => http.Response(_gatewayTimeout, 504)));
      final today = _localDay(_nowUtc());
      final yesterdayUtc = _nowUtc() ~/ 86400 - 1;
      SharedPreferences.setMockInitialValues({
        f.cacheKeyFor('onecall_daily', dt: yesterdayUtc): jsonEncode({
          'ts': DateTime.now().subtract(const Duration(hours: 3)).millisecondsSinceEpoch,
          'body': _dailyTimeline(today - 3, 10),
        }),
      });

      final weather = await f.fetchDailyWeather();

      expect(_localDay(weather.daily!.first.dt!), today);
      expect(weather.servedStale, isTrue);
    });

    test('is marked, and marks the whole forecast it is merged into', () async {
      final f = _fetcher(MockClient((r) async {
        if (_isHourly4(r)) return http.Response(_hourlyTimeline(), 200);
        return http.Response(_gatewayTimeout, 504);
      }));
      final today = _localDay(_nowUtc());
      SharedPreferences.setMockInitialValues({
        f.cacheKeyFor('onecall_daily', dt: _nowUtc() ~/ 86400): jsonEncode({
          'ts': DateTime.now().subtract(const Duration(hours: 2)).millisecondsSinceEpoch,
          'body': _dailyTimeline(today - 2, 10),
        }),
      });

      final weather = await f.fetchWeather();

      expect(weather.hourly, isNotEmpty);
      expect(weather.servedStale, isTrue,
          reason: 'any stale leg makes the forecast unfit to record');
    });

    test('current conditions are marked too; a fresh answer is not', () async {
      const body = '{"name":"Canberra","coord":{"lat":-35.28,"lon":149.13}}';
      Future<void> cacheNearest(WeatherFetcher f) async =>
          SharedPreferences.setMockInitialValues({
            f.cacheKeyFor('nearest'): jsonEncode({
              'ts': DateTime.now().subtract(const Duration(hours: 1)).millisecondsSinceEpoch,
              'body': body,
            }),
          });

      final failing = _fetcher(MockClient((_) async => http.Response(_gatewayTimeout, 504)));
      await cacheNearest(failing);
      expect((await failing.fetchNearestWeatherLocation()).servedStale, isTrue);

      final working = _fetcher(MockClient((_) async => http.Response(body, 200)));
      await cacheNearest(working);
      expect((await working.fetchNearestWeatherLocation()).servedStale, isFalse);
    });
  });
}
