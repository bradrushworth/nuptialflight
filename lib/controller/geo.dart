import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';

/// How far the phone must be from where the forecast on screen is for before
/// coming back to the app loads a new one. The weather is the same closer in,
/// and every new location is a paid request.
const movedMetres = 5000;

/// Whether [here] is somewhere else than the forecast for ([latitude],
/// [longitude]), either of which is null when there is no forecast yet.
bool hasMovedFrom(num? latitude, num? longitude, LatLng here) =>
    latitude == null ||
    longitude == null ||
    Geolocator.distanceBetween(
            latitude.toDouble(), longitude.toDouble(), here.latitude, here.longitude) >
        movedMetres;

/// Builds a [Position] from bare coordinates (cache restores, report
/// queries). Geolocator's constructor demands every accuracy/motion field,
/// so this is the one place the zero-filled boilerplate lives.
Position syntheticPosition(double latitude, double longitude) {
  return Position(
    latitude: latitude,
    longitude: longitude,
    timestamp: DateTime.now(),
    accuracy: 0.0,
    altitude: 0.0,
    altitudeAccuracy: 0.0,
    heading: 0.0,
    headingAccuracy: 0.0,
    speed: 0.0,
    speedAccuracy: 0.0,
  );
}
