import 'dart:io';

import 'package:flutter/foundation.dart';

import '../core/log.dart';
import '../data/store.dart';
import 'auth_service.dart';
import 'cache_leftovers.dart';
import 'daily_check.dart';
import 'diagnostics.dart';
import 'export_service.dart';
import 'feedback_service.dart';
import 'sync_engine.dart';

/// What signing out came to ([AccountWipe.signOutAndWipe]).
enum SignOutResult {
  /// Signed out, and this phone's data deleted.
  wiped,

  /// The sign-in had expired (or was refused) by the time the deletion was to start: signed out only, the
  /// data stays, and stays this account's.
  keptData,
}

/// Signing out didn't happen; [message] is for the user. Nothing was changed.
class SignOutStopped implements Exception {
  const SignOutStopped(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Signing out from the account sheet (登出, 登出所有裝置) with the sign-in valid: this phone signs out,
/// and then its diaries, images, videos and everything else of the account are deleted, so that the next
/// account to sign in starts empty instead of taking them over. The cloud keeps its copy; signing in with
/// the same account again and 「從雲端取回」 brings it back. (With 「登入已過期」 nothing is deleted: only
/// AuthService.signOut.) What the user is asked first is in ui/shell.dart (signOutFlow).
///
/// ★ Signed out first, deleted afterwards, and nothing but this phone touched. The order matters: with the
///   diaries gone and the sync still able to run, a pass would take every image and video in the cloud for
///   unused and put it in the trash, and a diary deleted the usual way would be deleted in the cloud too. So:
///   1. The sync is stopped (SyncEngine.stoppedFor): a pass under way is waited for, and none starts until
///      this is over, whatever asks for one (returning to the app, Wi‑Fi, the retry).
///   2. In one transaction: the account, the pass and the sync's switches and account are taken away, and
///      [pendingKey] is set. Then the rest of the sign-out (Google, the pass file, unsent feedback).
///   3. The tables are emptied outright (Store.deleteAllLocalData), not with the app's own deletion, which
///      leaves marks for the sync to carry to the cloud. Then the files, the usage log and the crash text.
///   4. [pendingKey] goes.
///   Closed part-way, [finishIfCut] at the next start signs out again and finishes the deletion, before the
///   app (and with it the sync) runs at all. While [pendingKey] is there no sync pass runs and nobody can
///   sign in (SyncEngine.syncNow, AuthService.signIn): a sign-in in between would be deleted with the rest.
///
/// While it runs ([running]) the app shows nothing but that it is signing out (ui/gate.dart), and an export
/// or import can't start: it holds their one slot (ExportService.begin).
class AccountWipe {
  AccountWipe(
      {required this.store,
      required this.auth,
      required this.noBackupDir,
      this.sync,
      this.export,
      this.updateRequired,
      this.leftovers = const CacheLeftovers()});

  final Store store;
  final AuthService auth;

  /// Where the unsent feedback, the usage log and the crash text are.
  final String noBackupDir;

  /// Stopped while the work is done; not there at start-up, before the app has made it.
  final SyncEngine? sync;

  /// Exports and imports: one at a time, and none while this runs.
  final ExportService? export;

  /// Whether this version is held back by a forced update: then nothing is deleted.
  final Future<bool> Function()? updateRequired;

  /// Signing out (and deleting) is under way.
  final ValueNotifier<bool> running = ValueNotifier(false);

  /// What pickers and an import the app was closed during left in the cache folder: a picked transfer
  /// package isn't encrypted.
  final CacheLeftovers leftovers;

  /// Set from signing out until everything is deleted.
  static const pendingKey = SyncKeys.wipePending;

  /// Settings that are this phone's, not the account's, and stay: the look, the first day of the week,
  /// whether images and videos go up only on Wi‑Fi (this phone's network), what the server said about versions, announcements and fonts (a forced update must not go away by
  /// signing out), and the phone's own counts of feedback and crashes. The rest goes; a setting added
  /// later goes too unless it is put here.
  static final keptSettings = <String>{
    pendingKey,
    Keys.theme,
    Keys.weekStart,
    SyncKeys.mediaWifiOnly,
    CheckKeys.lastOkDay,
    CheckKeys.lastAt,
    CheckKeys.failDay,
    CheckKeys.failCount,
    CheckKeys.failAt,
    CheckKeys.forceMin,
    CheckKeys.forceReason,
    CheckKeys.forceUrl,
    CheckKeys.announcement,
    CheckKeys.announcementSeen,
    CheckKeys.latestVersion,
    CheckKeys.latestNotified,
    CheckKeys.fonts,
    ...FeedbackService.countKeys,
    ...Diagnostics.crashKeys,
  };

  /// Taken away first, together with setting [pendingKey]: signed out, and the sync off and bound to no
  /// account.
  static const _signedOutKeys = [
    AuthService.userKey,
    AuthService.tokenKey,
    AuthService.tokenExpiryKey,
    SyncKeys.diaries,
    SyncKeys.media,
    SyncKeys.mediaSwitchingOff,
    SyncKeys.account,
  ];

  /// Tests: runs between emptying the tables and deleting the files.
  @visibleForTesting
  Future<void> Function()? afterTables;

  /// Tests: told 'signed_out' once signed out, and 'deleting' right before the first thing is deleted.
  @visibleForTesting
  Future<void> Function(String step)? onStep;

  /// Signs out, then deletes this phone's data. [shown]: what the user was told only this phone has;
  /// should there be more now, nothing happens ([SignOutChanged]).
  ///
  /// ★ Looked at again once the sync is stopped, not taken from when the user was asked: a sign-in that has
  ///   expired (or was refused) since signs out only and deletes nothing; a forced update stops it all
  ///   ([SignOutStopped]).
  Future<SignOutResult> signOutAndWipe({LeftOnPhone? shown}) async {
    if (running.value) throw const SignOutStopped('正在登出，請稍候');
    final exporting = export;
    if (exporting != null && !exporting.begin('正在登出並刪除手機上的資料')) {
      throw const SignOutStopped('正在匯出或匯入，請等它完成再登出');
    }
    running.value = true;
    try {
      return await sync!.stoppedFor(() async {
        if (await updateRequired?.call() ?? false) {
          throw const SignOutStopped('這個版本需要更新，這次沒有登出，手機上的資料都還在');
        }
        if (auth.state != AuthState.signedIn) {
          AppLog.info('account_wipe.expired_meanwhile');
          await auth.signOut();
          return SignOutResult.keptData;
        }
        AppLog.info('account_wipe.start');
        await _signOut();
        await _wipe();
        return SignOutResult.wiped;
      }, shown: shown);
    } finally {
      running.value = false;
      exporting?.end();
    }
  }

  /// After a deletion that failed (now, or at start-up): tried again from the page that holds the whole app
  /// meanwhile (ui/gate.dart). ★ Until it is done nothing of the app can be used: the old diaries would be
  ///   shown and new ones written, and the next try would delete those without asking. Throws when it fails
  ///   again; [pendingKey] stays.
  Future<void> retry() async {
    if (running.value) return;
    final exporting = export;
    if (exporting != null && !exporting.begin('正在刪除手機上的資料')) {
      throw const SignOutStopped('正在匯出或匯入，請等它完成再試');
    }
    running.value = true;
    try {
      await sync!.stoppedFor(finishIfCut);
    } finally {
      running.value = false;
      exporting?.end();
    }
  }

  /// At start-up, before the app runs: finishes a wipe the app was closed during (or that failed). true when
  /// there was one and it is done. Throws when it can't be done now: [pendingKey] stays, and with it no sync
  /// pass runs and nobody signs in until a later start finishes it.
  ///
  /// ★ Signed out again first, whatever is found: nothing may be deleted while signed in or syncing.
  Future<bool> finishIfCut() async {
    if (await store.getSetting(pendingKey) == null) return false;
    AppLog.info('account_wipe.resumed', {'user': auth.user != null});
    // ★ Signed out again first, whatever is found: nothing may be deleted while signed in or syncing.
    await _signOut();
    await _wipe();
    return true;
  }

  Future<void> _signOut() async {
    await store.db.transaction(() async {
      await store.setSetting(pendingKey, '1');
      for (final k in _signedOutKeys) {
        await store.setSetting(k, null);
      }
    });
    await auth.signOut();
    await onStep?.call('signed_out');
    try {
      // AuthService.onSignedOut does it too in the app; here as well, so that it doesn't depend on that.
      await FeedbackService.dropQueue(noBackupDir);
    } on FileSystemException catch (e) {
      // Each item names the account it was written under, and is dropped for another one anyway.
      AppLog.warn('account_wipe.feedback_left', {'type': e.runtimeType.toString()});
    }
  }

  Future<void> _wipe() async {
    await onStep?.call('deleting');
    await store.deleteAllLocalData(keep: keptSettings);
    await afterTables?.call();
    try {
      await store.deleteAllLocalFiles();
    } on FileSystemException catch (e) {
      // ★ Not left for the next start: by then someone may have signed in and written new diaries, whose
      //   files the next try would delete. What stays is no diary's any more: the clean-up of files
      //   nobody uses takes it (Store.cleanupMedia).
      AppLog.warn('account_wipe.files_left', {'type': e.runtimeType.toString()});
    }
    // No picker is open and nothing is being transferred: signing out waits for those (signOutFlow).
    await leftovers.sweep();
    // The usage log and the last native crash: feedback sends them along, and the next account's must not
    // carry what was done under this one.
    await AppLog.clear();
    for (final crash in Diagnostics.crashTextsIn(noBackupDir)) {
      try {
        if (await crash.exists()) await crash.delete();
      } on FileSystemException catch (e) {
        AppLog.warn('account_wipe.crash_text_left', {'type': e.runtimeType.toString()});
      }
    }
    await store.setSetting(pendingKey, null);
    try {
      // What was deleted doesn't stay readable in the database file's free pages.
      await store.db.customStatement('VACUUM');
    } catch (e) {
      AppLog.warn('account_wipe.vacuum_failed', {'type': e.runtimeType.toString()});
    }
    AppLog.info('account_wipe.done');
  }
}
