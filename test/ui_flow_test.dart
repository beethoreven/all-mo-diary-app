import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:allmodiary/app.dart';
import 'package:allmodiary/core/log.dart';
import 'package:allmodiary/core/time.dart';
import 'package:allmodiary/data/database.dart';
import 'package:allmodiary/data/store.dart';
import 'package:allmodiary/domain/diary.dart';
import 'package:allmodiary/domain/mood.dart';
import 'package:allmodiary/services/account_wipe.dart';
import 'package:allmodiary/services/api_client.dart';
import 'package:allmodiary/services/auth_service.dart';
import 'package:allmodiary/services/daily_check.dart';
import 'package:allmodiary/services/diagnostics.dart';
import 'package:allmodiary/services/export_crypto.dart';
import 'package:allmodiary/services/export_service.dart';
import 'package:allmodiary/services/font_manager.dart';
import 'package:allmodiary/services/cache_leftovers.dart';
import 'package:allmodiary/services/housekeeping.dart';
import 'package:allmodiary/services/image_service.dart';
import 'package:allmodiary/services/sync_engine.dart';
import 'package:allmodiary/services/video_service.dart';
import 'package:allmodiary/state/providers.dart';
import 'package:allmodiary/ui/editor/diary_page.dart';
import 'package:allmodiary/ui/editor/toolbar.dart';
import 'package:allmodiary/ui/editor/video_player_page.dart';
import 'package:allmodiary/ui/editor/video_trim_page.dart';
import 'package:allmodiary/ui/settings/import_export_page.dart';
import 'package:allmodiary/ui/widgets/common.dart';
import 'package:allmodiary/ui/widgets/mood.dart';
import 'package:archive/archive.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:file_picker/file_picker.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:flutter_quill/flutter_quill.dart' show QuillEditor;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import 'fake_video_player.dart';
import 'services/fake_cloud.dart';
import 'services/fake_pictures.dart';
import 'services/fake_video.dart';

/// "Now" in tests: 2026-11-11 12:00 in Taipei, whatever the computer's time zone.
final fixedNow = DateTime.utc(2026, 11, 11, 4);

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late Directory images;

  /// The phone's no-backup folder: the pass, the usage log, crash texts. Apart from [images], which signing
  /// out deletes.
  late Directory noBackup;

  setUp(() {
    GoogleSignInPlatform.instance = _NoGooglePlatform();
    TimeRules.now = () => fixedNow;
    images = Directory.systemTemp.createTempSync('amd_ui_');
    noBackup = Directory.systemTemp.createTempSync('amd_ui_nobackup_');
  });

  tearDown(() {
    TimeRules.now = DateTime.now;
    // Signing out deletes the phone's image folder, which is this one in these tests.
    if (images.existsSync()) images.deleteSync(recursive: true);
    noBackup.deleteSync(recursive: true);
    AppLog.debugReset();
  });

  Future<Store> pumpApp(
    WidgetTester tester, {
    String? name = '小明',
    List<DiaryInput> diaries = const [],
    bool signedIn = false,
    List<Override> overrides = const [],
    Map<String, String> settings = const {},
    Size size = const Size(1080, 2400),
    Future<void> Function(Store store)? before,
    ApiClient Function(AuthService auth)? api,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final store = Store(AppDb(NativeDatabase.memory()), imagesDir: images);
    final auth = AuthService(StoreAuthStorage(store, passDir: noBackup.path));
    await tester.runAsync(() async {
      if (name != null) await store.setSetting(Keys.userName, name);
      for (final e in settings.entries) {
        await store.setSetting(e.key, e.value);
      }
      for (final d in diaries) {
        await store.save(d);
      }
      await before?.call(store);
      if (signedIn) {
        await store.setSetting('auth_user', jsonEncode({'sub': 'u1', 'email': 'me@example.com', 'name': '小明'}));
      }
      await auth.init();
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          storeProvider.overrideWithValue(store),
          authServiceProvider.overrideWithValue(auth),
          diagnosticsProvider.overrideWithValue(Diagnostics(store)..noBackupDir = noBackup.path),
          // No backend in UI tests: the daily check and feedback stay off the network.
          apiClientProvider.overrideWithValue(api?.call(auth) ?? ApiClient(baseUrl: '')),
          // No phone to ask about its network.
          wifiArrivedProvider.overrideWithValue(const Stream<void>.empty()),
          ...overrides,
        ],
        child: const AllMoDiaryApp(),
      ),
    );
    await settle(tester);
    return store;
  }

  appTest('first launch asks for a name, then shows「名字的日記」and the tabs', (tester) async {
    await pumpApp(tester, name: null);
    expect(find.text('設定名字'), findsOneWidget);
    // Start fresh, or bring earlier diaries back.
    expect(find.text('從匯出檔匯入'), findsOneWidget);
    expect(find.text('從雲端取回'), findsOneWidget);
    await tester.tap(find.text('設定名字'));
    await settle(tester);
    await tester.enterText(find.byType(TextField), '  小美  ');
    await tester.pump();
    await tester.tap(find.text('確定'));
    await settle(tester);
    expect(find.text('小美的日記'), findsOneWidget);
    for (final tab in ['行事曆', '篩選', '搜尋', '即將推出']) {
      expect(find.text(tab), findsOneWidget);
    }
  });

  appTest('a small screen with text at twice the size: the tab bar does not overflow on any tab', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await pumpApp(tester, size: const Size(720, 1280));
    expect(tester.takeException(), isNull);
    for (final tab in ['行事曆', '篩選', '搜尋', '即將推出']) {
      expect(find.text(tab), findsOneWidget);
    }
    for (final tab in ['篩選', '搜尋', '行事曆']) {
      await tester.tap(find.text(tab));
      await settle(tester);
      expect(tester.takeException(), isNull, reason: '選到「$tab」時圖示變大、字變粗');
    }
  });

  group('forced update', () {
    const release = 'https://github.com/beethoreven/all-mo-diary-app/releases/latest';
    late _FakeLauncher launcher;

    setUp(() => UrlLauncherPlatform.instance = launcher = _FakeLauncher());

    Future<void> blocked(WidgetTester tester, String url,
        {String reason = '', Size? size, bool signedIn = false, List<Override> overrides = const []}) async {
      await pumpApp(tester,
          signedIn: signedIn,
          overrides: [appVersionProvider.overrideWithValue('1.0.0'), ...overrides],
          size: size ?? const Size(1080, 2400),
          settings: {
        CheckKeys.forceMin: '9.0.0',
        CheckKeys.forceUrl: url,
        CheckKeys.forceReason: reason,
      });
      expect(find.text('請更新全心日記'), findsOneWidget);
    }

    appTest('still lets you export', (tester) async {
      await blocked(tester, release);
      await tester.tap(find.text('匯出日記'));
      await settle(tester);
      expect(find.text('匯入／匯出'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '匯出'), findsOneWidget);
    });

    appTest('our release link opens from the button and from the address, and can be copied', (tester) async {
      final copied = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String);
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await blocked(tester, release);
      await tester.tap(find.text('前往更新'));
      await tester.pump();
      await tester.tap(find.text(release));
      await tester.pump();
      expect(launcher.opened, [release, release]);
      await tester.tap(find.byTooltip('複製更新網址'));
      await tester.pump();
      expect(copied, [release]);
      expect(find.text('已複製更新網址'), findsOneWidget);
      await settle(tester);
    });

    appTest('a link that is not ours is neither shown nor opened: the website is', (tester) async {
      await blocked(tester, 'https://example.com/all-mo-diary.apk');
      expect(find.textContaining('example.com'), findsNothing);
      expect(find.text(UpdateLinks.website), findsOneWidget);
      await tester.tap(find.text('前往更新'));
      await tester.pump();
      expect(launcher.opened, [UpdateLinks.website]);
      expect(find.textContaining('更新網址不對'), findsOneWidget);
      await settle(tester);
    });

    appTest('not signed in (or the sign-in expired): the page has a sign-in button, as checking again needs one',
        (tester) async {
      await blocked(tester, release);
      expect(find.text('登入 Google 帳號'), findsOneWidget);
    });

    appTest('signed in: no sign-in button', (tester) async {
      await blocked(tester, release, signedIn: true);
      expect(find.text('登入 Google 帳號'), findsNothing);
    });

    appTest('opening the app on this page checks by itself, and so does returning to it', (tester) async {
      late _CountingCheck check;
      await blocked(tester, release, overrides: [
        dailyCheckProvider.overrideWith((ref) => check = _CountingCheck(
            store: ref.watch(storeProvider),
            auth: ref.watch(authServiceProvider),
            api: ref.watch(apiClientProvider),
            appVersion: () => '1.0.0')),
      ]);
      expect(check.runs, 1, reason: 'the minimum may have been lowered since: without this only 重新檢查 would find out');
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await settle(tester);
      expect(check.runs, 2, reason: 'how often it really asks the server is up to DailyCheckService.maybeRun');
    });

    appTest('no link set: the website', (tester) async {
      await blocked(tester, '');
      await tester.tap(find.text(UpdateLinks.website));
      await tester.pump();
      expect(launcher.opened, [UpdateLinks.website]);
      expect(find.textContaining('更新網址不對'), findsNothing);
    });

    appTest('the smallest screen at a large text size: no overflow, every button reachable', (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 1.15;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await blocked(tester, release,
          reason: '這是一段比較長的更新原因，用來確認小螢幕放大字級時版面不會超出畫面。', size: const Size(960, 1920));
      expect(tester.takeException(), isNull);
      for (final f in [
        find.text('前往更新'),
        find.byTooltip('複製更新網址'),
        find.text('重新檢查'),
        find.text('登入 Google 帳號'),
        find.text('匯出日記'),
      ]) {
        await tester.scrollUntilVisible(f, 50, scrollable: find.byType(Scrollable).first);
        expect(f.hitTestable(), findsOneWidget);
      }
    });
  });

  appTest('tap an empty day → write → save → view; the calendar shows the dotted face', (tester) async {
    final store = await pumpApp(tester);
    expect(find.text('日記'), findsNothing);
    await tester.tap(find.bySemanticsLabel(RegExp(r'^2026/11/11（三），沒有日記$')));
    await settle(tester);
    expect(find.text('2026/11/11（三）'), findsOneWidget);
    expect(find.text('儲存'), findsOneWidget);
    expect(find.byType(DiaryToolbar), findsOneWidget);

    // No title → refused.
    await tester.tap(find.text('儲存'));
    await settle(tester);
    expect(find.text('請輸入標題'), findsOneWidget);

    await tester.enterText(find.widgetWithText(TextField, '標題'), '下雨天');
    await tester.tap(find.text('儲存'));
    await settle(tester);
    expect(find.text('編輯'), findsOneWidget);
    expect(find.text('刪除'), findsOneWidget);
    expect(find.byType(DiaryToolbar), findsNothing);

    await tester.tap(find.text('返回'));
    await settle(tester);
    // No mood: the dotted face without a word.
    expect(find.bySemanticsLabel(RegExp(r'^2026/11/11（三），有日記$')), findsOneWidget);
    expect(find.text('日記'), findsNothing);
    expect(find.text('無'), findsNothing);
    final saved = await tester.runAsync(() => store.diaryOn(const Day(2026, 11, 11)));
    expect(saved!.title, '下雨天');
    expect(saved.mood, isNull);
  });

  appTest('what is being written is kept as a draft every 3 seconds, but no timer runs while the app is away',
      (tester) async {
    final store = await pumpApp(tester);
    await tester.tap(find.bySemanticsLabel(RegExp(r'^2026/11/11（三），沒有日記$')));
    await settle(tester);
    Finder title() => find.widgetWithText(TextField, '標題');
    await tester.enterText(title(), '第一句');
    await tester.pump(const Duration(seconds: 3));
    await settle(tester);
    Future<String> drafted() async => (await tester.runAsync(store.drafts))!.single.title;
    expect(await drafted(), '第一句');

    void lifecycle(List<AppLifecycleState> states) {
      for (final state in states) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
    }

    lifecycle([AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]);
    await settle(tester);
    // Something that changes the text while away (here typed by the test) waits for the return.
    await tester.enterText(find.byType(TextField).first, '第二句');
    await tester.pump(const Duration(seconds: 10));
    await settle(tester);
    expect(await drafted(), '第一句', reason: 'the draft timer is stopped while the app is in the background');

    lifecycle([AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]);
    await tester.pump(const Duration(seconds: 3));
    await settle(tester);
    expect(await drafted(), '第二句', reason: 'back in the app, within the 3 seconds again');
  });

  appTest('an open diary nobody types in is not read again and again for the draft; a new mood counts', (tester) async {
    final store = await pumpApp(tester);
    await tester.tap(find.bySemanticsLabel(RegExp(r'^2026/11/11（三），沒有日記$')));
    await settle(tester);
    await tester.enterText(find.widgetWithText(TextField, '標題'), '寫好了');
    await tester.pump(const Duration(seconds: 3));
    await settle(tester);
    expect((await tester.runAsync(store.drafts))!.single.title, '寫好了');
    final reads = DiaryPage.draftReads;
    await tester.pump(const Duration(seconds: 30));
    await settle(tester);
    expect(DiaryPage.draftReads, reads, reason: 'nothing changed: the whole diary is not serialized every 3 seconds');
    await tester.tap(find.bySemanticsLabel('心情：無'));
    await settle(tester);
    await tester.tap(find.text('開心').last);
    await settle(tester);
    await tester.pump(const Duration(seconds: 3));
    await settle(tester);
    expect(DiaryPage.draftReads, reads + 1);
    expect((await tester.runAsync(store.drafts))!.single.mood, Mood.happy.code);
  });

  group('mood', () {
    Future<void> pick(WidgetTester tester, String from, String to) async {
      await tester.tap(find.bySemanticsLabel('心情：$from'));
      await settle(tester);
      for (final word in ['無', '平靜', '開心', '憤怒', '憂鬱', '難受', '緊張', '愉悅', '好笑', '幸福', '可愛', '累累', '感動']) {
        expect(find.text(word), findsWidgets, reason: 'the list offers $word');
      }
      await tester.tap(find.text(to).last);
      await settle(tester);
    }

    appTest('picked while writing: shown when viewing and on the calendar', (tester) async {
      final store = await pumpApp(tester);
      await tester.tap(find.bySemanticsLabel(RegExp(r'^2026/11/11（三），沒有日記$')));
      await settle(tester);
      expect(find.bySemanticsLabel('心情：無'), findsOneWidget);
      await tester.enterText(find.widgetWithText(TextField, '標題'), '晴天');
      await pick(tester, '無', '開心');
      expect(find.bySemanticsLabel('心情：開心'), findsOneWidget);
      await tester.tap(find.text('儲存'));
      await settle(tester);

      // Viewing: the mood next to the title, not a button.
      expect(find.text('開心'), findsOneWidget);
      expect(find.byType(PopupMenuButton<({Mood? mood})>), findsNothing);

      await tester.tap(find.text('返回'));
      await settle(tester);
      expect(find.bySemanticsLabel(RegExp(r'^2026/11/11（三），有日記，心情開心$')), findsOneWidget);
      expect(find.text('開心'), findsOneWidget);
      final saved = await tester.runAsync(() => store.diaryOn(const Day(2026, 11, 11)));
      expect(saved!.mood, Mood.happy);
    });

    appTest('changing only the mood counts as a change; 無 takes it away again', (tester) async {
      final store = await pumpApp(tester,
          diaries: [DiaryInput(day: const Day(2026, 11, 5), title: '心情', body: DiaryBody.empty, mood: Mood.calm)]);
      expect(find.text('平靜'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel(RegExp(r'^2026/11/05（四），有日記，心情平靜$')));
      await settle(tester);
      await tester.tap(find.text('編輯'));
      await settle(tester);
      await pick(tester, '平靜', '感動');
      await tester.tap(find.text('取消'));
      await settle(tester);
      expect(find.text('要放棄這次的修改嗎？'), findsOneWidget);
      await tester.tap(find.text('繼續寫'));
      await settle(tester);

      await pick(tester, '感動', '無');
      await tester.tap(find.text('儲存'));
      await settle(tester);
      expect(find.text('無'), findsNothing, reason: 'viewing shows nothing when no mood is chosen');
      final saved = await tester.runAsync(() => store.diaryOn(const Day(2026, 11, 5)));
      expect(saved!.mood, isNull);
    });

    appTest('on the calendar the face of no mood sits where a mood face does', (tester) async {
      await pumpApp(tester, diaries: [
        DiaryInput(day: const Day(2026, 11, 3), title: '沒心情', body: DiaryBody.empty),
        DiaryInput(day: const Day(2026, 11, 4), title: '有心情', body: DiaryBody.empty, mood: Mood.nervous),
      ]);
      Offset faceIn(String day) => tester.getCenter(find.descendant(
          of: find.bySemanticsLabel(RegExp('^2026/11/$day')), matching: find.byType(MoodFace)));
      final plain = faceIn('03'), mood = faceIn('04');
      expect(plain.dy, mood.dy);
      final cell = tester.getRect(find.bySemanticsLabel(RegExp(r'^2026/11/03')));
      final moodCell = tester.getRect(find.bySemanticsLabel(RegExp(r'^2026/11/04')));
      expect(plain.dx - cell.left, closeTo(mood.dx - moodCell.left, 0.01), reason: 'not centred on its own');
      expect(find.text('緊張'), findsOneWidget);
    });

    appTest('the smallest screen at a large text size: the title and the mood box fit', (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 1.3;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await pumpApp(tester,
          size: const Size(960, 1920),
          diaries: [DiaryInput(day: const Day(2026, 11, 5), title: '一二三四五六七八九十一二三四五六七八九十', body: DiaryBody.empty, mood: Mood.gloomy)]);
      expect(tester.takeException(), isNull);
      await tester.tap(find.bySemanticsLabel(RegExp(r'^2026/11/05')));
      await settle(tester);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('編輯'));
      await settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.bySemanticsLabel('心情：憂鬱').hitTestable(), findsOneWidget);
    });
  });

  appTest('cancel with something written asks first', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.bySemanticsLabel(RegExp(r'^2026/11/11')));
    await settle(tester);
    await tester.enterText(find.widgetWithText(TextField, '標題'), 'x');
    await tester.tap(find.text('取消'));
    await settle(tester);
    expect(find.text('要放棄這篇還沒儲存的日記嗎？'), findsOneWidget);
    await tester.tap(find.text('放棄'));
    await settle(tester);
    expect(find.text('小明的日記'), findsOneWidget);
  });

  appTest('delete needs a confirm and then typing 刪除日記', (tester) async {
    final store = await pumpApp(
      tester,
      diaries: [DiaryInput(day: const Day(2026, 11, 5), title: '要刪的', body: DiaryBody.empty)],
    );
    await tester.tap(find.bySemanticsLabel(RegExp(r'^2026/11/05（四），有日記$')));
    await settle(tester);
    await tester.tap(find.text('刪除'));
    await settle(tester);
    await tester.tap(find.widgetWithText(FilledButton, '刪除'));
    await settle(tester);
    final confirm = find.widgetWithText(FilledButton, '刪除');
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    await tester.enterText(find.byType(TextField), '刪除日記');
    await tester.pump();
    expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);
    await tester.tap(confirm);
    await settle(tester);
    expect(find.text('小明的日記'), findsOneWidget);
    expect(await tester.runAsync(() => store.diaryOn(const Day(2026, 11, 5))), isNull);
  });

  appTest('search: blank asks for text; results list oldest first; nothing → 沒有結果', (tester) async {
    await pumpApp(
      tester,
      diaries: [
        DiaryInput(day: const Day(2026, 11, 9), title: 'An Apple', body: DiaryBody.empty),
        DiaryInput(day: const Day(2026, 11, 2), title: 'apple pie', body: DiaryBody.empty),
      ],
    );
    await tester.tap(find.text('搜尋'));
    await settle(tester);
    await tester.tap(find.byTooltip('搜尋'));
    await settle(tester);
    expect(find.text('請輸入要搜尋的文字'), findsOneWidget);

    await tester.enterText(find.widgetWithText(TextField, '搜尋文字'), ' APPLE ');
    await tester.tap(find.byTooltip('搜尋'));
    await settle(tester);
    final first = tester.getTopLeft(find.text('apple pie')).dy;
    final second = tester.getTopLeft(find.text('An Apple')).dy;
    expect(first, lessThan(second));

    await tester.enterText(find.widgetWithText(TextField, '搜尋文字'), 'banana');
    await tester.tap(find.byTooltip('搜尋'));
    await settle(tester);
    expect(find.text('沒有結果'), findsOneWidget);
  });

  appTest('filter tab lists this year by default and shows 沒有結果 for an empty month', (tester) async {
    await pumpApp(
      tester,
      diaries: [DiaryInput(day: const Day(2026, 3, 1), title: '三月', body: DiaryBody.empty)],
    );
    await tester.tap(find.text('篩選'));
    await settle(tester);
    // Year, 「月：不指定」 and 「日：不指定」 fit on one line on a 360 dp wide phone.
    final rowY = tester.getCenter(find.text('2026 年').last).dy;
    expect(tester.getCenter(find.text('月：不指定')).dy, rowY);
    expect(tester.getCenter(find.text('日：不指定')).dy, rowY);
    expect(find.text('三月'), findsOneWidget);
    expect(find.text('2026/03/01（日）'), findsOneWidget);
    await tester.tap(find.text('月：不指定'));
    await settle(tester);
    await tester.tap(find.text('4 月'));
    await settle(tester);
    expect(find.text('沒有結果'), findsOneWidget);
  });

  appTest('signed out shows the Google sign-in button', (tester) async {
    await pumpApp(tester);
    expect(find.byTooltip('用 Google 帳號登入'), findsOneWidget);
  });

  appTest('a remembered account is signed in on launch (restart test at the UI level)', (tester) async {
    await pumpApp(tester, signedIn: true);
    expect(find.byTooltip('用 Google 帳號登入'), findsNothing);
    expect(find.byTooltip('me@example.com'), findsOneWidget);
    expect((GoogleSignInPlatform.instance as _NoGooglePlatform).lightweightCalls, 0);
  });

  appTest('the ⋮ menu opens the terms and the privacy policy', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.byTooltip('更多'));
    await settle(tester);
    await tester.tap(find.text('隱私權政策'));
    await settle(tester);
    expect(find.textContaining('你寫的日記、圖片與影片只存在你的手機'), findsOneWidget);
    await tester.tap(find.byTooltip('返回'));
    await settle(tester);
    await tester.tap(find.byTooltip('更多'));
    await settle(tester);
    await tester.tap(find.text('使用者條款'));
    await settle(tester);
    expect(find.textContaining('歡迎使用「全心日記」'), findsOneWidget);
  });

  appTest('an export still running after leaving the page: opened again, it shows that and offers no second run',
      (tester) async {
    await pumpApp(tester);
    final container = ProviderScope.containerOf(tester.element(find.byType(AllMoDiaryApp)), listen: false);
    final service = container.read(exportServiceProvider);
    expect(service.begin('正在匯出，請勿關閉 App'), isTrue); // started on an earlier visit to the page
    await tester.tap(find.byIcon(Icons.more_vert_rounded));
    await settle(tester);
    await tester.tap(find.text('匯入/匯出'));
    // A spinner is showing, so no pumpAndSettle.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    Finder button(String label) =>
        find.ancestor(of: find.text(label), matching: find.byWidgetPredicate((w) => w is ButtonStyleButton));
    expect(find.text('正在匯出，請勿關閉 App…'), findsOneWidget);
    expect(tester.widget<ButtonStyleButton>(button('匯出')).onPressed, isNull);
    expect(tester.widget<ButtonStyleButton>(button('匯入')).onPressed, isNull);
    expect(service.begin('正在讀取匯出檔'), isFalse, reason: 'one export or import at a time');
    service.end();
    await tester.pump();
    expect(tester.widget<ButtonStyleButton>(button('匯出')).onPressed, isNotNull);
  });

  Override syncWith(FakeCloud cloud) => syncEngineProvider.overrideWith((ref) {
        final engine = SyncEngine(
            store: ref.watch(storeProvider), auth: ref.watch(authServiceProvider), cloud: ({required interactive}) => cloud);
        ref.onDispose(engine.dispose);
        return engine;
      });

  appTest('first launch → 從雲端取回: the name and the diaries come back, then the main screen opens', (tester) async {
    GoogleSignInPlatform.instance = FakeGoogle(); // Drive access granted
    final cloud = FakeCloud();
    final at = fixedNow.millisecondsSinceEpoch;
    Uint8List json(Object v) => Uint8List.fromList(utf8.encode(jsonEncode(v)));
    await tester.runAsync(() async {
      await cloud.createAppData('amd_profile.json', json({'v': 1, 'user_name': '小美'}), props: {'u': '$at'});
      await cloud.createAppData(
          'amd_diary_d1.json',
          json({'v': 1, 'id': 'd1', 'day': '2026-11-10', 'title': '雲端的日記', 'body': DiaryBody.empty,
            'created_at': at, 'updated_at': at, 'deleted': false}),
          props: {'u': '$at', 'd': '0', 'day': '2026-11-10'});
    });
    final store = await pumpApp(tester, name: null, signedIn: true, overrides: [syncWith(cloud)]);
    await tester.tap(find.text('從雲端取回'));
    await settle(tester);
    expect(find.text('小美的日記'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp(r'^2026/11/10（二），有日記$')), findsOneWidget);
    expect(await tester.runAsync(() => store.getSetting(SyncKeys.diaries)), '1', reason: 'sync stays on');
  });

  appTest('first launch → 從雲端取回 with nothing in the cloud: says so and stays on the first page', (tester) async {
    GoogleSignInPlatform.instance = FakeGoogle();
    await pumpApp(tester, name: null, signedIn: true, overrides: [syncWith(FakeCloud())]);
    await tester.tap(find.text('從雲端取回'));
    await settle(tester);
    expect(find.textContaining('雲端上沒有找到之前同步的日記'), findsOneWidget);
    await tester.tap(find.text('好'));
    await settle(tester);
    expect(find.text('設定名字'), findsOneWidget);
  });

  appTest('importing a transfer package from the page brings its diaries in; the copy the picker made of the file '
      'doesn\'t stay, imported or refused', (tester) async {
    GoogleSignInPlatform.instance = FakeGoogle();
    // The app's cache folder, where Android's picker puts a copy of whatever is picked.
    final cache = Directory.systemTemp.createTempSync('amd_ui_cache_');
    final paths = PathProviderPlatform.instance, pickers = FilePickerPlatform.instance;
    final picker = _FilePicker();
    PathProviderPlatform.instance = _CacheFolder(cache.path);
    FilePickerPlatform.instance = picker;
    addTearDown(() {
      PathProviderPlatform.instance = paths;
      FilePickerPlatform.instance = pickers;
      _CacheFolder.remove(cache);
    });
    File copyOf(String name, Map<String, List<int>> entries) {
      final archive = Archive();
      entries.forEach((n, bytes) => archive.addFile(ArchiveFile(n, bytes.length, bytes)));
      return File(p.join(cache.path, 'file_picker', '3f2b8c1e-9a4d-4c7b-8e21-0d5f6a7b8c9d', name))
        ..createSync(recursive: true)
        ..writeAsBytesSync(ZipEncoder().encode(archive));
    }

    final store = await pumpApp(tester, signedIn: true, overrides: [syncWith(FakeCloud())]);
    final service =
        ProviderScope.containerOf(tester.element(find.byType(AllMoDiaryApp)), listen: false).read(exportServiceProvider);
    await tester.tap(find.byIcon(Icons.more_vert_rounded));
    await settle(tester);
    await tester.tap(find.text('匯入/匯出'));
    await settle(tester);

    /// Picks [file] for 匯入 and waits until the import has said [message] and finished with the file.
    Future<void> importFile(File file, String message) async {
      picker.next = file.path;
      await tester.tap(find.ancestor(of: find.text('匯入'), matching: find.byWidgetPredicate((w) => w is ButtonStyleButton)));
      // Every zip is taken for a file that isn't encrypted. While the question is open Android empties the
      // cache folder: what was picked is out of its reach by then.
      await waitForPlainWarning(tester);
      cache.deleteSync(recursive: true);
      await answerPlainWarning(tester);
      // The import reads and writes real files, so it gets turns until it is done. A spinner shows
      // meanwhile, so no pumpAndSettle.
      var said = false;
      for (var i = 0; i < 300 && !(said && service.step.value == null && _CacheFolder.work(cache).isEmpty); i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 50));
        said = said || find.textContaining(message).evaluate().isNotEmpty;
      }
      expect(said, isTrue, reason: 'the page should say「$message」');
      expect(service.step.value, isNull);
      await settle(tester);
    }

    final package = copyOf('transfer.zip', {
      'data.json': utf8.encode(jsonEncode({
        'format_version': ExportService.formatVersion,
        'user_name': null,
        'diaries': [
          {'id': 'd-moved', 'day': '2026-11-10', 'title': '搬過來的', 'body': DiaryBody.empty, 'created_at': 1, 'updated_at': 2},
        ],
      })),
    });
    await importFile(package, '匯入完成：新增 1 篇');
    expect((await tester.runAsync(() => store.diaryOn(const Day(2026, 11, 10))))!.title, '搬過來的');
    expect(_CacheFolder.work(cache), isEmpty, reason: 'a transfer package is not encrypted: its copy must not stay');

    final photos = copyOf('photos.zip', {'a.jpg': [1, 2]});
    await importFile(photos, '這不是全心日記的匯出檔');
    expect(_CacheFolder.work(cache), isEmpty, reason: 'a refused file\'s copy doesn\'t stay either');

    // Several files picked at once: the one that can't be imported is named with its reason, the
    // others come in, and no copy stays.
    Map<String, List<int>> diaryOn(String day, String title) => {
          'data.json': utf8.encode(jsonEncode({
            'format_version': ExportService.formatVersion,
            'user_name': null,
            'diaries': [
              {'id': 'd-$day', 'day': day, 'title': title, 'body': DiaryBody.empty, 'created_at': 1, 'updated_at': 2},
            ],
          })),
        };
    final batch = [
      copyOf('first.zip', diaryOn('2026-11-12', '第一包')),
      copyOf('holiday.zip', {'a.jpg': [1, 2]}),
      copyOf('third.zip', diaryOn('2026-11-13', '第三包')),
    ];
    picker.all = [for (final f in batch) f.path];
    await importFile(batch.last, '匯入了 2 個檔案：新增 2 篇');
    expect(find.textContaining('holiday.zip：這不是全心日記的匯出檔'), findsOneWidget);
    await tester.tap(find.text('好'));
    await settle(tester);
    expect((await tester.runAsync(() => store.diaryOn(const Day(2026, 11, 12))))!.title, '第一包');
    expect((await tester.runAsync(() => store.diaryOn(const Day(2026, 11, 13))))!.title, '第三包');
    expect(_CacheFolder.work(cache), isEmpty);
  });

  group('changing month', () {
    // The calendar opens on 2026/11 (fixedNow); a day of the month on screen tells which month it is.
    Finder november() => find.bySemanticsLabel(RegExp(r'^2026/11/11（三）'));
    Finder december() => find.bySemanticsLabel(RegExp(r'^2026/12/16（三）'));
    Finder october() => find.bySemanticsLabel(RegExp(r'^2026/10/14（三）'));
    Offset middle(WidgetTester tester) => tester.getCenter(november());

    appTest('a quick short flick changes month, in the direction of the flick', (tester) async {
      await pumpApp(tester);
      // 60 dp at 1000 dp a second: far from half the width, but a flick.
      await tester.flingFrom(middle(tester), const Offset(-60, 0), 1000);
      await settle(tester);
      expect(december(), findsOneWidget);
      await tester.flingFrom(tester.getCenter(december()), const Offset(60, 0), 1000);
      await settle(tester);
      expect(november(), findsOneWidget);
      await tester.flingFrom(tester.getCenter(november()), const Offset(60, 0), 1000);
      await settle(tester);
      expect(october(), findsOneWidget);
    });

    appTest('a slow short drag springs back; a slow drag past half the width changes month', (tester) async {
      await pumpApp(tester);
      final width = tester.view.physicalSize.width / tester.view.devicePixelRatio;
      // Slow (finger stops before letting go), a third of the width: back to November.
      final g = await tester.startGesture(middle(tester));
      for (var i = 0; i < 10; i++) {
        await g.moveBy(Offset(-width / 30, 0));
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pump(const Duration(milliseconds: 300));
      await g.up();
      await settle(tester);
      expect(november(), findsOneWidget);
      // Slow, past half: December.
      final g2 = await tester.startGesture(middle(tester));
      for (var i = 0; i < 20; i++) {
        await g2.moveBy(Offset(-width / 30, 0));
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pump(const Duration(milliseconds: 300));
      await g2.up();
      await settle(tester);
      expect(december(), findsOneWidget);
    });

    appTest('a quick flick that barely moves (a tap that slipped) changes nothing', (tester) async {
      await pumpApp(tester);
      await tester.flingFrom(middle(tester), const Offset(-15, 0), 1000);
      await settle(tester);
      expect(november(), findsOneWidget);
    });
  });

  appTest('turning a cloud switch on says it is syncing until the upload is done, then that it is done',
      (tester) async {
    GoogleSignInPlatform.instance = FakeGoogle();
    final cloud = FakeCloud();
    final gate = Completer<void>();
    cloud.beforeList = () => gate.future;
    await pumpApp(tester, signedIn: true, overrides: [syncWith(cloud)]);
    await tester.tap(find.byTooltip('更多'));
    await settle(tester);
    await tester.tap(find.text('App 設定'));
    await settle(tester);
    await tester.tap(find.text('日記與雲端同步'));
    await settle(tester);
    expect(find.text('正在同步日記，請稍候，不要關閉 App'), findsOneWidget);
    await tester.runAsync(() async {
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await settle(tester);
    expect(find.text('正在同步日記，請稍候，不要關閉 App'), findsNothing);
    expect(find.text('同步完成'), findsOneWidget);
  });

  appTest('字體設定 shows each font\'s source and licence statement on its row, installed or not', (tester) async {
    // The statement the CNS11643 font site asks products to show for its fonts.
    const source = '來源：數位發展部，CNS11643中文標準交換碼全字庫網站，https://www.cns11643.gov.tw';
    const notice = 'Copyright 2021 The Example Project Authors\nSIL Open Font License 1.1';
    final fonts = Directory('${images.path}/fonts')..createSync();
    File('${fonts.path}/2.otf').writeAsBytesSync([0]); // font 2 is installed
    final store = await pumpApp(tester, overrides: [fontManagerProvider.overrideWithValue(FontManager(fonts))]);
    await tester.runAsync(() => store.setSetting(
        CheckKeys.fonts,
        jsonEncode({
          'version': '20261124000000',
          'content': {
            'fonts': [
              {'id': 1, 'name': '全字庫正楷體', 'sort': 1, 'licensed': true, 'attribution': source, 'font_bytes': 59056348, 'download_bytes': 41589465},
              {'id': 2, 'name': '已安裝的字體', 'sort': 2, 'licensed': true, 'attribution': notice, 'font_bytes': 12000000},
              {'id': 3, 'name': '沒有說明的字體', 'sort': 3, 'licensed': false, 'font_bytes': 9000000, 'download_bytes': 6000000},
            ],
          },
        })));
    await tester.tap(find.byTooltip('更多'));
    await settle(tester);
    await tester.tap(find.text('App 設定'));
    await settle(tester);
    await tester.dragUntilVisible(find.text('字體設定'), find.byType(ListView).last, const Offset(0, -200));
    await settle(tester);
    await tester.tap(find.text('字體設定'));
    await settle(tester);

    expect(find.text('已安裝字體（2）'), findsOneWidget);
    expect(find.text('未安裝字體（2）'), findsOneWidget);
    expect(find.text(source), findsOneWidget, reason: 'shown before installing, where the font is offered');
    expect(find.text(notice), findsOneWidget, reason: 'and kept on the row once installed');
    // A font without a statement gets no empty line: only the two statements are on the page.
    expect(find.textContaining('來源'), findsOneWidget);
    expect(find.textContaining('Copyright'), findsOneWidget);
    // The rest of each row is as before.
    expect(find.text('有授權'), findsNWidgets(2));
    expect(find.text('未確認授權'), findsOneWidget);
    expect(find.byTooltip('安裝字體'), findsNWidgets(2));
    expect(find.byTooltip('刪除字體'), findsOneWidget);
  });

  group('messages are above everything', () {
    void expectOnTop(String text) => expect(find.text(text).hitTestable(), findsOneWidget, reason: text);

    appTest('over a dialog that is open and one opened afterwards, and it can still be answered', (tester) async {
      await pumpApp(tester);
      final page = tester.element(find.text('小明的日記'));
      for (final question in ['先開的', '後開的']) {
        confirmDialog(page, message: question).ignore();
        await tester.pump(const Duration(milliseconds: 500));
        if (question == '先開的') toast(page, '儲存沒有成功', duration: const Duration(seconds: 5));
        await tester.pump();
        expectOnTop('儲存沒有成功');
        expect(find.text('確定').hitTestable(), findsOneWidget);
      }
      await tester.pump(const Duration(seconds: 5));
      expect(find.text('儲存沒有成功'), findsNothing);
      await tester.tap(find.text('取消').last);
      await settle(tester);
      await tester.tap(find.text('取消'));
      await settle(tester);
    });

    appTest('over a bottom sheet, and above the keyboard', (tester) async {
      await pumpApp(tester);
      final page = tester.element(find.text('小明的日記'));
      showModalBottomSheet<void>(context: page, isScrollControlled: true, builder: (_) => const SizedBox(height: 700)).ignore();
      await settle(tester);
      toast(page, '測試提示');
      await tester.pump();
      expectOnTop('測試提示');
      tester.view.viewInsets = const FakeViewPadding(bottom: 900);
      await tester.pump();
      expectOnTop('測試提示');
      expect(tester.getRect(find.text('測試提示')).bottom, lessThan(500));
      await tester.tap(find.text('測試提示'));
      await tester.pump();
      expect(find.text('測試提示'), findsNothing, reason: 'a tap takes it away');
    });

    test('nothing shows a SnackBar: a dialog would cover it', () {
      for (final f in Directory('lib').listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart'))) {
        final code = f.readAsLinesSync().where((l) => !l.trimLeft().startsWith('//')).join('\n');
        expect(code, isNot(matches(RegExp('SnackBar|ScaffoldMessenger|MaterialBanner'))), reason: f.path);
      }
    });
  });

  appTest('several pictures at once are put where the cursor is, in the order chosen', (tester) async {
    final phone = FlutterImageCompressPlatform.instance;
    FlutterImageCompressPlatform.instance = FakeCompress();
    addTearDown(() => FlutterImageCompressPlatform.instance = phone);
    final cache = Directory('${noBackup.path}/picker');
    final paths = (await tester.runAsync(() async => [
          for (final width in [40, 50, 60])
            (File('${cache.path}/3f2b8c1e-9a4d-4c7b-8e21-0d5f6a7b8c$width/IMG.png')
                  ..createSync(recursive: true)
                  ..writeAsBytesSync(await pngOf(width, 30)))
                .path,
        ]))!;
    final store = await pumpApp(tester, overrides: [
      imageServiceProvider.overrideWith((ref) => ImageService(ref.watch(storeProvider),
          picker: FakePicker(paths), leftovers: CacheLeftovers(() async => cache, () async => Directory('${noBackup.path}/support')))),
    ]);
    await tester.tap(find.bySemanticsLabel(RegExp(r'^2026/11/11（三），沒有日記$')));
    await settle(tester);
    await tester.enterText(find.widgetWithText(TextField, '標題'), '有圖片的一天');
    final body = tester.widget<QuillEditor>(find.byType(QuillEditor)).controller;
    body.replaceText(0, 0, '前XX後', const TextSelection(baseOffset: 1, extentOffset: 3));
    await tester.pump();
    final button = find.byIcon(Icons.image_outlined);
    await tester.scrollUntilVisible(button, 120,
        scrollable: find.descendant(of: find.byType(DiaryToolbar), matching: find.byType(Scrollable)));
    await tester.ensureVisible(button);
    await tester.pump();
    await tester.tap(button);
    await settle(tester);
    // Three pictures take more turns than settle waits for, and a bar that stands still schedules no frame.
    bool busy() => tester.widget<FilledButton>(find.widgetWithText(FilledButton, '儲存')).onPressed == null;
    for (var i = 0; i < 20 && busy(); i++) {
      await settle(tester);
    }
    expect(busy(), isFalse);
    expect(find.text('正在加入圖片'), findsNothing, reason: 'the dialog closes when the work is done');
    await tester.tap(find.text('儲存'));
    await settle(tester);

    final saved = (await tester.runAsync(() => store.diaryOn(const Day(2026, 11, 11))))!.body;
    final inserted = [for (final op in jsonDecode(saved) as List) (op as Map)['insert']];
    expect((inserted.first, inserted.last), ('前', '後\n'), reason: 'they replace what was selected, and nothing else');
    final widths = RegExp(r'"w\D+(\d+)').allMatches(saved.replaceAll(r'\', '')).map((m) => m[1]);
    expect(widths, ['40', '50', '60']);
    expect(cache.listSync(), isEmpty);
  });

  group('videos', () {
    late FakeVideoPlatform phone;
    late FakeVideoPlayerPlatform player;
    const short = PickedVideo(uri: 'content://picker/short', durationMs: 83000, width: 1920, height: 1080);
    const long = PickedVideo(uri: 'content://picker/long', durationMs: 600000, width: 1920, height: 1080);

    setUp(() {
      phone = FakeVideoPlatform();
      player = FakeVideoPlayerPlatform();
      VideoPlayerPlatform.instance = player;
    });

    Override videosWith() =>
        videoServiceProvider.overrideWith((ref) => VideoService(ref.watch(storeProvider), platform: phone));

    /// The toolbar is one row that scrolls sideways; 「加上影片」 is near its end.
    Future<void> tapAddVideo(WidgetTester tester) async {
      final button = find.byIcon(Icons.videocam_outlined);
      await tester.scrollUntilVisible(button, 120,
          scrollable: find.descendant(of: find.byType(DiaryToolbar), matching: find.byType(Scrollable)));
      await tester.ensureVisible(button);
      await tester.pump();
      await tester.tap(button);
      await settle(tester);
    }

    /// Opens a new diary for 11/11 and presses 「加上影片」.
    Future<Store> pressAddVideo(WidgetTester tester) async {
      final store = await pumpApp(tester, overrides: [videosWith()]);
      await tester.tap(find.bySemanticsLabel(RegExp(r'^2026/11/11（三），沒有日記$')));
      await settle(tester);
      await tester.enterText(find.widgetWithText(TextField, '標題'), '有影片的一天');
      await tapAddVideo(tester);
      return store;
    }

    Future<String> savedBody(WidgetTester tester, Store store) async =>
        (await tester.runAsync(() => store.diaryOn(const Day(2026, 11, 11))))!.body;

    appTest('a video of two minutes or less is shrunk right away and shows as its cover with its length', (tester) async {
      phone.picked = short;
      final store = await pressAddVideo(tester);
      expect(find.byType(VideoTrimPage), findsNothing);
      expect(find.text('正在處理影片'), findsNothing, reason: 'the dialog closes when the work is done');
      expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
      expect(find.text('1:23'), findsOneWidget);
      expect((phone.startMs, phone.endMs, phone.height), (null, null, 608));

      await tester.tap(find.text('儲存'));
      await settle(tester);
      expect(find.text('編輯'), findsOneWidget);
      expect(find.text('1:23'), findsOneWidget, reason: 'still there when viewing');
      final body = await savedBody(tester, store);
      final id = DiaryBody.videoIds(body).single;
      expect(await tester.runAsync(() => store.videoFile(id).exists()), isTrue);
      expect(await tester.runAsync(() => store.imageFile(DiaryBody.imageIds(body).single).exists()), isTrue);
    });

    appTest('a longer video goes through the trim screen; the chosen part is what gets stored', (tester) async {
      phone.picked = long;
      final store = await pumpApp(tester, overrides: [videosWith()]);
      await tester.tap(find.bySemanticsLabel(RegExp(r'^2026/11/11（三），沒有日記$')));
      await settle(tester);
      await tester.enterText(find.widgetWithText(TextField, '標題'), '長影片');
      await tapAddVideo(tester);

      expect(find.byType(VideoTrimPage), findsOneWidget);
      expect(find.textContaining('這段影片長 10:00，日記裡的影片最長 2:00'), findsOneWidget);
      expect(find.text('留下的長度：2:00'), findsOneWidget);
      expect(phone.out, isNull, reason: 'nothing is shrunk before the part is chosen');
      expect(player.opened.single.uri, 'content://picker/long', reason: 'the preview plays the original where it is');

      // One second later at both ends: start first (the part gets shorter), then the end.
      await tester.tap(find.byTooltip('開始往後 1 秒'));
      await tester.pump();
      expect(find.text('留下的長度：1:59'), findsOneWidget);
      await tester.tap(find.byTooltip('結束往後 1 秒'));
      await tester.pump();
      expect(find.text('留下的長度：2:00'), findsOneWidget);
      await tester.tap(find.text('確定'));
      await settle(tester);

      expect(find.byType(VideoTrimPage), findsNothing);
      expect((phone.startMs, phone.endMs), (1000, 121000));
      expect(find.text('2:00'), findsOneWidget);
      await tester.tap(find.text('儲存'));
      await settle(tester);
      expect(DiaryBody.videoIds(await savedBody(tester, store)), hasLength(1));
    });

    appTest('backing out of the trim screen adds nothing', (tester) async {
      phone.picked = long;
      await pressAddVideo(tester);
      await tester.tap(find.descendant(of: find.byType(VideoTrimPage), matching: find.text('取消')));
      await settle(tester);
      expect(find.byType(VideoTrimPage), findsNothing);
      expect(phone.out, isNull);
      expect(find.byIcon(Icons.play_arrow_rounded), findsNothing);
      expect(find.text('儲存'), findsOneWidget, reason: 'back in the editor');
    });

    appTest('the work can be cancelled from its dialog, and then nothing is added', (tester) async {
      phone
        ..picked = short
        ..hold = Completer<void>();
      final store = await pressAddVideo(tester);
      expect(find.text('正在處理影片'), findsOneWidget);
      expect(find.text('40%'), findsOneWidget);
      // The buttons behind the dialog are off while it works.
      expect(tester.widget<ButtonStyleButton>(find.widgetWithText(FilledButton, '儲存')).onPressed, isNull);

      await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('取消')));
      await settle(tester);
      expect(phone.cancels, 1);
      expect(find.text('正在處理影片'), findsNothing);
      expect(find.byIcon(Icons.play_arrow_rounded), findsNothing);
      expect(find.text('加入影片沒有成功，請再試一次'), findsNothing, reason: 'cancelling is not a failure');
      expect(tester.widget<ButtonStyleButton>(find.widgetWithText(FilledButton, '儲存')).onPressed, isNotNull);
      expect(await tester.runAsync(() async => (await store.mediaRows()).length), 0);
    });

    appTest('a video the phone can\'t shrink says so and adds nothing', (tester) async {
      phone
        ..picked = short
        ..failWith = const VideoProblem('ERROR_CODE_DECODING_FORMAT_UNSUPPORTED');
      await pressAddVideo(tester);
      expect(find.text('加入影片沒有成功，請再試一次'), findsOneWidget);
      expect(find.byIcon(Icons.play_arrow_rounded), findsNothing);
      expect(tester.widget<ButtonStyleButton>(find.widgetWithText(FilledButton, '儲存')).onPressed, isNotNull);
    });

    appTest('while an earlier video is still being shrunk, another can\'t be started', (tester) async {
      phone.picked = short;
      final store = await pumpApp(tester, overrides: [videosWith()]);
      final videos = ProviderScope.containerOf(tester.element(find.byType(AllMoDiaryApp)), listen: false)
          .read(videoServiceProvider);
      // As if started from a screen that has since been left.
      phone.hold = Completer<void>();
      Future<VideoRef>? earlier;
      await tester.runAsync(() async {
        earlier = videos.add(short, const Size(1080, 2400));
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.tap(find.bySemanticsLabel(RegExp(r'^2026/11/11（三），沒有日記$')));
      await settle(tester);
      await tapAddVideo(tester);
      expect(find.text('上一段影片還在處理，請稍後再試'), findsOneWidget);
      expect(find.text('正在處理影片'), findsNothing);
      phone.hold!.complete();
      await tester.runAsync(() => earlier!);
      expect(await tester.runAsync(() async => (await store.mediaRows()).length), 2);
    });

    appTest('backing out of the picker does nothing', (tester) async {
      phone.picked = null;
      await pressAddVideo(tester);
      expect(phone.out, isNull);
      expect(find.text('正在處理影片'), findsNothing);
      expect(tester.widget<ButtonStyleButton>(find.widgetWithText(FilledButton, '儲存')).onPressed, isNotNull);
    });

    /// A saved diary for 11/10 holding one video whose files are on the phone.
    Future<(Store, VideoRef)> pumpWithVideoDiary(WidgetTester tester) async {
      const ref = VideoRef(id: 'v1', coverId: 'c1', width: 1080, height: 608, durationMs: 4000);
      final body = jsonEncode([
        {'insert': '看影片\n'},
        {'insert': {DiaryBody.videoType: ref.encode()}},
        {'insert': '\n'},
      ]);
      final store = await pumpApp(tester,
          diaries: [DiaryInput(day: const Day(2026, 11, 10), title: '有影片', body: body)], overrides: [videosWith()]);
      await tester.runAsync(() async {
        await store.videoFile(ref.id).create(recursive: true);
        await store.imageFile(ref.coverId).create(recursive: true);
        await store.addVideo(ref.id);
        await store.addImage(ref.coverId);
      });
      await tester.tap(find.bySemanticsLabel(RegExp(r'^2026/11/10（二），有日記$')));
      await settle(tester);
      return (store, ref);
    }

    appTest('tapping the cover plays the video over the whole screen; the screen may turn, and stays on', (tester) async {
      final orientations = <List<String>>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'SystemChrome.setPreferredOrientations') {
          orientations.add((call.arguments as List).cast<String>());
        }
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      final (store, ref) = await pumpWithVideoDiary(tester);
      expect(find.text('0:04'), findsOneWidget);
      orientations.clear();

      // The play mark lets touches through to the cover under it.
      await tester.tap(find.byIcon(Icons.play_arrow_rounded), warnIfMissed: false);
      await settle(tester);
      expect(find.byType(VideoPlayerPage), findsOneWidget);
      final sync = ProviderScope.containerOf(tester.element(find.byType(AllMoDiaryApp)), listen: false)
          .read(syncEngineProvider);
      expect(sync.playing, {ref.id}, reason: 'the sync must not delete the file under the player');
      expect(player.opened.single.uri, Uri.file(store.videoFile(ref.id).path).toString());
      expect(player.playing.values.single, isTrue, reason: 'starts playing by itself');
      expect(orientations.last, contains('DeviceOrientation.landscapeLeft'));
      expect(phone.screenOn.last, isTrue);
      expect(find.byIcon(Icons.pause_rounded), findsOneWidget);

      await tester.tap(find.byIcon(Icons.pause_rounded));
      await settle(tester);
      expect(player.playing.values.single, isFalse);
      expect(phone.screenOn.last, isFalse, reason: 'a paused video lets the screen switch off as usual');

      await tester.tap(find.byTooltip('返回'));
      await settle(tester);
      expect(find.byType(VideoPlayerPage), findsNothing);
      expect(orientations.last, ['DeviceOrientation.portraitUp']);
      expect(player.disposed, 1);
      expect(sync.playing, isEmpty);
      expect(find.text('編輯'), findsOneWidget, reason: 'back on the diary');
    });

    appTest('a video is saved to the phone\'s album from the player; a full phone says so', (tester) async {
      final given = _albumOf(tester, code: 'no_room');
      final (store, ref) = await pumpWithVideoDiary(tester);
      await tester.tap(find.byIcon(Icons.play_arrow_rounded), warnIfMissed: false);
      await settle(tester);
      await tester.tap(find.byTooltip('存到手機相簿'));
      await settle(tester);
      expect(given.single, containsPair('path', store.videoFile(ref.id).path));
      expect(given.single, containsPair('mime', 'video/mp4'));
      expect(find.text('手機的空間不足，沒有存到相簿'), findsOneWidget);
      await tester.tap(find.byTooltip('返回'));
      await settle(tester);
    });

    appTest('a video that is only in the cloud says what it takes to play it', (tester) async {
      final (store, ref) = await pumpWithVideoDiary(tester);
      await tester.runAsync(() => store.videoFile(ref.id).delete());
      // The play mark lets touches through to the cover under it.
      await tester.tap(find.byIcon(Icons.play_arrow_rounded), warnIfMissed: false);
      await settle(tester);
      expect(find.textContaining('登入 Google 帳號後才能播放這段影片'), findsOneWidget);
      expect(player.opened, isEmpty);
      await tester.tap(find.byTooltip('返回'));
      await settle(tester);
    });
  });

  group('an image in a diary', () {
    const id = 'i1';

    /// How often the image's file was looked up.
    var asked = 0;

    /// The app on a saved diary with one image. [lookUp] stands in for looking its file up, and [why] for
    /// the reason when there is none.
    Future<void> pumpWithImage(WidgetTester tester, Future<File?> Function(int time) lookUp, {Fetched? why}) async {
      asked = 0;
      final body = jsonEncode([
        {'insert': '有圖\n'},
        {'insert': {DiaryBody.imageType: const ImageRef(id, 1080, 608).encode()}},
        {'insert': '\n'},
      ]);
      await pumpApp(tester, diaries: [
        DiaryInput(day: const Day(2026, 11, 10), title: '有圖', body: body)
      ], overrides: [
        syncEngineProvider.overrideWith((ref) => _ImagesFrom((_) => lookUp(++asked),
            store: ref.watch(storeProvider), auth: ref.watch(authServiceProvider), cloud: ({required interactive}) => FakeCloud())
          ..notHad.addAll({id: ?why})),
      ]);
      await tester.tap(find.bySemanticsLabel(RegExp(r'^2026/11/10（二），有日記$')));
      await settle(tester);
    }

    // Not the face of the mood next to the title.
    Finder drawn() => find.byElementPredicate((e) =>
        e.widget is RawImage &&
        (e.widget as RawImage).image != null &&
        e.findAncestorWidgetOfExactType<MoodFace>() == null);

    // The sync deletes an uploaded image from the phone, and Android may clear the cache, at any moment.
    appTest('whose file was gone before it was drawn is looked up again by itself, under the same name too',
        (tester) async {
      final file = File('${images.path}/shown.png');
      await pumpWithImage(tester, (time) async {
        if (time > 1) await file.writeAsBytes(FakeVideoPlatform.frameBytes);
        return file;
      });
      expect(asked, 2);
      expect(drawn(), findsOneWidget);
      expect(find.textContaining('無法顯示'), findsNothing);
    });

    appTest('that can\'t be drawn says so after one more look, and a tap tries again', (tester) async {
      final file = File('${images.path}/broken.png');
      await pumpWithImage(tester, (_) async => file..writeAsStringSync('not an image'));
      expect(asked, 2);
      expect(find.textContaining('無法顯示這張圖片'), findsOneWidget);
      file.writeAsBytesSync(FakeVideoPlatform.frameBytes);
      // Not through the lookup above, which would break the file again.
      final engine = ProviderScope.containerOf(tester.element(find.byType(AllMoDiaryApp)), listen: false)
          .read(syncEngineProvider) as _ImagesFrom;
      engine.find = (_) async => file;
      await tester.tap(find.textContaining('無法顯示這張圖片'));
      await settle(tester);
      expect(drawn(), findsOneWidget);
    });

    // The sync may have deleted the file since: it is still in memory, and needs no network.
    appTest('opens full screen as it is shown, even when its file is gone by now', (tester) async {
      final file = File('${images.path}/shown.png')..writeAsBytesSync(FakeVideoPlatform.frameBytes);
      await pumpWithImage(tester, (time) async => time == 1 ? file : null);
      file.deleteSync();
      await tester.tap(drawn());
      await settle(tester);
      expect(find.widgetWithText(AppBar, '圖片'), findsOneWidget);
      expect(find.descendant(of: find.byType(InteractiveViewer), matching: drawn()), findsOneWidget);
      expect(asked, 1);
      // A tap there is for zooming: it opens nothing more.
      await tester.tap(find.descendant(of: find.byType(InteractiveViewer), matching: drawn()));
      await settle(tester);
      expect(find.widgetWithText(AppBar, '圖片'), findsOneWidget);
      await tester.tap(find.byTooltip('關閉'));
      await settle(tester);
      expect(find.text('編輯'), findsOneWidget);
    });

    for (final (why, says) in const [
      (null, '需要網路才能顯示'),
      (Fetched.unreachable, '需要網路才能顯示'),
      (Fetched.gone, '在雲端硬碟裡找不到這張圖片'),
      (Fetched.signedOut, '登入 Google 帳號後才能顯示'),
      (Fetched.otherAccount, '在另一個 Google 帳號的雲端硬碟裡'),
      (Fetched.noPermission, '需要雲端硬碟的權限'),
      (Fetched.noRoom, '手機的空間不足'),
    ]) {
      appTest('that can\'t be had (${why?.name}) says what would help', (tester) async {
        await pumpWithImage(tester, (_) async => null, why: why);
        expect(find.textContaining(says), findsOneWidget);
      });
    }

    appTest('opened full screen when neither memory nor the cloud has it: says what would help', (tester) async {
      final file = File('${images.path}/shown.png')..writeAsBytesSync(FakeVideoPlatform.frameBytes);
      await pumpWithImage(tester, (time) async => time == 1 ? file : null);
      final page = tester.widget<RawImage>(drawn());
      expect(page.image, isNotNull);
      file.deleteSync();
      imageCache
        ..clear()
        ..clearLiveImages();
      await tester.tap(drawn());
      await settle(tester);
      expect(find.descendant(of: find.byType(InteractiveViewer), matching: find.textContaining('需要網路才能顯示')),
          findsOneWidget);
    });

    appTest('is saved to the phone\'s album from the full screen while viewing, not while editing', (tester) async {
      final given = _albumOf(tester);
      final file = File('${images.path}/shown.png')..writeAsBytesSync(FakeVideoPlatform.frameBytes);
      await pumpWithImage(tester, (_) async => file);
      await tester.tap(drawn());
      await settle(tester);
      await tester.tap(find.byTooltip('存到手機相簿'));
      await settle(tester);
      expect(given.single, containsPair('path', file.path));
      expect(given.single, containsPair('mime', 'image/jpeg'));
      expect(find.text('已存到手機相簿'), findsOneWidget);

      await tester.tap(find.byTooltip('關閉'));
      await settle(tester);
      await tester.tap(find.text('編輯'));
      await settle(tester);
      await tester.tap(drawn());
      await settle(tester);
      expect(find.widgetWithText(AppBar, '圖片'), findsOneWidget);
      expect(find.byTooltip('存到手機相簿'), findsNothing);
    });

    appTest('taken out while editing: the one after it goes on showing its own picture', (tester) async {
      final files = {
        for (final name in ['i1', 'i2'])
          name: File('${images.path}/$name.png')..writeAsBytesSync(FakeVideoPlatform.frameBytes),
      };
      Map<String, Object> image(String name) =>
          {'insert': {DiaryBody.imageType: ImageRef(name, 1080, 608).encode()}};
      await pumpApp(tester, diaries: [
        DiaryInput(
            day: const Day(2026, 11, 10),
            title: '兩張圖',
            body: jsonEncode([image('i1'), image('i2'), {'insert': '\n'}]))
      ], overrides: [
        syncEngineProvider.overrideWith((ref) => _ImagesFrom((name) async => files[name],
            store: ref.watch(storeProvider), auth: ref.watch(authServiceProvider), cloud: ({required interactive}) => FakeCloud())),
      ]);
      await tester.tap(find.bySemanticsLabel(RegExp(r'^2026/11/10（二），有日記$')));
      await settle(tester);
      await tester.tap(find.text('編輯'));
      await settle(tester);
      List<String> shown() => [
            for (final w in tester.widgetList<Image>(find.descendant(of: find.byType(QuillEditor), matching: find.byType(Image))))
              (w.image as FileImage).file.uri.pathSegments.last,
          ];
      expect(shown(), ['i1.png', 'i2.png']);
      tester.widget<QuillEditor>(find.byType(QuillEditor)).controller
          .replaceText(0, 1, '', const TextSelection.collapsed(offset: 0));
      await settle(tester);
      expect(shown(), ['i2.png']);
    });
  });

  appTest('turning off the cloud switch for images says what the cloud didn\'t have any more', (tester) async {
    await pumpApp(tester, signedIn: true, settings: {
      SyncKeys.media: '1'
    }, overrides: [
      syncEngineProvider.overrideWith((ref) => _TwoMissing(
          store: ref.watch(storeProvider), auth: ref.watch(authServiceProvider), cloud: ({required interactive}) => FakeCloud())),
    ]);
    await tester.tap(find.byTooltip('更多'));
    await settle(tester);
    await tester.tap(find.text('App 設定'));
    await settle(tester);
    await tester.tap(find.widgetWithText(SwitchListTile, '圖片與影片存到雲端'));
    await settle(tester);
    expect(find.textContaining('大約 3 MB'), findsOneWidget);
    await tester.tap(find.text('下載並關閉'));
    await settle(tester);
    expect(find.textContaining('只有 2 個在雲端硬碟裡找不到'), findsOneWidget);
  });

  appTest('a draft left last time is offered at once, while the daily check still waits for a server waking up',
      (tester) async {
    final waking = Completer<void>();
    addTearDown(() {
      if (!waking.isCompleted) waking.complete();
    });
    late _WaitingCheck check;
    await pumpApp(tester,
        signedIn: true,
        // Written last time, and the app closed before it was saved.
        before: (store) => store.saveDraft(
            key: Store.newDraftKey(const Day(2026, 11, 10)),
            day: const Day(2026, 11, 10),
            title: '沒存的',
            body: DiaryBody.empty),
        overrides: [
          dailyCheckProvider.overrideWith((ref) => check = _WaitingCheck(waking.future,
              store: ref.watch(storeProvider),
              auth: ref.watch(authServiceProvider),
              api: ref.watch(apiClientProvider),
              appVersion: () => '1.0.0')),
        ]);
    expect(check.started, isTrue);
    expect(find.textContaining('有上次沒儲存的內容'), findsOneWidget, reason: 'what the user asked for doesn\'t wait for the server');
    await tester.tap(find.text('不要'));
    await settle(tester);
    waking.complete();
    await settle(tester);
  });

  appTest('an import goes on when its page is left: the diaries still sync, and how it ended is still told',
      (tester) async {
    GoogleSignInPlatform.instance = FakeGoogle();
    final cache = Directory.systemTemp.createTempSync('amd_ui_cache_');
    final paths = PathProviderPlatform.instance, pickers = FilePickerPlatform.instance;
    final picker = _FilePicker();
    PathProviderPlatform.instance = _CacheFolder(cache.path);
    FilePickerPlatform.instance = picker;
    addTearDown(() {
      PathProviderPlatform.instance = paths;
      FilePickerPlatform.instance = pickers;
      _CacheFolder.remove(cache);
    });
    final archive = Archive();
    final data = utf8.encode(jsonEncode({
      'format_version': ExportService.formatVersion,
      'user_name': null,
      'diaries': [
        for (var i = 0; i < 300; i++)
          {
            'id': 'left-$i',
            'day': const Day(2025, 1, 1).addDays(i).toString(),
            'title': '第 $i 篇',
            'body': DiaryBody.empty,
            'created_at': 1,
            'updated_at': 2,
          },
      ],
    }));
    archive.addFile(ArchiveFile('data.json', data.length, data));
    final package = File(p.join(cache.path, 'file_picker', '3f2b8c1e-9a4d-4c7b-8e21-0d5f6a7b8c9e', 'transfer.zip'))
      ..createSync(recursive: true)
      ..writeAsBytesSync(ZipEncoder().encode(archive));

    final cloud = FakeCloud();
    final store = await pumpApp(tester,
        signedIn: true, settings: {SyncKeys.diaries: '1', SyncKeys.account: 'u1'}, overrides: [syncWith(cloud)]);
    final service =
        ProviderScope.containerOf(tester.element(find.byType(AllMoDiaryApp)), listen: false).read(exportServiceProvider);
    await tester.tap(find.byIcon(Icons.more_vert_rounded));
    await settle(tester);
    await tester.tap(find.text('匯入/匯出'));
    await settle(tester);
    final before = cloud.files.length;
    picker.next = package.path;
    await tester.tap(find.ancestor(of: find.text('匯入'), matching: find.byWidgetPredicate((w) => w is ButtonStyleButton)));
    await answerPlainWarning(tester);
    // Left as soon as the import has begun.
    for (var i = 0; i < 100 && service.step.value == null; i++) {
      await tester.pump(const Duration(milliseconds: 1));
    }
    expect(service.step.value, isNotNull);
    await tester.binding.handlePopRoute(); // Android's back
    var said = false;
    for (var i = 0; i < 400 && !(said && service.step.value == null && cloud.files.length > before); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 50));
      said = said || find.textContaining('匯入完成').evaluate().isNotEmpty;
    }
    expect(find.text('匯入/匯出'), findsNothing, reason: 'the page was left');
    expect(said, isTrue, reason: 'how the import ended is told on the screen that shows');
    expect(service.step.value, isNull);
    expect(await tester.runAsync(() async => (await store.allDiaryRows()).length), 300);
    expect(cloud.files.length, greaterThan(before), reason: 'the imported diaries are synced');
    await settle(tester);
  });

  group('the export that isn\'t encrypted, and importing such a file', () {
    late Directory cache;
    late _FilePicker picker;

    /// Now, moved on by the tests that tap.
    late DateTime now;

    setUp(() {
      now = fixedNow;
      TimeRules.now = () => now;
      cache = Directory.systemTemp.createTempSync('amd_ui_cache_');
      final paths = PathProviderPlatform.instance, pickers = FilePickerPlatform.instance;
      PathProviderPlatform.instance = _CacheFolder(cache.path);
      FilePickerPlatform.instance = picker = _FilePicker();
      addTearDown(() {
        PathProviderPlatform.instance = paths;
        FilePickerPlatform.instance = pickers;
        _CacheFolder.remove(cache);
      });
    });

    Future<void> openPage(WidgetTester tester) async {
      await tester.tap(find.byIcon(Icons.more_vert_rounded));
      await settle(tester);
      await tester.tap(find.text('匯入/匯出'));
      await settle(tester);
    }

    /// Taps the empty space below the cards [times], [gap] apart.
    Future<void> tapSpace(WidgetTester tester, int times, {Duration gap = Duration.zero}) async {
      final space = find.descendant(
          of: find.byType(ImportExportPage),
          matching: find.byWidgetPredicate(
              (w) => w is GestureDetector && w.behavior == HitTestBehavior.opaque && w.excludeFromSemantics && w.child is SizedBox));
      expect(space, findsOneWidget);
      await tester.ensureVisible(space);
      await tester.pump();
      for (var i = 0; i < times; i++) {
        if (i > 0) now = now.add(gap);
        await tester.tap(space);
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    Finder plainButton() => find.widgetWithText(FilledButton, '不加密匯出');

    /// What the app's scratch folder holds (export and import).
    List<FileSystemEntity> scratch() => _CacheFolder.work(cache, CacheLeftovers.transferFolder);

    /// Gives real file work turns until [done].
    Future<void> waitFor(WidgetTester tester, bool Function() done) async {
      for (var i = 0; i < 400 && !done(); i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(done(), isTrue);
    }

    appTest('19 taps on the empty space show nothing; the 20th within 10 seconds shows it, in wine red, until the '
        'page is left', (tester) async {
      await pumpApp(tester);
      await openPage(tester);
      await tapSpace(tester, 19, gap: const Duration(milliseconds: 400));
      expect(find.text('不加密匯出'), findsNothing);
      now = now.add(const Duration(milliseconds: 400));
      await tapSpace(tester, 1);
      expect(plainButton(), findsOneWidget);
      final style = tester.widget<FilledButton>(plainButton()).style!;
      expect(style.backgroundColor!.resolve({}), const Color(0xFF7B1E2B));
      expect(style.foregroundColor!.resolve({}), Colors.white);
      expect(find.textContaining('任何人都能打開、拿去用'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await settle(tester);
      await openPage(tester);
      expect(find.text('不加密匯出'), findsNothing, reason: 'shown only while the page stays open');
    });

    appTest('20 taps over 11 seconds show nothing; the window slides, so two more right away do', (tester) async {
      await pumpApp(tester);
      await openPage(tester);
      final gap = Duration(milliseconds: 11000 ~/ 19);
      await tapSpace(tester, 20, gap: gap);
      expect(find.text('不加密匯出'), findsNothing);
      await tapSpace(tester, 1);
      expect(find.text('不加密匯出'), findsNothing, reason: 'the 21st and the 2nd: 10.4 seconds apart');
      await tapSpace(tester, 1);
      expect(plainButton(), findsOneWidget, reason: 'the 22nd and the 3rd: under 10 seconds apart');
    });

    appTest('without a sign-in it saves the zip where the user picks, never asking the cloud; backing out of the '
        'save screen saves nothing; no zip stays', (tester) async {
      var asked = 0;
      final store = await pumpApp(tester,
          diaries: [DiaryInput(day: const Day(2026, 11, 10), title: '留著的', body: DiaryBody.empty)],
          overrides: [
            exportServiceProvider.overrideWith((ref) => ExportService(
                store: ref.watch(storeProvider),
                sync: ref.watch(syncEngineProvider),
                appVersion: () => '1.0.0',
                cloud: ({required interactive}) {
                  asked++;
                  throw const NotSignedIn();
                },
                api: ref.watch(apiClientProvider))),
          ]);
      final service =
          ProviderScope.containerOf(tester.element(find.byType(AllMoDiaryApp)), listen: false).read(exportServiceProvider);
      await openPage(tester);
      await tapSpace(tester, 20);

      Future<void> exportIt() async {
        await tester.ensureVisible(plainButton());
        await tester.pump();
        await tester.tap(plainButton());
        await settle(tester);
        expect(find.textContaining('任何人都能打開、拿去用'), findsNWidgets(2), reason: 'said again before it starts');
        expect(find.textContaining(RegExp(r'製作時手機上大約需要 [\d.]+ (KB|MB) 的空間')), findsOneWidget);
        await tester.tap(find.text('我了解，仍要匯出'));
        await tester.pump();
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
        expect(find.text('只匯出手機上有的'), findsNothing, reason: 'nothing only in the cloud: no choice');
      }

      picker.cancelSave = true;
      await exportIt();
      await waitFor(tester, () => service.step.value == null && find.text('沒有存檔').evaluate().isNotEmpty);
      expect(find.text('匯出完成'), findsNothing);
      expect(scratch(), isEmpty);
      await settle(tester);

      picker.cancelSave = false;
      await exportIt();
      await waitFor(tester, () => find.textContaining('已存成不加密的檔案').evaluate().isNotEmpty);
      expect(find.textContaining('請妥善保管，這個檔案任何人都能打開。'), findsOneWidget);
      expect(find.textContaining('只有用這個 Google 帳號'), findsNothing);
      expect(picker.savedName, matches(RegExp(r'^全心日記_不加密_\d{8}_\d{6}\.zip$')));
      expect(find.textContaining(picker.savedName!), findsOneWidget);
      expect(picker.savedType, 'application/zip');
      final data = ZipDecoder().decodeBytes(picker.saved!).findFile('data.json')!;
      expect(jsonDecode(utf8.decode(data.content as List<int>)),
          await tester.runAsync(() => service.buildData()));
      expect(scratch(), isEmpty);
      expect(asked, 0);
      expect(find.textContaining('需要先登入'), findsNothing);
      await tester.tap(find.text('好'));
      await settle(tester);
      expect(await tester.runAsync(() => store.diaryOn(const Day(2026, 11, 10))), isNotNull);
    });

    appTest('images only in the cloud: the user chooses; only what is on the phone never asks the cloud', (tester) async {
      var asked = 0;
      final body = jsonEncode([
        {'insert': '有圖\n'},
        {'insert': {DiaryBody.imageType: const ImageRef('only-in-cloud', 10, 10).encode()}},
        {'insert': '\n'},
      ]);
      await pumpApp(tester, signedIn: true, diaries: [
        DiaryInput(day: const Day(2026, 11, 10), title: '有圖', body: body),
      ], overrides: [
        syncWith(FakeCloud()),
        exportServiceProvider.overrideWith((ref) => ExportService(
            store: ref.watch(storeProvider),
            sync: ref.watch(syncEngineProvider),
            appVersion: () => '1.0.0',
            cloud: ({required interactive}) {
              asked++;
              throw const NotSignedIn();
            },
            api: ref.watch(apiClientProvider))),
      ]);
      final service =
          ProviderScope.containerOf(tester.element(find.byType(AllMoDiaryApp)), listen: false).read(exportServiceProvider);
      await openPage(tester);
      await tapSpace(tester, 20);
      await tester.ensureVisible(plainButton());
      await tester.pump();
      await tester.tap(plainButton());
      await settle(tester);
      await tester.tap(find.text('我了解，仍要匯出'));
      await settle(tester);
      expect(find.text('有 1 個圖片或影片只在雲端。要先下載放進來（需要能連上雲端硬碟），還是只匯出手機上有的？'), findsOneWidget);
      expect(find.text('下載後放進來'), findsOneWidget);
      expect(find.text('取消'), findsOneWidget);
      await tester.tap(find.text('只匯出手機上有的'));
      await waitFor(tester, () => find.textContaining('已存成不加密的檔案').evaluate().isNotEmpty);
      expect(find.textContaining('有 1 個圖片或影片拿不到，沒有放進這個檔案。'), findsOneWidget);
      expect([for (final e in ZipDecoder().decodeBytes(picker.saved!)) e.name], ['data.json']);
      expect(asked, 0);
      expect(service.step.value, isNull);
      expect(scratch(), isEmpty);
      await tester.tap(find.text('好'));
      await settle(tester);
    });

    File picked(String name, List<int> bytes) =>
        File(p.join(cache.path, 'file_picker', '3f2b8c1e-9a4d-4c7b-8e21-0d5f6a7b8c9f', name))
          ..createSync(recursive: true)
          ..writeAsBytesSync(bytes);

    List<int> plainZipData(String id, String day, String title) => utf8.encode(jsonEncode({
          'format_version': ExportService.formatVersion,
          'user_name': null,
          'diaries': [
            {'id': id, 'day': day, 'title': title, 'body': DiaryBody.empty, 'created_at': 1, 'updated_at': 2},
          ],
        }));

    List<int> plainZip(String id, String day, String title) {
      final data = plainZipData(id, day, title);
      return ZipEncoder().encode(Archive()..addFile(ArchiveFile('data.json', data.length, data)));
    }

    Finder importButton() =>
        find.ancestor(of: find.text('匯入'), matching: find.byWidgetPredicate((w) => w is ButtonStyleButton));

    appTest('a small screen with text twice as big: the space is still at least 160 high and takes the taps',
        (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      // Through the forced-update page, which opens the page on its own: the tab bar under the main pages is
      // not this test's.
      await pumpApp(tester, size: const Size(720, 1280), overrides: [
        appVersionProvider.overrideWithValue('1.0.0'),
      ], settings: {
        CheckKeys.forceMin: '9.0.0',
        CheckKeys.forceUrl: UpdateLinks.website,
        CheckKeys.forceReason: '',
      });
      await tester.ensureVisible(find.text('匯出日記'));
      await tester.pump();
      await tester.tap(find.text('匯出日記'));
      await settle(tester);
      expect(find.text('匯入／匯出'), findsOneWidget);
      expect(tester.takeException(), isNull);
      final space = find.descendant(
          of: find.byType(ImportExportPage),
          matching: find.byWidgetPredicate(
              (w) => w is GestureDetector && w.behavior == HitTestBehavior.opaque && w.excludeFromSemantics && w.child is SizedBox));
      // Below the cards, past what is built ahead: scrolled to, as a thumb would.
      await tester.dragUntilVisible(
          space, find.descendant(of: find.byType(ImportExportPage), matching: find.byType(Scrollable)), const Offset(0, -200));
      await settle(tester);
      expect(tester.getSize(space).height, greaterThanOrEqualTo(160));
      await tapSpace(tester, 20);
      expect(plainButton(), findsOneWidget);
    });

    /// An export service like the app's, but that says the phone has [free] bytes left.
    Override freeRoom(int Function() free) => exportServiceProvider.overrideWith((ref) => ExportService(
        store: ref.watch(storeProvider),
        sync: ref.watch(syncEngineProvider),
        appVersion: () => '1.0.0',
        cloud: ({required interactive}) => throw const NotSignedIn(),
        api: ref.watch(apiClientProvider),
        freeBytes: () async => free()));

    appTest('what the screen says of a file that unpacks too big, or that the phone has no room for', (tester) async {
      var free = 0;
      await pumpApp(tester, overrides: [freeRoom(() => free)]);
      await openPage(tester);
      final service =
          ProviderScope.containerOf(tester.element(find.byType(AllMoDiaryApp)), listen: false).read(exportServiceProvider);
      List<int> zipOf(Map<String, List<int>> entries) {
        final archive = Archive();
        entries.forEach((n, bytes) => archive.addFile(ArchiveFile(n, bytes.length, bytes)));
        return ZipEncoder().encode(archive);
      }

      final data = plainZipData('d-1', '2026-11-10', '一');
      for (final (name, room, entries, says) in [
        ('room.zip', 3000, {'data.json': data, 'images/i1.jpg': List.filled(5000, 1)}, '手機的空間不足，請先騰出空間再試'),
        (
          'huge.zip',
          1 << 30,
          {'data.json': [...data, ...List.filled(ExportService.dataJsonMax, 0x20)]},
          '檔案太大，無法匯入'
        ),
      ]) {
        free = ExportService.importMargin + room;
        final file = picked(name, zipOf(entries));
        picker.next = file.path;
        await tester.tap(importButton());
        await answerPlainWarning(tester);
        await waitFor(tester, () => service.step.value == null && find.text(says).evaluate().isNotEmpty);
        await settle(tester);
      }
    });

    appTest('importing a file that isn\'t encrypted: warned, confirmed only with 匯入 typed, and no sign-in for it',
        (tester) async {
      final store = await pumpApp(tester);
      await openPage(tester);
      final service =
          ProviderScope.containerOf(tester.element(find.byType(AllMoDiaryApp)), listen: false).read(exportServiceProvider);

      var file = picked('plain.zip', plainZip('d-plain', '2026-11-10', '別人給的'));
      picker.next = file.path;
      await tester.tap(importButton());
      await answerPlainWarning(tester, confirm: false);
      await settle(tester);
      expect(find.text('沒有確認，沒有匯入'), findsOneWidget, reason: 'why is told although nothing began');
      expect(find.textContaining('需要先登入'), findsNothing, reason: 'nothing encrypted: no sign-in');
      expect(await tester.runAsync(() => store.diaryOn(const Day(2026, 11, 10))), isNull);
      expect(file.existsSync(), isFalse, reason: 'the picker\'s copy goes all the same');
      expect(find.text('匯入完成'), findsNothing);

      file = picked('plain.zip', plainZip('d-plain', '2026-11-10', '別人給的'));
      picker.next = file.path;
      await tester.tap(importButton());
      await waitForPlainWarning(tester);
      expect(find.text('・plain.zip'), findsOneWidget, reason: 'one file is named too');
      expect(find.textContaining('不是加密的：'), findsNothing);
      expect(
          find.text('這是一個不加密的匯出檔，內容可能不是由你本人撰寫，會不會有危害手機的內容，我們並不知道，是否確定要匯入'), findsOneWidget);
      expect(find.text('請輸入「匯入」'), findsOneWidget);
      final field = find.descendant(of: find.byType(AlertDialog), matching: find.byType(TextField));
      final confirmButton = find.descendant(of: find.byType(AlertDialog), matching: find.widgetWithText(FilledButton, '匯入'));
      VoidCallback? confirm() => tester.widget<FilledButton>(confirmButton).onPressed;
      expect(confirm(), isNull);
      for (final wrong in ['匯', '匯出', '匯 入', '匯入吧']) {
        await tester.enterText(field, wrong);
        await tester.pump();
        expect(confirm(), isNull, reason: '「$wrong」');
      }
      await tester.enterText(field, '  匯入 ');
      await tester.pump();
      expect(confirm(), isNotNull);
      await tester.tap(confirmButton);
      await waitFor(tester, () => service.step.value == null && find.textContaining('匯入完成').evaluate().isNotEmpty);
      expect((await tester.runAsync(() => store.diaryOn(const Day(2026, 11, 10))))!.title, '別人給的');
      expect(find.textContaining('需要先登入'), findsNothing);
      await settle(tester);
    });

    appTest('first launch: importing a file that isn\'t encrypted warns the same way and asks for no sign-in',
        (tester) async {
      final store = await pumpApp(tester, name: null);
      final file = picked('plain.zip', plainZip('d-plain', '2026-11-10', '別人給的'));
      picker.next = file.path;
      await tester.tap(find.text('從匯出檔匯入'));
      await answerPlainWarning(tester);
      await waitFor(tester, () => find.textContaining('匯入完成').evaluate().isNotEmpty);
      expect(find.textContaining('需要先登入'), findsNothing);
      expect((await tester.runAsync(() => store.diaryOn(const Day(2026, 11, 10))))!.title, '別人給的');
      expect(file.existsSync(), isFalse);
      await settle(tester);
    });

    appTest('an encrypted file among them still asks for a sign-in: declined, it is left out and the rest come in',
        (tester) async {
      final store = await pumpApp(tester);
      await openPage(tester);
      final header = AmdCrypto.buildHeader(const AmdHeader(
          formatVersion: ExportService.formatVersion,
          appVersion: '1.0.0',
          exportedAt: '2026-11-01T00:00:00Z',
          keyId: 'k1',
          noncePrefix: 'AAAAAAAAAAA='));
      final encrypted = picked('mine.amd', [...header, 1, 2, 3]);
      final plain = picked('plain.zip', plainZip('d-plain', '2026-11-10', '別人給的'));
      picker.all = [encrypted.path, plain.path];
      await tester.tap(importButton());
      for (var i = 0; i < 300 && find.textContaining('匯出與匯入需要先登入').evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.textContaining('匯出與匯入需要先登入'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pump();
      await answerPlainWarning(tester);
      await waitFor(tester, () => find.text('匯入完成，有檔案沒有匯入').evaluate().isNotEmpty);
      expect(find.textContaining('匯入了 1 個檔案：新增 1 篇'), findsOneWidget);
      expect(find.textContaining('・mine.amd：需要先登入'), findsOneWidget);
      expect((await tester.runAsync(() => store.diaryOn(const Day(2026, 11, 10))))!.title, '別人給的');
      expect(encrypted.existsSync() || plain.existsSync(), isFalse);
      await tester.tap(find.text('好'));
      await settle(tester);
    });

    appTest('declining the warning about several files leaves them all out, and says so', (tester) async {
      final store = await pumpApp(tester);
      await openPage(tester);
      final files = [
        picked('one.zip', plainZip('d-1', '2026-11-09', '一')),
        picked('two.zip', plainZip('d-2', '2026-11-10', '二')),
      ];
      picker.all = [for (final f in files) f.path];
      await tester.tap(importButton());
      await waitForPlainWarning(tester);
      expect(find.text('以下 2 個檔案不是加密的：'), findsOneWidget);
      expect(find.text('・one.zip'), findsOneWidget);
      expect(find.text('・two.zip'), findsOneWidget);
      await answerPlainWarning(tester, confirm: false);
      await settle(tester);
      expect(find.textContaining('匯入了 0 個檔案'), findsOneWidget);
      expect(find.textContaining('・one.zip：沒有確認，沒有匯入'), findsOneWidget);
      expect(find.textContaining('・two.zip：沒有確認，沒有匯入'), findsOneWidget);
      expect(await tester.runAsync(() async => (await store.allDiaryRows()).length), 0);
      expect(files.any((f) => f.existsSync()), isFalse);
      await tester.tap(find.text('好'));
      await settle(tester);
    });
  });

  for (final (answer, delete) in [(200, true), (200, false), (500, false)]) {
    appTest('登出所有裝置 ${answer == 200 ? 'then signs this phone out the way 登出 does (${delete ? 'deleting' : 'cancelled: signed out, data kept'})' : 'that fails changes nothing here'}',
        (tester) async {
      final asked = <String>[];
      final store = await pumpApp(tester,
          signedIn: true,
          before: (s) => StoreAuthStorage(s, passDir: noBackup.path).writeAll({
                'auth_app_token': 'amd1.mine',
                'auth_app_token_exp': '${DateTime(2100).millisecondsSinceEpoch ~/ 1000}',
              }),
          api: (auth) => ApiClient(
              baseUrl: 'https://backend.test/all-mo-diary',
              client: MockClient((req) async {
                // The daily check on opening the app: not this test's.
                if (!req.url.path.endsWith('/revoke-all')) return http.Response('{"code":"x","error":"x"}', 404);
                asked.add('${req.url.path} ${req.headers['Authorization']}');
                return answer == 200
                    ? http.Response('{"status":"ok"}', 200)
                    : http.Response.bytes(utf8.encode('{"code":"x","error":"伺服器忙"}'), 500);
              }))
            ..auth = auth);
      await tester.tap(find.byType(CircleAvatar));
      await settle(tester);
      await tester.tap(find.text('登出所有裝置'));
      await settle(tester);
      expect(find.textContaining('每一支手機（包括這支）都要重新登入'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '登出所有裝置'));
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(asked, ['/all-mo-diary/api/v1/session/revoke-all Bearer amd1.mine']);
      if (answer == 200) {
        // This phone goes on as 登出 does: the diaries aren't synced, so it says that all of them go.
        expect(find.textContaining('登出會刪除手機上的全部資料'), findsOneWidget);
        await tapAndWait(tester, find.text(delete ? '刪除並登出' : '取消'));
      }
      final user = await tester.runAsync(() => store.getSetting('auth_user'));
      if (answer == 200 && delete) {
        expect(user, isNull);
        expect(find.text('已登出，手機上的資料已刪除'), findsOneWidget);
      } else if (answer == 200) {
        // The pass here was stopped with the others': signed out all the same, keeping the data.
        expect(user, isNull);
        expect(find.text('其他裝置都已登出。這支手機已登出，手機上的資料都還在。'), findsOneWidget);
        expect(File('${noBackup.path}/auth_pass.json').existsSync(), isFalse);
      } else {
        expect(user, isNotNull, reason: 'the other phones are still signed in, so this one stays too');
        expect(find.textContaining('沒有登出：伺服器忙'), findsOneWidget);
      }
      await tester.pump(const Duration(seconds: 7));
      await settle(tester);
    });
  }

  group('主動登出與換帳號', () {
    const me = (sub: 'u1', email: 'me@example.com');
    const other = (sub: 'u2', email: 'other@example.com');

    Future<String?> setting(WidgetTester tester, Store store, String key) =>
        tester.runAsync(() => store.getSetting(key)).then((v) => v);

    Future<List<String>> titles(WidgetTester tester, Store store) async =>
        [for (final r in (await tester.runAsync(store.allDiaryRows))!) if (!r.deleted) r.title]..sort();

    AuthService authOf(WidgetTester tester) =>
        ProviderScope.containerOf(tester.element(find.byType(AllMoDiaryApp)), listen: false).read(authServiceProvider);

    DiaryInput diary(String title, {int daysAgo = 1}) =>
        DiaryInput(day: TimeRules.today().addDays(-daysAgo), title: title, body: DiaryBody.empty);

    /// The sign-in of u1 has expired: a backend is set and there is no pass.
    ApiClient expired(AuthService auth) {
      auth.exchange = (_) async => throw const SessionRefused();
      return ApiClient(baseUrl: 'https://backend.test/all-mo-diary', client: MockClient((_) async => http.Response('', 404)))
        ..auth = auth;
    }

    Future<void> signOutTapped(WidgetTester tester) async {
      await tester.tap(find.byType(CircleAvatar));
      await settle(tester);
      await tapAndWait(tester, find.text('登出'));
    }

    /// The usage log and the crash texts that feedback sends along, from before signing out: written into
    /// [logs] (where AppLog writes from now on) and the no-backup folder of these tests.
    Future<void> leaveTraces(Directory logs) async {
      await Directory('${logs.path}/diagnostics').create(recursive: true);
      await File('${logs.path}/diagnostics/log-20261110.jsonl').writeAsString('{"c":"before_sign_out"}\n');
      await AppLog.init(logs.path);
      for (final name in ['native_crash.txt', 'last_native_crash.txt']) {
        await File('${noBackup.path}/$name').writeAsString('crash before sign-out');
      }
    }

    Future<bool> tracesLeft(WidgetTester tester, Directory logs) async => (await tester.runAsync(() async {
          final logged = [
            for (final f in Directory('${logs.path}/diagnostics').listSync().whereType<File>()) await f.readAsString(),
          ];
          final crashes = [
            for (final name in ['native_crash.txt', 'last_native_crash.txt']) File('${noBackup.path}/$name').existsSync(),
          ];
          final log = logged.join().contains('before_sign_out');
          expect(crashes, [log, log], reason: 'the log and the crash texts go together, or stay together');
          return log;
        }))!;

    Future<void> signInTapped(WidgetTester tester) => tapAndWait(tester, find.byTooltip('用 Google 帳號登入'));

    /// [diaries] in u1's cloud, synced from this phone before the app opens.
    Future<void> syncedBefore(Store s, FakeCloud cloud) async {
      await s.setSetting('auth_user', jsonEncode({'sub': me.sub, 'email': me.email, 'name': '小明'}));
      final auth = AuthService(StoreAuthStorage(s, passDir: noBackup.path));
      await auth.init();
      final sync = SyncEngine(store: s, auth: auth, cloud: ({required interactive}) => cloud);
      await sync.setDiariesOn(true);
      expect(sync.state, SyncState.ok);
      sync.dispose();
    }

    appTest('資料屬於 A，用 B 登入：不讓登入、不記住 B、Google 登出、資料還在、說明要怎麼換', (tester) async {
      final google = SigningGoogle(other);
      GoogleSignInPlatform.instance = google;
      var exchanged = 0;
      final store = await pumpApp(tester,
          settings: {'data_owner': me.sub, 'data_owner_email': me.email},
          diaries: [diary('我的日記')],
          api: (auth) {
            auth.exchange = (_) async {
              exchanged++;
              return (token: 'amd1.x', expiresAt: 4102444800);
            };
            return ApiClient(baseUrl: '')..auth = auth;
          });
      await signInTapped(tester);
      expect(exchanged, 0, reason: 'no pass is asked for the other account');
      expect(find.text('這支手機上的資料屬於 me@example.com。要換帳號，請先用原本的帳號登入，再登出。'), findsOneWidget);
      expect(await setting(tester, store, 'auth_user'), isNull);
      expect(authOf(tester).user, isNull);
      expect(google.signOuts, 1, reason: 'the next 登入 asks which account again');
      await tapAndWait(tester, find.text('好'));
      expect(await titles(tester, store), ['我的日記']);
      expect(await setting(tester, store, 'data_owner'), me.sub);
    });

    appTest('舊版只知道同步綁定的帳號：一樣擋下，說「另一個 Google 帳號」', (tester) async {
      GoogleSignInPlatform.instance = SigningGoogle(other);
      final store = await pumpApp(tester, settings: {SyncKeys.diaries: '1', SyncKeys.account: me.sub});
      await signInTapped(tester);
      expect(find.textContaining('這支手機上的資料屬於 另一個 Google 帳號'), findsOneWidget);
      expect(await setting(tester, store, 'auth_user'), isNull);
      await tapAndWait(tester, find.text('好'));
    });

    appTest('「登入已過期」時重新登入卻選了別的帳號：一樣擋下，原本的帳號照舊記著', (tester) async {
      GoogleSignInPlatform.instance = SigningGoogle(other);
      final store = await pumpApp(tester, signedIn: true, diaries: [diary('我的日記')], api: expired);
      expect(authOf(tester).state, AuthState.sessionExpired);
      await tester.tap(find.byType(CircleAvatar));
      await settle(tester);
      await tapAndWait(tester, find.text('重新登入'));
      expect(find.textContaining('這支手機上的資料屬於 me@example.com'), findsOneWidget);
      await tapAndWait(tester, find.text('好'));
      expect(authOf(tester).user?.sub, me.sub);
      expect(await setting(tester, store, 'auth_user'), contains('"u1"'));
      expect(await titles(tester, store), ['我的日記']);
    });

    appTest('沒有主人時登入：主人設成這個帳號，之前寫的就是它的', (tester) async {
      GoogleSignInPlatform.instance = SigningGoogle(other);
      final store = await pumpApp(tester, diaries: [diary('還沒登入時寫的')]);
      await signInTapped(tester);
      expect(authOf(tester).user?.sub, other.sub);
      expect(await setting(tester, store, 'data_owner'), other.sub);
      expect(await setting(tester, store, 'data_owner_email'), other.email);
      expect(await titles(tester, store), ['還沒登入時寫的']);
      await tester.pump(const Duration(seconds: 3));
    });

    appTest('舊版升級上來、已經登入：主人設成目前的帳號', (tester) async {
      final store = await pumpApp(tester, signedIn: true);
      expect(await setting(tester, store, 'data_owner'), me.sub);
    });

    appTest('登入已過期時登出：不刪資料、只登出，主人不變；之後別的帳號被擋，原帳號登入資料都在', (tester) async {
      final google = SigningGoogle(other);
      GoogleSignInPlatform.instance = google;
      final cloud = FakeCloud();
      final store = await pumpApp(tester,
          signedIn: true,
          settings: {SyncKeys.diaries: '1', SyncKeys.account: me.sub},
          diaries: [diary('我的日記')],
          overrides: [syncWith(cloud)],
          api: expired,
          before: (_) => leaveTraces(noBackup));
      final calls = cloud.calls;
      await signOutTapped(tester);
      expect(find.text('登入已過期，這次登出不會刪除手機上的資料；要刪除，請先重新登入再登出。'), findsOneWidget);
      await tapAndWait(tester, find.widgetWithText(FilledButton, '登出'));
      expect(authOf(tester).user, isNull);
      expect(await titles(tester, store), ['我的日記']);
      expect(await setting(tester, store, Keys.userName), '小明');
      expect(await setting(tester, store, 'data_owner'), me.sub);
      expect(cloud.calls, calls, reason: 'nothing was checked or deleted');
      expect(await tracesLeft(tester, noBackup), isTrue,
          reason: 'the same account\'s phone: its usage log and crash texts stay');

      await signInTapped(tester);
      expect(find.textContaining('這支手機上的資料屬於 me@example.com'), findsOneWidget);
      await tapAndWait(tester, find.text('好'));
      expect(authOf(tester).user, isNull);

      google.next = me;
      await signInTapped(tester);
      expect(authOf(tester).user?.sub, me.sub);
      expect(await titles(tester, store), ['我的日記']);
      await tester.pump(const Duration(seconds: 3));
    });

    appTest('雲端同步有開、全部在雲端：說明後按確認，資料全刪、回到第一次開啟的畫面、雲端不動；同帳號「從雲端取回」全部拿回',
        (tester) async {
      GoogleSignInPlatform.instance = SigningGoogle(me);
      final cloud = FakeCloud();
      final logs = noBackup;
      final store = await pumpApp(tester, diaries: [diary('第一篇', daysAgo: 2), diary('第二篇')], overrides: [syncWith(cloud)],
          before: (s) async {
        await syncedBefore(s, cloud);
        await s.setSetting(Keys.theme, 'dark');
        await leaveTraces(logs);
      });
      final before = cloud.snapshot;
      expect(before.values.where((v) => v.startsWith('amd_diary_')), hasLength(2));
      await signOutTapped(tester);
      expect(find.text('登出後，這支手機上的日記、圖片與影片會刪除；雲端硬碟裡的保留，之後用同一個帳號登入可以取回。'), findsOneWidget);
      await tapAndWait(tester, find.widgetWithText(FilledButton, '登出'));
      expect(find.text('設定名字'), findsOneWidget, reason: 'the first-launch page');
      expect(find.text('已登出，手機上的資料已刪除'), findsOneWidget);
      expect(await titles(tester, store), isEmpty);
      for (final k in ['auth_user', SyncKeys.diaries, SyncKeys.account, 'data_owner', Keys.userName]) {
        expect(await setting(tester, store, k), isNull, reason: k);
      }
      expect(await setting(tester, store, Keys.theme), 'dark', reason: 'the phone\'s own setting stays');
      expect(cloud.snapshot, before);
      expect(await tracesLeft(tester, logs), isFalse,
          reason: 'the usage log and crash texts go: the next account\'s feedback starts afresh');

      await tester.pump(const Duration(seconds: 6));
      await tapAndWait(tester, find.text('從雲端取回'));
      await tapAndWait(tester, find.widgetWithText(FilledButton, '登入'));
      expect(find.text('小明的日記'), findsOneWidget);
      expect(await titles(tester, store), ['第一篇', '第二篇']);
      expect(await setting(tester, store, 'data_owner'), me.sub);
      expect(cloud.snapshot.values.where((v) => v.endsWith('|true')), isEmpty, reason: 'nothing in the trash');
      await tester.pump(const Duration(seconds: 6));
    });

    appTest('雲端同步有開、有沒送出的修改（同步失敗）：列出數量，預設取消不刪；按「仍要刪除並登出」才刪', (tester) async {
      GoogleSignInPlatform.instance = SigningGoogle(me);
      final cloud = FakeCloud();
      final store = await pumpApp(tester, diaries: [diary('第一篇', daysAgo: 2), diary('第二篇')], overrides: [syncWith(cloud)],
          before: (s) async {
        await syncedBefore(s, cloud);
        cloud.offline = true;
        await s.save(diary('沒網路時寫的', daysAgo: 3));
      });
      await signOutTapped(tester);
      expect(find.textContaining('這次沒有同步成功'), findsOneWidget);
      expect(find.textContaining('至少還有 1 篇日記、0 個圖片與影片只在這支手機上'), findsOneWidget);
      // A tap beside the dialog: nothing happens.
      await tester.tapAt(const Offset(10, 10));
      await settle(tester);
      expect(find.textContaining('這次沒有同步成功'), findsNothing);
      expect(await titles(tester, store), ['沒網路時寫的', '第一篇', '第二篇']);
      expect(authOf(tester).user, isNotNull);

      await signOutTapped(tester);
      await tapAndWait(tester, find.text('取消'));
      expect(await titles(tester, store), hasLength(3));

      await signOutTapped(tester);
      await tapAndWait(tester, find.text('仍要刪除並登出'));
      expect(await titles(tester, store), isEmpty);
      expect(find.text('設定名字'), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
    });

    appTest('只開日記同步、圖片沒存到雲端：日記用到的圖片算只在手機上，說出幾個', (tester) async {
      GoogleSignInPlatform.instance = SigningGoogle(me);
      final cloud = FakeCloud();
      const id = '33333333-3333-4333-8333-333333333333';
      final store = await pumpApp(tester, overrides: [syncWith(cloud)], before: (s) async {
        final file = s.imageFile(id);
        await file.create(recursive: true);
        await file.writeAsBytes(List.filled(100, 1));
        await s.addImage(id);
        await s.save(DiaryInput(
            day: TimeRules.today().addDays(-1),
            title: '有圖',
            body: jsonEncode([
              {'insert': {DiaryBody.imageType: ImageRef(id, 10, 10).encode()}},
              {'insert': '\n'},
            ])));
        await syncedBefore(s, cloud);
      });
      await signOutTapped(tester);
      expect(find.text('還有 0 篇日記、1 個圖片與影片只在這支手機上，現在登出會永久遺失。'), findsOneWidget);
      await tapAndWait(tester, find.text('取消'));
      expect(await titles(tester, store), ['有圖']);
      expect(store.imageFile(id).existsSync(), isTrue);
    });

    appTest('清除失敗：整個 App 擋住、看不到舊日記也不能寫新的；恢復後按「重試」刪完', (tester) async {
      var failing = true;
      final store = await pumpApp(tester, signedIn: true, diaries: [diary('舊的日記')], overrides: [
        accountWipeProvider.overrideWith((ref) => AccountWipe(
              store: ref.watch(storeProvider),
              auth: ref.watch(authServiceProvider),
              sync: ref.watch(syncEngineProvider),
              export: ref.watch(exportServiceProvider),
              noBackupDir: noBackup.path,
            )..onStep = (step) async {
                // The tables can't be emptied (a full disk, say) until this is set back.
                if (step == 'deleting' && failing) throw const FileSystemException('disk full');
              }),
      ]);
      await signOutTapped(tester);
      await tapAndWait(tester, find.text('刪除並登出'));
      expect(authOf(tester).user, isNull);
      expect(await titles(tester, store), ['舊的日記'], reason: 'the tables were never emptied');
      expect(find.textContaining('這支手機上的資料還沒刪除完'), findsOneWidget);
      expect(find.text('重試'), findsOneWidget);
      // Neither the old diaries nor a way to write: no main screen, no first-launch page.
      expect(find.text('舊的日記'), findsNothing);
      expect(find.text('小明的日記'), findsNothing);
      expect(find.text('設定名字'), findsNothing);
      expect(find.text('行事曆'), findsNothing);
      expect(find.byTooltip('用 Google 帳號登入'), findsNothing);

      await tapAndWait(tester, find.text('重試'));
      expect(find.textContaining('這支手機上的資料還沒刪除完'), findsOneWidget, reason: 'still failing: still blocked');
      expect(await titles(tester, store), ['舊的日記']);

      failing = false;
      await tapAndWait(tester, find.text('重試'));
      expect(await titles(tester, store), isEmpty);
      expect(await setting(tester, store, AccountWipe.pendingKey), isNull);
      expect(find.text('設定名字'), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
    });

    appTest('匯出或匯入進行中：不能登出', (tester) async {
      final store = await pumpApp(tester, signedIn: true, diaries: [diary('我的日記')]);
      final service = ProviderScope.containerOf(tester.element(find.byType(AllMoDiaryApp)), listen: false)
          .read(exportServiceProvider);
      expect(service.begin('正在匯出，請勿關閉 App'), isTrue);
      await signOutTapped(tester);
      expect(find.text('正在匯出或匯入，請等它完成再登出'), findsOneWidget);
      service.end();
      expect(await titles(tester, store), ['我的日記']);
      await tester.pump(const Duration(seconds: 5));
    });

    appTest('雲端同步沒開：警告會刪除全部；取消不刪，「先去匯出」打開匯出頁，「刪除並登出」才刪；這支手機的設定留著', (tester) async {
      final store = await pumpApp(tester,
          signedIn: true,
          diaries: [diary('只在手機上')],
          settings: {Keys.theme: 'dark', Keys.weekStart: 'sunday', SyncKeys.mediaWifiOnly: '1'});
      await signOutTapped(tester);
      expect(find.text('這支手機的日記沒有同步到雲端。登出會刪除手機上的全部資料，沒有匯出備份就救不回來。'), findsOneWidget);
      await tapAndWait(tester, find.text('取消'));
      expect(await titles(tester, store), ['只在手機上']);

      await signOutTapped(tester);
      await tapAndWait(tester, find.text('先去匯出'));
      expect(find.text('匯入/匯出'), findsOneWidget);
      expect(await titles(tester, store), ['只在手機上']);
      expect(authOf(tester).user, isNotNull);

      await signOutTapped(tester);
      await tapAndWait(tester, find.text('刪除並登出'));
      expect(await titles(tester, store), isEmpty);
      expect(authOf(tester).user, isNull);
      expect(find.text('設定名字'), findsOneWidget);
      expect(await setting(tester, store, Keys.theme), 'dark');
      expect(await setting(tester, store, Keys.weekStart), 'sunday');
      expect(await setting(tester, store, SyncKeys.mediaWifiOnly), '1', reason: 'this phone\'s network preference');
      await tester.pump(const Duration(seconds: 6));
    });
  });

  appTest('登出所有裝置 is not offered while the sign-in has expired: it needs a pass that works', (tester) async {
    // No pass on the phone, and a backend to get one from: 「登入已過期」.
    await pumpApp(tester, signedIn: true, api: (auth) {
      auth.exchange = (_) async => throw StateError('not in this test');
      return ApiClient(baseUrl: 'https://backend.test/all-mo-diary', client: MockClient((_) async => http.Response('', 404)))
        ..auth = auth;
    });
    await tester.tap(find.byType(CircleAvatar));
    await settle(tester);
    expect(find.text('重新登入'), findsOneWidget);
    expect(find.text('登出所有裝置'), findsNothing);
    await tester.tapAt(const Offset(10, 10));
    await settle(tester);
  });

  appTest('turning it off says so, not what an earlier sync had failed of', (tester) async {
    await pumpApp(tester, signedIn: true, settings: {
      SyncKeys.media: '1'
    }, overrides: [
      syncEngineProvider.overrideWith((ref) => _TwoMissing(
          store: ref.watch(storeProvider), auth: ref.watch(authServiceProvider), cloud: ({required interactive}) => FakeCloud())
        ..missing = 0
        ..state = SyncState.error
        ..lastError = '無法連上 Google 雲端硬碟，請確認網路後再試'),
    ]);
    await tester.tap(find.byTooltip('更多'));
    await settle(tester);
    await tester.tap(find.text('App 設定'));
    await settle(tester);
    await tester.tap(find.widgetWithText(SwitchListTile, '圖片與影片存到雲端'));
    await settle(tester);
    await tester.tap(find.text('下載並關閉'));
    await settle(tester);
    expect(find.text('已關閉，圖片與影片都在手機上了'), findsOneWidget);
    expect(find.textContaining('無法連上'), findsNothing);
  });

  for (final (page, name, settings, shows) in [
    ('the main screen', '小明', const <String, String>{}, '小明的日記'),
    ('the first-launch page', null, const <String, String>{}, '設定名字'),
    ('the forced-update page', '小明', const {CheckKeys.forceMin: '9.0.0'}, '請更新全心日記'),
  ]) {
    appTest('returning to the app on $page checks for temporary files that are over', (tester) async {
      late _CountingHousekeeping housekeeping;
      await pumpApp(tester, name: name, settings: settings, overrides: [
        appVersionProvider.overrideWithValue('2.0.0'),
        housekeepingProvider.overrideWith((ref) => housekeeping = _CountingHousekeeping(
            store: ref.watch(storeProvider),
            fonts: ref.watch(fontManagerProvider),
            diagnostics: ref.watch(diagnosticsProvider))),
      ]);
      expect(find.text(shows), findsOneWidget);
      // Leaving the app and coming back, in the order a phone sends it.
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await settle(tester);
      expect(housekeeping.returns, 1);
    });
  }

  appTest('something a newer app put in a diary shows as a notice and survives editing', (tester) async {
    final body = jsonEncode([
      {'insert': '前面\n'},
      {'insert': {'diary_hologram': '{"id":"h1"}'}},
      {'insert': '\n'},
    ]);
    final store =
        await pumpApp(tester, diaries: [DiaryInput(day: const Day(2026, 11, 10), title: '未來', body: body)]);
    await tester.tap(find.bySemanticsLabel(RegExp(r'^2026/11/10（二），有日記$')));
    await settle(tester);
    expect(find.text('這裡的內容要更新 App 才能顯示'), findsOneWidget);
    await tester.tap(find.text('編輯'));
    await settle(tester);
    await tester.enterText(find.widgetWithText(TextField, '標題'), '未來改過');
    await tester.tap(find.text('儲存'));
    await settle(tester);
    final saved = await tester.runAsync(() => store.diaryOn(const Day(2026, 11, 10)));
    expect(saved!.title, '未來改過');
    expect(saved.body, contains('diary_hologram'));
  });
}

/// testWidgets plus the drift clean-up: drift schedules a zero-length timer when its streams are
/// cancelled, so the app is unmounted and that timer run inside the test, then the database closed.
void appTest(String description, Future<void> Function(WidgetTester tester) body) {
  testWidgets(description, (tester) async {
    await body(tester);
    final store = ProviderScope.containerOf(tester.element(find.byType(AllMoDiaryApp)), listen: false).read(storeProvider);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 10));
    await tester.runAsync(store.db.close);
  });
}

/// Gives the reading of the picked files turns until the warning about the ones that aren't encrypted shows.
Future<void> waitForPlainWarning(WidgetTester tester) async {
  for (var i = 0; i < 300 && find.text(plainImportWarning).evaluate().isEmpty; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 50));
  }
  expect(find.text(plainImportWarning), findsOneWidget);
}

/// Waits for the warning about files that aren't encrypted, then types 匯入 and confirms ([confirm]), or
/// backs out.
Future<void> answerPlainWarning(WidgetTester tester, {bool confirm = true}) async {
  await waitForPlainWarning(tester);
  final dialog = find.byType(AlertDialog);
  if (confirm) {
    await tester.enterText(find.descendant(of: dialog, matching: find.byType(TextField)), '匯入');
    await tester.pump();
  }
  await tester.tap(find.descendant(of: dialog, matching: confirm ? find.widgetWithText(FilledButton, '匯入') : find.widgetWithText(TextButton, '取消')));
  await tester.pump();
}

/// Taps [finder], then gives the work it starts turns until no dialog shows a spinner (pumpAndSettle would
/// wait on the spinner for ever), then settles.
Future<void> tapAndWait(WidgetTester tester, Finder finder) async {
  await tester.tap(finder);
  for (var i = 0; i < 400; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 50));
    if (i > 5 && find.byType(CircularProgressIndicator).evaluate().isEmpty) break;
  }
  await settle(tester);
}

/// Pumps frames while letting real async work (the database) finish.
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 20; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 100));
  }
  await tester.pumpAndSettle(
    const Duration(milliseconds: 100),
    EnginePhase.sendSemanticsUpdate,
    const Duration(seconds: 5),
  );
}

/// A sync engine whose images are looked up by [find].
class _ImagesFrom extends SyncEngine {
  _ImagesFrom(this.find, {required super.store, required super.auth, required super.cloud});

  Future<File?> Function(String id) find;

  @override
  Future<File?> resolveImage(String id) => find(id);
}

/// What 「存到手機相簿」 hands to the phone from here on; it answers with [code] when given (a failure).
List<Map<Object?, Object?>> _albumOf(WidgetTester tester, {String? code}) {
  const channel = MethodChannel('tw.com.tutorarthur.allmodiary/album');
  final given = <Map<Object?, Object?>>[];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
    given.add(call.arguments as Map);
    if (code != null) throw PlatformException(code: code);
    return null;
  });
  addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
  return given;
}

/// A sync engine that finds two files missing in the cloud when the switch is turned off.
class _TwoMissing extends SyncEngine {
  _TwoMissing({required super.store, required super.auth, required super.cloud});

  var missing = 2;

  @override
  Future<int> bytesToBringBack() async => 5 << 19;

  @override
  Future<int> setMediaOn(bool on) async => missing;
}

class _CountingHousekeeping extends Housekeeping {
  _CountingHousekeeping({required super.store, required super.fonts, required super.diagnostics});

  var returns = 0;

  @override
  Future<void> onReturn() async => returns++;
}

/// The phone's folders in tests: the cache folder, at [cache], and the app's own next to it.
class _CacheFolder extends PathProviderPlatform {
  _CacheFolder(this.cache);

  final String cache;

  @override
  Future<String?> getTemporaryPath() async => cache;

  @override
  Future<String?> getApplicationSupportPath() async => '${cache}_support';

  /// What is in the app's folder for files being worked on.
  static List<File> work(Directory cache, [String folder = '']) {
    final dir = Directory(p.join('${cache.path}_support', 'work', folder));
    return dir.existsSync() ? dir.listSync(recursive: true).whereType<File>().toList() : [];
  }

  static void remove(Directory cache) {
    for (final dir in [cache, Directory('${cache.path}_support')]) {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    }
  }
}

/// The system file picker: hands over the file at [next], or nothing.
class _FilePicker extends FilePickerPlatform {
  String? next;

  /// Several files picked at once; when set, it is what the picker hands over.
  List<String>? all;

  @override
  Future<List<PlatformFile>> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async => [for (final path in all ?? [?next]) _PickedFile(path)];

  /// The save screen: the user backs out of it when [cancelSave].
  bool cancelSave = false;

  /// What the save screen was given: the name offered, the MIME type, and everything written.
  String? savedName, savedType;
  List<int>? saved;

  @override
  bool get supportsSaveFileFromStream => true;

  @override
  Future<Uri?> saveFileFromStream({
    required String fileName,
    required Stream<Uint8List> data,
    required String mimeType,
    String? dialogTitle,
    String? initialDirectory,
    Function(FilePickerStatus)? onFileSaving,
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    if (cancelSave) return null;
    final bytes = <int>[];
    await for (final chunk in data) {
      bytes.addAll(chunk);
    }
    savedName = fileName;
    savedType = mimeType;
    saved = bytes;
    return Uri.parse('content://documents/$fileName');
  }
}

final class _PickedFile extends PlatformFile {
  _PickedFile(this._path);

  final String _path;

  @override
  String get name => p.basename(_path);

  @override
  Uri get uri => Uri.file(_path);

  @override
  XFile get xFile => XFile(_path);

  @override
  int? lengthSync() => File(_path).lengthSync();

  @override
  Future<int?> length() => File(_path).length();

  @override
  Future<Uint8List> readAsBytes() => File(_path).readAsBytes();

  @override
  Stream<Uint8List> readAsByteStream() => File(_path).openRead().map(Uint8List.fromList);
}

/// No real Google in tests; counts silent sign-in attempts, which the app must never make on launch.
class _NoGooglePlatform extends GoogleSignInPlatform with MockPlatformInterfaceMixin {
  int lightweightCalls = 0;

  @override
  Future<void> init(InitParameters params) async {}

  @override
  Future<AuthenticationResults?>? attemptLightweightAuthentication(AttemptLightweightAuthenticationParameters params) {
    lightweightCalls++;
    return Future.value(null);
  }

  @override
  bool supportsAuthenticate() => true;

  @override
  Future<AuthenticationResults> authenticate(AuthenticateParameters params) => throw UnimplementedError();

  @override
  bool authorizationRequiresUserInteraction() => false;

  @override
  Future<ClientAuthorizationTokenData?> clientAuthorizationTokensForScopes(
    ClientAuthorizationTokensForScopesParameters params,
  ) async => null;

  @override
  Future<ServerAuthorizationTokenData?> serverAuthorizationTokensForScopes(
    ServerAuthorizationTokensForScopesParameters params,
  ) async => null;

  @override
  Future<void> clearAuthorizationToken(ClearAuthorizationTokenParams params) async {}

  @override
  Future<void> signOut(SignOutParams params) async {}

  @override
  Future<void> disconnect(DisconnectParams params) async {}
}

class _FakeLauncher extends UrlLauncherPlatform with MockPlatformInterfaceMixin {
  final opened = <String>[];

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    opened.add(url);
    return true;
  }
}

/// Counts the checks the app starts by itself (opening, returning); asks no server.
class _CountingCheck extends DailyCheckService {
  _CountingCheck({required super.store, required super.auth, required super.api, required super.appVersion});

  var runs = 0;

  @override
  Future<void> maybeRun() async => runs++;
}

/// A check that waits for [until], as for a server that is only waking up.
class _WaitingCheck extends DailyCheckService {
  _WaitingCheck(this.until, {required super.store, required super.auth, required super.api, required super.appVersion});

  final Future<void> until;
  var started = false;

  @override
  Future<void> maybeRun() {
    started = true;
    return until;
  }
}
