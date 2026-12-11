import 'dart:convert';
import 'dart:io';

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

  setUp(() {
    images = Directory.systemTemp.createTempSync('amd_check_');
    store = Store(AppDb(NativeDatabase.memory()), imagesDir: images);
    left = 3;
    fontsAnswer = {'status': 'none'};
    latestAnswer = null;
    minAnswer = '0.1.0';
  });

  tearDown(() async {
    await store.db.close();
    images.deleteSync(recursive: true);
  });

  Future<DailyCheckService> service() async {
    final storage = _MemoryStorage()
      ..values['auth_user'] = jsonEncode({'sub': 'u1', 'email': 'me@example.com', 'name': '小明', 'photo': null})
      ..values['auth_app_token'] = 'amd1.a.b'
      ..values['auth_app_token_exp'] =
          '${DateTime.now().toUtc().add(const Duration(days: 100)).millisecondsSinceEpoch ~/ 1000}';
    final auth = AuthService(storage);
    await auth.init();
    // Like the server: each check takes one; with none left it answers 429.
    final api = ApiClient(
      baseUrl: 'https://backend.test/all-mo-diary',
      client: MockClient((req) async {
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
            })),
            200);
      }),
    )..auth = auth;
    return DailyCheckService(store: store, auth: auth, api: api, appVersion: () => '1.0.0');
  }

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
