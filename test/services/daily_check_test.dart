import 'dart:convert';
import 'dart:io';

import 'package:allmodiary/core/time.dart';
import 'package:allmodiary/data/database.dart';
import 'package:allmodiary/data/store.dart';
import 'package:allmodiary/services/api_client.dart';
import 'package:allmodiary/services/auth_service.dart';
import 'package:allmodiary/services/daily_check.dart';
import 'package:allmodiary/services/font_licenses.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _MemoryStorage implements AuthStorage {
  final values = <String, String>{};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String? value) async => value == null ? values.remove(key) : values[key] = value;
}

/// Every check uses one of the day's checks; the app says how many are left, so repeated
/// 「已是最新」 answers are visibly new and the last ones aren't spent unawares.
void main() {
  late Store store;
  late Directory images;
  late int left;

  /// What the server says about the font list in its next answers.
  late Map<String, Object?> fontsAnswer;

  /// The newest release the server reports (null: it doesn't know), and its minimum version.
  String? latestAnswer;
  late String minAnswer;

  /// How many next requests the server answers 503 (just woken up, data not loaded yet); and all requests.
  var notReady = 0, asked = 0;

  /// How many next requests get no answer at all.
  var lost = 0;

  /// What maybeRun waits before asking again.
  var wait = Duration.zero;

  /// A fresh pass the server hands out with its next answer (the old one is over 30 days old).
  String? renewal;

  setUp(() {
    images = Directory.systemTemp.createTempSync('amd_check_');
    store = Store(AppDb(NativeDatabase.memory()), imagesDir: images);
    left = 3;
    fontsAnswer = {'status': 'none'};
    latestAnswer = '1.0.0';
    minAnswer = '0.1.0';
    notReady = 0;
    asked = 0;
    lost = 0;
    wait = Duration.zero;
    renewal = null;
  });

  tearDown(() async {
    await store.db.close();
    images.deleteSync(recursive: true);
  });

  Future<DailyCheckService> service({AuthService Function(AuthStorage storage)? authFor}) async {
    final storage = _MemoryStorage()
      ..values['auth_user'] = jsonEncode({'sub': 'u1', 'email': 'me@example.com', 'name': '小明', 'photo': null})
      ..values['auth_app_token'] = 'amd1.a.b'
      ..values['auth_app_token_exp'] =
          '${DateTime.now().toUtc().add(const Duration(days: 100)).millisecondsSinceEpoch ~/ 1000}';
    final auth = authFor?.call(storage) ?? AuthService(storage);
    await auth.init();
    // Like the server: each check takes one; with none left it answers 429.
    final api = ApiClient(
      baseUrl: 'https://backend.test/all-mo-diary',
      client: MockClient((req) async {
        asked++;
        if (lost > 0) {
          lost--;
          throw const SocketException('no answer'); // a server still starting up, past the request's time
        }
        if (notReady > 0) {
          notReady--;
          return http.Response.bytes(utf8.encode(jsonEncode({'code': 'not_ready', 'error': '暫時無法檢查，請稍後再試'})), 503);
        }
        if (left == 0) {
          return http.Response.bytes(utf8.encode(jsonEncode({'code': 'daily_limit', 'error': '今天的檢查次數已經用完，明天會自動恢復'})), 429);
        }
        left--;
        // As bytes: the font list has Chinese in it, and the server answers in UTF-8.
        return http.Response.bytes(
            utf8.encode(jsonEncode({
              'min_app_version': minAnswer,
              'force_update': DailyCheckService.compareVersions('1.0.0', minAnswer) < 0,
              'latest_version': latestAnswer,
              'force_reason': '',
              'update_url': '',
              'announcement': '',
              'checks_left': left,
              'fonts': fontsAnswer,
              if (renewal != null) ...{
                'session_token': renewal,
                'session_expires_at': DateTime.now().toUtc().add(const Duration(days: 180)).millisecondsSinceEpoch ~/ 1000,
              },
            })),
            200);
      }),
    )..auth = auth;
    return DailyCheckService(store: store, auth: auth, api: api, appVersion: () => '1.0.0', coldStartWait: wait);
  }

  test('a server just woken up: asked again shortly, and only a lasting failure counts against the day', () async {
    final check = await service();
    left = 10;
    notReady = 1; // the first request wakes it up; the data is loaded by the next
    await check.maybeRun();
    expect(asked, 2);
    expect(await store.getSetting(CheckKeys.lastOkDay), '${TimeRules.today()}');
    expect(await store.getSetting(CheckKeys.failCount), isNull, reason: 'not ready uses no retry');

    await store.setSetting(CheckKeys.lastOkDay, null);
    asked = 0;
    notReady = 99;
    await check.maybeRun();
    expect(asked, 3, reason: 'two quick retries, then it waits for a later launch');
    expect(await store.getSetting(CheckKeys.failCount), '1', reason: 'one failure, not one per attempt');
    expect(await store.getSetting(CheckKeys.lastOkDay), isNull);
  });

  test('no answer from a server still starting up is asked again shortly too', () async {
    final check = await service();
    left = 10;
    lost = 1;
    await check.maybeRun();
    expect(asked, 2);
    expect(await store.getSetting(CheckKeys.lastOkDay), '${TimeRules.today()}');
    expect(await store.getSetting(CheckKeys.failCount), isNull);
  });

  test('returning to the app while a check waits joins it: one failure, not two', () async {
    wait = const Duration(milliseconds: 50);
    final check = await service();
    left = 10;
    notReady = 99;
    final first = check.maybeRun();
    // Back in the app while the first waits to ask again.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final second = check.maybeRun();
    await Future.wait([first, second]);
    expect(asked, 3);
    expect(await store.getSetting(CheckKeys.failCount), '1');
  });

  test('the newest release not known yet: never「已是最新版」, and asked once more shortly', () async {
    final check = await service();
    left = 10;
    latestAnswer = null;
    expect(await check.run(), startsWith('暫時無法確認有沒有新版本'));
    asked = 0;
    await store.setSetting(CheckKeys.lastOkDay, null);
    await check.maybeRun();
    expect(asked, 2, reason: 'the server fetches it in the background after the first request');
    asked = 0;
    await check.maybeRun();
    expect(asked, 0, reason: 'once a day');
  });

  test('while blocked by a forced update, checks on opening or returning are spaced out and leave some for the button',
      () async {
    final check = await service();
    left = 10;
    minAnswer = '9.0.0';
    await check.maybeRun();
    expect(await check.forceUpdate(), isNotNull);
    expect(asked, 1);
    // Back from 「前往更新」 a minute later, and again: no check each time.
    await check.maybeRun();
    await check.maybeRun();
    expect(asked, 1);

    // Hours later: checked again (the minimum may have been lowered meanwhile).
    Future<void> hoursLater() =>
        store.setSetting(CheckKeys.lastAt, '${DateTime.now().subtract(const Duration(hours: 3)).millisecondsSinceEpoch}');
    await hoursLater();
    await check.maybeRun();
    expect(asked, 2);

    // Only a couple of the day's checks left: those are for 「重新檢查」.
    await store.setSetting(CheckKeys.checksLeft, '2');
    await store.setSetting(CheckKeys.checksLeftDay, '${TimeRules.today()}');
    await hoursLater();
    await check.maybeRun();
    expect(asked, 2);
    await check.run();
    expect(asked, 3);
  });

  test('a fresh pass is kept only for the account the check was sent for', () async {
    // The account changed while the check waited for the server (here: it already reads as another one).
    final check = await service(authFor: (storage) => _OtherAccountMeanwhile(storage));
    left = 10;
    renewal = 'amd1.for-u1';
    await check.run();
    expect(await check.auth.backendToken(), 'amd1.a.b', reason: 'the pass that came back belongs to the account asked for');

    final same = await service();
    await same.run();
    expect(await same.auth.backendToken(), 'amd1.for-u1');
  });

  test('each check says how many checks are left today', () async {
    final check = await service();
    expect(await check.run(), 'App 已是最新版，字體清單已是最新（今天還可以檢查 2 次）');
    expect(await check.checksLeftToday(), 2);
    expect(await check.run(), 'App 已是最新版，字體清單已是最新（今天還可以檢查 1 次）');
    expect(await check.run(), 'App 已是最新版，字體清單已是最新（今天還可以檢查 0 次）');
    expect(await check.run(), '今天的檢查次數已經用完，明天會自動恢復');
    expect(await check.checksLeftToday(), 0);
  });

  test('a newer release is said in the check, and once on opening the app', () async {
    final check = await service();
    left = 10;
    latestAnswer = '1.0.0';
    expect(await check.run(), startsWith('App 已是最新版'));
    expect(await check.takeNewVersion(), isNull);

    latestAnswer = '1.2.0';
    expect(await check.run(), startsWith('有新版本 1.2.0 可以下載，字體清單已是最新'));
    expect(await check.takeNewVersion(), '1.2.0');
    expect(await check.takeNewVersion(), isNull, reason: 'told once');

    latestAnswer = null; // the server doesn't know right now: what was known stays
    expect(await check.run(), startsWith('有新版本 1.2.0'));

    latestAnswer = '1.3.0';
    await check.run();
    expect(await check.takeNewVersion(), '1.3.0', reason: 'a newer one is told again');

    latestAnswer = 'v1.4';
    await check.run();
    expect(await store.getSetting(CheckKeys.latestVersion), '1.3.0', reason: 'not a version: ignored');
  });

  test('while a forced update shows, no separate new-version notice', () async {
    final check = await service();
    left = 10;
    latestAnswer = '2.0.0';
    minAnswer = '2.0.0';
    await check.run();
    expect(await check.forceUpdate(), isNotNull);
    expect(await check.takeNewVersion(), isNull);
  });

  test("yesterday's count says nothing today", () async {
    final check = await service();
    await check.run();
    await store.setSetting(CheckKeys.checksLeftDay, '2000-01-01');
    expect(await check.checksLeftToday(), isNull);
  });

  test('the licence page follows the font list on the phone: a newly listed font is credited at once', () async {
    const source = '來源：數位發展部，CNS11643中文標準交換碼全字庫網站，https://www.cns11643.gov.tw';
    LicenseRegistry.reset();
    addTearDown(LicenseRegistry.reset);
    // As registered at start-up (main.dart).
    LicenseRegistry.addLicense(() => fontLicenses(() => DailyCheckService.storedFonts(store)));
    Future<List<LicenseEntry>> fontEntries() => LicenseRegistry.licenses.where((e) => e is FontLicenseEntry).toList();
    expect(await fontEntries(), isEmpty, reason: 'no font list on the phone yet');

    fontsAnswer = {
      'status': 'updated',
      'version': '20261124000000',
      'content': {
        'fonts': [
          {'id': 1, 'name': '全字庫正楷體', 'sort': 1, 'licensed': true, 'attribution': source},
          {'id': 2, 'name': '不需要說明的字體', 'sort': 2, 'licensed': true},
        ],
      },
    };
    final check = await service();
    expect(await check.run(), contains('已更新字體清單'));
    final entries = await fontEntries();
    expect(entries.single.packages, ['全字庫正楷體']);
    expect(entries.single.paragraphs.single.text, source);
  });

  test('the update link only opens our own release page or website', () {
    expect(UpdateLinks.allowed('https://github.com/beethoreven/all-mo-diary-app/releases/latest'), isTrue);
    expect(UpdateLinks.allowed('https://all-mo-diary.github.io/'), isTrue);
    expect(UpdateLinks.allowed('https://ALL-MO-DIARY.github.io/download'), isTrue);
    for (final bad in [
      'http://all-mo-diary.github.io/',
      'https://github.com/someone-else/all-mo-diary-app/releases',
      'https://github.com/beethoreven/all-mo-diary-app-evil/releases',
      'https://github.com/beethoreven/all-mo-diary-app/issues/1',
      'https://github.com/beethoreven/all-mo-diary-app/releases/../issues/1',
      'https://github.com.evil.example/beethoreven/all-mo-diary-app/',
      'https://all-mo-diary.github.io.evil.example/',
      'https://user@all-mo-diary.github.io/',
      'https://all-mo-diary.github.io:8443/',
      'https://example.com/app.apk',
      '',
      'not a url',
    ]) {
      expect(UpdateLinks.allowed(bad), isFalse, reason: bad);
      expect(UpdateLinks.target(bad), UpdateLinks.website, reason: bad);
    }
    expect(UpdateLinks.target(' https://github.com/beethoreven/all-mo-diary-app/releases/latest '),
        'https://github.com/beethoreven/all-mo-diary-app/releases/latest');
  });
}

/// An account that reads as another one than it signed in as: as when someone else signed in while a check
/// was on its way.
class _OtherAccountMeanwhile extends AuthService {
  _OtherAccountMeanwhile(super._storage);

  @override
  SignedInUser? get user {
    final u = super.user;
    return u == null ? null : SignedInUser(sub: 'someone-else', email: u.email, name: u.name, photoUrl: u.photoUrl);
  }
}
