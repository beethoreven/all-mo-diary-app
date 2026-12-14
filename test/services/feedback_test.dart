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
        auth: AuthService(StoreAuthStorage(store)),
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
}
