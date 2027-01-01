import 'dart:io';

import 'package:allmodiary/core/log.dart';
import 'package:allmodiary/core/time.dart';
import 'package:allmodiary/data/database.dart';
import 'package:allmodiary/data/store.dart';
import 'package:allmodiary/domain/diary.dart';
import 'package:allmodiary/services/cache_leftovers.dart';
import 'package:allmodiary/services/diagnostics.dart';
import 'package:allmodiary/services/font_manager.dart';
import 'package:allmodiary/services/housekeeping.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late Directory dir;
  late Store store;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('amd_housekeeping_');
    // Laid out as on the phone (main.dart).
    store = Store(AppDb(NativeDatabase.memory()),
        imagesDir: Directory('${dir.path}/files/images'),
        videosDir: Directory('${dir.path}/files/videos'),
        cacheDir: Directory('${dir.path}/cache/images'),
        videoCacheDir: Directory('${dir.path}/cache/videos'),
        downloadDir: Directory('${dir.path}/files/work/download'));
  });

  tearDown(() async {
    await store.db.close();
    dir.deleteSync(recursive: true);
  });

  Housekeeping create({Duration? interval, DateTime Function() now = DateTime.now}) {
    Directory('${dir.path}/no_backup').createSync();
    final leftovers = CacheLeftovers(() async => Directory('${dir.path}/cache'), () async => Directory('${dir.path}/files'));
    final fonts = FontManager(Directory('${dir.path}/files/fonts'));
    final diagnostics = Diagnostics(store)..noBackupDir = '${dir.path}/no_backup';
    return interval == null
        ? Housekeeping(store: store, fonts: fonts, diagnostics: diagnostics, leftovers: leftovers, now: now)
        : Housekeeping(
            store: store, fonts: fonts, diagnostics: diagnostics, leftovers: leftovers, interval: interval);
  }

  /// A file last touched [ago].
  String put(String path, Duration ago) {
    File('${dir.path}/$path')
      ..createSync(recursive: true)
      ..writeAsStringSync('x')
      ..setLastModifiedSync(DateTime.now().subtract(ago));
    return path;
  }

  List<String> left() => [
        for (final e in dir.listSync(recursive: true))
          if (e is File) e.path.substring(dir.path.length + 1),
      ]..sort();

  Future<String> diaryWith(String id) async {
    await store.save(DiaryInput(
        day: const Day(2026, 11, 11),
        title: '圖',
        body: '[{"insert":{"${DiaryBody.imageType}":"{\\"id\\":\\"$id\\",\\"w\\":1,\\"h\\":1}"}},{"insert":"\\n"}]'));
    return id;
  }

  const hour = Duration(hours: 1), day = Duration(days: 1);

  test('a start clears what earlier runs left, and keeps what is in use or recent', () async {
    final id = await diaryWith('used');
    expect(DiaryBody.imageIds((await store.diaryOn(const Day(2026, 11, 11)))!.body), {id});
    put('cache/images/unused.jpg', hour);
    put('cache/images/used2.jpg.0e9d5f7e-1111-2222-3333-444455556666.part', day);
    put('cache/videos/unused.mp4', hour);
    put('cache/file_picker/0e9d5f7e-1111-2222-3333-444455556666/old.amd', hour);
    put('cache/amd_transfer/x/export.zip', hour);
    put('files/work/amd_transfer/x/export.zip', hour);
    put('files/work/picked/x/IMG_0001.jpg', hour);
    put('files/work/download/a.jpg.1.part', hour * 2);
    put('files/images/unused.jpg', hour);
    put('files/videos/unused.mp4.part', day);
    put('files/fonts/3.otf.part', hour);
    put('no_backup/native_crash.txt', day * 8);
    put('no_backup/last_native_crash.txt', day * 8);
    final kept = [
      put('cache/images/used.jpg', day * 6),
      put('files/fonts/3.otf', day * 400),
      put('no_backup/install_id', day * 400),
    ];
    await create().onStart();
    expect(left(), kept..sort());
  });

  // It may be the last copy there is: only a sync pass can ask the cloud (sync_test.dart).
  test('a start never deletes a download a diary uses, however old', () async {
    await diaryWith('used');
    final kept = [put('cache/images/used.jpg', day * 400)];
    final housekeeping = create(interval: Duration.zero);
    await housekeeping.onStart();
    await housekeeping.onReturn();
    expect(left(), kept);
  });

  test('the crash text stays for 7 days', () async {
    put('no_backup/native_crash.txt', day * 6);
    put('no_backup/last_native_crash.txt', day * 6);
    await create().onStart();
    expect(left(), hasLength(2));
  });

  test('a return clears by age only: a picker\'s copy and a file an open diary may still need stay', () async {
    final housekeeping = create();
    put('cache/videos/old.mp4.0e9d5f7e-1111-2222-3333-444455556666.part', hour * 2);
    put('no_backup/last_native_crash.txt', day * 8);
    await diaryWith('old');
    final kept = [
      put('cache/images/old.jpg', day * 8), // in use: the sync asks the cloud first
      put('cache/videos/new.mp4.0e9d5f7e-1111-2222-3333-444455556666.part', hour ~/ 2),
      put('cache/images/unused.jpg', hour),
      put('cache/0e9d5f7e-1111-2222-3333-444455556666/IMG_0001.jpg', hour),
      put('cache/file_picker/0e9d5f7e-1111-2222-3333-444455556666/a.amd', hour),
      put('cache/amd_transfer/x/import.zip', hour),
      put('files/work/amd_transfer/x/import.zip', hour),
      put('files/work/picked/x/a.amd', hour),
      put('files/work/download/new.mp4.1.part', hour ~/ 2),
      put('files/images/unused.jpg', hour),
    ];
    await housekeeping.onReturn();
    expect(left(), kept..sort());
  });

  // The app may go without a start for weeks: returning to it has to be enough.
  test('whatever its kind, nothing that is over stays longer than 7 days without a start', () async {
    await diaryWith('used'); // first: saving a diary clears up too
    const uuid = '0e9d5f7e-1111-2222-3333-444455556666';
    for (final path in [
      'cache/images/unused.jpg',
      'cache/images/a.jpg.$uuid.part',
      'cache/videos/unused.mp4',
      'cache/$uuid/IMG_0001.jpg',
      'cache/file_picker/$uuid/a.amd',
      'cache/amd_transfer/$uuid/import.zip',
      'files/work/amd_transfer/$uuid/import.zip',
      'files/work/picked/$uuid/a.amd',
      'files/work/download/a.mp4.1.part',
      'files/images/unused.jpg',
      'files/videos/unused.mp4',
      'files/videos/v.mp4.part',
      'files/fonts/3.otf.part',
      'no_backup/native_crash.txt',
      'no_backup/last_native_crash.txt',
    ]) {
      put(path, day * 8);
    }
    for (final folder in ['cache/$uuid', 'cache/file_picker', 'cache/amd_transfer', 'files/work/amd_transfer/$uuid', 'files/work/picked/$uuid']) {
      Process.runSync('touch', ['-t', '202601010000', '${dir.path}/$folder']);
    }
    final kept = [
      put('files/images/used.jpg', day * 400), // the phone's own, not in the cloud
      put('files/fonts/3.otf', day * 400),
      put('files/images/just-taken-out.jpg', day * 6), // undo may bring it back
    ];
    await create().onReturn();
    expect(left(), kept..sort());
  });

  // The privacy policy promises the 7 days, and the app may go without a start for weeks.
  test('a return clears the usage log\'s days older than 7 days', () async {
    await AppLog.init('${dir.path}/no_backup');
    AppLog.info('test.today');
    put('no_backup/diagnostics/log-20260101.jsonl', day * 8);
    put('no_backup/diagnostics/log-20260105.jsonl', day * 6);
    await create().onReturn();
    final logs = left();
    expect(logs, hasLength(2));
    expect(logs, contains('no_backup/diagnostics/log-20260105.jsonl'));
    expect((await AppLog.recent()).map((e) => e['c']), contains('test.today'));
  });

  test('returns in quick succession look once; a start counts too', () async {
    final housekeeping = create();
    await housekeeping.onStart();
    put('cache/images/a.jpg.1.part', day);
    await housekeeping.onReturn();
    expect(left(), hasLength(1));

    final later = create(interval: Duration.zero);
    await later.onStart();
    put('cache/images/a.jpg.2.part', day);
    await later.onReturn();
    expect(left(), isEmpty);
  });

  test('a clock that was ahead at the last look doesn\'t put the next one off', () async {
    var ahead = const Duration(days: 300);
    final housekeeping = create(now: () => DateTime.now().add(ahead));
    await housekeeping.onStart();
    put('cache/images/a.jpg.1.part', day);
    ahead = Duration.zero;
    await housekeeping.onReturn();
    expect(left(), isEmpty);
  });
}
