import 'dart:convert';
import 'dart:io';

import 'package:allmodiary/data/database.dart';
import 'package:allmodiary/data/store.dart';
import 'package:allmodiary/domain/font_catalog.dart';
import 'package:allmodiary/services/api_client.dart';
import 'package:allmodiary/services/auth_service.dart';
import 'package:allmodiary/services/diagnostics.dart';
import 'package:allmodiary/services/feedback_service.dart';
import 'package:allmodiary/state/providers.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the text of a crash goes along for 7 days, then it is deleted instead', () async {
    final dir = Directory.systemTemp.createTempSync('amd_feedback_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final store = Store(AppDb(NativeDatabase.memory()), imagesDir: Directory('${dir.path}/images'));
    addTearDown(store.db.close);
    const channel = MethodChannel('tw.com.tutorarthur.allmodiary/diagnostics');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async => switch (call.method) {
          'exitReasons' => const <Object?>[],
          'logcat' => '',
          _ => const <String, Object?>{},
        });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final diagnostics = Diagnostics(store)..noBackupDir = dir.path;
    final service = FeedbackService(
        store: store,
        api: ApiClient(baseUrl: ''),
        auth: AuthService(StoreAuthStorage(store, passDir: dir.path)),
        diagnostics: diagnostics,
        appVersion: () => '2.1.0',
        buildNumber: () => '1',
        fonts: () async => FontCatalog.empty);

    Future<Object?> attached(Duration age) async {
      diagnostics.crashText
        ..writeAsStringSync('java.lang.RuntimeException')
        ..setLastModifiedSync(DateTime.now().subtract(age));
      final draft = await service.prepare(FeedbackKind.problem, '');
      final bundle = utf8.decode(gzip.decode(base64.decode(draft.body['attachment']! as String)));
      return (jsonDecode(bundle) as Map)['native_crash'];
    }

    expect(await attached(const Duration(days: 6)), isNotNull);
    expect(await attached(const Duration(days: 8)), isNull);
    expect(diagnostics.crashText.existsSync(), isFalse);
  });

  test('feedback waiting to be sent goes out only under the account that wrote it; signing out drops it', () async {
    final dir = Directory.systemTemp.createTempSync('amd_feedback_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final store = Store(AppDb(NativeDatabase.memory()), imagesDir: Directory('${dir.path}/images'));
    addTearDown(store.db.close);
    const channel = MethodChannel('tw.com.tutorarthur.allmodiary/diagnostics');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async => call.method == 'noBackupDir' ? dir.path : null);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final queue = Directory('${dir.path}/feedback_queue');
    List<String> queued() => queue.existsSync() ? [for (final f in queue.listSync()) f.path.split('/').last] : [];

    var online = false;
    final sent = <(String?, String)>[];
    final client = MockClient((req) async {
      if (!online) throw const SocketException('offline');
      final id = (jsonDecode(req.body) as Map)['id'] as String;
      sent.add((req.headers['Authorization'], id));
      return http.Response(jsonEncode({'id': id}), 200);
    });

    /// The app as started with [sub] signed in (as the phone remembers it).
    Future<(AuthService, FeedbackService)> startAs(String sub) async {
      final storage = StoreAuthStorage(store);
      await storage.write('auth_user', jsonEncode({'sub': sub, 'email': '$sub@example.com', 'name': null, 'photo': null}));
      await storage.write('auth_app_token', 'amd1.$sub');
      await storage.write(
          'auth_app_token_exp', '${DateTime.now().toUtc().add(const Duration(days: 100)).millisecondsSinceEpoch ~/ 1000}');
      final auth = createAuthService(store);
      await auth.init();
      final service = FeedbackService(
          store: store,
          api: ApiClient(baseUrl: 'https://backend.test/all-mo-diary', client: client)..auth = auth,
          auth: auth,
          diagnostics: Diagnostics(store)..noBackupDir = dir.path,
          appVersion: () => '2.1.0',
          buildNumber: () => '1',
          fonts: () async => FontCatalog.empty);
      return (auth, service);
    }

    /// Written by [sub] (prepare() notes who is signed in when it is written).
    FeedbackDraft draft(String id, String sub) => FeedbackDraft(
        kind: FeedbackKind.suggestion, description: id, body: {'id': id, 'kind': 'suggestion'}, items: const [], sub: sub);

    // A writes one with no network, then B signs in (no sign-out in between: 重新登入 picked another account).
    var (_, a) = await startAs('a');
    expect((await a.submit(draft('from-a', 'a'))).sent, isFalse);
    expect(queued(), ['from-a.json']);
    online = true;
    var (bAuth, b) = await startAs('b');
    await b.retryQueued();
    expect(sent, isEmpty, reason: "A's feedback must not go out with B's email");
    expect(queued(), isEmpty);

    // B's own goes out under B.
    online = false;
    expect((await b.submit(draft('from-b', 'b'))).sent, isFalse);
    online = true;
    await b.retryQueued();
    expect(sent, [('Bearer amd1.b', 'from-b')]);

    // One left when signing out is dropped with the account.
    online = false;
    expect((await b.submit(draft('left-by-b', 'b'))).sent, isFalse);
    expect(queued(), ['left-by-b.json']);
    await bAuth.signOut();
    expect(queued(), isEmpty);

    // Queued by a version that didn't note the account: whose it is is unknown, so it isn't sent.
    queue.createSync(recursive: true);
    File('${queue.path}/old.json').writeAsStringSync(
        jsonEncode({'queued_at': DateTime.now().millisecondsSinceEpoch, 'body': {'id': 'old', 'kind': 'suggestion'}}));
    online = true;
    (_, a) = await startAs('a');
    await a.retryQueued();
    expect(sent, hasLength(1));
    expect(queued(), isEmpty);
  });
}
