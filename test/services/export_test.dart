import 'dart:convert';
import 'dart:io';

import 'package:allmodiary/core/time.dart';
import 'package:archive/archive_io.dart';
import 'package:allmodiary/data/database.dart';
import 'package:allmodiary/data/store.dart';
import 'package:allmodiary/domain/diary.dart';
import 'package:allmodiary/services/auth_service.dart';
import 'package:allmodiary/services/export_service.dart';
import 'package:allmodiary/services/sync_engine.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';

import 'fake_cloud.dart';

class _MemoryStorage implements AuthStorage {
  final values = <String, String>{};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String? value) async => value == null ? values.remove(key) : values[key] = value;
}

class _Phone {
  _Phone(this.store, this.export, this.dir);

  final Store store;
  final ExportService export;
  final Directory dir;

  static Future<_Phone> create(FakeCloud cloud) async {
    final dir = Directory.systemTemp.createTempSync('amd_export_');
    final store = Store(AppDb(NativeDatabase.memory()),
        imagesDir: Directory('${dir.path}/images'), cacheDir: Directory('${dir.path}/cache'));
    final storage = _MemoryStorage()
      ..values['auth_user'] = jsonEncode({'sub': 'u1', 'email': 'u1@example.com', 'name': null, 'photo': null});
    final auth = AuthService(storage);
    await auth.init();
    FakeCloud factory({required bool interactive}) => cloud;
    final sync = SyncEngine(store: store, auth: auth, cloud: factory);
    return _Phone(store, ExportService(store: store, sync: sync, appVersion: () => '0.1.0', cloud: factory), dir);
  }

  Future<void> dispose() async {
    await store.db.close();
    dir.deleteSync(recursive: true);
  }
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late FakeCloud cloud;
  late _Phone a, b;
  const day = Day(2026, 11, 11);

  setUp(() async {
    GoogleSignInPlatform.instance = FakeGoogle();
    cloud = FakeCloud();
    a = await _Phone.create(cloud);
    b = await _Phone.create(cloud);
  });

  tearDown(() async {
    await a.dispose();
    await b.dispose();
  });

  Future<File> exportFrom(_Phone p) async {
    final name = await p.export.export(Directory('${p.dir.path}/tmp'));
    final entry = cloud.files.values.singleWhere((f) => f.name == name);
    expect(name, startsWith('全心日記_匯出_'));
    final file = File('${p.dir.path}/$name')..writeAsBytesSync(entry.bytes);
    return file;
  }

  test('export → import on another phone brings back diaries, images and the name', () async {
    await a.store.setSetting(Keys.userName, '小明');
    final imageId = Store.newId();
    final img = a.store.imageFile(imageId);
    await img.parent.create(recursive: true);
    await img.writeAsBytes(List.generate(3000, (i) => i % 200));
    await a.store.addImage(imageId);
    final body = jsonEncode([
      {'insert': '有圖\n'},
      {'insert': {DiaryBody.imageType: ImageRef(imageId, 10, 10).encode()}},
      {'insert': '\n'},
    ]);
    await a.store.save(DiaryInput(day: day, title: '圖文', body: body));
    await a.store.save(DiaryInput(day: day.addDays(1), title: '第二篇', body: DiaryBody.empty));

    final file = await exportFrom(a);
    expect(utf8.decode(file.readAsBytesSync().sublist(0, 6)), 'ALLMOD');

    final opened = await b.export.open(file, Directory('${b.dir.path}/tmp'));
    final result = await b.export.apply(opened.data, opened.images, opened.videos, ImportConflict.keepPhone);
    expect(result.added, 2);
    expect(result.images, 1);
    expect((await b.store.diaryOn(day))!.title, '圖文');
    expect(await b.store.imageFile(imageId).readAsBytes(), List.generate(3000, (i) => i % 200));
    expect(await b.store.getSetting(Keys.userName), '小明');
  });

  test('videos are exported and imported with their covers', () async {
    const ref = VideoRef(id: 'video-1', coverId: 'cover-1', width: 10, height: 10, durationMs: 4000);
    final video = a.store.videoFile(ref.id), cover = a.store.imageFile(ref.coverId);
    await video.parent.create(recursive: true);
    await cover.parent.create(recursive: true);
    await video.writeAsBytes(List.generate(200000, (i) => i % 199));
    await cover.writeAsBytes(List.generate(800, (i) => i % 197));
    await a.store.addVideo(ref.id);
    await a.store.addImage(ref.coverId);
    final body = jsonEncode([
      {'insert': {DiaryBody.videoType: ref.encode()}},
      {'insert': '\n'},
    ]);
    await a.store.save(DiaryInput(day: day, title: '影片', body: body));

    final file = await exportFrom(a);
    final opened = await b.export.open(file, Directory('${b.dir.path}/tmp'));
    expect(opened.data['format_version'], 2);
    final result = await b.export.apply(opened.data, opened.images, opened.videos, ImportConflict.keepPhone);
    expect((result.added, result.images, result.videos), (1, 1, 1));
    expect(await b.store.videoFile(ref.id).readAsBytes(), List.generate(200000, (i) => i % 199));
    expect(await b.store.imageFile(ref.coverId).readAsBytes(), List.generate(800, (i) => i % 197));
    expect(MediaKind.of((await b.store.mediaRow(ref.id))!.kind), MediaKind.video);

    // Importing the same file again copies nothing twice.
    final again = await b.export.open(file, Directory('${b.dir.path}/tmp2'));
    final second = await b.export.apply(again.data, again.images, again.videos, ImportConflict.keepPhone);
    expect((second.added, second.videos), (0, 0));
  });

  test('a video that is only in the cloud and can\'t be downloaded stops the export with a message', () async {
    const ref = VideoRef(id: 'video-2', coverId: 'cover-2', width: 10, height: 10, durationMs: 4000);
    final cover = a.store.imageFile(ref.coverId);
    await cover.parent.create(recursive: true);
    await cover.writeAsBytes([1, 2, 3]);
    await a.store.addImage(ref.coverId);
    final body = jsonEncode([
      {'insert': {DiaryBody.videoType: ref.encode()}},
      {'insert': '\n'},
    ]);
    await a.store.save(DiaryInput(day: day, title: '影片', body: body));
    await expectLater(exportFrom(a), throwsA(isA<ExportProblem>().having((e) => e.message, 'message', contains('影片'))));
  });

  test('a day that already has another diary: keep the phone one, or replace it', () async {
    await a.store.save(DiaryInput(day: day, title: '匯出的', body: DiaryBody.empty));
    final file = await exportFrom(a);
    await b.store.save(DiaryInput(day: day, title: '手機上的', body: DiaryBody.empty));
    final opened = await b.export.open(file, Directory('${b.dir.path}/tmp'));
    expect(await b.export.conflicts(opened.data), [day]);
    expect((await b.export.apply(opened.data, opened.images, opened.videos, ImportConflict.keepPhone)).kept, 1);
    expect((await b.store.diaryOn(day))!.title, '手機上的');
    expect((await b.export.apply(opened.data, opened.images, opened.videos, ImportConflict.useImported)).replaced, 1);
    expect((await b.store.diaryOn(day))!.title, '匯出的');
  });

  test('a file from another Google account, a tampered file, and a non-export file are refused', () async {
    await a.store.save(DiaryInput(day: day, title: 'x', body: DiaryBody.empty));
    final file = await exportFrom(a);

    final bytes = file.readAsBytesSync();
    final tampered = File('${b.dir.path}/t.amd')..writeAsBytesSync([...bytes]..[bytes.length - 5] ^= 1);
    await expectLater(b.export.open(tampered, Directory('${b.dir.path}/tmp')),
        throwsA(isA<ExportProblem>().having((e) => e.message, 'message', contains('損壞'))));

    final other = File('${b.dir.path}/other.txt')..writeAsStringSync('hello');
    await expectLater(b.export.open(other, Directory('${b.dir.path}/tmp')), throwsA(isA<ExportProblem>()));

    cloud.files.removeWhere((_, f) => f.name.startsWith('amd_key_'));
    await expectLater(b.export.open(file, Directory('${b.dir.path}/tmp')),
        throwsA(isA<ExportProblem>().having((e) => e.message, 'message', contains('帳號'))));
  });

  group('several files at once', () {
    File package(String name, Map<String, Object?> diary) {
      final bytes = utf8.encode(jsonEncode({
        'format_version': 2,
        'user_name': null,
        'diaries': [diary],
      }));
      final archive = Archive()..addFile(ArchiveFile('data.json', bytes.length, bytes));
      return File('${b.dir.path}/$name')..writeAsBytesSync(ZipEncoder().encode(archive));
    }

    Map<String, Object?> diary(String id, Day on, String title) =>
        {'id': id, 'day': '$on', 'title': title, 'body': DiaryBody.empty, 'created_at': 1, 'updated_at': 2};

    var folders = 0;
    Future<Directory> scratch() async => Directory('${b.dir.path}/scratch/${folders++}');
    String reason(Object e) => e is ExportProblem ? e.message : '$e';

    setUp(() => folders = 0);

    test('every file is imported, one after another', () async {
      final files = [
        package('1.zip', diary('d1', day, '一')),
        package('2.zip', diary('d2', day.addDays(1), '二')),
        package('3.zip', diary('d3', day.addDays(2), '三')),
      ];
      final read = <String>[], order = <int>[];
      final result = await b.export.importAll(
        files,
        scratch: scratch,
        reason: reason,
        onFile: order.add,
        afterRead: (f) async => read.add(f.path),
        onConflict: (_, _) async => fail('no day has another diary'),
      );
      expect((result.files, result.added), (3, 3));
      expect(result.skipped, isEmpty);
      expect(order, [0, 1, 2]);
      expect(read, [for (final f in files) f.path]);
      expect([for (var i = 0; i < 3; i++) (await b.store.diaryOn(day.addDays(i)))!.title], ['一', '二', '三']);
      expect(Directory('${b.dir.path}/scratch').listSync(), isEmpty, reason: 'no file stays taken apart');
    });

    test('a file that can\'t be imported is left out with its reason; the others still come in', () async {
      final broken = File('${b.dir.path}/broken.zip')..writeAsStringSync('not an export');
      final files = [
        package('1.zip', diary('d1', day, '一')),
        broken,
        package('3.zip', diary('d3', day.addDays(2), '三')),
      ];
      final read = <String>[];
      final result = await b.export.importAll(
        files,
        scratch: scratch,
        reason: reason,
        afterRead: (f) async => read.add(f.path),
        onConflict: (_, _) async => fail('no day has another diary'),
      );
      expect((result.files, result.added), (2, 2));
      expect([for (final s in result.skipped) (s.name, s.reason)], [('broken.zip', '這不是全心日記的匯出檔')]);
      expect(read, [for (final f in files) f.path], reason: 'a refused file is handed back too, so its copy can go');
      expect((await b.store.diaryOn(day))!.title, '一');
      expect((await b.store.diaryOn(day.addDays(2)))!.title, '三');
    });

    test('each file with a day that already has another diary is asked about on its own', () async {
      await b.store.save(DiaryInput(day: day, title: '手機上的一', body: DiaryBody.empty));
      await b.store.save(DiaryInput(day: day.addDays(1), title: '手機上的二', body: DiaryBody.empty));
      await b.store.save(DiaryInput(day: day.addDays(2), title: '手機上的三', body: DiaryBody.empty));
      final files = [
        package('1.zip', diary('d1', day, '匯入的一')),
        package('2.zip', diary('d2', day.addDays(1), '匯入的二')),
        package('3.zip', diary('d3', day.addDays(2), '匯入的三')),
        package('4.zip', diary('d4', day.addDays(3), '匯入的四')),
      ];
      final asked = <String>[];
      final answers = [ImportConflict.useImported, null, ImportConflict.keepPhone];
      final result = await b.export.importAll(
        files,
        scratch: scratch,
        reason: reason,
        onConflict: (f, days) async {
          asked.add('${f.path.split('/').last}: ${days.join(' ')}');
          return answers[asked.length - 1];
        },
      );
      expect(asked, ['1.zip: $day', '2.zip: ${day.addDays(1)}', '3.zip: ${day.addDays(2)}']);
      expect((result.files, result.added, result.replaced, result.kept), (3, 1, 1, 1));
      expect([for (final s in result.skipped) (s.name, s.reason)], [('2.zip', ImportSkipped.declined)]);
      expect([for (var i = 0; i < 4; i++) (await b.store.diaryOn(day.addDays(i)))!.title],
          ['匯入的一', '手機上的二', '手機上的三', '匯入的四']);
    });
  });

  test('a transfer package (the export zip, not encrypted) imports; other zips are refused', () async {
    File zipOf(String name, Map<String, List<int>> entries) {
      final archive = Archive();
      entries.forEach((n, bytes) => archive.addFile(ArchiveFile(n, bytes.length, bytes)));
      return File('${b.dir.path}/$name')..writeAsBytesSync(ZipEncoder().encode(archive));
    }

    const ref = VideoRef(id: 'v-pkg', coverId: 'c-pkg', width: 10, height: 10, durationMs: 4000);
    final body = jsonEncode([
      {'insert': '搬過來的\n'},
      {'insert': {DiaryBody.imageType: const ImageRef('i-pkg', 10, 10).encode()}},
      {'insert': '\n'},
      {'insert': {DiaryBody.videoType: ref.encode()}},
      {'insert': '\n'},
    ]);
    Map<String, Object?> data(int version) => {
          'format_version': version,
          'user_name': null,
          'diaries': [
            {'id': 'd-pkg', 'day': '$day', 'title': '搬家', 'body': body, 'created_at': 1, 'updated_at': 2},
          ],
        };
    final pkg = zipOf('pkg.zip', {
      'data.json': utf8.encode(jsonEncode(data(2))),
      'images/i-pkg.jpg': [1, 2, 3],
      'images/c-pkg.jpg': [4, 5],
      'videos/v-pkg.mp4': List.generate(5000, (i) => i % 251),
    });

    final opened = await b.export.open(pkg, Directory('${b.dir.path}/tmp'));
    final result = await b.export.apply(opened.data, opened.images, opened.videos, ImportConflict.keepPhone);
    expect((result.added, result.images, result.videos), (1, 2, 1));
    expect((await b.store.diaryOn(day))!.title, '搬家');
    expect(await b.store.videoFile(ref.id).readAsBytes(), List.generate(5000, (i) => i % 251));
    expect(pkg.existsSync(), isTrue, reason: 'open() leaves the file alone: the import page removes a picker\'s copy');

    final notOurs = zipOf('photos.zip', {'a.jpg': [1, 2]});
    await expectLater(b.export.open(notOurs, Directory('${b.dir.path}/tmp2')),
        throwsA(isA<ExportProblem>().having((e) => e.message, 'message', contains('不是'))));
    final newer = zipOf('newer.zip', {'data.json': utf8.encode(jsonEncode(data(3)))});
    await expectLater(b.export.open(newer, Directory('${b.dir.path}/tmp3')),
        throwsA(isA<ExportProblem>().having((e) => e.message, 'message', contains('更新'))));
  });
}
