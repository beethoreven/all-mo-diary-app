import 'dart:io';

import 'package:path/path.dart' as p;

import '../core/constants.dart';
import '../core/log.dart';
import '../core/text.dart';
import '../data/store.dart';
import 'platform.dart';

/// 安裝 ID 與「上次意外關閉」的偵測。
class Diagnostics {
  Diagnostics(this.store);

  final Store store;
  late final String noBackupDir;
  String? _installId;

  static const _crashSeenKey = 'crash_seen_at';
  static const _crashPromptKey = 'crash_prompt_at';

  /// What this phone noted of its crashes: kept when signing out (AccountWipe).
  static const crashKeys = {_crashSeenKey, _crashPromptKey};

  Future<void> init() async {
    noBackupDir = await PlatformInfo.noBackupDir();
    await AppLog.init(noBackupDir);
  }

  /// 上次原生層當機的內容(意見回饋會附上)。
  File get crashText => crashTextsIn(noBackupDir).last;

  /// The native crash as written at the time (AllMoDiaryApp.kt) and as kept once read: feedback sends it
  /// along. Deleted with the usage log when signing out deletes the phone's data (AccountWipe).
  static List<File> crashTextsIn(String noBackupDir) =>
      [File(p.join(noBackupDir, 'native_crash.txt')), File(p.join(noBackupDir, 'last_native_crash.txt'))];

  /// 當機的內容跟記錄檔一樣只留 7 天:當機當下寫的那一份(AllMoDiaryApp.kt,要進到主畫面才會被讀走)
  /// 與讀走之後存的這一份。
  Future<void> pruneCrashText() async {
    final cutoff = DateTime.now().subtract(Timing.logRetention);
    for (final f in crashTextsIn(noBackupDir)) {
      try {
        if (await f.exists() && (await f.lastModified()).isBefore(cutoff)) await f.delete();
      } on FileSystemException catch (e) {
        AppLog.warn('diag.crash_text_kept', {'type': e.runtimeType.toString()});
      }
    }
  }

  /// App 第一次開啟時在手機上產生的隨機碼,只在送出意見回饋時附上;
  /// 放在不會被自動備份的資料夾,重新安裝就會換一個(用來看出是否重新安裝過)。
  Future<String> installId() async {
    final cached = _installId;
    if (cached != null) return cached;
    final f = File(p.join(noBackupDir, 'install_id'));
    if (await f.exists()) {
      final v = (await f.readAsString()).trim();
      if (isUuid4(v)) return _installId = v;
    }
    final id = newId();
    await f.writeAsString(id, flush: true);
    return _installId = id;
  }

  /// 上次是不是意外關閉(當機、無回應、原生層當機)。看過的不再算;一天最多提示一次。
  Future<Map<String, Object?>?> unexpectedExit() async {
    try {
      final native = await PlatformInfo.takeNativeCrash();
      if (native != null) {
        AppLog.warn('diag.native_crash_file');
        await crashText.writeAsString(
            native.length > FeedbackSpec.traceMaxBytes ? native.substring(0, FeedbackSpec.traceMaxBytes) : native);
      }
      final exits = await PlatformInfo.exitReasons();
      final seen = int.tryParse(await store.getSetting(_crashSeenKey) ?? '') ?? 0;
      final bad = exits.where((e) => (e['timestamp'] as int? ?? 0) > seen && e['abnormal'] == true).toList();
      if (exits.isNotEmpty) {
        final newest = exits.map((e) => e['timestamp'] as int? ?? 0).reduce((a, b) => a > b ? a : b);
        if (newest > seen) await store.setSetting(_crashSeenKey, '$newest');
      }
      for (final e in bad) {
        AppLog.warn('diag.unexpected_exit', {'reason': e['reason'] as String?, 'status': e['status'] as int?});
      }
      if (bad.isEmpty && native == null) return null;
      final last = int.tryParse(await store.getSetting(_crashPromptKey) ?? '') ?? 0;
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - last < Timing.crashPromptGap.inMilliseconds) return null;
      await store.setSetting(_crashPromptKey, '$now');
      return bad.isEmpty ? {'reason': 'native_crash'} : bad.first;
    } catch (e, st) {
      AppLog.error('diag.exit_check_failed', e, st);
      return null;
    }
  }
}
