import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../core/constants.dart';
import '../core/files.dart';
import '../core/log.dart';
import '../core/parallel.dart';
import '../core/time.dart';
import '../data/database.dart';
import '../data/store.dart';
import '../domain/diary.dart';
import '../domain/mood.dart';
import 'auth_service.dart';
import 'drive_store.dart';

abstract final class SyncKeys {
  /// 「日記與雲端同步」: '1' when on.
  static const diaries = 'sync_diaries';

  /// 「圖片與影片存到雲端」: '1' when on. Only together with [diaries]; on without it only where app 2.2.1 or
  /// earlier left it that way.
  static const media = 'sync_media';

  /// 「只在 Wi‑Fi 上傳圖片與影片」: '1' when on. Off unless the user turns it on.
  static const mediaWifiOnly = 'sync_media_wifi_only';

  /// When turning 「圖片與影片存到雲端」 off last brought a file back, until it got to the end (ms); see
  /// Timing.switchOffGoesOn.
  static const mediaSwitchingOff = 'sync_media_switching_off';

  /// The Google account (sub) the cloud data belongs to.
  static const account = 'sync_account';
  static const lastOk = 'sync_last_ok';
  static const lastError = 'sync_last_error';

  /// When the user name was last changed on this phone (ms), to compare with the cloud copy.
  static const profileUpdatedAt = 'profile_updated_at';

  /// '1' after an upgrade that added a field to diaries or moods to choose from (schema 5 and 7): the next
  /// diary sync downloads every cloud diary that is as new as the one here and not changed here, because an
  /// older app stored it without them. Set by the database migration; cleared once the sync succeeds.
  static const refetchDiaries = 'sync_refetch_diaries';

  /// The Taiwan day the cloud's images and videos were last compared with the diaries (_reconcile).
  static const reconciledDay = 'sync_reconciled_day';

  /// The user put the app's Drive folder in the trash: the id of that folder, or of a file found in the
  /// trash with it. The notice stays until that one is out of the trash (the folder taken out) or gone (the
  /// trash emptied); a pass that succeeds into a new folder says nothing about the old one.
  static const folderTrashed = 'sync_folder_trashed';

  /// Set from signing out (with the phone's data deleted) until everything is deleted (AccountWipe). No pass
  /// runs while it is there: it may be left by a deletion that failed or was cut off.
  static const wipePending = 'sign_out_wipe_pending';
}

enum SyncState { idle, running, ok, error }

/// Thrown when turning a cloud switch on or off can't proceed; the message is for the user.
class SyncProblem implements Exception {
  const SyncProblem(this.message);

  final String message;

  @override
  String toString() => message;
}

/// What only this phone has, as far as could be told before signing out ([SyncEngine.beforeSignOut]).
class LeftOnPhone {
  const LeftOnPhone({this.diaries = 0, this.files = 0, this.drafts = 0, this.unsure});

  /// Diaries with changes the cloud doesn't have.
  final int diaries;

  /// Images and videos the cloud isn't known to have.
  final int files;

  /// Writing that was never saved: drafts never sync.
  final int drafts;

  /// Why it couldn't be made sure of (the sync failed, no network); null when it could.
  final String? unsure;

  /// Everything is in the cloud.
  bool get nothing => unsure == null && diaries + files + drafts == 0;

  /// Something here that [shown] didn't count: the user agreed to lose less than this.
  bool isMoreThan(LeftOnPhone shown) => diaries > shown.diaries || files > shown.files || drafts > shown.drafts;
}

/// Something only this phone has was added after the user agreed to sign out ([SyncEngine.stoppedFor]).
class SignOutChanged implements Exception {
  const SignOutChanged();

  @override
  String toString() => '手機上的資料剛剛有變動，沒有登出。請再按一次登出';
}

/// What came of getting an image or video from the cloud.
enum Fetched {
  ok,

  /// The cloud doesn't have it: not uploaded yet by the phone it is on, or deleted in the user's Drive.
  gone,

  /// Nobody is signed in.
  signedOut,

  /// It belongs to the Drive of another Google account than the one signed in.
  otherAccount,

  /// Drive refuses until the user allows it again.
  noPermission,

  /// The phone is full.
  noRoom,

  /// It can't be had now: offline, too slow.
  unreachable,
}

/// Cloud backup. Two switches:
///
/// - **日記與雲端同步**: every diary is one file in the app's hidden Drive area (`drive.appdata`),
///   `amd_diary_<id>.json`, with appProperties u (last change, ms), d (deleted) and day, so a
///   listing alone tells what changed. The user name is `amd_profile.json`. Text and formatting stay
///   on the phone too (the phone keeps a full copy).
/// - **圖片與影片存到雲端**: images go to the visible folder 「全心日記/圖片」 as `<id>.jpg`, videos to
///   「全心日記/影片」 as `<id>.mp4`; once the cloud copy's MD5 matches, the phone's own file is given up:
///   it stays in the cache until nobody has looked at it for Timing.cacheKeep, like one downloaded to be
///   looked at (_endCached). One that nobody has looked at for that long already, as most of a library
///   when the switch is turned on, goes at once. A video's cover is an image like any other, so a diary
///   shows without downloading its videos; a video downloads when it is played.
///
/// ★ Why the second needs the first: any phone may clear files from the cloud that no diary uses
///   (_reconcile), and only a phone that has every diary can tell.
///
/// Rules: deleting leaves a tombstone so another phone can't bring a diary
/// back; nothing on the phone is deleted unless the cloud step it depends on verifiably succeeded.
/// ★ For images and videos that means asking the cloud, every time: the folder is the user's own, and
/// what the table remembers of it may have been deleted there since (_cloudCopy).
/// Two phones editing the same diary at once isn't handled yet: the newer change wins.
class SyncEngine extends ChangeNotifier {
  SyncEngine({
    required this.store,
    required this.auth,
    required CloudStore Function({required bool interactive}) cloud,
    Future<bool> Function()? onWifi,
    this._imageLimit = ImageSpec.loadTimeout,
    this._videoLimit = VideoSpec.loadTimeout,
    this._retryPause = const Duration(seconds: 2),
    this._patience = Timing.exportPatience,
    this.onLongWork,
    bool Function()? inFront,
  })  : _cloud = cloud, // ignore: prefer_initializing_formals
        _onWifi = onWifi ?? _always,
        _inFront = inFront ?? _yes;

  static Future<bool> _always() async => true;
  static bool _yes() => true;

  /// Whether the app is in front. The retry after a failure waits for that: returning to the app syncs
  /// anyway, and in the background a pass would only use the battery and the network.
  final bool Function() _inFront;

  /// Whether the phone is on Wi‑Fi now (network.dart). Only asked when
  /// 「只在 Wi‑Fi 上傳圖片與影片」 is on and there is something to upload.
  final Future<bool> Function() _onWifi;

  /// How long a download may take before it counts as "can't be had now". Tests make them shorter.
  final Duration _imageLimit, _videoLimit;

  /// The wait before a download is tried again, longer each time.
  final Duration _retryPause;

  /// How long an export goes on trying to download a file.
  final Duration _patience;

  /// Told what is going on while it takes long (many files going up or coming back); null when it is over.
  final void Function(String? text)? onLongWork;

  /// From here on it counts as long.
  static const _longFromBytes = 20 * 1024 * 1024;

  /// How many of the diaries that are newer in the cloud have arrived in this pass; null while none are on
  /// their way.
  final ValueNotifier<({int done, int total})?> arriving = ValueNotifier(null);

  /// Images and videos the last pass left on the phone because 「只在 Wi‑Fi 上傳圖片與影片」 is on
  /// and the phone wasn't on Wi‑Fi. They go up with a pass made on Wi‑Fi.
  int heldForWifi = 0;

  final Store store;
  final AuthService auth;
  final CloudStore Function({required bool interactive}) _cloud;

  static const _diaryPrefix = 'amd_diary_';
  static const _profileName = 'amd_profile.json';
  static const imageFolder = ['全心日記', '圖片'];
  static const videoFolder = ['全心日記', '影片'];

  static List<String> folderOf(MediaKind kind) => kind == MediaKind.video ? videoFolder : imageFolder;

  SyncState state = SyncState.idle;
  String? lastError;
  bool _again = false;

  /// This pass found the cloud changing under it and asked for another itself ([_againForCloud]).
  bool _cloudMoved = false;

  /// Somebody asked for a pass while this one ran (a diary saved, a switch turned): that one always runs.
  bool _askedMeanwhile = false;

  /// Passes in a row that asked for another themselves. A file that always reads as changed (broken, or
  /// written by something else) would otherwise keep the sync going round for as long as the app is open.
  int _cloudMovedRuns = 0;
  static const _cloudMovedMost = 3;

  /// Another pass, because the cloud changed while this one ran.
  void _againForCloud() {
    _again = true;
    _cloudMoved = true;
  }

  /// The Drive folders' ids as last looked up, by path: not asked again on every pass. Gone when the
  /// folder turns out to be in the trash or deleted, and with another account.
  final Map<String, String> _folders = {};

  Future<String> _folder(CloudStore cloud, List<String> path) async =>
      _folders[path.join('/')] ??= await cloud.folder(path);

  DateTime? _lastRun;
  Timer? _retry;
  int _retries = 0;
  DateTime _retryWindow = DateTime.now();

  /// A sync pass or a switch change holds the engine; only one at a time. ★ A switch change must not
  /// overlap a pass: turning 「圖片與影片存到雲端」 off brings the phone copies back while a pass (started
  /// by returning to the app, the retry timer or saving a diary) would free them again, leaving the
  /// switch off with files only in the cloud.
  bool _held = false;
  Completer<void>? _released;

  /// [stop]: for [stoppedFor]. Anyone else waits while a sign-out is stopping the engine, even if they asked
  /// first: what they would do is for an account that is going.
  Future<void> _hold({bool stop = false}) async {
    while (_held || _stopping && !stop) {
      await (_released ??= Completer<void>()).future;
    }
    _held = true;
  }

  /// Completes once no sync pass or switch change is running (including a pass queued meanwhile).
  Future<void> whenIdle() async {
    while (_held) {
      await (_released ??= Completer<void>()).future;
    }
  }

  void _release() {
    _held = false;
    final waiting = _released;
    _released = null;
    waiting?.complete();
  }

  /// Runs a switch change while holding the engine. The screen shows 「正在同步」 meanwhile, so the
  /// switches and 「現在同步」 stay disabled even on a settings page opened again.
  Future<void> _switching(Future<void> Function() change) async {
    await _hold();
    final before = state;
    state = SyncState.running;
    notifyListeners();
    try {
      await change();
    } finally {
      if (state == SyncState.running) state = before == SyncState.running ? SyncState.idle : before;
      _release();
      notifyListeners();
    }
  }

  Future<bool> _on(String key) async => await store.getSetting(key) == '1';

  Future<bool> get diariesOn => _on(SyncKeys.diaries);

  Future<bool> get mediaOn => _on(SyncKeys.media);

  // ── Switches ───────────────────────────────────────────────

  /// Turns 「日記與雲端同步」 on or off. Turning on asks for Drive access (a user tap) and binds the
  /// cloud data to the signed-in account; every diary on the phone is then uploaded once. Not off while
  /// the other switch is on.
  Future<void> setDiariesOn(bool on) async {
    if (!on) {
      if (await mediaOn) throw const SyncProblem('請先關閉「圖片與影片存到雲端」');
      await _switching(() async {
        await store.setSetting(SyncKeys.diaries, null);
        AppLog.info('sync.diaries_off');
      });
      return;
    }
    await _switching(() async {
      await _bindAccount();
      await store.markAllDirty();
      await store.setSetting(SyncKeys.diaries, '1');
      AppLog.info('sync.diaries_on');
    });
    _again = false; // the pass below covers anything asked for meanwhile
    await syncNow(interactive: true);
  }

  /// Turns 「圖片與影片存到雲端」 on or off. Turning off first downloads every image and video that is only
  /// in the cloud back to the phone, and only switches off once all of them are back (otherwise they'd
  /// be unreachable). Returns how many the cloud doesn't have any more, which nothing can bring back.
  Future<int> setMediaOn(bool on) async {
    if (on) {
      if (!await diariesOn) throw const SyncProblem('請先打開「日記與雲端同步」');
      await _switching(() async {
        await _bindAccount();
        await store.setSetting(SyncKeys.media, '1');
        await store.setSetting(SyncKeys.mediaSwitchingOff, null);
        AppLog.info('sync.media_on');
      });
      _again = false;
      await syncNow(interactive: true);
      return 0;
    }
    var missing = 0;
    try {
      await _switching(() async => missing = await _bringAllBack());
    } finally {
      // A pass asked for while switching (e.g. a diary saved meanwhile) runs now.
      if (_again) {
        _again = false;
        unawaited(syncNow());
      }
    }
    return missing;
  }

  /// Whether turning 「圖片與影片存到雲端」 off broke off a short while ago: until then nothing is freed on
  /// the phone, or the next try would start from nothing.
  Future<bool> _switchingOff() async {
    final at = int.tryParse(await store.getSetting(SyncKeys.mediaSwitchingOff) ?? '');
    if (at == null) return false;
    final since = DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(at));
    return since.abs() < Timing.switchOffGoesOn;
  }

  /// What the diaries and drafts use that isn't on the phone. ★ By what they use, not what the table lists:
  /// an image uploaded by another phone, or by this one before the app was installed again, has no row.
  Future<List<(String, MediaKind)>> _elsewhere() async => [
        for (final MapEntry(key: id, value: kind) in (await store.mediaInUse()).entries)
          if (!await store.mediaFile(id, kind).exists()) (id, kind),
      ];

  /// How many bytes turning the switch off downloads. Throws when the cloud can't be asked.
  Future<int> bytesToBringBack() async {
    final names = <String>{
      for (final (id, kind) in await _elsewhere())
        if (!await store.cachedMediaFile(id, kind).exists()) '$id.${kind.ext}',
    };
    if (names.isEmpty) return 0;
    if (!await _rightAccount()) throw const SyncProblem(_inOtherAccount);
    var sum = 0;
    for (final f in await _cloud(interactive: true).listFiles()) {
      if (!f.trashed && names.remove(f.name)) sum += f.size ?? 0;
    }
    return sum;
  }

  /// Every file back on the phone, then the switch off. Returns how many the cloud doesn't have.
  ///
  /// Without a network it stops where it is and goes on from there next time. Without room on the phone
  /// what this run brought goes again (the cloud has it) and the switch stays on: the phone would
  /// otherwise be left full.
  Future<int> _bringAllBack() async {
    final elsewhere = await _elsewhere();
    if (elsewhere.isNotEmpty && !await _rightAccount()) throw const SyncProblem(_inOtherAccount);
    final cloud = _cloud(interactive: true);
    final rows = {for (final r in await store.mediaRows()) r.id};
    final brought = <(String, MediaKind, bool cached)>[];
    var missing = 0;
    try {
      await store.recordLocalFiles();
      for (final (i, (id, kind)) in elsewhere.indexed) {
        onLongWork?.call('正在把圖片與影片下載回手機（${i + 1}／${elsewhere.length}）');
        // Copied only while it is being played (moving about in a video reads its file again); the cached
        // one then goes with the next clean-up.
        if (await store.takeFromCache(id, kind, move: !playing.contains(id))) {
          brought.add((id, kind, true));
        } else if (await _get(cloud, id, kind, store.mediaFile(id, kind))) {
          brought.add((id, kind, false));
          await store.addMedia(id, kind);
        } else {
          missing++;
          await store.markLost(id, kind);
          continue;
        }
        await store.markUnseen(id, kind);
        // Every time, not once at the start: bringing back many videos can take longer than a day.
        await store.setSetting(SyncKeys.mediaSwitchingOff, '${DateTime.now().millisecondsSinceEpoch}');
      }
      await store.setSetting(SyncKeys.media, null);
      await store.setSetting(SyncKeys.mediaSwitchingOff, null);
      AppLog.info('sync.media_off', {'missing': missing});
      return missing;
    } catch (e, st) {
      if (e is CloudError || e is SyncProblem || e is NotSignedIn || e is DriveNotAuthorized) rethrow;
      // The phone's side failed (a file or the database couldn't be written): most likely no room.
      AppLog.error('sync.media_off_failed', e, st);
      for (final (id, kind, cached) in brought) {
        if (cached) {
          // It was taken out of the cache, maybe as the last copy there is: back to where it was.
          await store.markSeen(store.mediaFile(id, kind));
          await store.giveUpOwn(id, kind);
        } else {
          await deleteIfThere(store.mediaFile(id, kind));
        }
      }
      // With room again the database can be written.
      for (final (id, _, _) in brought) {
        rows.contains(id) ? await store.setMediaLocal(id, false) : await store.deleteMediaRow(id);
      }
      await store.setSetting(SyncKeys.mediaSwitchingOff, null);
      // What an earlier, broken-off try brought back goes with the next pass.
      _again = true;
      throw const SyncProblem('下載失敗，手機的空間不足，所以沒有關閉。這次下載的檔案已經清掉，圖片與影片都還在雲端。請先騰出空間再試');
    } finally {
      onLongWork?.call(null);
    }
  }

  Future<void> _bindAccount() async {
    final user = auth.user;
    if (user == null) throw const SyncProblem('請先用 Google 帳號登入');
    // Asks for Drive access now, while the user is looking (never from a background sync).
    try {
      await auth.driveAccessToken(interactive: true);
    } on DriveNotAuthorized {
      throw const SyncProblem('需要雲端硬碟的權限才能開啟');
    }
    final previous = await store.getSetting(SyncKeys.account);
    if (previous != null && previous != user.sub && await _anyOnlyInCloud()) {
      throw const SyncProblem(_inOtherAccount);
    }
    // Another account's Drive: forget where images and videos were stored there; they upload again.
    if (previous != user.sub) {
      _folders.clear();
      await store.setSetting(SyncKeys.folderTrashed, null);
      await store.forgetMediaCloud();
      await store.forgetSynced();
      await store.setSetting(SyncKeys.reconciledDay, null);
    }
    await store.setSetting(SyncKeys.account, user.sub);
  }

  static const _inOtherAccount = '有圖片或影片只存在另一個 Google 帳號的雲端硬碟。請先登入原本的帳號，把「圖片與影片存到雲端」關掉，'
      '讓它們下載回手機（本來就關著的話，先打開再關掉）';

  /// Whether the signed-in account is the one the cloud data belongs to.
  ///
  /// ★ Asked with another account, Drive answers "not found" for every file, as if all were deleted.
  Future<bool> _rightAccount() async {
    final account = await store.getSetting(SyncKeys.account);
    return account == null || account == auth.user?.sub;
  }

  Future<bool> _anyOnlyInCloud() async {
    final rows = {for (final r in await store.mediaRows()) r.id: r};
    for (final MapEntry(key: id, value: kind) in (await store.mediaInUse()).entries) {
      final row = rows[id];
      // A row that names no place in the cloud: never uploaded, or lost (Store.markLost). No row at all:
      // uploaded by another phone, or by this one before the app was installed again.
      if (row != null && row.cloudFileId == null) continue;
      if (!await store.mediaFile(id, kind).exists()) return true;
    }
    return false;
  }

  // ── Running ────────────────────────────────────────────────

  /// On opening the app or returning to it: at most once a minute.
  Future<void> maybeSync() async {
    final last = _lastRun;
    if (last != null && DateTime.now().difference(last) < Timing.syncMinInterval) return;
    await syncNow();
  }

  /// One sync pass. Never shows a Google screen unless [interactive] (a user tap).
  Future<void> syncNow({bool interactive = false}) async {
    // A sign-out is stopping the engine (stoppedFor): no pass, not even one asked for meanwhile.
    if (_stopping) return;
    // Taken before the first await, so two callers can't both start a pass.
    if (_held) {
      _again = true;
      _askedMeanwhile = true;
      return;
    }
    _held = true;
    _cloudMoved = false;
    _askedMeanwhile = false;
    _inTrash.clear();
    try {
      // ★ Before anything: what is left of a sign-out's deletion goes first (AccountWipe.finishIfCut).
      if (await store.getSetting(SyncKeys.wipePending) != null) {
        AppLog.warn('sync.wipe_pending');
        return;
      }
      final diaries = await diariesOn, media = await mediaOn;
      final user = auth.user;
      if (user == null) return;
      if (!diaries && !media) {
        _lastRun = DateTime.now();
        // Nothing syncs, but what is in the cache ends all the same.
        if (await _rightAccount()) await _endCached();
        return;
      }
      if (await store.getSetting(SyncKeys.account) != user.sub) {
        await _fail('目前登入的帳號跟雲端同步的帳號不同。請換回原本的帳號，或把雲端同步關掉再打開，改用這個帳號。');
        return;
      }
      state = SyncState.running;
      _lastRun = DateTime.now();
      notifyListeners();
      try {
        final cloud = _cloud(interactive: interactive);
        // Without the diaries synced (see SyncKeys.media) this phone can't tell what the others use.
        var known = const _Known(all: false);
        try {
          if (diaries) known = await _syncDiaries(cloud);
        } finally {
          // Whatever stops the diaries or the uploads (a full Drive, say) must not keep these from ending.
          await _endCached();
        }
        await _lookAtTrashedFolder(cloud);
        if (media) await _syncMedia(cloud, free: !await _switchingOff());
        if (known.all || !diaries) await _reconcile(cloud, known, media: media, now: interactive);
        state = SyncState.ok;
        lastError = null;
        _okPasses++;
        // Not while the cloud keeps changing under the passes: the retries are what is left then, and
        // their limit must hold (see the end of syncNow).
        if (!_cloudMoved) {
          _retries = 0;
          // A retry still waiting has nothing left to do.
          _retry?.cancel();
          _retry = null;
        }
        await store.setSetting(SyncKeys.lastOk, '${DateTime.now().millisecondsSinceEpoch}');
        await store.setSetting(SyncKeys.lastError, null);
        AppLog.info('sync.ok');
      } on DriveNotAuthorized {
        await _fail('需要雲端硬碟的權限，請到 App 設定按「現在同步」');
      } on NotSignedIn {
        await _fail('請先用 Google 帳號登入');
      } on CloudError catch (e) {
        await _fail(e.message);
        _scheduleRetry();
      } catch (e, st) {
        AppLog.error('sync.error', e, st);
        await _fail('同步沒有成功，稍後會自動重試');
        _scheduleRetry();
      } finally {
        if (state == SyncState.running) state = SyncState.error;
      }
    } finally {
      _release();
      notifyListeners();
    }
    if (!_again) {
      _cloudMovedRuns = 0;
      return;
    }
    if (!_cloudMoved || _askedMeanwhile) {
      _cloudMovedRuns = 0;
    } else if (++_cloudMovedRuns > _cloudMovedMost) {
      // Not at once again: the retry, a later return to the app or the next change will.
      _again = false;
      _cloudMovedRuns = 0;
      AppLog.warn('sync.again_stopped');
      _scheduleRetry();
      return;
    }
    _again = false;
    await syncNow();
  }

  Future<void> _fail(String message) async {
    state = SyncState.error;
    lastError = message;
    AppLog.warn('sync.failed');
    notifyListeners();
    // Waited for: the pass isn't over until what it says is stored.
    try {
      await store.setSetting(SyncKeys.lastError, message);
    } catch (e) {
      AppLog.warn('sync.error_not_stored', {'type': e.runtimeType.toString()});
    }
  }

  /// A sync pass or a switch change is running.
  bool get busy => _held;

  /// Passes that ended well: how [beforeSignOut] knows its own pass ran to the end, not only that the state
  /// says ok from an earlier one.
  int _okPasses = 0;

  /// Goes up as a sign-out starts and as it ends ([stoppedFor]). A download for showing an image runs outside
  /// the passes, so it isn't waited for: one that started under the account signed out doesn't put its file
  /// in the cache once this has changed ([_transfer]).
  int _generation = 0;

  /// While [stoppedFor] runs: no download for showing starts.
  bool _stopping = false;

  /// Tests: how long after a failure the retry waits.
  @visibleForTesting
  Duration retryInterval = Timing.syncRetryInterval;

  /// Tests: as if the last pass was long ago, so [maybeSync] (returning to the app) runs one.
  @visibleForTesting
  void debugForgetLastRun() => _lastRun = null;

  /// Tests: a retry is waiting.
  @visibleForTesting
  bool get retryWaiting => _retry?.isActive ?? false;

  // ── Signing out (account_wipe.dart) ────────────────────────

  /// Before signing out with 「日記與雲端同步」 on: one pass now (the user is looking, so Google may ask for
  /// access), then what only this phone has. Nothing in the cloud or here is changed by the counting.
  ///
  /// ★ A file the phone keeps only a cached copy of counts unless the cloud's copy is this very one (its
  ///   MD5): the table saying that the cloud has it is no proof (the user may have deleted it there).
  Future<LeftOnPhone> beforeSignOut() async {
    // A pass of its own (interactive), not merged into one that was running: syncNow takes the engine
    // before its first await, so nothing can take it between the look and the call.
    final passes = _okPasses;
    while (true) {
      await whenIdle();
      if (_held) continue;
      await syncNow(interactive: true);
      break;
    }
    await _hold();
    try {
      // How the last pass ended, ours or one that ran right after it. ★ Only a pass that ran to the end
      //   counts: one that stopped early (another account, a sign-out pending) leaves an older ok behind.
      var unsure = state == SyncState.ok && _okPasses > passes ? null : (lastError ?? '同步沒有成功');
      final here = await _leftHere();
      var files = here.files;
      final cached = await store.cachedMediaInUse();
      if (unsure != null) {
        files += cached.length;
      } else {
        final cloud = _cloud(interactive: false);
        for (final (id, kind) in cached) {
          try {
            if (!await _sameInCloud(cloud, id, kind, store.cachedMediaFile(id, kind))) files++;
          } on FileSystemException {
            // Gone from the cache meanwhile: the cloud is all there is of it now, whatever happens here.
          } catch (e) {
            files++;
            unsure ??= e is CloudError ? e.message : '沒辦法確認圖片與影片都在雲端';
          }
        }
      }
      AppLog.info('sync.before_sign_out',
          {'diaries': here.diaries, 'files': files, 'drafts': here.drafts, 'unsure': unsure != null});
      return LeftOnPhone(diaries: here.diaries, files: files, drafts: here.drafts, unsure: unsure);
    } finally {
      _release();
    }
  }

  /// What only this phone has by its own records, without asking the cloud: unsent changes, drafts, and
  /// the phone's own files ([Store.ownMediaToKeep]).
  Future<LeftOnPhone> _leftHere() async {
    final unsent = await store.notSentToCloud();
    return LeftOnPhone(
        diaries: unsent.diaries, drafts: unsent.drafts, files: (await store.ownMediaToKeep()).length);
  }

  /// Runs [work] (signing out, then deleting this phone's data) with the sync stopped: a pass or a switch
  /// change under way is waited for, the retry is called off, and nothing starts until [work] is over (a
  /// pass asked for meanwhile, by returning to the app, Wi‑Fi or the retry, does nothing). Afterwards the
  /// engine knows nothing of the account any more.
  ///
  /// [shown]: what the user was told would be lost. Something more of it here now (a diary saved meanwhile)
  /// stops it before [work] with [SignOutChanged].
  Future<T> stoppedFor<T>(Future<T> Function() work, {LeftOnPhone? shown}) async {
    // ★ Everything stopped at once, before waiting for a pass under way: while it is waited for, no other
    //   pass may follow it, no switch change get in first, no retry fire, and no download start.
    if (_stopping) throw StateError('already stopped');
    _stopping = true;
    _generation++;
    _retry?.cancel();
    _retry = null;
    await _hold(stop: true);
    try {
      if (shown != null && (await _leftHere()).isMoreThan(shown)) throw const SignOutChanged();
      return await work();
    } finally {
      _forgetAccount();
      _generation++;
      _stopping = false;
      _release();
      notifyListeners();
    }
  }

  /// What the engine remembers of the account and its cloud.
  void _forgetAccount() {
    _retry?.cancel();
    _retry = null;
    _retries = 0;
    _again = false;
    _cloudMoved = false;
    _askedMeanwhile = false;
    _cloudMovedRuns = 0;
    _folders.clear();
    _inTrash.clear();
    _lastRun = null;
    heldForWifi = 0;
    notHad.clear();
    arriving.value = null;
    state = SyncState.idle;
    lastError = null;
  }

  /// Every 5 minutes after a failure, at most 10 times per half day, while the app is open.
  void _scheduleRetry() {
    if (DateTime.now().difference(_retryWindow) > const Duration(hours: 12)) {
      _retryWindow = DateTime.now();
      _retries = 0;
    }
    if (_retries >= Timing.syncRetriesPerHalfDay || (_retry?.isActive ?? false)) return;
    _retries++;
    _retry = Timer(retryInterval, () {
      if (_inFront()) unawaited(syncNow());
    });
  }

  @override
  void dispose() {
    _retry?.cancel();
    super.dispose();
  }

  // ── Diaries ────────────────────────────────────────────────

  static Map<String, Object?> _encode(DiaryRow r) => {
        'v': 1,
        'id': r.id,
        'day': r.day,
        'title': r.title,
        'body': r.body,
        // Added later in format 1: older app versions ignore it.
        if (r.mood != null) 'mood': r.mood,
        'created_at': r.createdAt,
        'updated_at': r.updatedAt,
        'deleted': r.deleted,
      };

  static DiaryRow? _decode(Map<String, Object?> m) {
    if (m['v'] != 1 || m['id'] is! String || m['day'] is! String || m['updated_at'] is! int) return null;
    final body = m['body'] is String ? m['body'] as String : DiaryBody.empty;
    return DiaryRow(
      id: m['id'] as String,
      day: m['day'] as String,
      title: m['title'] is String ? m['title'] as String : '',
      body: body,
      bodyPlain: DiaryBody.plainText(body),
      mood: Mood.tryParse(m['mood'])?.code,
      createdAt: m['created_at'] is int ? m['created_at'] as int : m['updated_at'] as int,
      updatedAt: m['updated_at'] as int,
      deleted: m['deleted'] == true,
      dirty: false,
    );
  }

  static Map<String, String> _props(DiaryRow r) => {'u': '${r.updatedAt}', 'd': r.deleted ? '1' : '0', 'day': r.day};

  Future<_Known> _syncDiaries(CloudStore cloud) async {
    final files = await cloud.listAppData('amd_');
    final cloudDiaries = <String, CloudFile>{};
    CloudFile? profile;
    for (final f in files) {
      if (f.name == _profileName) profile = _newer(profile, f);
      if (f.name.startsWith(_diaryPrefix) && f.name.endsWith('.json')) {
        final id = f.name.substring(_diaryPrefix.length, f.name.length - 5);
        cloudDiaries[id] = _newer(cloudDiaries[id], f);
      }
    }
    // The files no phone reads any more (see _newer).
    final doubles = [
      for (final f in files)
        if (!identical(f, profile) && !cloudDiaries.values.any((kept) => identical(kept, f)) &&
            (f.name == _profileName || f.name.startsWith(_diaryPrefix) && f.name.endsWith('.json')))
          f,
    ];
    final local = {for (final r in await store.allDiaryRows()) r.id: r};
    final refetch = await store.getSetting(SyncKeys.refetchDiaries) == '1';
    var down = 0, up = 0, skipped = 0, all = true;
    final elsewhere = <String>{};

    // Cloud → phone: anything newer in the cloud than here.
    bool isNews(MapEntry<String, CloudFile> e) {
      final cloudU = int.tryParse(e.value.props['u'] ?? '') ?? 0;
      final mine = local[e.key];
      if (mine == null) return true;
      // Same version: nothing to do, except once after an upgrade (see SyncKeys.refetchDiaries). A
      // diary changed here is never replaced; it goes up below.
      return mine.updatedAt == cloudU ? refetch && !mine.dirty : mine.updatedAt < cloudU;
    }

    Future<void> take(MapEntry<String, CloudFile> e) async {
      final raw = await cloud.readAppData(e.value.id);
      final remote = _decode((jsonDecode(utf8.decode(raw)) as Map).cast<String, Object?>());
      if (remote == null) {
        // From a newer version of the app.
        all = false;
        return;
      }
      switch (await store.applyRemote(remote)) {
        case Applied.done:
          down++;
        case Applied.changedHere:
          all = false;
          _againForCloud();
        case Applied.dayTaken:
          skipped++;
          elsewhere.addAll(DiaryBody.mediaIds(remote.body));
          AppLog.warn('sync.day_taken');
      }
    }

    final news = cloudDiaries.entries.where(isNews).toList();
    try {
      for (final (i, e) in news.indexed) {
        arriving.value = (done: i, total: news.length);
        await take(e);
      }
    } finally {
      arriving.value = null;
    }

    // Phone → cloud: changed here and newer than the cloud copy.
    for (final id in [for (final r in await store.allDiaryRows()) if (r.dirty) r.id]) {
      final existing = cloudDiaries[id];
      final r = await store.takeForUpload(id);
      // Asked once more right before overwriting: another phone may have sent its version meanwhile.
      final now = existing == null ? null : await cloud.metadata(existing.id);
      if ((int.tryParse(now?.props['u'] ?? '') ?? -1) > r.updatedAt) {
        all = false;
        // Not when it was newer from the start and couldn't be taken above: it would never end.
        if (now!.props['u'] != existing!.props['u']) _againForCloud();
        continue;
      }
      final bytes = Uint8List.fromList(utf8.encode(jsonEncode(_encode(r))));
      final props = _props(r);
      if (now == null) {
        await cloud.createAppData('$_diaryPrefix${r.id}.json', bytes, props: props);
      } else {
        await cloud.updateAppData(now.id, bytes, props: props);
        // ★ Drive can't make a write wait for the version read just before: another phone may have written
        //   between the two. When that write came after this one, the cloud has its version, not this one;
        //   this one is not taken as sent, so the next pass settles it by the newer change: brings that one
        //   in, or sends this one again. Not covered: the other phone wrote and looked again before this
        //   write, all between this phone's check and its write. Then this write replaces it unseen. The look
        //   narrows the window, no more.
        final after = await cloud.metadata(now.id);
        if (after == null || props.entries.any((e) => after.props[e.key] != e.value)) {
          all = false;
          _againForCloud();
          continue;
        }
      }
      await store.markClean(r.id, r.updatedAt);
      up++;
    }
    await store.noteAllSynced();
    await _syncProfile(cloud, profile);
    await _dropDoubles(cloud, doubles);
    if (refetch) await store.deleteSetting(SyncKeys.refetchDiaries);
    AppLog.info('sync.diaries', {'down': down, 'up': up, 'skipped': skipped, if (refetch) 'refetch': true});
    return _Known(all: all, elsewhere: elsewhere);
  }

  /// Of two files of the same name (two phones sent it as new at the same moment): the one with the newer
  /// change, so every phone reads, and writes to, the same one whatever order Drive lists them in. The
  /// other one holds the change that lost (newer wins), and goes at the end of the pass ([_dropDoubles]).
  static CloudFile _newer(CloudFile? had, CloudFile f) {
    if (had == null) return f;
    int at(CloudFile x) => int.tryParse(x.props['u'] ?? '') ?? -1;
    final d = at(f) - at(had);
    if (d != 0) return d > 0 ? f : had;
    // The same time: any rule all phones share.
    return f.id.compareTo(had.id) > 0 ? f : had;
  }

  /// Deletes the files that lost to another of the same name ([_newer]). Nothing reads them, and a diary
  /// deleted since must not keep its text there (the tombstone went to the other one).
  ///
  /// Asked again right before each goes: one written since the listing (a phone that hadn't seen the other
  /// yet) is left for the next pass to judge. Best effort: one that can't go now is tried again next time.
  Future<void> _dropDoubles(CloudStore cloud, List<CloudFile> doubles) async {
    for (final f in doubles) {
      try {
        final now = await cloud.metadata(f.id);
        if (now == null || now.props['u'] != f.props['u']) continue;
        await cloud.delete(f.id);
        // The change in it lost to the other file's (newer wins): a trace, never the text.
        AppLog.warn('sync.double_dropped', {'profile': f.name == _profileName});
      } on CloudError catch (e) {
        if (e.kind == 'network') rethrow;
        AppLog.warn('sync.double_not_dropped', {'kind': e.kind});
      }
    }
  }

  /// The user name (synced with the diaries). The newer change wins.
  ///
  /// ★ A name saved on this phone while the file comes down or goes up must not be lost: what comes down
  ///   is only written when the name's time here is still the one read at the start, and what went up
  ///   only counts as sent when it is.
  Future<void> _syncProfile(CloudStore cloud, CloudFile? profile) async {
    final name = await store.getSetting(Keys.userName);
    final mineAtText = await store.getSetting(SyncKeys.profileUpdatedAt);
    final mineAt = int.tryParse(mineAtText ?? '') ?? 0;
    final cloudAt = int.tryParse(profile?.props['u'] ?? '') ?? -1;
    if (profile != null && cloudAt > mineAt) {
      final m = (jsonDecode(utf8.decode(await cloud.readAppData(profile.id))) as Map).cast<String, Object?>();
      final cloudName = m['user_name'];
      if (cloudName is String && cloudName.trim().isNotEmpty) {
        final taken = await store.db.transaction(() async {
          if (await store.getSetting(SyncKeys.profileUpdatedAt) != mineAtText) return false;
          await store.setSetting(Keys.userName, cloudName);
          await store.setSetting(SyncKeys.profileUpdatedAt, '$cloudAt');
          return true;
        });
        // Saved here meanwhile: that one is newer, and goes up with the next pass.
        if (!taken) _again = true;
      }
    } else if (name != null && (profile == null || cloudAt < mineAt)) {
      final at = mineAt == 0 ? TimeRules.nowMs() : mineAt;
      final bytes = Uint8List.fromList(utf8.encode(jsonEncode({'v': 1, 'user_name': name})));
      if (profile == null) {
        await cloud.createAppData(_profileName, bytes, props: {'u': '$at'});
      } else {
        await cloud.updateAppData(profile.id, bytes, props: {'u': '$at'});
      }
      final sent = await store.db.transaction(() async {
        if (await store.getSetting(SyncKeys.profileUpdatedAt) != mineAtText) return false;
        await store.setSetting(SyncKeys.profileUpdatedAt, '$at');
        return true;
      });
      if (!sent) _again = true;
    }
  }

  // ── Images and videos ──────────────────────────────────────

  /// The cloud's copy of an image or video as it is now: the one the table names or, when that is gone
  /// or in the trash, or the table names none (another phone uploaded it), the one with its name. null
  /// when there is none.
  Future<CloudFile?> _cloudCopy(CloudStore cloud, String id, MediaKind kind) async {
    final known = (await store.mediaRow(id))?.cloudFileId;
    if (known != null) {
      final copy = await cloud.metadata(known);
      if (copy != null && !copy.trashed) return copy;
    }
    final named = await cloud.findByName('$id.${kind.ext}');
    if (named != null && known != null) await store.setMediaCloud(id, fileId: named.id, md5: named.md5);
    return named;
  }

  /// Whether the cloud has [file] itself: a copy that tells its MD5, and the same one.
  Future<bool> _sameInCloud(CloudStore cloud, String id, MediaKind kind, File file) async {
    final copy = await _cloudCopy(cloud, id, kind);
    return copy != null && copy.md5 != null && copy.md5 == await _md5Of(file);
  }

  /// Ends the cached files nobody has looked at for a while (Store.dueCached), all of them. Never throws:
  /// what can't be settled now is asked about again with the next pass.
  ///
  /// ★ One that a diary uses goes only when the cloud has it. Otherwise it is the last copy there is
  ///   (the user deleted the cloud's; and up to 2.1.0 the app freed the phone's file without asking), so
  ///   it becomes the phone's own again and uploads like a new one.
  Future<void> _endCached() async {
    try {
      await _endDue(_cloud(interactive: false));
    } catch (e) {
      AppLog.warn('sync.cached_not_ended', {'type': e.runtimeType.toString()});
    }
  }

  Future<void> _endDue(CloudStore cloud) async {
    final due = await store.dueCached();
    if (due.isEmpty) return;
    final used = await store.mediaInUse();
    var kept = 0;
    await together(due, imageUploadsAtOnce, (file) async {
      final (id, kind) = file;
      try {
        // ★ The cloud's copy must be this one, as when the phone's own goes (_freeLocal): a copy of the same
        //   name that is another file, or tells no MD5, would leave no copy of this one anywhere.
        final needless = !used.containsKey(id) || await _sameInCloud(cloud, id, kind, store.cachedMediaFile(id, kind));
        // Looked at only now: asking took a while, and it may have been opened meanwhile.
        if (playing.contains(id) || !await store.isDue(id, kind)) return;
        if (needless) {
          await store.dropCached(id, kind);
        } else if (await store.takeFromCache(id, kind, move: true)) {
          kept++;
        }
      } on FileSystemException catch (e) {
        // No room for it, or Android cleared the folder just now. It stays where it is for a later pass.
        AppLog.warn('sync.last_copy_stays_cached', {'type': e.runtimeType.toString()});
      } on CloudError catch (e) {
        if (e.kind == 'network') rethrow;
        // The cloud had no answer about this one: the others needn't wait for it.
        AppLog.warn('sync.one_not_ended', {'kind': e.kind});
      }
    });
    AppLog.info('sync.cached_ended', {'n': due.length, 'last_copies': kept});
  }

  /// [free]: whether the phone's copy goes once the cloud has the file (not while the switch is being
  /// turned off, see [_switchingOff]).
  Future<void> _syncMedia(CloudStore cloud, {required bool free}) async {
    await store.recordLocalFiles();
    // 「全心日記/圖片」 has always been created by the first pass. 「全心日記/影片」 is only created once
    // there is a video to put in it, so a user without videos gets no empty folder.
    await _folder(cloud, imageFolder);
    final used = await store.usedMediaIds();
    final uploaded = {for (final k in MediaKind.values) k: 0};
    final toUpload = {for (final k in MediaKind.values) k: <MediaRow>[]};
    final toFree = <MediaRow>[];
    for (final row in await store.mediaRows()) {
      final kind = MediaKind.of(row.kind);
      final inDiary = used.diaries.contains(row.id);
      final inDraft = used.drafts.contains(row.id);
      if (row.cloudFileId == null && row.hasLocal && inDiary) {
        toUpload[kind]!.add(row);
      } else if (row.cloudFileId != null && row.hasLocal && inDiary && !inDraft) {
        // In the cloud already, and still on the phone: switched off and on again, the app closed
        // before the phone's copy was deleted, a video that was being played then, or the cloud told no
        // MD5 that is this file's.
        if (free) toFree.add(row);
      }
    }
    await together(toFree, imageUploadsAtOnce, (row) async {
      try {
        if (!await _freeIfInCloud(cloud, row)) toUpload[MediaKind.of(row.kind)]!.add(row);
      } on CloudError catch (e) {
        if (e.kind == 'network') rethrow;
        // No answer about this one: it stays on the phone, and keeps nothing from being uploaded.
        AppLog.warn('sync.media_not_freed', {'kind': e.kind});
      }
    });
    // Uploads last, images several at a time: an image is a few hundred KB, so one after another
    // most of the time goes to waiting for Drive's answers, not to sending. A video goes alone: it
    // is large, and each one in flight holds a piece of it in memory (DriveStore.uploadChunkSize).
    // Only uploads are held back for Wi‑Fi. Everything above went ahead, and so do downloads: they
    // are what the user is looking at.
    final waiting = toUpload.values.fold(0, (n, rows) => n + rows.length);
    final hold = waiting > 0 && await _on(SyncKeys.mediaWifiOnly) && !await _onWifi();
    heldForWifi = hold ? waiting : 0;
    if (hold) AppLog.info('sync.media_held_for_wifi', {'n': waiting});
    final long = !hold && await _isLong(toUpload);
    var gone = 0;
    void tell() {
      if (long) onLongWork?.call('正在上傳圖片與影片（$gone／$waiting）');
    }

    tell();
    try {
      for (final kind in MediaKind.values) {
        final rows = toUpload[kind]!;
        if (rows.isEmpty || hold) continue;
        await together(rows, kind == MediaKind.image ? imageUploadsAtOnce : 1, (row) async {
          try {
            if (await _upload(cloud, row, free: free)) uploaded[kind] = uploaded[kind]! + 1;
            gone++;
            tell();
          } catch (_) {
            // Its diary was deleted just now, and the file with it: there is nothing to upload any more.
            if (await store.mediaFile(row.id, kind).exists()) rethrow;
          }
        });
      }
    } finally {
      if (long) onLongWork?.call(null);
    }
    AppLog.info('sync.media',
        {'up': uploaded[MediaKind.image], 'up_videos': uploaded[MediaKind.video]});
  }

  Future<bool> _isLong(Map<MediaKind, List<MediaRow>> files) async {
    var sum = 0;
    for (final MapEntry(key: kind, value: rows) in files.entries) {
      for (final row in rows) {
        try {
          sum += await store.mediaFile(row.id, kind).length();
        } on FileSystemException {
          // Deleted meanwhile.
        }
        if (sum >= _longFromBytes) return true;
      }
    }
    return false;
  }

  /// How many images go up at the same time.
  static const imageUploadsAtOnce = 4;

  /// The file's MD5, read in pieces: a video is tens of megabytes.
  static Future<String> _md5Of(File file) async => (await md5.bind(file.openRead()).first).toString();

  /// Uploads the phone's copy, then frees it. false when there was nothing to upload or the upload
  /// was thrown away.
  Future<bool> _upload(CloudStore cloud, MediaRow row, {required bool free}) async {
    final kind = MediaKind.of(row.kind);
    final file = store.mediaFile(row.id, kind);
    if (!await file.exists()) return false;
    final md5Local = await _md5Of(file);
    if (row.cloudFileId == null && await diariesOn) {
      // The cloud may have it already: another phone's, or this one's from before the app was installed
      // again, brought back by turning the switch off. It isn't uploaded a second time. (With the diaries
      // not synced, a diary deleted on one phone stays on the other: each has its own copy.)
      final there = await _cloudCopy(cloud, row.id, kind);
      if (there != null && there.md5 == md5Local) {
        await store.setMediaCloud(row.id, fileId: there.id, md5: there.md5);
        await store.noteSynced([row.id]);
        if (free) await _freeLocal(row.id, kind, there.md5);
        return false;
      }
    }
    // ★ Its diary may have been saved after the diaries went up, and may lose the image again before they do
    //   next time: no synced diary would ever have had it, and nobody would clear it from the cloud. Noted
    //   before it goes: the cloud may get it without this phone hearing so.
    if (await diariesOn) await store.noteSynced([row.id]);
    final uploaded = await _uploadInto(cloud, kind, '${row.id}.${kind.ext}', file);
    if (uploaded.md5 != null && uploaded.md5 != md5Local) {
      // Corrupted on the way (or the file changed while uploading): remove the bad copy, keep ours,
      // try again next time.
      AppLog.warn('sync.media_md5_mismatch', {'kind': kind.code});
      await cloud.delete(uploaded.id);
      return false;
    }
    if (!await store.setMediaCloud(row.id, fileId: uploaded.id, md5: uploaded.md5)) {
      // Its diary was deleted while it was going up, and the phone's file and row with it: nothing would
      // ever delete this copy.
      await cloud.delete(uploaded.id);
      return false;
    }
    if (free) await _freeLocal(row.id, kind, uploaded.md5);
    return true;
  }

  /// Uploads [file] into its folder.
  ///
  /// - The folder deleted for good since it was looked up: looked up (and made) again, and the file goes
  ///   there, once, in this same pass. There is nothing left to take back then.
  /// - The folder in the trash (what is put into it goes there too): the pass stops and the user is told to
  ///   take it out, since the images and videos are only there now. No new folder in this pass: whether to
  ///   take it back is theirs. The next pass looks the folder up again, as all-know-note does.
  Future<CloudFile> _uploadInto(CloudStore cloud, MediaKind kind, String name, File file) async {
    final path = folderOf(kind), key = path.join('/');
    for (var again = false;; again = true) {
      // Found in the trash by an upload alongside: none goes into a new folder in this pass.
      if (_inTrash.contains(key)) throw const CloudError('folder_trashed', _folderTrashed);
      final folder = await _folder(cloud, path);
      // Forgotten only while it is still the one looked up: an upload alongside may have found the new one.
      void forget() {
        if (_folders[key] == folder) _folders.remove(key);
      }

      final CloudFile uploaded;
      try {
        uploaded = await cloud.upload(folder, name, file, kind.mime);
      } on CloudError catch (e) {
        if (e.kind != 'not_found') rethrow;
        forget();
        AppLog.warn('sync.folder_gone', {'again': again});
        if (again) rethrow;
        continue;
      }
      if (!uploaded.trashed) return uploaded;
      forget();
      _inTrash.add(key);
      AppLog.warn('sync.folder_trashed');
      // Told until the user takes the folder out or empties the trash: only they decide about what is in it.
      // The folder itself is what is asked about later: the copy that showed it is deleted just below.
      await store.setSetting(SyncKeys.folderTrashed, folder);
      // The copy that went into the trash with the folder: just made here, and no one else's.
      try {
        await cloud.delete(uploaded.id);
      } on CloudError catch (e) {
        if (e.kind == 'network') rethrow;
      }
      throw const CloudError('folder_trashed', _folderTrashed);
    }
  }

  /// The folders (by path) an upload of this pass found in the trash.
  final Set<String> _inTrash = {};

  static const _folderTrashed = '雲端硬碟的「全心日記」資料夾在垃圾桶裡，圖片與影片只剩那裡的一份。請到雲端硬碟的垃圾桶把它還原';

  /// What the settings page says while [SyncKeys.folderTrashed] is set.
  static const folderTrashedNotice = _folderTrashed;

  /// Asks about what showed the folder in the trash: out of the trash, or gone with an emptied trash, and
  /// the notice goes. Not reachable now: it stays for a later pass.
  Future<void> _lookAtTrashedFolder(CloudStore cloud) async {
    final id = await store.getSetting(SyncKeys.folderTrashed);
    if (id == null) return;
    try {
      final now = await cloud.metadata(id);
      if (now == null || !now.trashed) await store.setSetting(SyncKeys.folderTrashed, null);
    } on CloudError catch (e) {
      if (e.kind == 'network') rethrow;
    }
  }

  /// Frees a file that the table says is in the cloud. false when the cloud doesn't have it any more;
  /// then it uploads again.
  Future<bool> _freeIfInCloud(CloudStore cloud, MediaRow row) async {
    final kind = MediaKind.of(row.kind);
    if (!await store.mediaFile(row.id, kind).exists()) {
      await store.setMediaLocal(row.id, false);
      return true;
    }
    final copy = await _cloudCopy(cloud, row.id, kind);
    if (copy == null) {
      AppLog.warn('sync.media_gone_from_cloud', {'kind': kind.code});
      await store.forgetMediaCloud(row.id);
      return false;
    }
    return _freeLocal(row.id, kind, copy.md5);
  }

  /// Gives up the phone's own file (Store.giveUpOwn), and only when [cloudMd5] — what the cloud itself
  /// just reported for its copy — is this file's.
  ///
  /// ★ The cloud's copy is the only one from here on. Nothing reported means nothing was checked: the
  ///   phone's copy stays, and the next pass asks again (_freeIfInCloud).
  ///
  /// false when the cloud's copy turned out to be another file: then the phone's is to go up.
  Future<bool> _freeLocal(String id, MediaKind kind, String? cloudMd5) async {
    final file = store.mediaFile(id, kind);
    if (!await file.exists()) {
      await store.setMediaLocal(id, false);
      return true;
    }
    if (cloudMd5 == null) {
      AppLog.warn('sync.media_kept', {'kind': kind.code, 'checked': false});
      return true;
    }
    if (await _md5Of(file) != cloudMd5) {
      // The cloud's file is another one (one of the same name, or damaged): the phone's goes up again, as
      // when a cached one is found so (_endDue). Kept until then.
      AppLog.warn('sync.media_kept', {'kind': kind.code, 'checked': true});
      await store.forgetMediaCloud(id);
      return false;
    }
    // Moving about in a video reads its file again. It goes with a later pass.
    if (playing.contains(id)) return true;
    await store.giveUpOwn(id, kind);
    return true;
  }

  // ── In step with the diaries ───────────────────────────────

  /// Once a day, and whenever the user asks for a sync ([now]): compares the images and videos in the user's
  /// Drive with what the diaries use, whichever phone uploaded them.
  ///
  /// - Seen in a synced diary before, used by nothing now, and there for [Timing.cloudUnusedKeep]: into
  ///   Drive's trash, where it can still be got back for 30 days. A newer one may belong to a diary
  ///   another phone hasn't sent yet. Only once, whichever phone did it (clearedMark): one that the user
  ///   takes out of the trash is left to them. ★ Never one this phone hasn't seen in a synced diary: a phone whose
  ///   diaries aren't synced may be using it (Store.syncedMedia). And none at all without knowing every
  ///   diary ([known]).
  /// - Used, but in the trash: taken out again.
  /// - Used, and nowhere in the cloud: uploads again when this phone has it.
  ///
  /// Drafts count as using, and so do diaries whose day is taken here. Other files are left alone.
  Future<void> _reconcile(CloudStore cloud, _Known known, {required bool media, required bool now}) async {
    final today = '${TimeRules.today()}';
    if (!now && await store.getSetting(SyncKeys.reconciledDay) == today) return;
    // ★ The files first, then what is in use: a file that came after this list isn't judged.
    final live = <(String, CloudFile)>[], trashed = <String, CloudFile>{};
    for (final f in await cloud.listFiles()) {
      final id = _idIn(f.name);
      if (id == null) continue;
      f.trashed ? trashed[id] = f : live.add((id, f));
    }
    final used = await store.mediaInUse();
    final seen = known.all ? await store.syncedMedia() : const <String, int?>{};
    final before = DateTime.now().subtract(Timing.cloudUnusedKeep);
    var cleared = 0, restored = 0, again = 0, folderTrashed = false;

    /// Runs [change] on one file. One that the cloud refuses keeps nothing else from being settled.
    Future<bool> change(Future<void> Function() change) async {
      try {
        await change();
        return true;
      } on CloudError catch (e) {
        if (e.kind == 'network') rethrow;
        AppLog.warn('sync.one_not_settled', {'kind': e.kind});
        return false;
      }
    }

    final there = <String>{};
    for (final (id, f) in live) {
      final marked = f.props.containsKey(clearedMark);
      if (marked && used.containsKey(id)) {
        // In use again: once nothing uses it any more it is to go like any other.
        await change(() => cloud.setTrashed(f.id, false));
      }
      // Marked and here all the same: the user took it out of the trash, and means to keep it.
      if (marked || !seen.containsKey(id) || used.containsKey(id) || known.elsewhere.contains(id) ||
          f.createdAt == null || f.createdAt!.isAfter(before) || !await change(() => cloud.setTrashed(f.id, true))) {
        there.add(id);
      } else {
        cleared++;
        await store.forgetSynced(id);
      }
    }
    for (final MapEntry(key: id, value: kind) in used.entries) {
      if (there.contains(id)) continue;
      if (trashed[id] case final f?) {
        await change(() async {
          await cloud.setTrashed(f.id, false);
          if ((await cloud.metadata(f.id))?.trashed ?? true) return;
          there.add(id);
          // For the same reason as in _upload.
          if (known.all) await store.noteSynced([id]);
          restored++;
        });
        if (there.contains(id)) continue;
      }
      final row = await store.mediaRow(id);
      final here = await store.mediaFile(id, kind).exists() || await store.cachedMediaFile(id, kind).exists();
      // Still in the trash, because its folder is: only the user can take that out.
      if (trashed[id] case final f? when !(media && here)) {
        folderTrashed = true;
        await store.setSetting(SyncKeys.folderTrashed, f.id);
      }
      if (!media || !here || row != null && row.cloudFileId == null && row.hasLocal) continue;
      await change(() async {
        // Asked by its id: a list may leave out what went up a moment ago.
        if (await _cloudCopy(cloud, id, kind) != null) return;
        if (!await store.mediaFile(id, kind).exists()) {
          await store.takeFromCache(id, kind, move: !playing.contains(id));
        }
        await store.forgetMediaCloud(id);
        again++;
      });
    }
    // What nothing uses and no one has any more needs no row.
    for (final row in await store.mediaRows()) {
      if (known.all && !row.hasLocal && !used.containsKey(row.id) && !there.contains(row.id)) {
        await store.deleteMediaRow(row.id);
      }
    }
    if (again > 0) _againForCloud();
    AppLog.info('sync.reconciled', {'cleared': cleared, 'restored': restored, 'again': again});
    if (folderTrashed) throw const CloudError('folder_trashed', _folderTrashed);
    await store.setSetting(SyncKeys.reconciledDay, today);
  }

  /// The id of the image or video a file in the user's Drive is, by its name; null when it is neither.
  static String? _idIn(String name) {
    for (final kind in MediaKind.values) {
      if (!name.endsWith('.${kind.ext}')) continue;
      final id = name.substring(0, name.length - kind.ext.length - 1);
      return DiaryBody.isFileId(id) ? id : null;
    }
    return null;
  }

  // ── Showing images, playing videos ─────────────────────────

  final Map<String, Future<File?>> _resolving = {};
  final Map<String, ValueNotifier<double?>> _progress = {};

  /// Ids of the videos being played now: their files stay on the phone meanwhile.
  final Set<String> playing = {};

  /// Why images and videos couldn't be had when they were last asked for, by id.
  final Map<String, Fetched> notHad = {};

  /// The file to show for an image: the phone's copy, the cache, or a fresh download from the cloud.
  /// null when it can't be had ([notHad] says why).
  Future<File?> resolveImage(String id) => _resolve(id, MediaKind.image);

  /// The file to play for a video, found the same way as an image. [videoProgress] tells how far a
  /// download is.
  Future<File?> resolveVideo(String id) => _resolve(id, MediaKind.video);

  /// How much of a video's download has arrived (0–1), null while there is nothing to tell.
  ValueListenable<double?> videoProgress(String id) => _progress.putIfAbsent(id, () => ValueNotifier(null));

  Future<File?> _resolve(String id, MediaKind kind) async {
    for (final file in [store.mediaFile(id, kind), store.cachedMediaFile(id, kind)]) {
      if (await store.markSeen(file)) return file;
    }
    // One download per file at a time. ★ Block body: an arrow returning map.remove(id) would return
    // the stored future itself, and the future would wait on itself forever (whenComplete waits for
    // a Future its callback returns).
    return _resolving.putIfAbsent(id, () => _toCache(id, kind).whenComplete(() {
          _resolving.remove(id);
          _progress[id]?.value = null;
        }));
  }

  Future<File?> _toCache(String id, MediaKind kind) async {
    final progress = kind == MediaKind.video ? _progress.putIfAbsent(id, () => ValueNotifier(null)) : null;
    final target = store.cachedMediaFile(id, kind);
    final got = await _fetch(id, kind, target,
        onProgress: progress == null
            ? null
            : (received, total) => progress.value = total == null || total <= 0 ? null : received / total);
    return got == Fetched.ok ? target : null;
  }

  /// Runs [use] on the file of an image or video, for an export: the phone's copy, the cached one, or
  /// else one downloaded into [scratch] that goes again right after. Nobody is looking at it, so a
  /// cached one stays no longer for it.
  ///
  /// A download is tried for a while: an export needs every one of them, and starts from nothing when
  /// it is tried again.
  Future<Fetched> withFile(String id, MediaKind kind, Directory scratch, Future<void> Function(File file) use,
      {void Function(int received, int? total)? onProgress}) async {
    for (final file in [store.mediaFile(id, kind), store.cachedMediaFile(id, kind)]) {
      if (!await file.exists()) continue;
      try {
        await use(file);
        return Fetched.ok;
      } on PathNotFoundException {
        // Deleted between being found and being opened: the sync had just uploaded it, or Android
        // cleared the cache. It is in the next place.
      }
    }
    final file = File('${scratch.path}/$id.${kind.ext}');
    final got = await _fetch(id, kind, file, patient: true, onProgress: onProgress);
    if (got != Fetched.ok) return got;
    try {
      await use(file);
    } finally {
      await deleteIfThere(file);
    }
    return Fetched.ok;
  }

  /// Downloads an image or video to [target], for showing or packing it.
  Future<Fetched> _fetch(String id, MediaKind kind, File target,
      {bool patient = false, void Function(int received, int? total)? onProgress}) async {
    final got = await _tryFetch(id, kind, target, patient, onProgress);
    got == Fetched.ok ? notHad.remove(id) : notHad[id] = got;
    return got;
  }

  Future<Fetched> _tryFetch(String id, MediaKind kind, File target, bool patient,
      void Function(int received, int? total)? onProgress) async {
    if (auth.user == null || _stopping) return Fetched.signedOut;
    if (!await _rightAccount()) return Fetched.otherAccount;
    final trying = Stopwatch()..start();
    for (var n = 1;; n++) {
      try {
        final got = await _get(_cloud(interactive: false), id, kind, target,
            // Nobody is waiting in front of the screen for an export's: it may take as long as it moves
            // (CloudStore.downloadToFile).
            limit: patient ? null : (kind == MediaKind.video ? _videoLimit : _imageLimit), onProgress: onProgress);
        return got ? Fetched.ok : Fetched.gone;
      } on NotSignedIn {
        return Fetched.signedOut;
      } on DriveNotAuthorized {
        return Fetched.noPermission;
      } catch (e) {
        AppLog.warn('sync.media_download_failed', {'kind': kind.code, 'type': e.runtimeType.toString()});
        if (isNoRoom(e)) return Fetched.noRoom;
        // Waiting doesn't bring a permission back.
        final refused = e is CloudError && e.kind == 'unauthorized';
        if (!patient || n >= 3 && (refused || trying.elapsed > _patience)) {
          return refused ? Fetched.noPermission : Fetched.unreachable;
        }
        await Future<void>.delayed(_retryPause * (n < 10 ? n : 10));
      }
    }
  }

  /// Gets an image or video from the cloud to [target], there only once it is whole. false when the
  /// cloud doesn't have it; throws when that can't be told now.
  Future<bool> _get(CloudStore cloud, String id, MediaKind kind, File target,
      {Duration? limit, void Function(int received, int? total)? onProgress}) async {
    // Straight by the id in the table: asking first whether it is still there would double the wait for
    // every image of a diary.
    final row = await store.mediaRow(id);
    final known = row?.cloudFileId;
    if (known != null) {
      try {
        await _transfer(cloud, known, row?.cloudMd5, target, limit, onProgress);
        return true;
      } on CloudError catch (e) {
        if (e.kind != 'not_found') rethrow;
      }
    }
    final copy = await _cloudCopy(cloud, id, kind);
    if (copy == null) return false;
    await _transfer(cloud, copy.id, copy.md5, target, limit, onProgress);
    return true;
  }

  Future<void> _transfer(CloudStore cloud, String fileId, String? expected, File target, Duration? limit,
      void Function(int received, int? total)? onProgress) async {
    final generation = _generation;
    // A temporary file of its own per attempt: on timeout the download is abandoned but keeps
    // writing, and with a shared name it would write into the next attempt's file — after that
    // one was renamed, into the target itself.
    final tmp = store.downloadFile(target);
    await tmp.parent.create(recursive: true);
    final transfer = cloud.downloadToFile(fileId, tmp, onProgress: onProgress);
    try {
      await (limit == null ? transfer : transfer.timeout(limit));
      if (expected != null && await _md5Of(tmp) != expected) {
        throw const CloudError('other', '下載的檔案不完整');
      }
      // ★ Signed out meanwhile (with the phone's data deleted): what was downloaded for the account before
      //   isn't left on the phone.
      if (generation != _generation) throw const CloudError('other', '已經登出');
      await moveFile(tmp, target);
      if (generation != _generation) {
        await deleteIfThere(target);
        throw const CloudError('other', '已經登出');
      }
    } catch (_) {
      await deleteIfThere(tmp);
      // Given up on, the transfer still goes on, and when the cloud hadn't answered yet it only now
      // creates its file: that goes once the transfer ends.
      unawaited(transfer.then((_) {}, onError: (Object _) {}).whenComplete(() => deleteIfThere(tmp)));
      rethrow;
    }
  }
}

/// What a pass learned about the diaries in the cloud.
class _Known {
  const _Known({required this.all, this.elsewhere = const {}});

  /// Whether this phone knows every one of them.
  final bool all;

  /// The images and videos of those that aren't here, because their day is taken.
  final Set<String> elsewhere;
}
