import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/log.dart';
import '../services/account_wipe.dart';
import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../services/sync_engine.dart';
import 'widgets/common.dart';

import 'calendar/calendar_tab.dart';
import 'filter/filter_tab.dart';
import 'search/search_tab.dart';
import 'settings/settings_page.dart';
import 'settings/feedback_page.dart';
import 'settings/import_export_page.dart';
import 'settings/text_pages.dart';
import 'theme.dart';
import '../state/providers.dart';

/// A page opened from the ⋮ menu; it replaces the tab content and the top bar shows a back arrow.
class SubPage {
  const SubPage(this.title, this.builder);

  final String title;
  final WidgetBuilder builder;
}

class ShellState {
  const ShellState({this.tab = 0, this.sub});

  final int tab;
  final SubPage? sub;
}

class ShellController extends Notifier<ShellState> {
  @override
  ShellState build() => const ShellState();

  void selectTab(int tab) => state = ShellState(tab: tab);

  void open(SubPage page) => state = ShellState(tab: state.tab, sub: page);

  bool close() {
    if (state.sub == null) return false;
    state = ShellState(tab: state.tab);
    return true;
  }
}

final shellProvider = NotifierProvider<ShellController, ShellState>(ShellController.new);

/// Main screen: top bar「名字的日記」with the ⋮ menu; bottom bar with
/// 行事曆／篩選／搜尋 and a greyed-out fourth tab reserved for later.
class MainShell extends ConsumerWidget {
  const MainShell({super.key});

  static const _tabs = [
    (Icons.calendar_month_rounded, '行事曆'),
    (Icons.filter_list_rounded, '篩選'),
    (Icons.search_rounded, '搜尋'),
  ];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final shell = ref.watch(shellProvider);
    final c = context.colors;
    final sub = shell.sub;
    return PopScope(
      canPop: sub == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) ref.read(shellProvider.notifier).close();
      },
      child: Scaffold(
        appBar: _TopBar(sub: sub),
        body: sub != null
            ? sub.builder(context)
            : IndexedStack(index: shell.tab, children: const [CalendarTab(), FilterTab(), SearchTab()]),
        bottomNavigationBar: Container(
          decoration: BoxDecoration(
            color: c.surface,
            border: Border(top: BorderSide(color: c.border)),
          ),
          child: SafeArea(
            top: false,
            child: SizedBox(
              height: 64,
              child: Row(
                children: [
                  for (var i = 0; i < _tabs.length; i++)
                    Expanded(
                      child: _TabItem(
                        icon: _tabs[i].$1,
                        label: _tabs[i].$2,
                        selected: sub == null && i == shell.tab,
                        onTap: () => ref.read(shellProvider.notifier).selectTab(i),
                      ),
                    ),
                  // Tab 4 is reserved: shown greyed out, does nothing.
                  const Expanded(
                    child: _TabItem(icon: Icons.more_horiz_rounded, label: '即將推出', selected: false, onTap: null),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TabItem extends StatelessWidget {
  const _TabItem({required this.icon, required this.label, required this.selected, required this.onTap});

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final disabled = onTap == null;
    final color = disabled ? c.muted.withValues(alpha: 0.45) : (selected ? c.accent : c.text2);
    return InkWell(
      onTap: onTap,
      child: Semantics(
        selected: selected,
        button: true,
        enabled: !disabled,
        // The bar is a fixed 64 dp: the label grows with the phone's text size only up to 1.3 times (as
        // Material's NavigationBar does), and stays on one line; anything that still does not fit (a narrow
        // phone) is scaled down as a whole instead of overflowing.
        child: Center(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: selected ? 28 : 22, color: color),
                const SizedBox(height: 2),
                Text(
                  label,
                  maxLines: 1,
                  textScaler: MediaQuery.textScalerOf(context).clamp(maxScaleFactor: _maxLabelScale),
                  style: weight(
                    Theme.of(context).textTheme.labelSmall!.copyWith(color: color, fontSize: 11),
                    selected ? 500 : 400,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

const _maxLabelScale = 1.3;

class _TopBar extends ConsumerWidget implements PreferredSizeWidget {
  const _TopBar({required this.sub});

  final SubPage? sub;

  @override
  Size get preferredSize => const Size.fromHeight(56);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final name = settingsOf(ref).userName ?? '';
    return AppBar(
      automaticallyImplyLeading: false,
      titleSpacing: sub == null ? 16 : 0,
      leading: sub == null
          ? null
          : IconButton(
              tooltip: '返回',
              icon: const Icon(Icons.arrow_back_rounded),
              onPressed: () => ref.read(shellProvider.notifier).close(),
            ),
      title: Text(sub?.title ?? '$name的日記', overflow: TextOverflow.ellipsis),
      actions: [
        const _AccountButton(),
        PopupMenuButton<int>(
          tooltip: '更多',
          icon: const Icon(Icons.more_vert_rounded),
          color: c.surface2,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          onSelected: (i) => ref.read(shellProvider.notifier).open(switch (i) {
            0 => SubPage('App 設定', (_) => const SettingsPage()),
            1 => SubPage('匯入/匯出', (_) => const ImportExportPage()),
            2 => SubPage('使用者條款', (_) => const LegalPage(key: ValueKey('terms'), asset: 'terms')),
            3 => SubPage('隱私權政策', (_) => const LegalPage(key: ValueKey('privacy'), asset: 'privacy')),
            _ => SubPage('意見回饋', (_) => const FeedbackPage()),
          }),
          itemBuilder: (_) => const [
            PopupMenuItem(value: 0, child: Text('App 設定')),
            PopupMenuItem(value: 1, child: Text('匯入/匯出')),
            PopupMenuItem(value: 2, child: Text('使用者條款')),
            PopupMenuItem(value: 3, child: Text('隱私權政策')),
            PopupMenuDivider(),
            PopupMenuItem(value: 4, child: Text('意見回饋')),
          ],
        ),
        const SizedBox(width: 4),
      ],
    );
  }
}

/// Sign-in entry in the top bar, left of the ⋮ menu: a Google "G" when
/// signed out, the account avatar when signed in; tapping the avatar shows the e-mail and 登出.
class _AccountButton extends ConsumerWidget {
  const _AccountButton();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final user = ref.watch(authUserProvider);
    final c = context.colors;
    if (user == null) {
      return IconButton(
        tooltip: '用 Google 帳號登入',
        icon: Container(
          width: 30,
          height: 30,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: Colors.white,
            shape: BoxShape.circle,
            border: Border.all(color: c.border),
          ),
          child: const Text(
            'G',
            style: TextStyle(color: Color(0xFF4285F4), fontWeight: FontWeight.w700, fontSize: 16),
          ),
        ),
        onPressed: () => signInFlow(context, ref),
      );
    }
    // The pass has expired (long unused, or the server refused it): a small dot on the avatar; the
    // account sheet offers 重新登入. The phone's diaries are unaffected either way.
    final expired = ref.watch(authStateProvider) == AuthState.sessionExpired;
    final avatar = CircleAvatar(
      radius: 15,
      backgroundColor: c.accentSoft,
      foregroundImage: user.photoUrl == null ? null : NetworkImage(user.photoUrl!),
      child: Text(user.email.characters.first.toUpperCase(), style: TextStyle(color: c.text, fontSize: 14)),
    );
    return IconButton(
      tooltip: expired ? '登入已過期，請重新登入' : user.email,
      icon: expired ? Badge(backgroundColor: c.danger, child: avatar) : avatar,
      onPressed: () => showAccountSheet(context, ref, user),
    );
  }
}

Future<void> signInFlow(BuildContext context, WidgetRef ref) async {
  try {
    await ref.read(authServiceProvider).signIn();
    if (context.mounted) toast(context, '已登入');
  } on DataOfAnotherAccount catch (e) {
    // Said in a dialog, not a passing message: it tells what to do, and that nothing was signed in.
    if (context.mounted) await _tell(context, e.toString());
  } catch (e) {
    AppLog.warn('auth.sign_in_failed', {'type': e.runtimeType.toString()});
    if (context.mounted) toast(context, signInMessage(e), duration: const Duration(seconds: 5));
  }
}

Future<void> _tell(BuildContext context, String message) => showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        content: Text(message),
        actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('好'))],
      ),
    );

/// Signed in already, or asks (with [message]) and signs in now. true when signed in afterwards.
Future<bool> ensureSignedIn(BuildContext context, WidgetRef ref, String message) async {
  if (ref.read(authUserProvider) != null) return true;
  final ok = await confirmDialog(context, message: message, confirm: '登入');
  if (!ok || !context.mounted) return false;
  await signInFlow(context, ref);
  return context.mounted && ref.read(authUserProvider) != null;
}

/// What a failed sign-in tells the user.
@visibleForTesting
String signInMessage(Object e) {
  if (e is DataOfAnotherAccount || e is SignOutUnderway) return e.toString();
  if (e is SessionRefused && e.code == SessionRefused.signedOutEverywhere) {
    return '這個帳號剛登出所有裝置，這次拿到的是之前的登入資料。請再按一次登入；還是不行的話，請過幾分鐘再試。';
  }
  final text = e.toString();
  if (text.contains('canceled')) return '已取消登入';
  if (text.contains('還沒設定')) return text.replaceFirst('Bad state: ', '');
  return '登入沒有成功，請稍後再試';
}

Future<void> showAccountSheet(BuildContext context, WidgetRef ref, SignedInUser u) async {
  final auth = ref.read(authServiceProvider);
  final expired = auth.state == AuthState.sessionExpired;
  final action = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: const Icon(Icons.account_circle_rounded),
            title: Text(u.name ?? u.email),
            subtitle: Text(u.email),
          ),
          if (expired)
            ListTile(
              leading: Icon(Icons.login_rounded, color: ctx.colors.danger),
              title: const Text('重新登入'),
              subtitle: const Text('登入已過期。手機上的日記不受影響，重新登入後才能使用需要連線的功能。'),
              onTap: () => Navigator.pop(ctx, 'relogin'),
            ),
          ListTile(
            leading: const Icon(Icons.logout_rounded),
            title: const Text('登出'),
            onTap: () => Navigator.pop(ctx, 'logout'),
          ),
          if (!expired && ref.read(apiClientProvider).configured)
            ListTile(
              leading: const Icon(Icons.devices_rounded),
              title: const Text('登出所有裝置'),
              subtitle: const Text('用這個帳號登入的其他手機也會登出'),
              onTap: () => Navigator.pop(ctx, 'logout_all'),
            ),
        ],
      ),
    ),
  );
  if (!context.mounted) return;
  if (action == 'relogin') return signInFlow(context, ref);
  if (action == 'logout_all') return signOutEverywhere(context, ref);
  if (action == 'logout') await signOutFlow(context, ref);
}

/// Why signing out has to wait, or null: what is under way would be cut off by the deletion.
String? _signOutMustWait(WidgetRef ref) {
  if (ref.read(exportServiceProvider).step.value != null) return '正在匯出或匯入，請等它完成再登出';
  if (ref.read(syncEngineProvider).busy) return '正在同步，請等它完成再登出';
  return null;
}

/// 登出 from the account sheet, and the second half of 登出所有裝置. true when signed out.
///
/// - 「登入已過期」: signs out and deletes nothing; the diaries stay this account's (the user can't be
///   asked to make sure they are in the cloud, and a deletion is not what an expired sign-in should
///   bring).
/// - Otherwise this phone's data goes with the sign-out (AccountWipe), after saying what would be lost:
///   with 「日記與雲端同步」 on, a pass first, then what only this phone has; with it off, that everything
///   goes. Every question defaults to keeping everything. AccountWipe looks at the sign-in again once the
///   sync is stopped.
/// - Not while an export, an import or a sync pass runs.
///
/// [afterRevoke]: the backend has signed the account out everywhere already, so this phone signs out
/// whatever comes: only the deletion can be declined or have to wait, and then the data stays.
Future<bool> signOutFlow(BuildContext context, WidgetRef ref, {bool afterRevoke = false}) async {
  final auth = ref.read(authServiceProvider);
  Future<bool> outKeepingData(String message) async {
    await auth.signOut();
    if (context.mounted) toast(context, message, duration: const Duration(seconds: 6));
    return true;
  }

  if (!afterRevoke && auth.state == AuthState.sessionExpired) {
    final ok = await confirmDialog(context,
        message: '登入已過期，這次登出不會刪除手機上的資料；要刪除，請先重新登入再登出。', confirm: '登出');
    if (!ok) return false;
    return outKeepingData('已登出，手機上的資料都還在');
  }
  if (_signOutMustWait(ref) case final why?) {
    if (afterRevoke) return outKeepingData('其他裝置都已登出。$why才能刪除手機上的資料；這支手機已登出，資料都還在。');
    toast(context, why, duration: const Duration(seconds: 4));
    return false;
  }
  const keptAfterRevoke = '其他裝置都已登出。這支手機已登出，手機上的資料都還在。';
  final sync = ref.read(syncEngineProvider);
  LeftOnPhone? shown;
  final bool go;
  if (await sync.diariesOn) {
    if (!context.mounted) return false;
    final left = await _whileShowing(context, '正在同步，確認資料都在雲端', sync.beforeSignOut);
    shown = left;
    if (!context.mounted) return false;
    go = left.nothing ? await _allInCloud(context) : await _onlyHere(context, left);
  } else {
    if (!context.mounted) return false;
    final choice = await _notSynced(context);
    if (choice == 'export' && context.mounted) {
      ref.read(shellProvider.notifier).open(SubPage('匯入/匯出', (_) => const ImportExportPage()));
    }
    go = choice == 'delete';
  }
  if (!go || !context.mounted) return afterRevoke ? outKeepingData(keptAfterRevoke) : false;
  // Kept now: the main screen gives way to the first-launch page as the data goes.
  final messenger = ScaffoldMessenger.maybeOf(context);
  final shell = ref.read(shellProvider.notifier);
  void say(String text) => messenger
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text), duration: const Duration(seconds: 5)));
  final SignOutResult result;
  try {
    result = await _whileShowing(
        context, '正在登出並刪除手機上的資料', () => ref.read(accountWipeProvider).signOutAndWipe(shown: shown));
  } on SignOutChanged catch (e) {
    if (afterRevoke) return outKeepingData(keptAfterRevoke);
    say(e.toString());
    return false;
  } on SignOutStopped catch (e) {
    if (afterRevoke) return outKeepingData(keptAfterRevoke);
    say(e.message);
    return false;
  } catch (e, st) {
    AppLog.error('account_wipe.failed', e, st);
    // Signed out by now, or not at all; what is left of the deletion goes at the next start.
    if (afterRevoke && auth.user != null) await auth.signOut();
    final out = auth.user == null;
    say(out ? '已登出，但手機上的資料還沒刪除完，請按「重試」' : '沒有登出，請稍後再試');
    if (out) shell.close();
    return out;
  }
  if (result == SignOutResult.keptData) {
    say('登入已過期，這次只登出，手機上的資料都還在');
    return true;
  }
  // The next to sign in starts on the main screen, not on a page of this account's.
  shell.close();
  say('已登出，手機上的資料已刪除');
  return true;
}

/// Runs [work] behind a dialog that can't be closed meanwhile.
Future<T> _whileShowing<T>(BuildContext context, String text, Future<T> Function() work) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  unawaited(showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => PopScope(
      canPop: false,
      child: AlertDialog(
        content: Row(children: [
          const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5)),
          const SizedBox(width: 16),
          Flexible(child: Text('$text…')),
        ]),
      ),
    ),
  ));
  try {
    return await work();
  } finally {
    navigator.pop();
  }
}

/// Everything is in the cloud.
Future<bool> _allInCloud(BuildContext context) => confirmDialog(context,
    message: '登出後，這支手機上的日記、圖片與影片會刪除；雲端硬碟裡的保留，之後用同一個帳號登入可以取回。', confirm: '登出');

/// Something is only here: keeping it is what a tap anywhere but the red button does.
Future<bool> _onlyHere(BuildContext context, LeftOnPhone left) async {
  final what = [
    '${left.diaries} 篇日記',
    '${left.files} 個圖片與影片',
    if (left.drafts > 0) '${left.drafts} 則還沒儲存的編輯',
  ].join('、');
  final message = left.unsure == null
      ? '還有 $what只在這支手機上，現在登出會永久遺失。'
      : '這次沒有同步成功（${left.unsure}），沒辦法確認手機上的資料都在雲端。'
          '${left.diaries + left.files + left.drafts > 0 ? '至少還有 $what只在這支手機上。' : ''}'
          '現在登出，只在這支手機上的資料會永久遺失。';
  return await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          content: Text(message),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              style: TextButton.styleFrom(foregroundColor: ctx.colors.danger),
              child: const Text('仍要刪除並登出'),
            ),
            FilledButton(autofocus: true, onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          ],
        ),
      ) ??
      false;
}

/// 「日記與雲端同步」 is off: 'export', 'delete', or null to keep everything.
Future<String?> _notSynced(BuildContext context) => showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        content: const Text('這支手機的日記沒有同步到雲端。登出會刪除手機上的全部資料，沒有匯出備份就救不回來。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'delete'),
            style: TextButton.styleFrom(foregroundColor: ctx.colors.danger),
            child: const Text('刪除並登出'),
          ),
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(autofocus: true, onPressed: () => Navigator.pop(ctx, 'export'), child: const Text('先去匯出')),
        ],
      ),
    );

/// 登出所有裝置: the backend stops every pass this account was given so far, then this phone signs out the
/// way 登出 does (signOutFlow). Nothing changes here when the backend can't be reached or refuses: the
/// other phones would still be signed in.
Future<void> signOutEverywhere(BuildContext context, WidgetRef ref) async {
  if (_signOutMustWait(ref) case final why?) {
    toast(context, why, duration: const Duration(seconds: 4));
    return;
  }
  final ok = await confirmDialog(context,
      message: '要登出所有裝置嗎？用這個帳號登入的每一支手機（包括這支）都要重新登入，才能使用需要連線的功能。'
          '其他手機上的日記會保留；這支手機接著照「登出」處理，會先告訴你手機上的資料會怎樣。',
      confirm: '登出所有裝置');
  if (!ok || !context.mounted) return;
  try {
    await ref.read(apiClientProvider).revokeAllSessions();
  } on ApiError catch (e) {
    AppLog.warn('auth.revoke_all_failed', {'status': e.status, 'code': e.code});
    if (context.mounted) toast(context, '沒有登出：${e.message}', duration: const Duration(seconds: 5));
    return;
  } on NotSignedIn {
    if (context.mounted) toast(context, '登入已過期，請先重新登入再試', duration: const Duration(seconds: 5));
    return;
  }
  AppLog.info('auth.revoked_all');
  // ★ Signed out whatever the user answers next: the pass here was stopped with the others'.
  if (!context.mounted) {
    await ref.read(authServiceProvider).signOut();
    return;
  }
  await signOutFlow(context, ref, afterRevoke: true);
}
