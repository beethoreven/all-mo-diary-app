import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants.dart';
import '../../core/time.dart';
import '../../data/store.dart';
import '../../services/auth_service.dart';
import '../../services/daily_check.dart';
import '../../services/drive_store.dart';
import '../../services/sync_engine.dart';
import '../../state/providers.dart';
import '../first_run/name_dialog.dart';
import '../shell.dart';
import '../theme.dart';
import '../widgets/common.dart';
import 'font_settings_page.dart';
import 'text_pages.dart' show openLink;

/// Saves a new user name and stamps when it changed, so the newer name wins in the cloud.
Future<void> saveUserName(WidgetRef ref, String name) async {
  final store = ref.read(storeProvider);
  // In one: the sync looks at the time to tell whether the name changed while it ran.
  await store.db.transaction(() async {
    await store.setSetting(Keys.userName, name);
    await store.setSetting(SyncKeys.profileUpdatedAt, '${TimeRules.nowMs()}');
  });
  await ref.read(syncEngineProvider).syncNow();
}

/// App 設定: user name, display, cloud (two switches), the font list and
/// font settings, update check, app version, open-source licences.
class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({super.key});

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  bool _busy = false;
  String? _checkResult;

  /// Runs a cloud switch change. Turning a switch on uploads everything once (and turning images
  /// and videos off downloads them back), which can take a while: [working] stays on screen
  /// meanwhile, then the result replaces it: what [action] returns, or that it is done ('' says nothing). Without
  /// [working] (a change that is instant) nothing is shown unless it fails, or [said]: [action] tells itself what
  /// it is working on.
  Future<void> _toggle(Future<String?> Function() action, {String? working, bool said = false}) async {
    if (ref.read(authUserProvider) == null) {
      toast(context, '請先用右上角的按鈕登入 Google 帳號');
      return;
    }
    final sync = ref.read(syncEngineProvider);
    // Kept from the start: the message must be replaced even when this page was left meanwhile.
    final messenger = ScaffoldMessenger.maybeOf(context);
    void say(String text, Duration duration) => messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text), duration: duration));
    setState(() => _busy = true);
    if (working != null) say(working, const Duration(hours: 1));
    // Many phones pause an app when the screen goes off. Best effort: one that refuses only lets it time out.
    final phone = ref.read(videoServiceProvider).platform;
    void awake(bool on) => unawaited(phone.keepScreenOn(on, why: 'switch').catchError((Object _) {}));
    if (working != null || said) awake(true);
    final notice = ref.read(workNoticeProvider);
    if (working != null) notice.say('switch', working);
    try {
      final result = await action();
      if (result != null) {
        if (result.isNotEmpty) say(result, const Duration(seconds: 8));
      } else if (working != null || said) {
        // The upload's own failures don't throw: the engine records them.
        sync.state == SyncState.error
            ? say(sync.lastError ?? '同步沒有成功，稍後會自動重試', const Duration(seconds: 5))
            : say('同步完成', const Duration(seconds: 2));
      }
    } on SyncProblem catch (e) {
      say(e.message, const Duration(seconds: 5));
    } catch (e) {
      say('沒有成功：$e', const Duration(seconds: 2));
    } finally {
      awake(false);
      notice.say('switch', null);
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Turning it off brings everything back first; how much that is, is said before it starts.
  Future<void> _setMedia(bool on) => _toggle(() async {
        final sync = ref.read(syncEngineProvider);
        if (!on) {
          final bytes = await sync.bytesToBringBack();
          if (!mounted) return '';
          final size = bytes < 1024 * 1024 ? '不到 1 MB' : '大約 ${(bytes / 1024 / 1024).ceil()} MB';
          final ok = await confirmDialog(context,
              message: bytes == 0
                  ? '圖片與影片都在手機上，不用下載。要關閉嗎？'
                  : '關閉前會先把全部圖片與影片下載回手機，$size。空間不足的話會取消，並清掉這次下載的檔案。要關閉嗎？',
              confirm: bytes == 0 ? '關閉' : '下載並關閉');
          if (!ok || !mounted) return '';
        }
        final doing = on ? '正在上傳圖片與影片，請稍候，不要關閉 App' : '正在把圖片與影片下載回手機，請稍候，不要關閉 App';
        toast(context, doing, duration: const Duration(hours: 1));
        ref.read(workNoticeProvider).say('switch', doing); // Over in _toggle.
        final int missing;
        try {
          missing = await sync.setMediaOn(on);
        } on CloudError catch (e) {
          if (on) rethrow;
          throw SyncProblem('${e.message}。已經下載回來的會先留在手機上，再關一次會從中斷的地方繼續');
        }
        if (on) return null;
        return missing == 0 ? '已關閉，圖片與影片都在手機上了' : '已關閉，圖片與影片都在手機上了，只有 $missing 個在雲端硬碟裡找不到';
      }, said: true);

  /// Checks left today, from the settings already watched here (so the line updates after a check).
  int? _checksLeft(Map<String, String?> raw) =>
      raw[CheckKeys.checksLeftDay] == '${TimeRules.today()}' ? int.tryParse(raw[CheckKeys.checksLeft] ?? '') : null;

  String _time(String? ms) {
    final v = int.tryParse(ms ?? '');
    if (v == null) return '還沒有';
    final t = DateTime.fromMillisecondsSinceEpoch(v).toLocal();
    String two(int x) => x.toString().padLeft(2, '0');
    return '${t.year}/${two(t.month)}/${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final settings = settingsOf(ref);
    final raw = settings.raw;
    final store = ref.read(storeProvider);
    final sync = ref.read(syncEngineProvider);
    final syncState = ref.watch(syncStateProvider);
    final signedIn = ref.watch(authUserProvider) != null;
    final expired = ref.watch(authStateProvider) == AuthState.sessionExpired;
    final c = context.colors;
    final t = Theme.of(context).textTheme;
    final diariesOn = raw[SyncKeys.diaries] == '1';
    final mediaOn = raw[SyncKeys.media] == '1';
    final fonts = ref.read(dailyCheckProvider);
    Widget section(String title) =>
        Padding(padding: const EdgeInsets.fromLTRB(16, 20, 16, 8), child: Text(title, style: weight(t.titleSmall!, 600)));
    final lastLine = syncState == SyncState.running
        ? '正在同步，請勿關閉 App'
        : raw[SyncKeys.folderTrashed] != null
            ? SyncEngine.folderTrashedNotice
        : raw[SyncKeys.lastError] != null
            ? '上次同步沒有成功：${raw[SyncKeys.lastError]}'
            : '最後同步：${_time(raw[SyncKeys.lastOk])}';
    return ListView(padding: const EdgeInsets.only(bottom: 24), children: [
      section('個人'),
      ListTile(
        title: const Text('使用者名稱'),
        subtitle: Text(settings.userName ?? ''),
        trailing: const Icon(Icons.edit_rounded),
        onTap: () async {
          final name = await askUserName(context, initial: settings.userName ?? '');
          if (name != null) await saveUserName(ref, name);
        },
      ),
      section('顯示'),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        child: Row(children: [
          const Expanded(child: Text('週起始日')),
          SegmentedButton<String>(
            showSelectedIcon: false,
            segments: const [
              ButtonSegment(value: 'monday', label: Text('星期一')),
              ButtonSegment(value: 'sunday', label: Text('星期日')),
            ],
            selected: {settings.weekStartsMonday ? 'monday' : 'sunday'},
            onSelectionChanged: (v) => store.setSetting(Keys.weekStart, v.first),
          ),
        ]),
      ),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('主題'),
          const SizedBox(height: 8),
          SegmentedButton<String>(
            showSelectedIcon: false,
            segments: const [
              ButtonSegment(value: 'system', label: Text('跟隨系統')),
              ButtonSegment(value: 'light', label: Text('淺色')),
              ButtonSegment(value: 'dark', label: Text('深色')),
            ],
            selected: {settings.themeCode},
            onSelectionChanged: (v) => store.setSetting(Keys.theme, v.first),
          ),
        ]),
      ),
      section('雲端'),
      if (!signedIn)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Text('用右上角的按鈕登入 Google 帳號後才能使用雲端功能。', style: t.bodySmall),
        ),
      SwitchListTile(
        title: const Text('日記與雲端同步'),
        subtitle: Text(signedIn && diariesOn ? '存到你自己的 Google 雲端硬碟中只有本 App 能讀取的區域\n$lastLine' : '存到你自己的 Google 雲端硬碟中只有本 App 能讀取的區域'),
        isThreeLine: signedIn && diariesOn,
        value: diariesOn,
        onChanged: _busy || syncState == SyncState.running ? null : (v) => _toggle(() async {
              await sync.setDiariesOn(v);
              return null;
            }, working: v ? '正在同步日記，請稍候，不要關閉 App' : null),
      ),
      SwitchListTile(
        title: const Text('圖片與影片存到雲端'),
        subtitle: Text('存到你的雲端硬碟「全心日記/圖片」「全心日記/影片」資料夾，上傳成功並核對無誤後，'
            '手機上的那一份 7 天沒看就自動刪掉。之後要看時再下載（需要網路），也是 7 天沒看就刪${diariesOn ? '' : '\n要先打開「日記與雲端同步」'}'),
        isThreeLine: true,
        value: mediaOn,
        onChanged: _busy || syncState == SyncState.running || !diariesOn && !mediaOn ? null : _setMedia,
      ),
      if (mediaOn)
        SwitchListTile(
          title: const Text('只在 Wi‑Fi 上傳圖片與影片'),
          subtitle: const Text('用行動網路時先留在手機上，接上 Wi‑Fi 後再上傳。日記的文字不受影響'),
          isThreeLine: true,
          value: raw[SyncKeys.mediaWifiOnly] == '1',
          onChanged: (v) async {
            await ref.read(storeProvider).setSetting(SyncKeys.mediaWifiOnly, v ? '1' : null);
            // Turned off: what was waiting for Wi‑Fi can go now.
            if (!v) unawaited(sync.syncNow());
          },
        ),
      if (mediaOn && !diariesOn)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Text('只開了「圖片與影片存到雲端」：日記的文字沒有雲端備份，手機遺失時文字救不回來，雲端硬碟裡用不到的圖片也不會自動清掉。請打開「日記與雲端同步」。',
              style: t.bodySmall!.copyWith(color: c.danger)),
        ),
      if (diariesOn || mediaOn)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: syncState == SyncState.running || !signedIn
                  ? null
                  : () async {
                      await sync.syncNow(interactive: true);
                      if (!context.mounted) return;
                      toast(
                          context,
                          sync.state != SyncState.ok
                              ? (sync.lastError ?? '同步沒有成功')
                              : sync.heldForWifi > 0
                                  ? '同步完成；${sync.heldForWifi} 個圖片或影片等接上 Wi‑Fi 再上傳'
                                  : '同步完成');
                    },
              icon: const Icon(Icons.sync_rounded),
              label: const Text('現在同步'),
            ),
          ),
        ),
      section('字體與版本'),
      ListTile(
        title: const Text('字體設定'),
        subtitle: const Text('安裝或刪除日記可以用的字體'),
        trailing: const Icon(Icons.chevron_right_rounded),
        onTap: () => ref.read(shellProvider.notifier).open(SubPage('字體設定', (_) => const FontSettingsPage())),
      ),
      FutureBuilder(
        future: fonts.fontCatalog(),
        builder: (context, snap) => ListTile(
          title: const Text('檢查更新'),
          subtitle: Text([
            '字體清單 ${snap.data?.version ?? '還沒有'}｜最後檢查：${_time(raw[CheckKeys.lastAt])}',
            '每天最多檢查 ${Limits.checksPerDay} 次（含開 App 時的自動檢查）'
                '${_checksLeft(raw) == null ? '' : '，今天還有 ${_checksLeft(raw)} 次'}',
            if (!signedIn) '需要登入 Google 帳號才能檢查。',
            if (expired) '登入已過期，請重新登入。',
            ?_checkResult,
          ].join('\n')),
          trailing: TextButton(
            onPressed: !signedIn || _busy
                ? null
                : () async {
                    setState(() => _busy = true);
                    final result = await fonts.run();
                    if (mounted) {
                      setState(() {
                        _busy = false;
                        _checkResult = result;
                      });
                    }
                  },
            child: const Text('檢查'),
          ),
        ),
      ),
      section('關於'),
      const _VersionTile(),
      ListTile(
        title: const Text('開放原始碼授權'),
        subtitle: const Text('本 App 使用的套件與字型（Noto Sans TC 等）的授權條款，以及可安裝字體的來源與授權'),
        trailing: const Icon(Icons.chevron_right_rounded),
        onTap: () => showLicensePage(context: context, applicationName: '全心日記'),
      ),
    ]);
  }
}

class _VersionTile extends ConsumerWidget {
  const _VersionTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final current = ref.watch(appVersionProvider);
    final latest = ref.watch(settingsProvider).value?.raw[CheckKeys.latestVersion];
    final newer = latest != null && DailyCheckService.compareVersions(current, latest) < 0;
    return ListTile(
      title: const Text('App 版本'),
      subtitle: Text(newer ? '$current（有新版本 $latest 可以下載）' : current),
      trailing: newer ? TextButton(onPressed: () => openLink(context, UpdateLinks.website), child: const Text('下載')) : null,
    );
  }
}
