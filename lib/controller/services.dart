import 'dart:async';
import 'dart:convert';
import 'dart:ui';

import 'package:background_fetch/background_fetch.dart';
import 'package:flutter/material.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:geolocator/geolocator.dart';
import 'package:home_widget/home_widget.dart';

import '../l10n/app_localizations.dart';
import '../responses/onecall_response.dart';
import '../view/l10n_ext.dart' show bandLabelOf;
import 'app_language.dart';
import 'report_api.dart';
import 'flight_index.dart';
import 'geo.dart';
import 'nuptials.dart';
import 'saved_place.dart';
import 'scoring.dart';
import 'weather_fetcher.dart';
import 'widgets_mobile.dart';

/// Localized strings for the background isolate, which has no widget tree:
/// read the saved app choice, then fall back to the device locale or English.
Future<AppLocalizations> backgroundL10n() async {
  try {
    final locale = await AppLanguage.savedLocale() ?? PlatformDispatcher.instance.locale;
    return lookupAppLocalizations(locale);
  } catch (_) {
    return lookupAppLocalizations(const Locale('en'));
  }
}

// Android notification channel id for "nearby users reported a flight" alerts.
const notificationChannelIdReport = 'report_flight';

// Android notification id for the report alert (used to update/replace it).
const notificationIdReport = 100;

// Android notification channel id for the daily percentage / widget alerts.
const notificationChannelIdPercentage = 'percentage';

// Android notification id for the percentage alert (used to update/replace it).
const notificationIdPercentage = 101;

/// Whether a "flights reported near you" notification should be raised.
/// [firstRun] is true when this phone has no record of earlier checks, i.e.
/// this is the first background pass after an install: that pass only records
/// what is already there, so a new user is never greeted by a push about
/// reports that predate them.
bool shouldNotifyReports({required bool firstRun, required int numFlights}) =>
    numFlights > 0 && !firstRun;

/// How far back every nearby-report check looks, in minutes.
///
/// The alert calls itself a *current* flight and asks the user to go outside
/// and look, so it must only cover sightings that could still be happening.
/// Three hours is generous for a nuptial flight and still honest.
///
/// Every check looks back this far, not just to the previous check. The server
/// dates a sighting by its weather reading, which is taken when the reporter
/// opens the app and not when they report. A window that began at the previous
/// check therefore missed any sighting reported a while after opening the app.
/// [seenReportsKey] is what stops the same sighting being announced again.
const reportWindowMinutes = 180;

/// How near a sighting must be for the alert, in km. The API answers for
/// 500 km, which suits the map but not an alert that says "local".
///
/// Measured on 8,012 reports up to December 2026: within three hours of a
/// report, another one is about 3 times as likely as usual inside 150 km, 1.8
/// times at 200 to 300 km, and 1.4 times at 400 to 500 km.
const reportAlertRadiusKm = 150;

/// Home-widget store key for the sightings this phone already knows about: a
/// JSON object of report key to the time first seen (ms since epoch).
const seenReportsKey = 'seen_report_keys';

/// Reads the [seenReportsKey] value. Null when nothing usable is stored, which
/// means this phone has not completed a check yet.
Map<String, int>? decodeSeenReports(String? stored) {
  if (stored == null) return null;
  try {
    return Map<String, int>.from(jsonDecode(stored) as Map);
  } catch (_) {
    return null;
  }
}

/// One pass of the nearby-report alert: looks up recent sightings, calls
/// [alert] for those within [reportAlertRadiusKm] this phone has not seen
/// before, and records them. Those further off are left unrecorded, so they
/// can still be announced if the phone comes closer.
///
/// A failed lookup ([lookUp] returns null) changes nothing, so the next pass
/// still announces what this one could not fetch.
Future<void> checkNearbyReports({
  required Future<List?> Function(int minutes) lookUp,
  required Future<String?> Function() load,
  required Future<void> Function(String value) save,
  required Future<void> Function(int numFlights, int closestKm) alert,
  DateTime? now,
}) async {
  final rows = await lookUp(reportWindowMinutes);
  if (rows == null) {
    debugPrint('checkNearbyReports: lookup failed - trying again next time');
    return;
  }
  final seen = decodeSeenReports(await load());
  final fresh = [
    for (final row in rows)
      if ((row['distance'] as num) <= reportAlertRadiusKm &&
          !(seen?.containsKey(row['key']) ?? false))
        row,
  ];
  debugPrint('checkNearbyReports: ${rows.length} nearby, ${fresh.length} new');
  if (shouldNotifyReports(firstRun: seen == null, numFlights: fresh.length)) {
    await alert(fresh.length, closestReportDistanceKm(fresh));
  }

  // A sighting is at least as old as the time it was first seen, so once that
  // is outside the window the server cannot return it again.
  final nowMs = (now ?? DateTime.now()).millisecondsSinceEpoch;
  final oldestMs =
      nowMs - const Duration(minutes: reportWindowMinutes).inMilliseconds;
  await save(jsonEncode({
    for (final entry in (seen ?? const <String, int>{}).entries)
      if (entry.value >= oldestMs) entry.key: entry.value,
    for (final row in fresh) row['key'] as String: nowMs,
  }));
}

/// Distance in km to the closest of [flights], the rows returned by
/// `tryRecentFlightsNearMe` (each carries a whole-km `distance`). Zero when
/// nothing was reported.
///
/// The alert reads "with the nearest N km away", so this must be the minimum.
/// It used to keep the row with the LARGER distance, which announced the
/// farthest flight in range as the nearest.
int closestReportDistanceKm(List<dynamic> flights) {
  if (flights.isEmpty) return 0;
  return flights
      .map<int>((flight) => (flight['distance'] as num).toInt())
      .reduce((a, b) => a < b ? a : b);
}

/// Runs the background [steps] side by side, each isolated from the others.
///
/// The forecast refresh (widget, Prime-day alert) does not use the reporting
/// API, so it must neither wait behind the nearby-reports lookup nor be
/// skipped because that lookup threw. Run one after the other, a stalled
/// reporting API used up the OS background window before the widget was
/// touched. Failures are logged and never escape.
Future<void> runBackgroundSteps(List<Future<void> Function()> steps) =>
    Future.wait<void>([
      for (final step in steps)
        Future<void>.sync(step).catchError((Object e) {
          debugPrint('background step failed: $e');
        }),
    ]);

// Background fetch runs without a UI context, so we stash the last known position
// here (geolocator forbids a fresh GPS fix in the background) and reuse it for
// the proximity and percentage checks.
Position? _lastKnownPosition;

bool _isServiceInitialized = false;

/// Lazily configures the notification channels and plugin registrant exactly once
/// (called from both the foreground entry and the headless background task).
Future<void> _ensureInitialized() async {
  if (_isServiceInitialized) return;

  // Only available for flutter 3.0.0 and later
  DartPluginRegistrant.ensureInitialized();

  try {
    await dotenv.load(fileName: 'assets/.env');
  } catch (e) {
    debugPrint("Failed to load dotenv in background: $e");
  }

  const AndroidNotificationChannel channelReport = AndroidNotificationChannel(
    notificationChannelIdReport, // id
    'Nuptial Flight Reports', // title
    description: 'Notify when nearby users report a nuptial flight.', // description
    importance: Importance.high, // importance must be at low or higher level
  );

  const AndroidNotificationChannel channelPercentage = AndroidNotificationChannel(
    notificationChannelIdPercentage, // id
    'Nuptial Flight Percentage', // title
    description: 'Update widget and notify for high nuptial flight percentage.', // description
    importance: Importance.high, // importance must be at low or higher level
  );

  final FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin =
      FlutterLocalNotificationsPlugin();

  // Initialize Flutter Local Notifications Plugin
  const AndroidInitializationSettings initializationSettingsAndroid =
      AndroidInitializationSettings('ic_launcher_foreground');
  const InitializationSettings initializationSettings = InitializationSettings(
    android: initializationSettingsAndroid,
  );
  await flutterLocalNotificationsPlugin.initialize(settings: initializationSettings);

  await flutterLocalNotificationsPlugin
      .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
    ?..createNotificationChannel(channelReport)
    ..createNotificationChannel(channelPercentage);

  _isServiceInitialized = true;
}

/// Entry point for the background-fetch service. Wires up the headless task,
/// configures the periodic fetch (min 15 min), and schedules an initial
/// one-shot task. Intended to be launched *after* runApp() via `unawaited(...)`
/// so it never blocks the first frame (see main()).
Future<void> initializeService() async {
  await _ensureInitialized();

  // Register to receive BackgroundFetch events after app is terminated.
  // Requires {stopOnTerminate: false, enableHeadless: true}
  BackgroundFetch.registerHeadlessTask(backgroundFetchHeadlessTask);

  // Configure BackgroundFetch.
  try {
    var status = await BackgroundFetch.configure(BackgroundFetchConfig(
        minimumFetchInterval: 30,
        forceAlarmManager: false,
        stopOnTerminate: false,
        startOnBoot: true,
        enableHeadless: true,
        requiresBatteryNotLow: false,
        requiresCharging: false,
        requiresStorageNotLow: false,
        requiresDeviceIdle: false,
        // Every step needs the network, so a wake-up without one is wasted.
        requiredNetworkType: NetworkType.ANY
    ), _onBackgroundFetch, _onBackgroundFetchTimeout);
    print('[BackgroundFetch] configure success: $status');

    // Schedule a "one-shot" custom-task in 10000ms.
    // These are fairly reliable on Android (particularly with forceAlarmManager) but not iOS,
    // where device must be powered (and delay will be throttled by the OS).
    BackgroundFetch.scheduleTask(TaskConfig(
        taskId: "com.transistorsoft.customtask",
        delay: 10000,
        periodic: false,
        forceAlarmManager: true,
        stopOnTerminate: false,
        enableHeadless: true
    ));
  } on Exception catch(e) {
    print("[BackgroundFetch] configure ERROR: $e");
  }
}

/// Resolves the best available position for the background task, in order of
/// preference: a cached GPS fix, an active low-accuracy GPS fix, then the last
/// position persisted to the home widget. Background fetch cannot request a
/// fresh fix reliably, hence the fallbacks.
Future<void> _updatePosition() async {
  try {
    _lastKnownPosition = await Geolocator.getLastKnownPosition();
  } catch (e) {
    debugPrint("Failed to get last known position: $e");
  }

  if (_lastKnownPosition == null) {
    try {
      _lastKnownPosition = await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(
              accuracy: LocationAccuracy.low,
              timeLimit: Duration(seconds: 10)));
    } catch (e) {
      debugPrint("Failed to get current position actively: $e");
    }
  }

  if (_lastKnownPosition == null) {
    try {
      final double? lat = await HomeWidget.getWidgetData<double>(savedLatitudeKey);
      final double? lon = await HomeWidget.getWidgetData<double>(savedLongitudeKey);
      if (lat != null && lon != null) {
        _lastKnownPosition = syntheticPosition(lat, lon);
        debugPrint("Restored last known location from cache");
      }
    } catch (e) {
      debugPrint("Failed to read location cache: $e");
    }
  } else {
    await savePosition(
        _lastKnownPosition!.latitude, _lastKnownPosition!.longitude);
  }
}

/// Foreground BackgroundFetch callback. Refreshes the cached position, then asks
/// the backend about nearby recent flights and recomputes today's percentage for
/// the widget/notification. Must call `BackgroundFetch.finish` to avoid OS
/// throttling (see the related timeout handler below).
void _onBackgroundFetch(String taskId) async {
  // This is the fetch-event callback.
  print("[BackgroundFetch] Event received: $taskId");

  try {
    await _ensureInitialized();
    if (taskId == "flutter_background_fetch" || taskId == "com.transistorsoft.customtask") {
      await _updatePosition();
      await runBackgroundSteps([getReportedFlightsNearMe, getServicePercentage]);
    }
  } catch (e) {
    debugPrint('background fetch failed: $e');
  } finally {
    // IMPORTANT:  You must signal completion of your fetch task or the OS can punish your app
    // for taking too long in the background.
    BackgroundFetch.finish(taskId);
  }
}

// This event fires shortly before your task is about to timeout.
// You must finish any outstanding work and call BackgroundFetch.finish(taskId).
void _onBackgroundFetchTimeout(String taskId) {
  print("[BackgroundFetch] TIMEOUT: $taskId");
  BackgroundFetch.finish(taskId);
}

// [Android-only] This "Headless Task" is run when the Android app is terminated with `enableHeadless: true`
// Be sure to annotate your callback function to avoid issues in release mode on Flutter >= 3.3.0
@pragma('vm:entry-point')
void backgroundFetchHeadlessTask(HeadlessEvent task) async {
  String taskId = task.taskId;
  bool isTimeout = task.timeout;
  if (isTimeout) {
    // This task has exceeded its allowed running-time.
    // You must stop what you're doing and immediately .finish(taskId)
    print("[BackgroundFetch] Headless task timed-out: $taskId");
    BackgroundFetch.finish(taskId);
    return;
  }
  print('[BackgroundFetch] Headless event received: $taskId');

  try {
    await _ensureInitialized();
    await _updatePosition();
    await runBackgroundSteps([getReportedFlightsNearMe, getServicePercentage]);
  } catch (e) {
    debugPrint('background fetch failed: $e');
  } finally {
    BackgroundFetch.finish(taskId);
  }
}

/// The saved name of the place the background work is using, or null.
Future<String?> _alertPlaceName() async {
  final position = _lastKnownPosition;
  return position == null
      ? null
      : loadPlaceName(position.latitude, position.longitude);
}

/// Text of the nearby-report alert. It says which [place] the distance is
/// measured from, because that can be a town the user has since left.
String reportAlertBody(
        AppLocalizations t, int numFlights, int closestKm, String? place) =>
    place == null
        ? t.notifReportBody(numFlights, reportWindowMinutes, closestKm)
        : t.notifReportBodyPlace(
            numFlights, reportWindowMinutes, closestKm, place);

/// Text of the Prime-day alert, led by the [place] the forecast is for.
String primeAlertBody(AppLocalizations t, int oneIn, String? place) {
  final body = t.notifPrimeBody(oneIn);
  return place == null ? body : t.notifForPlace(place, body);
}

/// Alerts the user to flights other people reported nearby since the last
/// successful check. See [checkNearbyReports].
Future<void> getReportedFlightsNearMe() => checkNearbyReports(
      lookUp: (minutes) =>
          ReportApi().tryRecentFlightsNearMe(_lastKnownPosition, minutes),
      load: () async {
        try {
          return await HomeWidget.getWidgetData<String>(seenReportsKey);
        } catch (e) {
          debugPrint('Failed to get $seenReportsKey: $e');
          return null;
        }
      },
      save: (value) async {
        try {
          await HomeWidget.saveWidgetData<String>(seenReportsKey, value);
        } catch (e) {
          debugPrint('Failed to save $seenReportsKey: $e');
        }
      },
      alert: (numFlights, closestKm) async {
        final t = await backgroundL10n();
        await FlutterLocalNotificationsPlugin().show(
          id: notificationIdReport,
          title: t.notifReportTitle,
          body: reportAlertBody(
              t, numFlights, closestKm, await _alertPlaceName()),
          notificationDetails: const NotificationDetails(
            android: AndroidNotificationDetails(
              notificationChannelIdReport,
              'Nuptial Flight Reports',
              icon: 'ic_launcher_foreground',
              ongoing: false,
            ),
          ),
        );
      },
    );

/// Recomputes today's nuptial-flight percentage at the cached location, pushes it
/// to the home-screen widget, and — on Prime Ant Flight Index days (calibrated
/// odds at least 2x the local average) — raises the "Prime conditions" notification. Runs from the background
/// fetch (and from the headless task) to keep the widget/notification fresh.
Future<void> getServicePercentage() async {
  final FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin =
      FlutterLocalNotificationsPlugin();

  // Only refresh the nuptial-flight percentage during local daytime.
  // Ants don't fly at night and the daily % barely changes hour-to-hour, so
  // skipping ~23:00-05:00 local cuts ~40% of the (paid) OneCall calls with no
  // loss to the widget, which keeps showing the last computed percentage
  // (persisted via updateAppWidget / the 30-min shared_preferences cache).
  final now = DateTime.now();
  if (now.hour < 6 || now.hour >= 23) {
    debugPrint('getServicePercentage: skipping night-time refresh (hour=${now.hour})');
    return;
  }
  // Throttle the (paid) OneCall weather poll to at most every 4 hours, while
  // the free ArangoDB report-check still runs on the background-fetch cadence.
  int lastOneCallMs = 0;
  try {
    lastOneCallMs = await HomeWidget.getWidgetData<int>(
          'last_onecall_check',
          defaultValue: 0,
        ) ??
        0;
  } catch (e) {
    debugPrint('getServicePercentage: failed to read last_onecall_check: $e');
  }
  if (DateTime.now().millisecondsSinceEpoch - lastOneCallMs <
      4 * 60 * 60 * 1000) {
    debugPrint('getServicePercentage: skipping OneCall, last call < 4h ago');
    return;
  }




  if (_lastKnownPosition == null) {
    debugPrint('getServicePercentage: Last known position is null');
  } else {
    debugPrint('getServicePercentage: Last known position is available');
    WeatherFetcher weatherFetcher = WeatherFetcher();
    weatherFetcher.setPosition(_lastKnownPosition!);
    await Nuptials.ensureLoaded();
    await FlightIndex.ensureLoaded();
    int percentage = 0;
    double score = 0;
    FlightBand band = FlightBand.quiet;
    final weather = await weatherFetcher.fetchDailyWeather();
    final daily = weather.daily ?? const <Daily>[];
    if (daily.isEmpty || weather.lat == null || weather.lon == null) {
      debugPrint('getServicePercentage: empty daily forecast - skipping refresh');
      return;
    }
    // One shared scoring path with the app UI (incl. lead-up features from
    // the split's past slice) - see scoring.dart.
    score = computeDailyScores(weather.lat!, weather.lon!, daily, 1,
        leadUpDaily: weather.leadUpDaily ?? const <Daily>[]).first;
    percentage = (score * 100.0).toInt();
    band = bandFor(score, weather.lat, weather.lon);
    final t = await backgroundL10n();
    debugPrint('getServicePercentage: Percentage for nuptial flights: $percentage');
    updateAppWidget(
      percentage,
      bandKey: band.name,
      bandLabel: bandLabelOf(t, band),
      oddsText: t.oneInN(FlightIndex().oneInN(score)),
    );
    try {
      await HomeWidget.saveWidgetData<int>(
        'last_onecall_check',
        DateTime.now().millisecondsSinceEpoch,
      );
    } catch (e) {
      debugPrint('getServicePercentage: failed to save last_onecall_check: $e');
    }

    // Notify only on Prime days: calibrated odds at least 2x the local average,
    // per the Ant Flight Index bands (lib/controller/flight_index.dart).
    if (band == FlightBand.prime) {
      final int n = FlightIndex().oneInN(score);
      flutterLocalNotificationsPlugin.show(
        id: notificationIdPercentage,
        title: t.notifPrimeTitle,
        body: primeAlertBody(t, n, await _alertPlaceName()),
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            notificationChannelIdPercentage,
            'Nuptial Flight Percentage',
            icon: 'ic_launcher_foreground',
            ongoing: false,
          ),
        ),
      );
    }
  }
}
