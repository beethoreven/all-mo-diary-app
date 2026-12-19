import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/log.dart';
import '../core/time.dart';
import '../services/auth_service.dart';
import '../services/daily_check.dart';
import '../services/feedback_service.dart';
import '../services/sync_engine.dart';
import '../state/providers.dart';
import 'editor/diary_page.dart';
import 'first_run/welcome_page.dart';
import 'settings/feedback_page.dart';
import 'settings/import_export_page.dart';
import 'settings/text_pages.dart';
import 'shell.dart';
import 'widgets/common.dart';

/// Decides the first screen: the first-launch page (set a name, import, or restore) when there is no
/// name, a forced-update screen when this version is below the minimum, otherwise the main screen.
/// On reaching the main screen (and on every return to the app) it runs the daily check and the cloud
/// sync, offers an unsaved draft, and shows a new announcement once.
class AppGate extends ConsumerStatefulWidget {
  const AppGate({super.key});

  @override
  ConsumerState<AppGate> createState() => _AppGateState();
}

class _AppGateState extends ConsumerState<AppGate> with WidgetsBindingObserver {
  bool _started = false;

  /// An import or restore on the first-launch page is running: stay on that page until it's done.
  bool _firstRunBusy = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    // On the first-launch and the forced-update page too, where someone may stay for long.
    unawaited(ref.read(housekeepingProvider).onReturn());
    if (!_started) return;
    AppLog.info('app.resumed');
    unawaited(_background());
  }

  /// The daily check and the sync; neither ever shows a Google screen by itself.
  ///
  /// [meanwhile] runs while the check is under way: the check may wait for a server that has only just
  /// woken up (DailyCheckService.coldStartWait), and what the user asked for must not wait with it.
  Future<void> _background({Future<void> Function()? meanwhile}) async {
    final check = ref.read(dailyCheckProvider);
    unawaited(ref.read(syncEngineProvider).maybeSync());
    // Its failures are recorded by the check itself.
    final checking = check.maybeRun().catchError((Object _) {});
    if (meanwhile != null) await meanwhile();
    await checking;
    // Unsent feedback (no network when it was sent) goes out now, at most 5 tries a day. After the check,
    // which may have renewed the pass.
    unawaited(ref.read(feedbackServiceProvider).retryQueued().catchError((_) => 0));
    if (!mounted) return;
    final newer = await check.takeNewVersion();
    if (newer != null && mounted) {
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('有新版本'),
          content: Text('全心日記 $newer 已經可以下載（目前是 ${ref.read(appVersionProvider)}）。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('之後再說')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('前往下載')),
          ],
        ),
      );
      if (go == true && mounted) openLink(context, UpdateLinks.website);
    }
    if (!mounted) return;
    final text = await check.takeAnnouncement();
    if (text != null && mounted) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('公告'),
          content: Text(text),
          actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('知道了'))],
        ),
      );
    }
  }

  /// After the app closed unexpectedly (crash, not responding, native crash): ask once a day whether
  /// to send feedback. Only asks; nothing is sent automatically. Returns true when
  /// the feedback page was opened.
  Future<bool> _offerCrashFeedback() async {
    final exit = await ref.read(diagnosticsProvider).unexpectedExit();
    if (exit == null || !mounted) return false;
    final go = await confirmDialog(context, message: 'App 上次意外關閉，要送出意見回饋告訴我們嗎？', confirm: '要', cancel: '不要');
    if (!mounted) return false;
    if (go) {
      ref.read(shellProvider.notifier).open(SubPage('意見回饋', (_) => const FeedbackPage(kind: FeedbackKind.problem)));
      return true;
    }
    await showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        content: const Text('如果問題持續發生，可以點右上角選單的「意見回饋」告訴我們，我們會嘗試修正。'),
        actions: [FilledButton(onPressed: () => Navigator.pop(c), child: const Text('好'))],
      ),
    );
    return false;
  }

  Future<void> _onMainScreen() async {
    _started = true;
    // A new version or an announcement is told once these are dealt with.
    await _background(meanwhile: _afterLastTime);
  }

  /// What the last run left: a crash to tell about, a diary that wasn't saved.
  Future<void> _afterLastTime() async {
    if (!mounted) return;
    if (await _offerCrashFeedback() || !mounted) return;
    final store = ref.read(storeProvider);
    final drafts = await store.drafts();
    if (drafts.isEmpty || !mounted) return;
    final latest = drafts.first;
    final day = Day.parse(latest.day);
    final resume = await confirmDialog(context,
        message: '${day.label}有上次沒儲存的內容，要接著寫嗎？', confirm: '接著寫', cancel: '不要');
    if (!mounted) return;
    if (resume) {
      await openDiary(context, day: day, resume: latest);
    } else {
      await store.deleteDraft(latest.key);
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    if (!settings.hasValue) return const Scaffold(body: SizedBox.shrink());
    final s = settings.value!;
    AppLog.userName = s.userName;
    // ★ Signing out is deleting: nothing to do meanwhile, and the first-launch page only once it is over.
    if (ref.watch(signingOutProvider)) return const _SigningOutPage();
    // A deletion that failed: the old diaries can't be used and no new ones written until it is done (the
    // next try would delete them without asking).
    if (s.raw[SyncKeys.wipePending] != null) return const _WipeLeftPage();
    // First launch: set a name, import, or restore from the cloud (an import or restore that is
    // still running keeps this page even once the name has come back).
    if (s.userName == null || _firstRunBusy) {
      return WelcomePage(onBusy: (busy) {
        if (mounted) setState(() => _firstRunBusy = busy);
      });
    }
    final min = s.raw[CheckKeys.forceMin];
    if (min != null && DailyCheckService.compareVersions(ref.read(appVersionProvider), min) < 0) {
      return _ForceUpdatePage(reason: s.raw[CheckKeys.forceReason] ?? '', url: s.raw[CheckKeys.forceUrl] ?? '');
    }
    if (!_started) WidgetsBinding.instance.addPostFrameCallback((_) => _onMainScreen());
    return const MainShell();
  }
}

/// Shown while a sign-out deletes this phone's data (AccountWipe): nothing can be opened or started.
class _SigningOutPage extends StatelessWidget {
  const _SigningOutPage();

  @override
  Widget build(BuildContext context) => const PopScope(
        canPop: false,
        child: Scaffold(
          body: Center(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              CircularProgressIndicator(),
              SizedBox(height: 16),
              Text('正在登出並刪除手機上的資料，請勿關閉 App'),
            ]),
          ),
        ),
      );
}

/// A sign-out's deletion failed (AccountWipe): nothing but trying again.
class _WipeLeftPage extends ConsumerStatefulWidget {
  const _WipeLeftPage();

  @override
  ConsumerState<_WipeLeftPage> createState() => _WipeLeftPageState();
}

class _WipeLeftPageState extends ConsumerState<_WipeLeftPage> {
  bool _trying = false;

  Future<void> _retry() async {
    setState(() => _trying = true);
    try {
      await ref.read(accountWipeProvider).retry();
    } catch (e, st) {
      AppLog.error('account_wipe.retry_failed', e, st);
      if (mounted) toast(context, '還是沒有刪除完，請稍後再按一次「重試」', duration: const Duration(seconds: 5));
    } finally {
      if (mounted) setState(() => _trying = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: false,
        child: Scaffold(
          body: SafeArea(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const Text('這支手機上的資料還沒刪除完（上次登出時沒有刪完）。刪除完成前不能使用 App，請按「重試」。',
                      textAlign: TextAlign.center),
                  const SizedBox(height: 20),
                  FilledButton(onPressed: _trying ? null : _retry, child: const Text('重試')),
                ]),
              ),
            ),
          ),
        ),
      );
}

/// This version is below the minimum set in the admin console: explain why and link to the update.
/// The diaries stay on the phone; checking again (the minimum may have been lowered) is one tap away.
///
/// Checks again by itself on opening the app here and on returning to it (DailyCheckService.maybeRun spaces
/// those out). Checking needs the sign-in, so when that has expired (or there is none) the page offers it:
/// otherwise only an update would ever get past this page, even after the minimum was lowered.
///
/// ★ The minimum and the link come from the backend. So that a compromised backend can't lock people
///   out of their own diaries or send them to someone else's download, this page always offers the
///   export (it goes straight to the user's Drive, not through our backend), and the link only opens
///   when it points at our own release page or website (UpdateLinks); otherwise the website opens.
class _ForceUpdatePage extends ConsumerStatefulWidget {
  const _ForceUpdatePage({required this.reason, required this.url});

  final String reason;
  final String url;

  @override
  ConsumerState<_ForceUpdatePage> createState() => _ForceUpdatePageState();
}

class _ForceUpdatePageState extends ConsumerState<_ForceUpdatePage> with WidgetsBindingObserver {
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Opening the app straight onto this page: the main screen, which checks otherwise, never comes.
    WidgetsBinding.instance.addPostFrameCallback((_) => _autoCheck());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _autoCheck();
  }

  /// A check the user didn't ask for: nothing to say about it. A lowered minimum takes this page away.
  void _autoCheck() {
    if (!mounted) return;
    unawaited(ref.read(dailyCheckProvider).maybeRun().catchError((Object _) {}));
  }

  Future<void> _signIn() async {
    await signInFlow(context, ref);
    // Signed in: check at once, that is what the sign-in was for.
    if (mounted && ref.read(authStateProvider) == AuthState.signedIn) await _recheck();
  }

  Future<void> _recheck() async {
    setState(() => _checking = true);
    try {
      final check = ref.read(dailyCheckProvider);
      final message = await check.run();
      final stillForced = await check.forceUpdate() != null;
      if (mounted && stillForced) toast(context, message);
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  void _openUpdate() {
    final url = widget.url;
    if (url.isNotEmpty && !UpdateLinks.allowed(url)) {
      AppLog.warn('force_update.url_refused');
      toast(context, '更新網址不對，改開全心日記的網站', duration: const Duration(seconds: 5));
    }
    openLink(context, UpdateLinks.target(url));
  }

  Future<void> _copyUpdateLink() async {
    await Clipboard.setData(ClipboardData(text: UpdateLinks.target(widget.url)));
    if (mounted) toast(context, '已複製更新網址');
  }

  void _openExport() {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => Scaffold(appBar: AppBar(title: const Text('匯入／匯出')), body: const ImportExportPage()),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final signedIn = ref.watch(authStateProvider) == AuthState.signedIn;
    return PopScope(
      canPop: false,
      child: Scaffold(
        body: SafeArea(
          // Scrolls so the smallest screen at a large text size still reaches every button; centred
          // when everything fits.
          child: LayoutBuilder(builder: (context, box) => SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: box.maxHeight - 48),
              child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                const Icon(Icons.system_update_rounded, size: 56),
                const SizedBox(height: 12),
                Text('請更新全心日記', style: t.titleLarge, textAlign: TextAlign.center),
                const SizedBox(height: 12),
                // Selectable so it can be copied. A link inside it stays plain text: the reason is
                // free text from the admin console and doesn't go through UpdateLinks.
                SelectableText(widget.reason.isEmpty ? '這個版本已經不能使用，請更新到最新版。' : widget.reason,
                    style: t.bodyMedium, textAlign: TextAlign.center),
                const SizedBox(height: 8),
                Text('手機上的日記不會受影響。', style: t.bodySmall, textAlign: TextAlign.center),
                const SizedBox(height: 24),
                FilledButton(onPressed: _openUpdate, child: const Text('前往更新')),
                const SizedBox(height: 4),
                // The address the button opens, to tap or copy (e.g. to download on a computer).
                Row(children: [
                  Expanded(
                    child: InkWell(
                      onTap: _openUpdate,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        child: Text(
                          UpdateLinks.target(widget.url),
                          style: t.bodyMedium?.copyWith(
                            color: Theme.of(context).colorScheme.primary,
                            decoration: TextDecoration.underline,
                          ),
                        ),
                      ),
                    ),
                  ),
                  IconButton(onPressed: _copyUpdateLink, tooltip: '複製更新網址', icon: const Icon(Icons.copy_rounded)),
                ]),
                const SizedBox(height: 8),
                OutlinedButton(onPressed: _checking ? null : _recheck, child: Text(_checking ? '檢查中…' : '重新檢查')),
                if (!signedIn) ...[
                  const SizedBox(height: 8),
                  OutlinedButton(onPressed: _checking ? null : _signIn, child: const Text('登入 Google 帳號')),
                ],
                const SizedBox(height: 8),
                TextButton(onPressed: _openExport, child: const Text('匯出日記')),
              ]),
            ),
          )),
        ),
      ),
    );
  }
}
