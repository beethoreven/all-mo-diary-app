import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:allmodiary/main.dart' as app;
import 'package:allmodiary/state/providers.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'services/fake_cloud.dart';

/// The phone's folders, under [root].
class _Folders extends PathProviderPlatform {
  _Folders(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => '$root/files';

  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';

  @override
  Future<String?> getTemporaryPath() async => '$root/cache';
}

void main() {
  testWidgets('main() clears what earlier runs left, and the app goes on with that same clean-up', (tester) async {
    final dir = Directory.systemTemp.createTempSync('amd_main_');
    for (final d in ['files', 'cache', 'no_backup']) {
      Directory('${dir.path}/$d').createSync();
    }
    PathProviderPlatform.instance = _Folders(dir.path);
    GoogleSignInPlatform.instance = FakeGoogle();
    PackageInfo.setMockInitialValues(
        appName: '全心日記', packageName: 'x', version: '2.1.0', buildNumber: '1', buildSignature: '');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('tw.com.tutorarthur.allmodiary/diagnostics'),
        (call) async => call.method == 'noBackupDir' ? '${dir.path}/no_backup' : null);
    messenger.setMockMethodCallHandler(SystemChannels.platform, (_) async => null);
    messenger.setMockStreamHandler(const EventChannel('dev.fluttercommunity.plus/connectivity_status'),
        MockStreamHandler.inline(onListen: (_, _) {}));

    File put(String path, Duration ago) => File('${dir.path}/$path')
      ..createSync(recursive: true)
      ..writeAsStringSync('x')
      ..setLastModifiedSync(DateTime.now().subtract(ago));
    const hour = Duration(hours: 1), day = Duration(days: 1);
    final leftovers = [
      put('files/images/unused.jpg', hour),
      put('files/fonts/3.otf.part', hour),
      put('cache/images/unused.jpg', hour),
      put('cache/images/x.jpg.0e9d5f7e-1111-2222-3333-444455556666.part', hour * 2),
      put('cache/file_picker/0e9d5f7e-1111-2222-3333-444455556666/old.amd', hour),
      put('files/work/picked/0e9d5f7e-1111-2222-3333-444455556666/IMG_0001.jpg', hour),
      put('files/work/download/x.jpg.1.part', hour * 2),
      put('no_backup/last_native_crash.txt', day * 8),
    ];
    final kept = put('files/fonts/3.otf', day * 30);

    // main() puts its own handlers in place; the test's have to be back before anything is checked.
    final onError = FlutterError.onError, uncaught = PlatformDispatcher.instance.onError;
    await tester.runAsync(() async {
      await app.main();
      FlutterError.onError = onError;
      PlatformDispatcher.instance.onError = uncaught;
      for (var i = 0; i < 100 && leftovers.any((f) => f.existsSync()); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    expect([for (final f in leftovers) if (f.existsSync()) f.path.substring(dir.path.length + 1)], isEmpty);
    expect(kept.existsSync(), isTrue);

    // The start counts as a check: a return right after looks at nothing.
    await tester.pump();
    final late = put('cache/images/y.jpg.0e9d5f7e-1111-2222-3333-444455556666.part', hour * 2);
    final scope = ProviderScope.containerOf(tester.element(find.byType(Directionality).first), listen: false);
    await tester.runAsync(() => scope.read(housekeepingProvider).onReturn());
    expect(late.existsSync(), isTrue);

    final store = scope.read(storeProvider);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 10));
    await tester.runAsync(store.db.close);
    dir.deleteSync(recursive: true);
  });
}
