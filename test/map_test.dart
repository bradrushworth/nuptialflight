import 'package:flutter/material.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:nuptialflight/view/map.dart';

/// The map stops at zoom 10 to protect reporters and the tile cache, so the
/// town names have to be readable by then. Only the OpenStreetMap layer has
/// them that early.
void main() {
  setUp(() => dotenv.loadFromString(envString: 'OPENWEATHERMAP_API_KEY=test'));

  TileLayer baseLayer(WidgetTester tester, String name) => tester
      .widgetList<TileLayer>(find.byType(TileLayer))
      .singleWhere((l) => l.urlTemplate?.contains('/$name/') ?? false);

  testWidgets('place names cover the two closest zooms, and 10 is the limit',
      (tester) async {
    await tester.pumpWidget(MaterialApp(home: MapPage()));
    await tester.pump();

    final options =
        tester.widget<FlutterMap>(find.byType(FlutterMap)).options;
    expect(options.maxZoom, 10);

    final names = baseLayer(tester, 'osm');
    final backdrop = baseLayer(tester, 'backdrop');
    expect(names.minZoom, 9);
    // The backdrop is never fetched where the other layer hides it.
    expect(backdrop.maxNativeZoom, 8);

    // The camera cannot be pushed past the limit.
    final controller =
        tester.widget<FlutterMap>(find.byType(FlutterMap)).mapController!;
    controller.move(const LatLng(-32.4, 151.76), 15);
    await tester.pump();
    expect(controller.camera.zoom, 10);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 30));
  });
}
