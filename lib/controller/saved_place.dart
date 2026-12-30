import 'dart:convert';

import 'package:flutter/foundation.dart' show debugPrint, kIsWeb;
import 'package:geolocator/geolocator.dart';
import 'package:home_widget/home_widget.dart';

/// The place the alerts and the home-screen widget work from while the app is
/// closed.
///
/// The app only holds while-in-use location permission, so in the background
/// the phone does not tell it where it is. It uses the position saved here
/// when the app was last open. After travelling, that is the previous town
/// until the app is opened again, which is why the alerts name the place.
const savedLatitudeKey = 'last_latitude';
const savedLongitudeKey = 'last_longitude';

/// Home-widget store key for the name of the saved position: a JSON object of
/// `name`, `lat` and `lon`. It carries its own coordinates because the
/// position can move without the name being looked up again.
const savedPlaceNameKey = 'last_place_name';

/// How far a position may be from the one a name was saved for and still go by
/// that name.
const _sameNameMetres = 10000;

/// Saves the position the background work uses. Never throws: a phone that
/// cannot save it still has a working page.
Future<void> savePosition(double latitude, double longitude) async {
  if (kIsWeb) return;
  try {
    await HomeWidget.saveWidgetData<double>(savedLatitudeKey, latitude);
    await HomeWidget.saveWidgetData<double>(savedLongitudeKey, longitude);
  } catch (e) {
    debugPrint('Failed to save position: $e');
  }
}

/// Saves [name] as what to call the position ([latitude], [longitude]).
Future<void> savePlaceName(
    String name, double latitude, double longitude) async {
  if (kIsWeb) return;
  try {
    await HomeWidget.saveWidgetData<String>(savedPlaceNameKey,
        encodePlaceName(name, latitude, longitude));
  } catch (e) {
    debugPrint('Failed to save place name: $e');
  }
}

/// The saved name for ([latitude], [longitude]), or null when none fits.
Future<String?> loadPlaceName(double latitude, double longitude) async {
  try {
    return decodePlaceName(
        await HomeWidget.getWidgetData<String>(savedPlaceNameKey),
        latitude,
        longitude);
  } catch (e) {
    debugPrint('Failed to read place name: $e');
    return null;
  }
}

String encodePlaceName(String name, double latitude, double longitude) =>
    jsonEncode({'name': name, 'lat': latitude, 'lon': longitude});

/// The name in [stored], or null when it is missing, unreadable, or belongs to
/// somewhere other than ([latitude], [longitude]).
String? decodePlaceName(String? stored, double latitude, double longitude) {
  if (stored == null) return null;
  try {
    final place = jsonDecode(stored) as Map;
    final name = (place['name'] as String).trim();
    final metres = Geolocator.distanceBetween(
      latitude,
      longitude,
      (place['lat'] as num).toDouble(),
      (place['lon'] as num).toDouble(),
    );
    return name.isEmpty || metres > _sameNameMetres ? null : name;
  } catch (_) {
    return null;
  }
}
