import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'app.dart';
import 'core/log.dart';
import 'data/database.dart';
import 'data/store.dart';
import 'services/account_wipe.dart';
import 'services/daily_check.dart';
import 'services/diagnostics.dart';
import 'services/font_licenses.dart';
import 'services/font_manager.dart';
import 'services/housekeeping.dart';
import 'state/providers.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Crashes go to the on-phone diagnostic log; native ones are caught by AllMoDiaryApp.kt.
  FlutterError.onError = (details) {
    AppLog.error('flutter.error', details.exception, details.stack);
    if (kDebugMode) FlutterError.presentError(details);
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    AppLog.error('dart.uncaught', error, stack);
    return true;
  };
  // The bundled fonts aren't pub packages, so their licences must be registered by hand
  // (SIL OFL 1.1 requires shipping the notice with the font).
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(const ['Noto Sans TC'], await rootBundle.loadString('assets/fonts/OFL.txt'));
    // The mood faces are pictures drawn from this font.
    yield LicenseEntryWithLineBreaks(const ['Noto Color Emoji'], await rootBundle.loadString('assets/moods/OFL.txt'));
  });
  // Portrait only for now.
  await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  final support = await getApplicationSupportDirectory();
  final cache = await getApplicationCacheDirectory();
  final store = Store(AppDb.open(),
      imagesDir: Directory(p.join(support.path, 'images')),
      videosDir: Directory(p.join(support.path, 'videos')),
      cacheDir: Directory(p.join(cache.path, 'images')),
      videoCacheDir: Directory(p.join(cache.path, 'videos')),
      downloadDir: Directory(p.join(support.path, 'work', 'download')));
  // The downloadable fonts aren't in the build: their source and licence statements come with the
  // font list, so they are read from the list on the phone whenever the licence page opens.
  LicenseRegistry.addLicense(() => fontLicenses(() => DailyCheckService.storedFonts(store)));
  final diagnostics = Diagnostics(store);
  await diagnostics.init();
  final package = await PackageInfo.fromPlatform();
  final version = package.version;
  AppLog.info('app.start', {'version': version});
  // Restores the remembered account (database) and pass (no-backup folder); never asks Google for a
  // silent sign-in (that fails on real phones and shows an account picker).
  final auth = createAuthService(store);
  await auth.init();
  // A sign-out that deletes this phone's data, cut off by the app closing: finished before anything else
  // runs, the sync and the clean-up of files above all (AccountWipe).
  try {
    await AccountWipe(store: store, auth: auth, noBackupDir: diagnostics.noBackupDir).finishIfCut();
  } catch (e, st) {
    // The mark stays: the app opens on a page that holds it until the deletion is done (ui/gate.dart).
    AppLog.error('account_wipe.resume_failed', e, st);
  }
  final fonts = FontManager(Directory(p.join(support.path, 'fonts')));
  // Files that earlier runs left behind. Not awaited: start-up doesn't wait.
  final housekeeping = Housekeeping(store: store, fonts: fonts, diagnostics: diagnostics);
  unawaited(housekeeping.onStart());
  runApp(ProviderScope(
    overrides: [
      storeProvider.overrideWithValue(store),
      authServiceProvider.overrideWithValue(auth),
      appVersionProvider.overrideWithValue(version),
      buildNumberProvider.overrideWithValue(package.buildNumber),
      diagnosticsProvider.overrideWithValue(diagnostics),
      fontManagerProvider.overrideWithValue(fonts),
      housekeepingProvider.overrideWithValue(housekeeping),
    ],
    child: const AllMoDiaryApp(),
  ));
}
