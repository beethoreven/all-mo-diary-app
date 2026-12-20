import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:allmodiary/services/api_client.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:allmodiary/data/database.dart';
import 'package:allmodiary/data/store.dart';
import 'package:allmodiary/state/providers.dart';
import 'package:allmodiary/ui/shell.dart' show signInMessage;
import 'package:drift/native.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:allmodiary/services/auth_service.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _MemoryStorage implements AuthStorage {
  final values = <String, String>{};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String? value) async => value == null ? values.remove(key) : values[key] = value;
}

class _FakePlatform extends GoogleSignInPlatform with MockPlatformInterfaceMixin {
  final requests = <AuthorizationRequestDetails>[];
  bool granted = true;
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

  /// What the account picker answers (null: no test picks an account).
  AuthenticationResults? picked;

  @override
  Future<AuthenticationResults> authenticate(AuthenticateParameters params) async =>
      picked ?? (throw UnimplementedError());

  @override
  bool authorizationRequiresUserInteraction() => false;

  @override
  Future<ClientAuthorizationTokenData?> clientAuthorizationTokensForScopes(
    ClientAuthorizationTokensForScopesParameters params,
  ) async {
    requests.add(params.request);
    return granted || params.request.promptIfUnauthorized
        ? const ClientAuthorizationTokenData(accessToken: 'drive-at')
        : null;
  }

  @override
  Future<ServerAuthorizationTokenData?> serverAuthorizationTokensForScopes(
    ServerAuthorizationTokensForScopesParameters params,
  ) async => null;

  @override
  Future<void> clearAuthorizationToken(ClearAuthorizationTokenParams params) async {}

  int signOuts = 0;

  @override
  Future<void> signOut(SignOutParams params) async => signOuts++;

  @override
  Future<void> disconnect(DisconnectParams params) async {}
}

/// 登入一次就記住:開 App 不請系統「自動登入」(那會在系統不肯時跳出選帳號畫面)。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _MemoryStorage storage;
  late _FakePlatform platform;

  /// The phone's folder that Android leaves out of its backup (noBackupFilesDir), as the native side
  /// tells it; a test can swap it for an empty one to play a new phone restored from the backup.
  late Directory noBackup;
  const channel = MethodChannel('tw.com.tutorarthur.allmodiary/diagnostics');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    storage = _MemoryStorage();
    platform = _FakePlatform();
    GoogleSignInPlatform.instance = platform;
    noBackup = Directory.systemTemp.createTempSync('amd_nobackup_');
    messenger.setMockMethodCallHandler(channel, (call) async => call.method == 'noBackupDir' ? noBackup.path : null);
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    if (noBackup.existsSync()) noBackup.deleteSync(recursive: true);
  });

  Future<AuthService> restored({String? token, DateTime? expiry}) async {
    storage.values['auth_user'] = jsonEncode({'sub': 'u1', 'email': 'me@example.com', 'name': '小明', 'photo': null});
    if (token != null) {
      storage.values['auth_app_token'] = token;
      storage.values['auth_app_token_exp'] = '${expiry!.millisecondsSinceEpoch ~/ 1000}';
    }
    final auth = AuthService(storage);
    await auth.init();
    return auth;
  }

  test('重開 App:記住的帳號直接是登入狀態，不會請系統自動登入', () async {
    final auth = await restored(token: 'amd1.a.b', expiry: DateTime.now().toUtc().add(const Duration(days: 100)));
    expect(auth.signedIn, isTrue);
    expect(auth.user!.email, 'me@example.com');
    expect(platform.lightweightCalls, 0);
    expect(await auth.backendToken(), 'amd1.a.b');
  });

  test('沒登入過:不是登入狀態，後端請求要先登入', () async {
    final auth = AuthService(storage);
    await auth.init();
    expect(auth.signedIn, isFalse);
    expect(auth.backendToken, throwsA(isA<NotSignedIn>()));
  });

  test('通行證快過期或被後端拒絕:用這次登入的 ID Token 換一張；換不到就請使用者重新登入', () async {
    final auth = await restored(token: 'amd1.old', expiry: DateTime.now().toUtc().add(const Duration(hours: 2)));
    var exchanged = 0;
    auth.exchange = (idToken) async {
      exchanged++;
      return (
        token: 'amd1.new',
        expiresAt: DateTime.now().toUtc().add(const Duration(days: 180)).millisecondsSinceEpoch ~/ 1000,
      );
    };
    // 這次開 App 沒按登入,手上沒有 ID Token:換不到新的,先用手上還沒過期的那張。
    expect(await auth.backendToken(), 'amd1.old');
    expect(exchanged, 0);
    auth.debugSetIdToken('google-id', DateTime.now().toUtc().add(const Duration(minutes: 30)));
    expect(await auth.backendToken(), 'amd1.new');
    expect(exchanged, 1);
    expect(storage.values['auth_app_token'], 'amd1.new', reason: '換到的通行證要存起來,下次開 App 還在');

    await auth.invalidateBackendToken();
    expect(storage.values.containsKey('auth_app_token'), isFalse);
  });

  SessionExchange neverCalled() =>
      (_) async => fail('不該換通行證');

  group('登入已過期(記住了帳號,但通行證拿不到)', () {
    test('重開 App 時通行證已過期、手上沒有 ID Token:是「登入已過期」，不是未登入，也不請系統自動登入', () async {
      storage.values['auth_user'] = jsonEncode({'sub': 'u1', 'email': 'me@example.com', 'name': null, 'photo': null});
      storage.values['auth_app_token'] = 'amd1.old';
      storage.values['auth_app_token_exp'] =
          '${DateTime.now().toUtc().subtract(const Duration(days: 1)).millisecondsSinceEpoch ~/ 1000}';
      final auth = AuthService(storage)..exchange = neverCalled();
      final seen = <AuthState>[];
      auth.addListener(() => seen.add(auth.state));
      await auth.init();
      expect(auth.state, AuthState.sessionExpired);
      expect(seen, [AuthState.sessionExpired], reason: '通知畫面時通行證要已經讀回來,不能先通知一個不對的狀態');
      expect(auth.signedIn, isTrue, reason: '帳號還記得,雲端硬碟照常能用');
      expect(platform.lightweightCalls, 0);
      await expectLater(auth.backendToken(), throwsA(isA<NotSignedIn>()));
      expect(await auth.driveAccessToken(interactive: false), 'drive-at');
    });

    test('重開 App 時通行證還有效:直接是登入狀態，畫面只收到一次正確的通知', () async {
      storage.values['auth_user'] = jsonEncode({'sub': 'u1', 'email': 'me@example.com', 'name': null, 'photo': null});
      storage.values['auth_app_token'] = 'amd1.ok';
      storage.values['auth_app_token_exp'] =
          '${DateTime.now().toUtc().add(const Duration(days: 100)).millisecondsSinceEpoch ~/ 1000}';
      final auth = AuthService(storage)..exchange = neverCalled();
      final seen = <AuthState>[];
      auth.addListener(() => seen.add(auth.state));
      await auth.init();
      expect(seen, [AuthState.signedIn]);
    });

    test('後端拒絕通行證(401):通知畫面變成「登入已過期」；重新登入拿到 ID Token 後恢復', () async {
      final auth = await restored(token: 'amd1.a.b', expiry: DateTime.now().toUtc().add(const Duration(days: 100)));
      auth.exchange = (_) async => (
        token: 'amd1.new',
        expiresAt: DateTime.now().toUtc().add(const Duration(days: 180)).millisecondsSinceEpoch ~/ 1000,
      );
      expect(auth.state, AuthState.signedIn);
      var notified = 0;
      auth.addListener(() => notified++);
      await auth.invalidateBackendToken();
      expect(auth.state, AuthState.sessionExpired);
      expect(notified, 1);

      auth.debugSetIdToken('google-id', DateTime.now().toUtc().add(const Duration(minutes: 30)));
      expect(auth.state, AuthState.signedIn);
      expect(await auth.backendToken(), 'amd1.new');
    });

    test('backendToken 發現拿不到通行證時通知畫面', () async {
      final auth = await restored();
      auth.exchange = neverCalled();
      var notified = 0;
      auth.addListener(() => notified++);
      await expectLater(auth.backendToken(), throwsA(isA<NotSignedIn>()));
      expect(notified, 1);
    });

    test('沒有設定後端的版本:沒有通行證也算登入，不會顯示登入已過期', () async {
      final auth = await restored();
      expect(auth.exchange, isNull);
      expect(auth.state, AuthState.signedIn);
    });

    test('換新通行證失敗(連不上後端)時，手上還沒過期的先繼續用', () async {
      final auth = await restored(token: 'amd1.old', expiry: DateTime.now().toUtc().add(const Duration(hours: 2)));
      auth.exchange = (_) async => throw Exception('offline');
      auth.debugSetIdToken('google-id', DateTime.now().toUtc().add(const Duration(minutes: 30)));
      expect(await auth.backendToken(), 'amd1.old');
    });

    test('登出後是未登入', () async {
      final auth = await restored();
      auth.exchange = neverCalled();
      expect(auth.state, AuthState.sessionExpired);
      await auth.signOut();
      expect(auth.state, AuthState.signedOut);
    });
  });

  test('每日檢查附的新通行證會換上', () async {
    final auth = await restored(token: 'amd1.old', expiry: DateTime.now().toUtc().add(const Duration(days: 100)));
    await auth.renewBackendToken(
      'amd1.renewed',
      DateTime.now().toUtc().add(const Duration(days: 180)).millisecondsSinceEpoch ~/ 1000,
    );
    expect(await auth.backendToken(), 'amd1.renewed');
  });

  test('每日檢查等待中換了帳號:帶回來的新通行證是前一個帳號的,不換上', () async {
    final auth = await restored(token: 'amd1.mine', expiry: DateTime.now().toUtc().add(const Duration(days: 100)));
    await auth.renewBackendToken(
      'amd1.someone-else',
      DateTime.now().toUtc().add(const Duration(days: 180)).millisecondsSinceEpoch ~/ 1000,
      forSub: 'another-account',
    );
    expect(await auth.backendToken(), 'amd1.mine');
  });

  test('登出:帳號與通行證都清掉', () async {
    final auth = await restored(token: 'amd1.a.b', expiry: DateTime.now().toUtc().add(const Duration(days: 100)));
    await auth.signOut();
    expect(auth.signedIn, isFalse);
    expect(storage.values, isEmpty);
  });

  test('雲端硬碟授權:指定記住的帳號，不跳畫面；沒有授權時只有使用者按按鈕才跳', () async {
    final auth = await restored();
    expect(await auth.driveAccessToken(interactive: false), 'drive-at');
    expect(platform.requests.single.userId, 'u1');
    expect(platform.requests.single.email, 'me@example.com');
    expect(platform.requests.single.promptIfUnauthorized, isFalse);

    platform.granted = false;
    expect(() => auth.driveAccessToken(interactive: false), throwsA(isA<DriveNotAuthorized>()));
    expect(await auth.driveAccessToken(interactive: true), 'drive-at');
    expect(platform.requests.last.promptIfUnauthorized, isTrue);
    expect(platform.lightweightCalls, 0);
  });

  test('重開測試（App 真正用的儲存：帳號在資料庫的設定表、通行證在不備份的資料夾）：新的 AuthService 直接是登入狀態，不呼叫自動登入', () async {
    final db = AppDb(NativeDatabase.memory());
    addTearDown(db.close);
    final store = Store(db, imagesDir: Directory.systemTemp);
    final storeStorage = StoreAuthStorage(store);
    await storeStorage.write(
      'auth_user',
      jsonEncode({'sub': 'u1', 'email': 'me@example.com', 'name': null, 'photo': null}),
    );
    await storeStorage.write('auth_app_token', 'amd1.x.y');
    await storeStorage.write(
      'auth_app_token_exp',
      '${DateTime.now().toUtc().add(const Duration(days: 100)).millisecondsSinceEpoch ~/ 1000}',
    );
    // "Restart": a brand-new service over the same database.
    final auth = AuthService(storeStorage)..exchange = (_) async => fail('不該換通行證');
    await auth.init();
    expect(auth.state, AuthState.signedIn);
    expect(await auth.backendToken(), 'amd1.x.y');
    expect(platform.lightweightCalls, 0);
    await auth.signOut();
    expect(await store.getSetting('auth_user'), isNull);
    expect(await store.getSetting('auth_app_token'), isNull);
  });

  group('通行證不進 Android 的備份與換機轉移(files/db/ 會備份)', () {
    late Store store;
    setUp(() {
      store = Store(AppDb(NativeDatabase.memory()), imagesDir: Directory('${noBackup.path}_files'));
    });
    tearDown(() => store.db.close());

    String inDays(int days) =>
        '${DateTime.now().toUtc().add(Duration(days: days)).millisecondsSinceEpoch ~/ 1000}';
    const user = '{"sub":"u1","email":"me@example.com","name":null,"photo":null}';

    test('重開 App 仍是登入狀態；通行證不在資料庫裡；還原到新手機要重新登入', () async {
      final first = StoreAuthStorage(store);
      await first.write('auth_user', user);
      await first.write('auth_app_token', 'amd1.x.y');
      await first.write('auth_app_token_exp', inDays(100));
      expect(await store.getSetting('auth_app_token'), isNull, reason: '資料庫會跟著雲端備份到別支手機');
      expect(await store.getSetting('auth_app_token_exp'), isNull);
      expect(await store.getSetting('auth_user'), isNotNull, reason: '記住的帳號照樣備份,新手機知道是誰');

      // 重開:同一個資料庫、同一支手機,全新的服務。
      final again = AuthService(StoreAuthStorage(store))..exchange = neverCalled();
      await again.init();
      expect(again.state, AuthState.signedIn);
      expect(await again.backendToken(), 'amd1.x.y');
      expect(platform.lightweightCalls, 0);

      // 新手機:資料庫從備份還原,不備份的資料夾是空的。
      noBackup = Directory.systemTemp.createTempSync('amd_nobackup_new_');
      final restoredPhone = AuthService(StoreAuthStorage(store))..exchange = neverCalled();
      await restoredPhone.init();
      expect(restoredPhone.state, AuthState.sessionExpired, reason: '帳號記得,但要按一次登入才拿得到通行證');
      expect(platform.lightweightCalls, 0);
    });

    test('同時寫入(401 丟掉舊的、同時換上新的)也不會讓檔案跟手上的不一致', () async {
      final storage = StoreAuthStorage(store);
      await storage.write('auth_user', user);
      await Future.wait([
        storage.write('auth_app_token', null),
        storage.write('auth_app_token_exp', null),
        storage.write('auth_app_token', 'amd1.new'),
        storage.write('auth_app_token_exp', inDays(180)),
      ]);
      final again = AuthService(StoreAuthStorage(store))..exchange = neverCalled();
      await again.init();
      expect(await again.backendToken(), 'amd1.new');
    });

    test('舊版升級上來不會被登出:資料庫裡的通行證搬到不備份的地方', () async {
      // 2.3.2 以前把通行證跟帳號一起存在資料庫的設定表。
      await store.setSetting('auth_user', user);
      await store.setSetting('auth_app_token', 'amd1.old');
      await store.setSetting('auth_app_token_exp', inDays(100));

      final upgraded = AuthService(StoreAuthStorage(store))..exchange = neverCalled();
      await upgraded.init();
      expect(upgraded.state, AuthState.signedIn);
      expect(await upgraded.backendToken(), 'amd1.old');
      expect(await store.getSetting('auth_app_token'), isNull, reason: '搬走之後下一次備份就沒有它');
      expect(await store.getSetting('auth_app_token_exp'), isNull);

      final next = AuthService(StoreAuthStorage(store))..exchange = neverCalled();
      await next.init();
      expect(next.state, AuthState.signedIn);
      expect(await next.backendToken(), 'amd1.old');

      await next.signOut();
      final afterSignOut = AuthService(StoreAuthStorage(store));
      await afterSignOut.init();
      expect(afterSignOut.state, AuthState.signedOut);
      expect(await StoreAuthStorage(store).read('auth_app_token'), isNull);
    });

    test('搬移時檔案裡已經有通行證(較新的):不被資料庫裡的舊值蓋掉;只剩一半的舊值也不搬', () async {
      final storage = StoreAuthStorage(store);
      await storage.write('auth_user', user);
      await storage.writeAll({'auth_app_token': 'amd1.new', 'auth_app_token_exp': inDays(100)});
      // 從 2.3.2 以前的備份還原的設定表,或搬到一半被關掉留下的。
      await store.setSetting('auth_app_token', 'amd1.old');
      final again = AuthService(StoreAuthStorage(store))..exchange = neverCalled();
      await again.init();
      expect(await again.backendToken(), 'amd1.new');
      expect(await store.getSetting('auth_app_token'), isNull, reason: '舊值照樣從會備份的地方拿掉');

      await again.signOut();
      await store.setSetting('auth_user', user);
      await store.setSetting('auth_app_token_exp', inDays(100)); // 只剩到期日
      final half = AuthService(StoreAuthStorage(store))..exchange = neverCalled();
      await half.init();
      expect(half.state, AuthState.sessionExpired);
      expect(await store.getSetting('auth_app_token_exp'), isNull);
    });

    test('通行證和到期日一次寫入:中途被關掉不會只留一半', () async {
      final storage = _CountingStorage(StoreAuthStorage(store));
      await storage.write('auth_user', user);
      final auth = AuthService(storage)..exchange = neverCalled();
      await auth.init();
      storage.writes.clear();
      final exp = inDays(100); // 只算一次:跨過整秒時,兩次算出來會差 1
      await auth.renewBackendToken('amd1.r', int.parse(exp));
      expect(storage.writes, [
        {'auth_app_token': 'amd1.r', 'auth_app_token_exp': exp},
      ]);
      final m = jsonDecode(File('${noBackup.path}/${StoreAuthStorage.fileName}').readAsStringSync()) as Map;
      expect((m['auth_app_token'], m['auth_app_token_exp']), ('amd1.r', exp));
    });

    test('登出時通行證寫不進去:照樣變成未登入,其他清理也照做', () async {
      final storage = _FailingPassStorage(StoreAuthStorage(store));
      await storage.write('auth_user', user);
      await storage.inner.writeAll({'auth_app_token': 'amd1.x', 'auth_app_token_exp': inDays(100)});
      var cleaned = false;
      final auth = AuthService(storage)
        ..exchange = neverCalled()
        ..onSignedOut = () async => cleaned = true;
      await auth.init();
      expect(auth.state, AuthState.signedIn);
      storage.failing = true;
      await auth.signOut();
      expect(auth.state, AuthState.signedOut);
      expect(await store.getSetting('auth_user'), isNull);
      expect(cleaned, isTrue, reason: 'the unsent feedback is dropped all the same');
    });
  });

  test('401 晚回來、通行證已經換新:只丟送出去的那張,新的留著並拿來重送', () async {
    final auth = await restored(token: 'amd1.old', expiry: DateTime.now().toUtc().add(const Duration(days: 100)));
    auth.exchange = neverCalled();
    final answer = Completer<void>();
    final sent = <String?>[];
    final api = ApiClient(
      baseUrl: 'https://backend.test/all-mo-diary',
      client: MockClient((req) async {
        sent.add(req.headers['Authorization']);
        if (sent.length == 1) {
          await answer.future;
          return http.Response('{"code":"invalid_token","error":"x"}', 401);
        }
        return http.Response('{"id":"f1"}', 200);
      }),
    )..auth = auth;
    final call = api.feedback({'id': 'f1'});
    await pumpEventQueue();
    // 同時,每日檢查拿到一張新的。
    await auth.renewBackendToken('amd1.new', DateTime.now().toUtc().add(const Duration(days: 180)).millisecondsSinceEpoch ~/ 1000);
    answer.complete();
    expect(await call, {'id': 'f1'});
    expect(sent, ['Bearer amd1.old', 'Bearer amd1.new']);
    expect(auth.state, AuthState.signedIn);
    expect(storage.values['auth_app_token'], 'amd1.new');
  });

  test('登出所有裝置之後,這次登入的 Google ID Token 也被後端拒絕(401):變成「登入已過期」,不是停在已登入', () async {
    // Another phone signed every device out: this phone's pass and this launch's ID token are both refused.
    final auth = await restored(token: 'amd1.revoked', expiry: DateTime.now().toUtc().add(const Duration(days: 100)));
    auth.debugSetIdToken('google-id-token', DateTime.now().toUtc().add(const Duration(minutes: 50)));
    final asked = <String>[];
    final api = ApiClient(
      baseUrl: 'https://backend.test/all-mo-diary',
      client: MockClient((req) async {
        asked.add(req.url.path);
        return http.Response('{"code":"invalid_token","error":"x"}', 401);
      }),
    )..auth = auth;
    auth.exchange = sessionExchange(api);
    var told = 0;
    auth.addListener(() => told++);
    await expectLater(api.feedback({'id': 'f1'}), throwsA(isA<NotSignedIn>()));
    expect(auth.state, AuthState.sessionExpired, reason: 'the screen offers 重新登入');
    expect(told, greaterThan(0));
    final before = asked.length;
    await expectLater(api.feedback({'id': 'f2'}), throwsA(isA<NotSignedIn>()));
    expect(asked.length, before, reason: 'nothing more is sent with what the backend refused');
  });

  group('按登入時換通行證', () {
    late Store store;
    setUp(() {
      store = Store(AppDb(NativeDatabase.memory()), imagesDir: Directory('${noBackup.path}_files'));
      platform.picked = const AuthenticationResults(
        user: GoogleSignInUserData(email: 'me@example.com', id: 'u1'),
        authenticationTokens: AuthenticationTokenData(idToken: 'google-id-token'),
      );
    });
    tearDown(() => store.db.close());

    /// The service as the app makes it (createAuthService), its backend answering with [answer].
    AuthService withBackend(Future<http.Response> Function() answer) => createAuthService(store,
        api: ApiClient(baseUrl: 'https://backend.test/all-mo-diary', client: MockClient((_) => answer())),
        noBackupDir: noBackup.path);

    Future<Object?> signInError(AuthService auth) async {
      try {
        await auth.signIn();
        return null;
      } catch (e) {
        return e;
      }
    }

    test('登出所有裝置之後,Google 給的是之前的登入資料(後端拒絕):不是已登入,清掉 Google 的登入快取,下次才拿得到新的', () async {
      final auth = withBackend(() async =>
          http.Response('{"code":"signed_out_everywhere","error":"x"}', 401, headers: {'content-type': 'application/json'}));
      final error = await signInError(auth);
      expect(error, isA<SessionRefused>().having((e) => e.code, 'code', SessionRefused.signedOutEverywhere));
      expect(error, isA<NotSignedIn>(), reason: 'not 「已登入」');
      expect(auth.state, isNot(AuthState.signedIn));
      expect(signInMessage(error!), '這個帳號剛登出所有裝置，這次拿到的是之前的登入資料。請再按一次登入；還是不行的話，請過幾分鐘再試。');
      expect(platform.signOuts, 1);
    });

    test('其他 401:同樣不是已登入', () async {
      final auth = withBackend(() async => http.Response('{"code":"invalid_token","error":"x"}', 401));
      final error = await signInError(auth);
      expect(error, isA<NotSignedIn>());
      expect(auth.state, isNot(AuthState.signedIn));
      expect(signInMessage(error!), '登入沒有成功，請稍後再試');
    });

    test('連不上後端:照舊算登入成功,之後要用時再換', () async {
      final auth = withBackend(() async => throw const SocketException('offline'));
      expect(await signInError(auth), isNull);
      expect(auth.state, AuthState.signedIn);
      expect(platform.signOuts, 0);
    });
  });

  test('401 拒絕的就是手上這張:丟掉', () async {
    final auth = await restored(token: 'amd1.bad', expiry: DateTime.now().toUtc().add(const Duration(days: 100)));
    auth.exchange = neverCalled();
    final api = ApiClient(
      baseUrl: 'https://backend.test/all-mo-diary',
      client: MockClient((req) async => http.Response('{"code":"invalid_token","error":"x"}', 401)),
    )..auth = auth;
    await expectLater(api.feedback({'id': 'f1'}), throwsA(isA<NotSignedIn>()));
    expect(storage.values.containsKey('auth_app_token'), isFalse);
    expect(auth.state, AuthState.sessionExpired);
  });
}

/// Notes every write, each as the values it carried at once.
class _CountingStorage implements AuthStorage, AuthStorageAllAtOnce {
  _CountingStorage(this.inner);

  final StoreAuthStorage inner;
  final writes = <Map<String, String?>>[];

  @override
  Future<String?> read(String key) => inner.read(key);

  @override
  Future<void> write(String key, String? value) {
    writes.add({key: value});
    return inner.write(key, value);
  }

  @override
  Future<void> writeAll(Map<String, String?> values) {
    writes.add(Map.of(values));
    return inner.writeAll(values);
  }
}

/// Fails every write of the pass once [failing] is set, as a file that can't be written does.
class _FailingPassStorage implements AuthStorage, AuthStorageAllAtOnce {
  _FailingPassStorage(this.inner);

  final StoreAuthStorage inner;
  bool failing = false;

  @override
  Future<String?> read(String key) => inner.read(key);

  @override
  Future<void> write(String key, String? value) => writeAll({key: value});

  @override
  Future<void> writeAll(Map<String, String?> values) async {
    if (failing && values.keys.any((k) => k.startsWith('auth_app_token'))) {
      throw const FileSystemException('no room');
    }
    return inner.writeAll(values);
  }
}
