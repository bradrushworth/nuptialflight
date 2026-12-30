import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:nuptialflight/controller/foreground_refresh.dart';

void main() {
  const hour = Duration(hours: 1);
  late DateTime now;
  late int refreshes;
  late int lookups;
  late bool moved;
  late bool works;
  late ForegroundRefresh page;

  setUp(() {
    now = DateTime.utc(2026, 12, 30, 8);
    refreshes = lookups = 0;
    moved = false;
    works = true;
    page = ForegroundRefresh(
      interval: hour,
      refresh: () async {
        refreshes++;
        return works;
      },
      hasMoved: () async {
        lookups++;
        return moved;
      },
      now: () => now,
    );
  });

  /// Lets [by] pass for both the clock and the timers.
  Future<void> pass(WidgetTester tester, Duration by) async {
    now = now.add(by);
    await tester.pump(by);
  }

  testWidgets('refreshes every hour while it is on screen', (tester) async {
    page.loaded(ok: true);
    for (var i = 0; i < 3; i++) await pass(tester, hour);
    expect(refreshes, 3);
    page.dispose();
  });

  testWidgets('does nothing while the app is in the background',
      (tester) async {
    // The regression: a phone left overnight fetched and recorded the weather
    // every hour until morning.
    page.loaded(ok: true);
    page.hide();
    for (var i = 0; i < 10; i++) await pass(tester, hour);
    expect(refreshes, 0);
    await page.show();
    expect(refreshes, 1);
    page.dispose();
  });

  testWidgets('coming back somewhere else refreshes at once', (tester) async {
    // The regression: reopened in another town, the app stayed in the last one.
    page.loaded(ok: true);
    page.hide();
    await pass(tester, const Duration(minutes: 5));
    moved = true;
    await page.show();
    expect(refreshes, 1);
    page.dispose();
  });

  testWidgets('coming back soon to the same place costs no refresh',
      (tester) async {
    page.loaded(ok: true);
    page.hide();
    await pass(tester, const Duration(minutes: 5));
    await page.show();
    expect((lookups, refreshes), (1, 0));
    page.dispose();
  });

  testWidgets('repeated returns and widget taps leave one timer',
      (tester) async {
    // The regression: every home-screen widget tap added another hourly timer.
    page.loaded(ok: true);
    for (var i = 0; i < 4; i++) {
      page.hide();
      await Future.wait([page.show(), page.show()]);
    }
    expect(lookups, 4);
    await pass(tester, hour);
    expect(refreshes, 1);
    page.dispose();
  });

  testWidgets('leaving and returning during a slow pass keeps the timer',
      (tester) async {
    final lookup = Completer<bool>();
    page = ForegroundRefresh(
      interval: hour,
      refresh: () async {
        refreshes++;
        return true;
      },
      hasMoved: () => lookup.future,
      now: () => now,
    );
    page.loaded(ok: true);
    page.hide();
    final first = page.show();
    page.hide();
    final second = page.show();
    lookup.complete(false);
    await Future.wait([first, second]);
    await pass(tester, hour);
    expect(refreshes, 1);
    page.dispose();
  });

  testWidgets('a failed load is tried again on return', (tester) async {
    page.loaded(ok: false);
    page.hide();
    works = false;
    await page.show();
    works = true;
    page.hide();
    await page.show();
    expect(refreshes, 2);
    page.hide();
    await page.show();
    expect(refreshes, 2);
    page.dispose();
  });

  testWidgets('returning during the first load leaves it alone',
      (tester) async {
    page.hide();
    await page.show();
    expect((lookups, refreshes), (0, 0));
    page.dispose();
  });

  testWidgets('a page closed while looking up the location is not refreshed',
      (tester) async {
    final lookup = Completer<bool>();
    page = ForegroundRefresh(
      interval: hour,
      refresh: () async {
        refreshes++;
        return true;
      },
      hasMoved: () => lookup.future,
      now: () => now,
    );
    page.loaded(ok: true);
    final showing = page.show();
    page.dispose();
    lookup.complete(true);
    await showing;
    await pass(tester, hour);
    expect(refreshes, 0);
  });
}
