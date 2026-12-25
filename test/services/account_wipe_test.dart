import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:allmodiary/core/log.dart';
import 'package:allmodiary/core/time.dart';
import 'package:allmodiary/data/database.dart';
import 'package:allmodiary/data/store.dart';
import 'package:allmodiary/domain/diary.dart';
import 'package:allmodiary/services/account_wipe.dart';
import 'package:allmodiary/services/api_client.dart';
import 'package:allmodiary/services/export_service.dart';
import 'package:allmodiary/services/auth_service.dart';
import 'package:allmodiary/services/daily_check.dart';
import 'package:allmodiary/services/sync_engine.dart';
import 'package:allmodiary/state/providers.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';

import 'fake_cloud.dart';

/// One phone signed in as u1: its own database and folders, the shared fake cloud. The sign-in is kept as
/// the app keeps it (StoreAuthStorage), so signing out and whose the diaries are go through the settings.
class _Phone {
  _Phone._(this.store, this.auth, this.sync, this.dir);

  final Store store;
  final AuthService auth;
  final SyncEngine sync;
  final Directory dir;

  /// Whether the phone is on Wi‑Fi.
  bool onWifi = true;

  static Future<_Phone> create(FakeCloud cloud, Directory dir) async {
    final store = Store(AppDb(NativeDatabase.memory()),
        imagesDir: Directory('${dir.path}/images'), cacheDir: Directory('${dir.path}/cache'));
    await store.setSetting('auth_user', jsonEncode({'sub': 'u1', 'email': 'u1@example.com', 'name': null, 'photo': null}));
    final auth = AuthService(StoreAuthStorage(store, passDir: '${dir.path}/no_backup'));
    await auth.init();
    late _Phone phone;
    final sync = SyncEngine(
        store: store, auth: auth, cloud: ({required interactive}) => cloud, onWifi: () async => phone.onWifi);
    return phone = _Phone._(store, auth, sync, dir);
  }

  /// The phone's files, as paths under its folder.
  List<String> get files => [
        for (final f in dir.listSync(recursive: true).whereType<File>()) f.path.substring(dir.path.length + 1),
      ];

  Future<List<String>> titles() async =>
      [for (final r in await store.allDiaryRows()) if (!r.deleted) r.title]..sort();

  Future<String> addImage({int seed = 1}) async {
    final id = Store.newId();
    final f = store.imageFile(id);
    await f.parent.create(recursive: true);
    await f.writeAsBytes(List.generate(500, (i) => (i * seed) % 251));
    await store.addImage(id);
    return id;
  }

  Future<void> write(String title, {int daysAgo = 1, String? image}) => store.save(DiaryInput(
      day: TimeRules.today().addDays(-daysAgo),
      title: title,
      body: image == null
          ? DiaryBody.empty
          : jsonEncode([
              {'insert': {DiaryBody.imageType: ImageRef(image, 10, 10).encode()}},
              {'insert': '\n'},
            ])));
}

class _MemoryStorage implements AuthStorage {
  final values = <String, String>{};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String? value) async => value == null ? values.remove(key) : values[key] = value;
}

/// A sign-in of u1 that the clear doesn't take away: for an engine that, but for being held, could reach the
/// cloud while the phone signs out.
Future<AuthService> _stillSignedIn() async {
  final auth = AuthService(_MemoryStorage()
    ..values['auth_user'] = jsonEncode({'sub': 'u1', 'email': 'u1@example.com', 'name': null, 'photo': null}));
  await auth.init();
  return auth;
}

/// Runs [trigger] with everything but the engine's hold saying a pass may run: the switches on and bound to
/// u1, no sign-out pending. Put back as it was afterwards. The engine's own sign-in ([_stillSignedIn]) stays.
Future<void> _withSyncAllowed(Store store, Future<void> Function() trigger) async {
  const keys = [SyncKeys.diaries, SyncKeys.media, SyncKeys.account, SyncKeys.wipePending];
  final was = {for (final k in keys) k: await store.getSetting(k)};
  await store.setSetting(SyncKeys.diaries, '1');
  await store.setSetting(SyncKeys.media, '1');
  await store.setSetting(SyncKeys.account, 'u1');
  await store.setSetting(SyncKeys.wipePending, null);
  try {
    await trigger();
  } finally {
    for (final e in was.entries) {
      await store.setSetting(e.key, e.value);
    }
  }
}

/// 主動登出：先登出、後只刪本機（AccountWipe）。雲端一個檔案都不能動。
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late FakeCloud cloud;
  late _Phone a;
  late Directory dir;
  String noBackup() => '${dir.path}/no_backup';

  setUp(() async {
    GoogleSignInPlatform.instance = FakeGoogle();
    cloud = FakeCloud();
    dir = Directory.systemTemp.createTempSync('amd_wipe_');
    a = await _Phone.create(cloud, dir);
  });

  tearDown(() async {
    a.sync.dispose();
    await a.store.db.close();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  AccountWipe wipeOf(_Phone p) => AccountWipe(store: p.store, auth: p.auth, sync: p.sync, noBackupDir: noBackup());

  late String image;

  /// Two diaries, one with an image, in the cloud (the phone keeps only the cached copy of the image), and
  /// what signing out takes and keeps.
  Future<void> inCloud() async {
    await a.store.setSetting(Keys.userName, '小明');
    await a.write('第一篇', daysAgo: 2);
    image = await a.addImage();
    await a.write('有圖', image: image);
    await a.sync.setDiariesOn(true);
    await a.sync.setMediaOn(true);
    expect(a.sync.state, SyncState.ok);
    expect(await a.sync.resolveImage(image), isNotNull, reason: 'looked at: a cached copy');
    await a.store.setSetting(Keys.theme, 'dark');
    await a.store.setSetting(CheckKeys.forceMin, '0.1.0');
    await Directory('${noBackup()}/feedback_queue').create(recursive: true);
    await File('${noBackup()}/feedback_queue/x.json').writeAsString('{}');
  }

  Future<void> expectEmpty(_Phone p) async {
    expect(await p.store.allDiaryRows(), isEmpty, reason: 'no tombstones either');
    expect(await p.store.mediaRows(), isEmpty);
    expect(await p.store.syncedMedia(), isEmpty);
    expect(await p.store.drafts(), isEmpty);
    final s = await p.store.allSettings();
    expect(s.keys.toSet(), {Keys.theme, CheckKeys.forceMin}, reason: 'only what is the phone\'s stays');
    expect(p.files.where((f) => !f.startsWith('no_backup/diagnostics')), isEmpty,
        reason: 'images, the cache, the pass and unsent feedback are gone');
    expect(p.auth.user, isNull);
  }

  test('先登出、後刪除：本機全清，雲端一個檔案都沒有被刪或丟進垃圾桶；清除期間叫同步也不碰雲端', () async {
    await inCloud();
    final before = cloud.snapshot;
    expect(before.length, greaterThanOrEqualTo(4), reason: 'two diaries, the profile, the image');
    final wipe = wipeOf(a);
    var during = -1;
    wipe.afterTables = () async {
      // The diaries are gone here: a pass now would take the cloud's image for unused.
      expect(await a.store.allDiaryRows(), isEmpty);
      expect(await a.store.getSetting(SyncKeys.diaries), isNull, reason: 'signed out and sync off before deleting');
      expect(a.auth.user, isNull);
      final calls = cloud.calls;
      await a.sync.syncNow();
      await a.sync.syncNow(interactive: true);
      await a.sync.maybeSync();
      during = cloud.calls - calls;
    };
    await wipe.signOutAndWipe();
    expect(during, 0);
    await expectEmpty(a);
    final calls = cloud.calls;
    await a.sync.syncNow(interactive: true);
    expect(cloud.calls, calls, reason: 'nothing syncs afterwards either');
    expect(cloud.snapshot, before);
  });

  test('同一個帳號再登入、從雲端取回：全部拿回，圖片也看得到，雲端不少任何東西', () async {
    await inCloud();
    final bytes = await a.store.cachedImageFile(image).readAsBytes();
    await wipeOf(a).signOutAndWipe();
    final before = cloud.snapshot;
    // Signed in again with the same account, on the same phone.
    await a.store.setSetting('auth_user', jsonEncode({'sub': 'u1', 'email': 'u1@example.com', 'name': null, 'photo': null}));
    final auth = AuthService(StoreAuthStorage(a.store, passDir: noBackup()));
    await auth.init();
    final sync = SyncEngine(store: a.store, auth: auth, cloud: ({required interactive}) => cloud);
    addTearDown(sync.dispose);
    await sync.setDiariesOn(true);
    await sync.setMediaOn(true);
    expect(sync.state, SyncState.ok);
    expect(await a.titles(), ['有圖', '第一篇']);
    expect(await a.store.getSetting(Keys.userName), '小明');
    expect(await (await sync.resolveImage(image))?.readAsBytes(), bytes);
    expect(cloud.snapshot, before, reason: 'getting it back takes nothing away from the cloud');
  });

  test('刪除時一起刪掉意見回饋會附上的使用記錄與當機內容', () async {
    await inCloud();
    final logs = Directory('${noBackup()}/diagnostics');
    await AppLog.init(noBackup());
    await File('${logs.path}/log-20261110.jsonl').writeAsString('{"c":"before_sign_out"}\n');
    for (final name in ['native_crash.txt', 'last_native_crash.txt']) {
      await File('${noBackup()}/$name').writeAsString('crash');
    }
    await wipeOf(a).signOutAndWipe();
    await AppLog.prune(); // waits for what was queued
    final logged = [for (final f in logs.listSync().whereType<File>()) await f.readAsString()].join();
    expect(logged, isNot(contains('before_sign_out')));
    for (final name in ['native_crash.txt', 'last_native_crash.txt']) {
      expect(File('${noBackup()}/$name').existsSync(), isFalse, reason: name);
    }
  });

  test('刪到一半被關掉：下次開 App 先確認已登出、同步已關，再刪完', () async {
    await inCloud();
    final before = cloud.snapshot;
    final wipe = wipeOf(a)..afterTables = () async => throw const FileSystemException('closed');
    await expectLater(wipe.signOutAndWipe(), throwsA(isA<FileSystemException>()));
    expect(await a.store.getSetting(AccountWipe.pendingKey), '1');
    expect(a.files.where((f) => f.contains(image)), isNotEmpty, reason: 'the files weren\'t reached');
    // The next start: a new sign-in service over the same storage, no sync yet.
    final auth = AuthService(StoreAuthStorage(a.store, passDir: noBackup()));
    await auth.init();
    expect(auth.user, isNull);
    expect(await AccountWipe(store: a.store, auth: auth, noBackupDir: noBackup()).finishIfCut(), isTrue);
    await expectEmpty(a);
    expect(await a.store.getSetting(AccountWipe.pendingKey), isNull);
    expect(cloud.snapshot, before);
  });

  test('開 App 時看到「正在清除」：不管怎樣先登出、關同步，才刪；雲端不動', () async {
    await inCloud();
    final before = cloud.snapshot;
    await a.store.setSetting(AccountWipe.pendingKey, '1');
    expect(a.auth.user, isNotNull);
    final steps = <String>[];
    final wipe = AccountWipe(store: a.store, auth: a.auth, noBackupDir: noBackup())
      ..onStep = (step) async {
        steps.add(step);
        if (step == 'deleting') {
          expect(a.auth.user, isNull);
          expect(await a.store.getSetting(SyncKeys.diaries), isNull);
        }
      };
    expect(await wipe.finishIfCut(), isTrue);
    expect(steps, ['signed_out', 'deleting']);
    await expectEmpty(a);
    final calls = cloud.calls;
    await a.sync.syncNow(interactive: true);
    expect(cloud.calls, calls);
    expect(cloud.snapshot, before);
  });

  test('「正在清除」的記號還在（上次沒刪完）：同步一輪都不跑、誰都不能登入', () async {
    await inCloud();
    await a.store.setSetting(AccountWipe.pendingKey, '1');
    final calls = cloud.calls;
    a.sync.debugForgetLastRun();
    await a.sync.syncNow(interactive: true);
    await a.sync.maybeSync();
    expect(cloud.calls, calls, reason: 'still signed in and syncing on paper, but the deletion goes first');
    final google = SigningGoogle((sub: 'u1', email: 'u1@example.com'));
    GoogleSignInPlatform.instance = google;
    await expectLater(a.auth.signIn(), throwsA(isA<SignOutUnderway>()));
  });

  test('接著刪除時出錯：記號留著（App 整個擋住，見畫面測試）；重試還是失敗就再留著，成功才刪完', () async {
    await inCloud();
    var failing = true;
    final wipe = wipeOf(a)
      ..afterTables = () async {
        if (failing) throw const FileSystemException('disk');
      };
    await expectLater(wipe.signOutAndWipe(), throwsA(isA<FileSystemException>()));
    expect(await a.store.getSetting(AccountWipe.pendingKey), '1');
    await expectLater(wipe.retry(), throwsA(isA<FileSystemException>()));
    expect(await a.store.getSetting(AccountWipe.pendingKey), '1');
    expect(wipe.running.value, isFalse);
    failing = false;
    await wipe.retry();
    expect(await a.store.getSetting(AccountWipe.pendingKey), isNull);
    await expectEmpty(a);
  });

  test('沒有「正在清除」：開 App 什麼都不做', () async {
    await inCloud();
    expect(await AccountWipe(store: a.store, auth: a.auth, noBackupDir: noBackup()).finishIfCut(), isFalse);
    expect(await a.titles(), ['有圖', '第一篇']);
    expect(a.auth.user, isNotNull);
  });

  test('正在同步時登出：等那一輪做完才開始，不會在它中途刪', () async {
    await inCloud();
    await a.write('之後寫的', daysAgo: 3);
    final gate = Completer<void>();
    cloud.beforeList = () => gate.future;
    final pass = a.sync.syncNow();
    var wiped = false;
    final wiping = wipeOf(a).signOutAndWipe().then((_) => wiped = true);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(wiped, isFalse);
    expect(await a.titles(), hasLength(3), reason: 'nothing is deleted while the pass runs');
    gate.complete();
    cloud.beforeList = null;
    await pass;
    await wiping;
    await expectEmpty(a);
  });

  test('等正在跑的那一輪時就已經停住：它結束後不再接一輪，也不開始新的下載；第二次登出與匯入當場被擋', () async {
    await inCloud();
    await a.store.cachedImageFile(image).delete(); // showing it needs a download
    final gate = Completer<void>();
    cloud.beforeList = () => gate.future;
    final pass = a.sync.syncNow();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final listings = cloud.listings;
    final export = ExportService(
        store: a.store,
        sync: a.sync,
        appVersion: () => '0.1.0',
        cloud: ({required interactive}) => cloud,
        api: ApiClient(baseUrl: ''));
    final wipe = AccountWipe(store: a.store, auth: a.auth, sync: a.sync, export: export, noBackupDir: noBackup());
    final wiping = wipe.signOutAndWipe();
    // The same moment, before anything was awaited: a second sign-out and an import are refused.
    await expectLater(wipe.signOutAndWipe(), throwsA(isA<SignOutStopped>()));
    expect(export.begin('正在匯入'), isFalse);
    // While it waits for the pass: a diary saved asks for another pass, the screen asks for an image.
    var downloads = 0;
    cloud.beforeDownload = (_) async => downloads++;
    await a.sync.syncNow();
    expect(await a.sync.resolveImage(image), isNull);
    gate.complete();
    cloud.beforeList = null;
    await pass;
    await wiping;
    expect(cloud.listings, listings, reason: 'no pass after the one that was running');
    expect(downloads, 0);
    await expectEmpty(a);
  });

  test('先登出、才刪：記下順序；兩個時間點觸發的同步（回到前景、按鈕）在只差握住時也不碰雲端', () async {
    await inCloud();
    final before = cloud.snapshot;
    // The engine signed in on its own: what keeps it from the cloud during the clear is being held.
    final engine = SyncEngine(store: a.store, auth: await _stillSignedIn(), cloud: ({required interactive}) => cloud);
    addTearDown(engine.dispose);
    final steps = <String>[];
    var calls = 0;
    final wipe = AccountWipe(store: a.store, auth: a.auth, sync: engine, noBackupDir: noBackup())
      ..onStep = (step) async {
        steps.add(step);
        if (step == 'deleting') {
          expect(a.auth.user, isNull, reason: 'signed out before the first deletion');
          expect(await a.store.getSetting(SyncKeys.diaries), isNull);
          expect(await a.store.getSetting(SyncKeys.account), isNull);
          expect(await a.titles(), hasLength(2), reason: 'nothing deleted yet');
        }
        await _withSyncAllowed(a.store, () async {
          final at = cloud.calls;
          engine.debugForgetLastRun(); // not kept back by the minute between passes
          await engine.maybeSync();
          await engine.syncNow();
          await engine.syncNow(interactive: true);
          calls += cloud.calls - at;
        });
      }
      ..afterTables = () async {
        // The diaries are gone: a pass now would put the cloud's image in the trash.
        await _withSyncAllowed(a.store, () async {
          final at = cloud.calls;
          engine.debugForgetLastRun();
          await engine.maybeSync();
          await engine.syncNow(interactive: true);
          calls += cloud.calls - at;
        });
      };
    await wipe.signOutAndWipe();
    expect(steps, ['signed_out', 'deleting']);
    expect(calls, 0);
    expect(cloud.snapshot, before);
  });

  test('失敗後排好的重試：登出時取消，清除期間到時間也不跑', () async {
    await inCloud();
    a.sync.retryInterval = const Duration(milliseconds: 5);
    cloud.offline = true;
    await a.sync.syncNow();
    expect(a.sync.state, SyncState.error);
    expect(a.sync.retryWaiting, isTrue);
    cloud.offline = false;
    final before = cloud.snapshot;
    final wipe = wipeOf(a)
      ..afterTables = () async {
        final at = cloud.calls;
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(cloud.calls, at, reason: 'no retry ran meanwhile');
      };
    await wipe.signOutAndWipe();
    expect(a.sync.retryWaiting, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(cloud.snapshot, before);
    await expectEmpty(a);
  });

  test('上傳到一半時登出：等它傳完才登出、刪除；雲端有完整的圖片與日記，什麼都沒被刪或丟進垃圾桶', () async {
    await inCloud();
    final id = await a.addImage(seed: 7);
    final bytes = await a.store.imageFile(id).readAsBytes();
    await a.write('剛寫的', daysAgo: 3, image: id);
    final gate = Completer<void>(), started = Completer<void>();
    cloud.beforeUpload = (name) async {
      if (!started.isCompleted) started.complete();
      await gate.future;
    };
    final pass = a.sync.syncNow();
    await started.future;
    var wiped = false;
    final wiping = wipeOf(a).signOutAndWipe().then((_) => wiped = true);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(wiped, isFalse);
    expect(await a.titles(), hasLength(3), reason: 'nothing deleted while the upload runs');
    gate.complete();
    await pass;
    await wiping;
    await expectEmpty(a);
    final uploaded = cloud.files.entries.where((e) => e.value.name == '$id.jpg').toList();
    expect(uploaded, hasLength(1));
    expect(uploaded.single.value.bytes, bytes);
    expect(cloud.trashed, isEmpty);
    expect(cloud.trashedFolders, isEmpty);
    expect(cloud.files.values.where((f) => f.name.startsWith('amd_diary_')), hasLength(3));
  });

  test('顯示用的下載在登出前開始、登出後才到：檔案不留在手機上', () async {
    await inCloud();
    await a.store.cachedImageFile(image).delete();
    final gate = Completer<void>();
    cloud.beforeDownload = (_) => gate.future;
    final showing = a.sync.resolveImage(image);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await wipeOf(a).signOutAndWipe();
    // The folder is back by then (as it is once anything is downloaded again): the late file could land.
    await a.store.cachedImageFile(image).parent.create(recursive: true);
    gate.complete();
    expect(await showing, isNull);
    await expectEmpty(a);
  });

  test('清除期間不能登入，也不能開始匯出或匯入', () async {
    await inCloud();
    GoogleSignInPlatform.instance = SigningGoogle((sub: 'u1', email: 'u1@example.com'));
    final export = ExportService(
        store: a.store,
        sync: a.sync,
        appVersion: () => '0.1.0',
        cloud: ({required interactive}) => cloud,
        api: ApiClient(baseUrl: ''));
    final wipe = AccountWipe(store: a.store, auth: a.auth, sync: a.sync, export: export, noBackupDir: noBackup())
      ..afterTables = () async {
        expect(export.begin('正在匯出'), isFalse);
        await expectLater(a.auth.signIn(), throwsA(isA<SignOutUnderway>()));
      };
    expect(wipe.running.value, isFalse);
    final wiping = wipe.signOutAndWipe();
    expect(wipe.running.value, isTrue);
    await wiping;
    expect(wipe.running.value, isFalse);
    expect(export.begin('正在匯出'), isTrue, reason: 'free again afterwards');
    export.end();
    await expectEmpty(a);

    // An export under way: no sign-out at all.
    final b = AccountWipe(store: a.store, auth: a.auth, sync: a.sync, export: export, noBackupDir: noBackup());
    expect(export.begin('正在匯出'), isTrue);
    await expectLater(b.signOutAndWipe(), throwsA(isA<SignOutStopped>()));
    export.end();
  });

  test('真正刪除前再看一次：登入已經過期就只登出、不刪；要強制更新就整個不做', () async {
    await inCloud();
    final forced = AccountWipe(
        store: a.store, auth: a.auth, sync: a.sync, noBackupDir: noBackup(), updateRequired: () async => true);
    await expectLater(forced.signOutAndWipe(), throwsA(isA<SignOutStopped>()));
    expect(a.auth.user, isNotNull);
    expect(await a.titles(), ['有圖', '第一篇']);

    // The backend refused the pass meanwhile: 「登入已過期」.
    a.auth.exchange = (_) async => throw const SessionRefused();
    expect(a.auth.state, AuthState.sessionExpired);
    expect(await wipeOf(a).signOutAndWipe(), SignOutResult.keptData);
    expect(a.auth.user, isNull);
    expect(await a.titles(), ['有圖', '第一篇']);
    expect(await a.store.getSetting(Keys.dataOwner), 'u1', reason: 'still theirs: another account can\'t sign in');
    expect(await a.store.getSetting(AccountWipe.pendingKey), isNull);
  });

  test('接上 Wi‑Fi 觸發的同步（App 裡的引擎）：清除期間不碰雲端', () async {
    final wifi = StreamController<void>.broadcast();
    addTearDown(wifi.close);
    final container = ProviderContainer(overrides: [
      storeProvider.overrideWithValue(a.store),
      // Signed in on its own: what keeps it from the cloud during the clear is being held.
      authServiceProvider.overrideWithValue(await _stillSignedIn()),
      syncCloudProvider.overrideWithValue(({required interactive}) => cloud),
      wifiArrivedProvider.overrideWithValue(wifi.stream),
    ]);
    addTearDown(container.dispose);
    final engine = container.read(syncEngineProvider);
    await a.write('第一篇');
    await engine.setDiariesOn(true);
    expect(engine.state, SyncState.ok);
    final before = cloud.snapshot;
    final wipe = AccountWipe(store: a.store, auth: a.auth, sync: engine, noBackupDir: noBackup())
      ..afterTables = () async {
        // The diaries are gone, and something waits for Wi‑Fi: arriving on it starts a pass, which would put
        // the cloud's files in the trash.
        await _withSyncAllowed(a.store, () async {
          engine.heldForWifi = 2;
          final at = cloud.calls;
          wifi.add(null);
          await Future<void>.delayed(const Duration(milliseconds: 50));
          expect(cloud.calls, at);
        });
      };
    await wipe.signOutAndWipe();
    expect(cloud.snapshot, before);
  });

  group('登出前檢查只在這支手機上的東西', () {
    test('全部在雲端：沒有', () async {
      await inCloud();
      expect((await a.sync.beforeSignOut()).nothing, isTrue);
    });

    test('只在 Wi‑Fi 上傳而暫緩的圖片、草稿、沒送出的修改都算；同步失敗也算', () async {
      await inCloud();
      await a.store.setSetting(SyncKeys.mediaWifiOnly, '1');
      a.onWifi = false;
      final held = await a.addImage(seed: 3);
      await a.write('等 Wi‑Fi', daysAgo: 3, image: held);
      await a.store.saveDraft(
          key: Store.newDraftKey(TimeRules.today()), day: TimeRules.today(), title: '草稿', body: DiaryBody.empty);
      var left = await a.sync.beforeSignOut();
      expect((left.diaries, left.files, left.drafts, left.unsure), (0, 1, 1, null));

      cloud.offline = true;
      await a.write('沒網路時寫的', daysAgo: 4);
      left = await a.sync.beforeSignOut();
      expect(left.unsure, isNotNull);
      expect(left.diaries, 1);
      expect(left.nothing, isFalse);
    });

    test('日記同步開、圖片沒開：日記用到的圖片全部只在手機上', () async {
      await a.write('第一篇', daysAgo: 2);
      final id = await a.addImage();
      await a.write('有圖', image: id);
      await a.sync.setDiariesOn(true);
      final left = await a.sync.beforeSignOut();
      expect((left.diaries, left.files, left.unsure), (0, 1, null));
    });

    test('手機只有暫存、雲端那份已經不是這個檔案：算只在手機上（資料表說雲端有不算數）', () async {
      await inCloud();
      expect(await a.store.cachedMediaInUse(), hasLength(1));
      expect((await a.store.mediaRow(image))?.cloudFileId, isNotNull);
      cloud.files.values.singleWhere((f) => f.name == '$image.jpg').bytes = [9, 9, 9];
      final left = await a.sync.beforeSignOut();
      expect((left.files, left.unsure), (1, null));
    });

    test('答應之後又多了只在手機上的東西：不登出、不刪', () async {
      await inCloud();
      final shown = await a.sync.beforeSignOut();
      cloud.offline = true;
      await a.write('剛剛寫的', daysAgo: 3);
      await expectLater(wipeOf(a).signOutAndWipe(shown: shown), throwsA(isA<SignOutChanged>()));
      expect(a.auth.user, isNotNull);
      expect(await a.titles(), hasLength(3));
    });
  });

  test('保留清單裡的設定都是這支手機的，不是帳號的', () {
    for (final k in [Keys.userName, Keys.dataOwner, Keys.dataOwnerEmail, SyncKeys.account, SyncKeys.diaries,
      SyncKeys.media, SyncKeys.lastOk, SyncKeys.folderTrashed, SyncKeys.profileUpdatedAt, AuthService.userKey,
      CheckKeys.checksLeft]) {
      expect(AccountWipe.keptSettings, isNot(contains(k)), reason: k);
    }
  });
}
