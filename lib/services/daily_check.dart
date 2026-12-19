import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../core/constants.dart';
import '../core/log.dart';
import '../core/time.dart';
import '../data/store.dart';
import '../domain/font_catalog.dart';
import 'api_client.dart';
import 'auth_service.dart';

abstract final class CheckKeys {
  static const lastOkDay = 'check_last_ok_day';
  static const lastAt = 'check_last_at';
  static const failDay = 'check_fail_day';
  static const failCount = 'check_fail_count';
  static const failAt = 'check_fail_at';
  static const checksLeft = 'check_left';

  /// The Taiwan day [checksLeft] was counted on; on another day it no longer says anything.
  static const checksLeftDay = 'check_left_day';
  static const forceMin = 'force_min_version';
  static const forceReason = 'force_reason';
  static const forceUrl = 'force_url';
  static const announcement = 'announcement';
  static const announcementSeen = 'announcement_seen';

  /// The newest released version, as last told by the server (kept when the server doesn't know).
  static const latestVersion = 'latest_version';

  /// The newest version the user was already told about on opening the app, so it is said once.
  static const latestNotified = 'latest_notified';

  /// The font list as received: {"version": ..., "content": {"fonts": [...]}}.
  static const fonts = 'fonts_release';
}

/// Where 「前往更新」 may go. The update link comes from the backend, so a compromised backend could
/// otherwise send everyone to a download of its choosing; only our own release page and website pass.
abstract final class UpdateLinks {
  /// The website, whose home page has「下載最新版全心日記」. The bare all-mo-diary.github.io is a 404,
  /// so the address carries the repo path.
  static const website = 'https://all-mo-diary.github.io/all-mo-diary-web/';

  static bool allowed(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || uri.scheme != 'https' || uri.hasPort || uri.userInfo.isNotEmpty) return false;
    if (uri.pathSegments.any((s) => s == '.' || s == '..')) return false;
    final host = uri.host.toLowerCase();
    if (host == 'all-mo-diary.github.io') return true;
    // Only the release pages and files: anyone can comment and attach files on the repo's issues.
    final path = uri.path.toLowerCase();
    const releases = '/beethoreven/all-mo-diary-app/releases';
    return host == 'github.com' && (path == releases || path.startsWith('$releases/'));
  }

  /// What「前往更新」actually opens, and what the page shows: the backend's link when it is ours,
  /// otherwise the website.
  static String target(String url) => allowed(url) ? url.trim() : website;
}

/// How one check went, for [DailyCheckService.maybeRun] to decide on a quick retry.
enum _Outcome { ok, latestUnknown, notReady, failed, busy }

class ForceUpdate {
  const ForceUpdate({required this.minVersion, required this.reason, required this.url});

  final String minVersion;
  final String reason;
  final String url;
}

/// The daily check: once signed in, on opening the app it checks
/// once a Taiwan day for the minimum app version, an announcement and the font list. Failures retry
/// at least 2 hours apart, at most 5 times a day. App 設定 can also check by hand (sharing the server's
/// 10 a day).
class DailyCheckService extends ChangeNotifier {
  DailyCheckService(
      {required this.store,
      required this.auth,
      required this.api,
      required this.appVersion,
      this.coldStartWait = const Duration(seconds: 15)});

  final Store store;
  final AuthService auth;
  final ApiClient api;
  final String Function() appVersion;

  /// How long [maybeRun] waits before asking again a server that has only just woken up. The backend
  /// sleeps when idle (Render): the request that wakes it may get no answer in time, or find the data
  /// not loaded yet (503, no check used) and the newest release not fetched yet (it is fetched in the
  /// background, never waited on). All are there a little later, while two hours later the server would
  /// be asleep again.
  final Duration coldStartWait;

  bool _running = false;
  Future<void>? _maybeRunning;

  /// While blocked by a forced update, the checks the app starts by itself are at least this far apart
  /// (「前往更新」 goes to the browser and back, each return would be one) ...
  static const forcedCheckGap = Duration(hours: 2);

  /// ... and leave the day's last checks to 「重新檢查」: the server allows 10 a day, that button included.
  static const checksKeptForButton = 2;

  static int compareVersions(String a, String b) {
    List<int> parts(String v) => v.split('.').map((x) => int.tryParse(x) ?? 0).toList();
    final x = parts(a), y = parts(b);
    for (var i = 0; i < 3; i++) {
      final d = (i < x.length ? x[i] : 0) - (i < y.length ? y[i] : 0);
      if (d != 0) return d;
    }
    return 0;
  }

  /// This version is older than the minimum set in the admin console → forced update (with the reason).
  Future<ForceUpdate?> forceUpdate() async {
    final min = await store.getSetting(CheckKeys.forceMin);
    if (min == null || compareVersions(appVersion(), min) >= 0) return null;
    return ForceUpdate(
      minVersion: min,
      reason: await store.getSetting(CheckKeys.forceReason) ?? '',
      url: await store.getSetting(CheckKeys.forceUrl) ?? '',
    );
  }

  Future<FontCatalog> fontCatalog() => storedFonts(store);

  /// The font list this phone last received. Also read where no service exists yet (start-up).
  static Future<FontCatalog> storedFonts(Store store) async =>
      FontCatalog.decode(await store.getSetting(CheckKeys.fonts));

  /// On opening the app or returning to it. One at a time: returning to the app while a check waits for
  /// the server joins that one rather than starting a second.
  Future<void> maybeRun() {
    final running = _maybeRunning;
    if (running != null) return running;
    final run = _maybeRun();
    _maybeRunning = run;
    run.whenComplete(() {
      if (identical(_maybeRunning, run)) _maybeRunning = null;
    }).ignore();
    return run;
  }

  Future<void> _maybeRun() async {
    // With an expired pass the check would only fail and burn retries; it resumes after signing in.
    if (!api.configured || auth.state != AuthState.signedIn) return;
    final today = '${TimeRules.today()}';
    // While blocked by a forced update, check on opening the app and on returning to it (the minimum may
    // have been lowered), spaced out and not down to the day's last checks.
    if (await forceUpdate() != null) {
      final at = int.tryParse(await store.getSetting(CheckKeys.lastAt) ?? '');
      // Either way round: a clock set back since must not hold the checks off for that long.
      if (at != null && (DateTime.now().millisecondsSinceEpoch - at).abs() < forcedCheckGap.inMilliseconds) return;
      final left = await checksLeftToday();
      if (left != null && left <= checksKeptForButton) return;
    } else if (await store.getSetting(CheckKeys.lastOkDay) == today) {
      return;
    }
    if (await store.getSetting(CheckKeys.failDay) == today) {
      final count = int.tryParse(await store.getSetting(CheckKeys.failCount) ?? '') ?? 0;
      final at = int.tryParse(await store.getSetting(CheckKeys.failAt) ?? '') ?? 0;
      if (count >= Timing.dailyCheckRetriesPerDay) return;
      if (DateTime.now().millisecondsSinceEpoch - at < Timing.dailyCheckRetryGap.inMilliseconds) return;
    }
    try {
      var (_, outcome) = await _check();
      // A server that has just woken up: ask again shortly rather than in two hours. Not ready uses
      // none of the day's checks; an unknown newest release uses one more, once.
      for (var i = 0; i < 2 && outcome == _Outcome.notReady; i++) {
        await Future<void>.delayed(coldStartWait);
        (_, outcome) = await _check();
      }
      if (outcome == _Outcome.latestUnknown) {
        await Future<void>.delayed(coldStartWait);
        (_, outcome) = await _check();
      }
      // Still not ready: one failure for the day's retries, not one per attempt.
      if (outcome == _Outcome.notReady) await _noteFailure(today);
    } catch (_) {
      // The failure is recorded; tried again on a later launch.
    }
  }

  /// One check (also the manual one). Returns a message for the user.
  Future<String> run() async => (await _check()).$1;

  /// One check: the message for the user, and how it went.
  Future<(String, _Outcome)> _check() async {
    if (_running) return ('正在檢查中', _Outcome.busy);
    _running = true;
    final today = '${TimeRules.today()}';
    // The account the check is sent for: a pass it brings back is that account's.
    final asking = auth.user?.sub;
    try {
      final current = await fontCatalog();
      final res = await api.check(appVersion: appVersion(), fontsVersion: current.version);
      var fontsUpdated = false;
      final fonts = res['fonts'];
      if (fonts is Map && fonts['status'] == 'updated' && fonts['content'] is Map) {
        await store.setSetting(CheckKeys.fonts, jsonEncode({'version': fonts['version'], 'content': fonts['content']}));
        fontsUpdated = true;
      }
      if (res['force_update'] == true) {
        await store.setSetting(CheckKeys.forceMin, res['min_app_version'] as String?);
        await store.setSetting(CheckKeys.forceReason, res['force_reason'] as String? ?? '');
        await store.setSetting(CheckKeys.forceUrl, res['update_url'] as String? ?? '');
      } else {
        await store.setSetting(CheckKeys.forceMin, null);
      }
      final latest = res['latest_version'];
      // Not known (GitHub unreachable, just restarted): keep what was known.
      final latestKnown = latest is String && RegExp(r'^\d+\.\d+\.\d+$').hasMatch(latest);
      if (latestKnown) await store.setSetting(CheckKeys.latestVersion, latest);
      final announcement = (res['announcement'] as String? ?? '').trim();
      await store.setSetting(CheckKeys.announcement, announcement.isEmpty ? null : announcement);
      await store.setSetting(CheckKeys.lastOkDay, today);
      await store.setSetting(CheckKeys.lastAt, '${DateTime.now().millisecondsSinceEpoch}');
      final left = res['checks_left'];
      await _noteLeft(today, left is int ? left : null);
      // A fresh pass when the old one is over 30 days old.
      final renewed = res['session_token'];
      final renewedExp = res['session_expires_at'];
      if (renewed is String && renewedExp is int) {
        // Not keeping it is no failure of the check: the old pass still works for weeks.
        try {
          await auth.renewBackendToken(renewed, renewedExp, forSub: asking);
        } catch (e) {
          AppLog.warn('check.pass_not_kept', {'type': e.runtimeType.toString()});
        }
      }
      AppLog.info('check.ok', {'fonts_updated': fontsUpdated, 'force': res['force_update'] == true});
      notifyListeners();
      final outcome = latestKnown ? _Outcome.ok : _Outcome.latestUnknown;
      final newer = await newVersion();
      final result = [
        // Not「已是最新版」when the server couldn't say: that would be a guess.
        if (newer != null)
          '有新版本 $newer 可以下載'
        else if (latestKnown)
          'App 已是最新版'
        else
          '暫時無法確認有沒有新版本',
        fontsUpdated ? '已更新字體清單' : '字體清單已是最新',
      ].join('，');
      // Every check uses one of the day's checks; saying how many remain makes a repeated
      // 「已是最新」 visibly a new answer and warns before the last one is spent.
      return (left is int ? '$result（今天還可以檢查 $left 次）' : result, outcome);
    } on ApiError catch (e) {
      AppLog.warn('check.failed', {'status': e.status, 'code': e.code});
      if (e.isDailyLimit) {
        await _noteLeft(today, 0);
        await store.setSetting(CheckKeys.failDay, today);
        await store.setSetting(CheckKeys.failCount, '${Timing.dailyCheckRetriesPerDay}');
        notifyListeners();
        return ('今天的檢查次數已經用完，明天會自動恢復', _Outcome.failed);
      }
      if (e.isNotReady) {
        // Uses none of the day's checks; maybeRun asks again shortly and counts it only if that fails too.
        return ('暫時無法檢查，請稍後再試', _Outcome.notReady);
      }
      if (e.status == 0 && e.code == 'network') {
        // Likewise for no answer at all: a server still starting up can take longer than the request may.
        return (e.message, _Outcome.notReady);
      }
      await _noteFailure(today);
      return (e.message, _Outcome.failed);
    } on NotSignedIn {
      return (auth.signedIn ? '登入已過期，請重新登入 Google 帳號' : '請先用 Google 帳號登入', _Outcome.failed);
    } catch (e, st) {
      AppLog.error('check.error', e, st);
      await _noteFailure(today);
      return ('檢查失敗，請稍後再試', _Outcome.failed);
    } finally {
      _running = false;
    }
  }

  /// Checks left today as last told by the server, or null when not known for today.
  Future<int?> checksLeftToday() async {
    if (await store.getSetting(CheckKeys.checksLeftDay) != '${TimeRules.today()}') return null;
    return int.tryParse(await store.getSetting(CheckKeys.checksLeft) ?? '');
  }

  Future<void> _noteLeft(String today, int? left) async {
    await store.setSetting(CheckKeys.checksLeft, left?.toString());
    await store.setSetting(CheckKeys.checksLeftDay, left == null ? null : today);
  }

  /// A released version newer than this one, or null. Not while a forced update is showing: that
  /// page already says to update.
  Future<String?> newVersion() async {
    final latest = await store.getSetting(CheckKeys.latestVersion);
    if (latest == null || compareVersions(appVersion(), latest) >= 0) return null;
    if (await forceUpdate() != null) return null;
    return latest;
  }

  /// A newer version the user hasn't been told about on opening the app; marks it told.
  Future<String?> takeNewVersion() async {
    final newer = await newVersion();
    if (newer == null || newer == await store.getSetting(CheckKeys.latestNotified)) return null;
    await store.setSetting(CheckKeys.latestNotified, newer);
    return newer;
  }

  /// The announcement if it hasn't been shown yet; marks it shown.
  Future<String?> takeAnnouncement() async {
    final text = await store.getSetting(CheckKeys.announcement);
    if (text == null || text == await store.getSetting(CheckKeys.announcementSeen)) return null;
    await store.setSetting(CheckKeys.announcementSeen, text);
    return text;
  }

  Future<void> _noteFailure(String today) async {
    final sameDay = await store.getSetting(CheckKeys.failDay) == today;
    final count = sameDay ? (int.tryParse(await store.getSetting(CheckKeys.failCount) ?? '') ?? 0) : 0;
    await store.setSetting(CheckKeys.failDay, today);
    await store.setSetting(CheckKeys.failCount, '${count + 1}');
    await store.setSetting(CheckKeys.failAt, '${DateTime.now().millisecondsSinceEpoch}');
  }
}
