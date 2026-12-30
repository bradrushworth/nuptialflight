import 'dart:async';

/// Keeps a page fresh while it is on screen, and only then.
///
/// The page used to run a plain hourly timer. Android keeps the app in memory
/// after the user leaves, so the timer went on fetching (paid) weather and
/// recording it all night. Coming back did not refresh anything either: after
/// travelling, reopening the app still showed the last town, and the alerts
/// kept using it.
class ForegroundRefresh {
  ForegroundRefresh({
    required this.interval,
    required this.refresh,
    required this.hasMoved,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  /// How old the page may get while it is on screen.
  final Duration interval;

  /// Reloads the page. True when that worked.
  final Future<bool> Function() refresh;

  /// Looks up where the phone is. True when that is somewhere new.
  final Future<bool> Function() hasMoved;

  final DateTime Function() _now;
  Timer? _timer;
  DateTime? _due;
  bool _visible = true;
  bool _disposed = false;
  Future<void>? _showing;

  /// The page has finished its first load. After a failed one ([ok] false),
  /// the next [show] tries again.
  void loaded({required bool ok}) {
    _due = ok ? _now().add(interval) : _now();
    _startTimer();
  }

  /// The page is no longer visible.
  void hide() {
    _visible = false;
    _timer?.cancel();
  }

  /// The page is visible again, or the user asked for it from the home-screen
  /// widget. Those arrive together, so overlapping calls share one pass.
  Future<void> show() {
    // Set even when a pass is already running: the user can leave and come
    // back during a slow one, and it decides at its end whether to go on.
    _visible = true;
    return _showing ??= _show().whenComplete(() => _showing = null);
  }

  Future<void> _show() async {
    final due = _due;
    // The first load is still running; it starts the timer when it is done.
    if (due == null) return;
    if (!_now().isBefore(due) || await hasMoved()) await _refresh();
    _startTimer();
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
  }

  Future<void> _refresh() async {
    if (_disposed) return;
    final ok = await refresh();
    _due = ok ? _now().add(interval) : _now();
  }

  void _startTimer() {
    _timer?.cancel();
    if (!_visible || _disposed) return;
    _timer = Timer.periodic(interval, (_) => _refresh());
  }
}
