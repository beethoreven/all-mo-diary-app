import 'dart:async';

import '../core/constants.dart';
import '../core/log.dart';
import '../data/store.dart';
import 'cache_leftovers.dart';
import 'diagnostics.dart';
import 'font_manager.dart';

/// When temporary files are cleaned up; each kind's own rule is with the code that makes it.
///
/// Nothing the app leaves on the phone may depend on Android to go away: Android clears the cache
/// folder only when storage runs low or the app wasn't opened for months, and the rest never.
///
/// ★ No temporary file may stay longer than Timing.cacheKeep, whether the app is started again or only
///   returned to: whoever adds a kind that is cleared at a start adds it to [onReturn] too, by age.
///
/// Not here: cached images and videos that a diary uses. They go with a sync pass, which can ask the
/// cloud whether it still has them (SyncEngine).
class Housekeeping {
  Housekeeping(
      {required this.store,
      required this.fonts,
      required this.diagnostics,
      this._leftovers = const CacheLeftovers(),
      this._interval = Timing.housekeepingInterval,
      this._now = DateTime.now});

  final Store store;
  final FontManager fonts;
  final Diagnostics diagnostics;
  final CacheLeftovers _leftovers;
  final Duration _interval;
  final DateTime Function() _now;
  DateTime? _lastCheck;

  /// On starting the app, before anything is being written, picked or downloaded.
  Future<void> onStart() => Future.wait([
        store.cleanupMedia(),
        fonts.cleanupPartials(),
        _leftovers.sweep(),
        _check(),
      ]);

  /// On returning to the app: Android can keep it running for weeks, so a start alone is not enough.
  ///
  /// ★ Only what is certain to be over by its age. A diary may be open for editing with an image that is
  ///   in no draft (Store.cleanupMedia), and the return may be the one from a picker, whose copy is
  ///   about to be read (CacheLeftovers.sweep). The rest of it goes after a week at the latest.
  Future<void> onReturn() async {
    final last = _lastCheck;
    // Also when the phone's clock was set back since: that time may be a year away.
    if (last != null && _now().difference(last).abs() < _interval) return;
    await Future.wait([
      _check(),
      store.cleanupMedia(onlyOld: true),
      fonts.cleanupPartials(olderThan: Timing.cacheKeep),
      _leftovers.sweep(olderThan: Timing.cacheKeep),
    ]);
  }

  Future<void> _check() {
    _lastCheck = _now();
    return Future.wait([store.dropAbandonedDownloads(), diagnostics.pruneCrashText(), AppLog.prune()]);
  }
}
