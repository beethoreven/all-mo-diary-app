import 'dart:async';

import 'package:flutter/services.dart';

import '../core/log.dart';

/// Tells the phone that long work is under way, so that it lets it go on when another app is in front
/// (WorkService.kt). Several may run at once: the notification shows the one that spoke last, and goes with
/// the last of them.
class WorkNotice {
  WorkNotice({Future<void> Function(String method, String? text)? call, this._gap = const Duration(seconds: 1)})
      : _call = call ?? _toPhone;

  /// What the sync says by itself. Everybody else is the user waiting for something they started.
  static const sync = 'sync';

  static const _channel = MethodChannel('tw.com.tutorarthur.allmodiary/work');

  static Future<void> _toPhone(String method, String? text) => _channel.invokeMethod<void>(method, text);

  final Future<void> Function(String method, String? text) _call;

  /// Android drops updates that come faster than a few a second.
  final Duration _gap;
  final _running = <String, String>{};
  Timer? _later;

  /// Shows [text] for [who], from the first time on; null when it is over.
  void say(String who, String? text) {
    final was = _running.isNotEmpty, before = _running.remove(who);
    if (text != null) _running[who] = text; // Put in again: it is the last now.
    if (_running.isEmpty) {
      _later?.cancel();
      _later = null;
      if (was) _send('stop', null);
      return;
    }
    // Without the permission the work goes on all the same, only unseen. Nobody is asked out of the blue.
    final starts = before == null && text != null;
    if (starts && who != sync) _send('ask', null);
    // Each of them, not only the first: the phone may have refused the first one (a sync with the app not in
    // front), and an "update" would never bring the service up.
    if (starts) return _send('show', text);
    // A moment later, with what is said by then: the last word is never the one that gets lost.
    _later ??= Timer(_gap, () {
      _later = null;
      _send('update', _running.values.last);
    });
  }

  // One after another: a "stop" must not overtake its "show".
  Future<void> _queue = Future.value();

  void _send(String method, String? text) => _queue = _queue.then((_) => _call(method, text)).catchError((Object e) {
        // The work goes on without it, as long as the app stays in front.
        AppLog.warn('work.notice_failed', {'method': method, 'type': e.runtimeType.toString()});
      });
}
