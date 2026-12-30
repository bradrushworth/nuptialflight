import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:nuptialflight/controller/geo.dart';
import 'package:nuptialflight/controller/saved_place.dart';
import 'package:nuptialflight/controller/services.dart';
import 'package:nuptialflight/controller/weather_fetcher.dart';
import 'package:nuptialflight/l10n/app_localizations.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const newcastle = (-32.93, 151.78);
  const dubbo = (-32.25, 148.60);

  /// What the home-widget store holds.
  late Map<String, Object?> store;

  setUp(() {
    store = {};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('home_widget'),
            (call) async {
      final id = call.arguments['id'] as String;
      if (call.method == 'saveWidgetData') {
        store[id] = call.arguments['data'];
        return true;
      }
      return store[id];
    });
  });
  tearDown(() => WeatherFetcher.deviceLocated = false);

  group('place name', () {
    test('is given back for the position it was saved for', () async {
      await savePlaceName('Newcastle', newcastle.$1, newcastle.$2);
      expect(await loadPlaceName(newcastle.$1, newcastle.$2),
          'Newcastle');
      expect(await loadPlaceName(-32.95, 151.80), 'Newcastle');
    });

    test('is not used for somewhere else', () async {
      await savePlaceName('Newcastle', newcastle.$1, newcastle.$2);
      expect(await loadPlaceName(dubbo.$1, dubbo.$2), isNull);
    });

    test('is null when missing or unreadable', () {
      expect(decodePlaceName(null, 0, 0), isNull);
      expect(decodePlaceName('not json', 0, 0), isNull);
      expect(decodePlaceName('{"name":3,"lat":0,"lon":0}', 0, 0), isNull);
      expect(decodePlaceName(encodePlaceName(' ', 0, 0), 0, 0), isNull);
    });
  });

  group('looking at another place', () {
    test('does not move the alerts of a phone that knows where it is',
        () async {
      // The regression: a search or a long-press on the map moved the alerts
      // and the widget to that place.
      WeatherFetcher.deviceLocated = true;
      await savePosition(dubbo.$1, dubbo.$2);
      final fetcher = WeatherFetcher()
        ..setLocation(LatLng(newcastle.$1, newcastle.$2));
      await fetcher.rememberPlaceName('Newcastle');
      await pumpEventQueue();
      expect(fetcher.getLocation().latitude, newcastle.$1);
      expect(store, {
        savedLatitudeKey: dubbo.$1,
        savedLongitudeKey: dubbo.$2,
      });
    });

    test('sets the alerts of a phone that does not', () async {
      final fetcher = WeatherFetcher()
        ..setLocation(LatLng(newcastle.$1, newcastle.$2));
      await fetcher.rememberPlaceName('Newcastle');
      await pumpEventQueue();
      expect(store[savedLatitudeKey], newcastle.$1);
      expect(await loadPlaceName(newcastle.$1, newcastle.$2),
          'Newcastle');
    });
  });

  test('a new forecast is loaded for another town, not another street', () {
    final (lat, lon) = dubbo;
    expect(hasMovedFrom(lat, lon, LatLng(lat + 0.03, lon)), isFalse);
    expect(hasMovedFrom(lat, lon, LatLng(lat + 0.06, lon)), isTrue);
    expect(hasMovedFrom(newcastle.$1, newcastle.$2, LatLng(lat, lon)),
        isTrue);
    expect(hasMovedFrom(null, null, LatLng(lat, lon)), isTrue);
  });

  test('setPosition only sets this fetcher', () async {
    WeatherFetcher().setPosition(syntheticPosition(dubbo.$1, dubbo.$2));
    await pumpEventQueue();
    expect(store, isEmpty);
  });

  group('alert text', () {
    final en = lookupAppLocalizations(const Locale('en'));

    test('says where the distance is measured from', () {
      expect(
          reportAlertBody(en, 1, 65, 'Newcastle'),
          '1 flight was reported in the last 180 minutes, '
          '65 km from Newcastle.');
      expect(
          reportAlertBody(en, 3, 65, 'Newcastle'),
          '3 flights were reported in the last 180 minutes, '
          'the nearest 65 km from Newcastle.');
      expect(reportAlertBody(en, 1, 65, null),
          '1 flight was reported in the last 180 minutes, 65 km away.');
    });

    test('names the place in the Prime alert', () {
      expect(primeAlertBody(en, 4, 'Dubbo'),
          'Dubbo: ${en.notifPrimeBody(4)}');
      expect(primeAlertBody(en, 4, null), en.notifPrimeBody(4));
    });

    test('carries every value in every language', () {
      for (final locale in AppLocalizations.supportedLocales) {
        final t = lookupAppLocalizations(locale);
        for (final n in [1, 2, 3, 5, 12, 22]) {
          for (final place in ['Dubbo', null]) {
            final text = reportAlertBody(t, n, 65, place);
            for (final part in ['$n', '65', '180', if (place != null) place]) {
              expect(text, contains(part), reason: '$locale $n: $text');
            }
            expect(text, isNot(matches(r'[{}]')), reason: '$locale: $text');
          }
        }
        expect(primeAlertBody(t, 4, 'Dubbo'), startsWith('Dubbo'));
      }
    });
  });
}
