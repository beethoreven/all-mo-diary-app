import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:allmodiary/core/time.dart';
import 'package:archive/archive_io.dart';
import 'package:allmodiary/data/database.dart';
import 'package:allmodiary/data/store.dart';
import 'package:allmodiary/domain/diary.dart';
import 'package:allmodiary/domain/mood.dart';
import 'package:allmodiary/services/api_client.dart';
import 'package:allmodiary/services/auth_service.dart';
import 'package:allmodiary/services/drive_store.dart';
import 'package:allmodiary/services/export_service.dart';
import 'package:allmodiary/services/sync_engine.dart';
import 'package:allmodiary/services/work_notice.dart';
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

/// Stands in for the server's conversion: what router-backend's export_formats does for these
/// versions (1→2 nothing, 2→3 a null mood after the body), or the error it was told to give.
class _FakeApi extends ApiClient {
  _FakeApi() : super(baseUrl: 'https://test.invalid');

  final sent = <Map<String, Object?>>[];
  Object? error;

  @override
  Future<Map<String, dynamic>> convert(Map<String, Object?> dataJson) async {
    sent.add(jsonDecode(jsonEncode(dataJson)) as Map<String, Object?>);
    if (error != null) throw error!;
    final diaries = [
      for (final d in (dataJson['diaries']! as List).cast<Map>())
        {for (final e in d.entries) ...{e.key: e.value, if (e.key == 'body') 'mood': null}},
    ];
    return {
      'format_version': ExportService.formatVersion,
      'data': {...dataJson, 'format_version': ExportService.formatVersion, 'diaries': diaries},
      'missing': const [],
    };
  }
}

class _Phone {
  _Phone(this.store, this.sync, this.export, this.dir, this.api, this.awake);

  /// What the screen was told.
  final List<bool> awake;

  final Store store;
  final SyncEngine sync;
  final ExportService export;
  final Directory dir;
  final _FakeApi api;

  /// [signedIn]: false for a phone nobody is signed in on. [cloudFor]: what the app gets when it asks for the
  /// cloud, instead of [cloud].
  static Future<_Phone> create(FakeCloud cloud,
      {Duration patience = Duration.zero,
      bool signedIn = true,
      CloudStore Function({required bool interactive})? cloudFor,
      Future<int?> Function()? freeBytes}) async {
    final dir = Directory.systemTemp.createTempSync('amd_export_');
    final store = Store(AppDb(NativeDatabase.memory()),
        imagesDir: Directory('${dir.path}/images'), cacheDir: Directory('${dir.path}/cache'));
    final storage = _MemoryStorage();
    if (signedIn) {
      storage.values['auth_user'] = jsonEncode({'sub': 'u1', 'email': 'u1@example.com', 'name': null, 'photo': null});
    }
    final auth = AuthService(storage);
    await auth.init();
    final factory = cloudFor ?? ({required bool interactive}) => cloud;
    final sync = SyncEngine(store: store, auth: auth, cloud: factory, retryPause: Duration.zero, patience: patience);
    final api = _FakeApi();
    final awake = <bool>[];
    final export = ExportService(
        store: store,
        sync: sync,
        appVersion: () => '0.1.0',
        cloud: factory,
        api: api,
        keepAwake: (on) async => awake.add(on),
        freeBytes: freeBytes,
        patience: patience);
    return _Phone(store, sync, export, dir, api, awake);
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
    final (:name, missing: _) = await p.export.export(Directory('${p.dir.path}/tmp'));
    final entry = cloud.files.values.singleWhere((f) => f.name == name);
    expect(name, startsWith('全心日記_匯出_'));
    final file = File('${p.dir.path}/$name')..writeAsBytesSync(entry.bytes);
    return file;
  }

  test('an export says what it is doing and how far it is, and keeps the screen on', () async {
    final ids = [for (var i = 0; i < 2; i++) Store.newId()];
    for (final (i, id) in ids.indexed) {
      await a.store.imageFile(id).create(recursive: true);
      await a.store.imageFile(id).writeAsBytes(List.filled(900, i));
      await a.store.addImage(id);
      await a.store.save(DiaryInput(
          day: day.addDays(i),
          title: '圖',
          body: jsonEncode([
            {'insert': {DiaryBody.imageType: ImageRef(id, 1, 1).encode()}},
            {'insert': '\n'},
          ])));
    }
    final said = <String>[];
    a.export.step.addListener(() => said.add(a.export.step.value ?? ''));
    expect(a.export.begin('開始'), isTrue);
    expect(a.awake, [true]);
    await exportFrom(a);
    a.export.end();
    a.export.end(); // an import ends before it shows its summary, and once more after it
    expect(a.awake, [true, false]);
    String part(int n) => said.where((s) => s.contains('第 $n 步，共 3 步')).join();
    expect(part(1), allOf(contains('1／2'), contains('2／2')));
    expect(part(2), contains('100%'));
    expect(part(3), contains('100%'));
  });

  test('the phone is told about it from the start to the end, the last word included', () async {
    final told = <(String, String?)>[];
    Future<void> moment() => Future<void>.delayed(const Duration(milliseconds: 60));
    final notice = WorkNotice(
        call: (method, text) async => told.add((method, text)), gap: const Duration(milliseconds: 20));
    final s = ExportService(
        store: a.store,
        sync: a.sync,
        appVersion: () => '0.1.0',
        cloud: ({required interactive}) => cloud,
        api: a.api,
        notice: notice);
    s.begin('正在匯出');
    s.update('太快了');
    s.update('正在匯出，請勿關閉 App\n第 2 步');
    await moment();
    // Something else runs at the same time: it asks for the service again (the first may have been refused),
    // the notification goes with the last of them, and nobody is asked for the sync.
    notice.say(WorkNotice.sync, '上傳');
    s.end();
    s.end();
    await moment();
    told.removeWhere((t) => t == ('update', '上傳')); // what is left of them, said once more
    s.update('已經結束');
    notice.say(WorkNotice.sync, '趕不上');
    notice.say(WorkNotice.sync, null);
    await moment();
    expect(told, [('ask', null), ('show', '正在匯出'), ('update', '第 2 步'), ('show', '上傳'), ('stop', null)]);
  });

  test('work of the user\'s starts the service although a sync runs already', () async {
    final told = <(String, String?)>[];
    final notice = WorkNotice(call: (method, text) async => told.add((method, text)));
    notice.say(WorkNotice.sync, '上傳');
    notice.say('transfer', '正在匯出');
    notice.say('transfer', null);
    notice.say(WorkNotice.sync, null);
    await Future<void>.delayed(Duration.zero);
    expect(told, [('show', '上傳'), ('ask', null), ('show', '正在匯出'), ('stop', null)]);
  });

  test('Drive refuses: told after a few tries, not after the whole patience', () async {
    final p = await _Phone.create(cloud, patience: const Duration(minutes: 5));
    addTearDown(p.dispose);
    final id = Store.newId();
    await p.store.save(DiaryInput(
        day: day, title: '圖', body: jsonEncode([{'insert': {DiaryBody.imageType: ImageRef(id, 1, 1).encode()}}, {'insert': '\n'}])));
    cloud.files['i'] = FakeEntry('$id.jpg', [1], {}, appData: false);
    var tries = 0;
    cloud.beforeDownload = (_) async {
      tries++;
      throw const CloudError('unauthorized', '沒有權限');
    };
    await expectLater(p.export.export(Directory('${p.dir.path}/tmp')), throwsA(isA<ExportProblem>()));
    expect(tries, 3);
  });

  test('images only in the cloud come down several at a time, and each ends up whole in the file', () async {
    final ids = [for (var i = 0; i < 20; i++) Store.newId()];
    for (final (i, id) in ids.indexed) {
      cloud.files['i$i'] = FakeEntry('$id.jpg', List.filled(500 + i, i), {}, appData: false);
    }
    await a.store.save(DiaryInput(
        day: day,
        title: '很多圖',
        body: jsonEncode([
          for (final id in ids) {'insert': {DiaryBody.imageType: ImageRef(id, 1, 1).encode()}},
          {'insert': '\n'},
        ])));
    var now = 0, most = 0;
    cloud.beforeDownload = (_) async {
      if (++now > most) most = now;
      await Future<void>.delayed(const Duration(milliseconds: 5));
      now--;
    };
    final file = await exportFrom(a);
    expect(most, ExportService.imagesAtOnce);
    cloud.beforeDownload = null;
    final opened = await b.export.open(file, Directory('${b.dir.path}/tmp'));
    await b.export.apply(opened.data, opened.images, opened.videos, ImportConflict.keepPhone);
    for (final (i, id) in ids.indexed) {
      expect(await b.store.imageFile(id).readAsBytes(), List.filled(500 + i, i));
    }
  });

  test('the connection is gone for a while during an export: it waits, also before the upload', () async {
    final p = await _Phone.create(cloud, patience: const Duration(seconds: 30));
    addTearDown(p.dispose);
    final id = Store.newId();
    await p.store.save(DiaryInput(
        day: day,
        title: '圖',
        body: jsonEncode([
          {'insert': {DiaryBody.imageType: ImageRef(id, 1, 1).encode()}},
          {'insert': '\n'},
        ])));
    cloud.files['i'] = FakeEntry('$id.jpg', [1, 2, 3], {}, appData: false);
    var tries = 0;
    cloud.beforeDownload = (_) async {
      if (++tries < 8) throw const CloudError('network', '連不上');
    };
    p.export.begin('開始');
    p.export.step.addListener(() {
      // Offline exactly when it wants to upload.
      if (cloud.offline || !(p.export.step.value ?? '').endsWith('準備上傳')) return;
      cloud.offline = true;
      Timer(const Duration(seconds: 1), () => cloud.offline = false);
    });
    final (name: _, :missing) = await p.export.export(Directory('${p.dir.path}/tmp'));
    expect((tries, missing), (8, 0));
  });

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

  test('the mood goes along in an export; files from before moods import with none', () async {
    await a.store.save(DiaryInput(day: day, title: '有心情', body: DiaryBody.empty, mood: Mood.calm));
    await a.store.save(DiaryInput(day: day.addDays(1), title: '沒心情', body: DiaryBody.empty));
    final data = await a.export.buildData();
    final rows = (data['diaries']! as List).cast<Map>();
    expect(rows.map((r) => r['mood']), ['calm', null]);

    final opened = await b.export.open(await exportFrom(a), Directory('${b.dir.path}/tmp'));
    await b.export.apply(opened.data, opened.images, opened.videos, ImportConflict.keepPhone);
    expect((await b.store.diaryOn(day))!.mood, Mood.calm);
    expect((await b.store.diaryOn(day.addDays(1)))!.mood, isNull);
  });

  List<String> filesOn(_Phone p) => [
        for (final e in p.dir.listSync(recursive: true))
          if (e is File) e.path.substring(p.dir.path.length + 1),
      ];

  group('images and videos that are only in the cloud', () {
    late VideoRef video;
    late String image;
    final videoBytes = List.generate(40000, (i) => i % 239), coverBytes = List.generate(700, (i) => i % 233);

    /// Phone A wrote a diary with an image and a video and uploaded both; phone B has the text.
    setUp(() async {
      image = Store.newId();
      video = VideoRef(id: Store.newId(), coverId: Store.newId(), width: 10, height: 10, durationMs: 4000);
      for (final (file, bytes) in [
        (a.store.imageFile(image), coverBytes),
        (a.store.imageFile(video.coverId), coverBytes),
        (a.store.videoFile(video.id), videoBytes),
      ]) {
        await file.parent.create(recursive: true);
        await file.writeAsBytes(bytes);
        // Long ago, so that it doesn't stay on the phone once the cloud has it.
        await file.setLastModified(DateTime.now().subtract(const Duration(days: 30)));
      }
      await a.store.addImage(image);
      await a.store.addImage(video.coverId);
      await a.store.addVideo(video.id);
      await a.store.save(DiaryInput(
          day: day,
          title: '都有',
          body: jsonEncode([
            {'insert': '都有\n'},
            {'insert': {DiaryBody.imageType: ImageRef(image, 10, 10).encode()}},
            {'insert': {DiaryBody.videoType: video.encode()}},
            {'insert': '\n'},
          ])));
      await a.sync.setDiariesOn(true);
      await a.sync.setMediaOn(true);
      await b.sync.setDiariesOn(true);
    });

    /// Imports [file] on a phone that has nothing yet and checks the media that came with it.
    Future<void> expectWhole(File file) async {
      final fresh = await _Phone.create(cloud);
      addTearDown(fresh.dispose);
      final opened = await fresh.export.open(file, Directory('${fresh.dir.path}/tmp'));
      await fresh.export.apply(opened.data, opened.images, opened.videos, ImportConflict.keepPhone);
      expect(await fresh.store.imageFile(image).readAsBytes(), coverBytes);
      expect(await fresh.store.imageFile(video.coverId).readAsBytes(), coverBytes);
      expect(await fresh.store.videoFile(video.id).readAsBytes(), videoBytes);
    }

    test('are in the export, and none of them stays on the phone', () async {
      for (final phone in [a, b]) {
        var most = 0;
        cloud.beforeDownload = (_) async {
          final media = filesOn(phone).where((f) => f.endsWith('.jpg') || f.endsWith('.mp4'));
          if (media.length > most) most = media.length;
        };
        final (:name, :missing) = await phone.export.export(Directory('${phone.dir.path}/tmp'));
        expect(missing, 0);
        expect(filesOn(phone), isEmpty);
        expect(most, 0, reason: 'each is gone before the next one is downloaded');
        final file = File('${phone.dir.path}/$name')
          ..writeAsBytesSync(cloud.files.values.singleWhere((f) => f.name == name).bytes);
        await expectWhole(file);
        file.deleteSync();
        cloud.files.removeWhere((_, f) => f.name == name);
      }
    });

    test('one that can\'t be had now stops the export with a message and leaves no image or video', () async {
      final gone = cloud.files.entries.singleWhere((e) => e.value.name == '${video.id}.mp4').key;
      var tries = 0;
      cloud.beforeDownload = (id) async {
        if (id != gone) return;
        tries++;
        throw const CloudError('network', '連不上');
      };
      final tmp = Directory('${a.dir.path}/tmp');
      await expectLater(a.export.export(tmp),
          throwsA(isA<ExportProblem>().having((e) => e.message, 'message', contains('影片'))));
      expect(tries, 3);
      expect(filesOn(a).where((f) => f.endsWith('.jpg') || f.endsWith('.mp4')), isEmpty);
    });

    test('a connection that drops now and then doesn\'t cost the export', () async {
      var downloads = 0;
      cloud.beforeDownload = (_) async {
        if ((++downloads).isOdd) throw const CloudError('network', '連不上');
      };
      final (:name, :missing) = await a.export.export(Directory('${a.dir.path}/tmp'));
      expect(missing, 0);
      final file = File('${a.dir.path}/$name')
        ..writeAsBytesSync(cloud.files.values.singleWhere((f) => f.name == name).bytes);
      cloud.beforeDownload = null;
      await expectWhole(file);
    });

    test('one the cloud doesn\'t have any more is left out and counted; everything else is exported', () async {
      cloud.files.removeWhere((_, f) => f.name == '${video.id}.mp4');
      final (:name, :missing) = await a.export.export(Directory('${a.dir.path}/tmp'));
      expect(missing, 1);
      final fresh = await _Phone.create(cloud);
      addTearDown(fresh.dispose);
      final file = File('${a.dir.path}/$name')
        ..writeAsBytesSync(cloud.files.values.singleWhere((f) => f.name == name).bytes);
      final opened = await fresh.export.open(file, Directory('${fresh.dir.path}/tmp'));
      await fresh.export.apply(opened.data, opened.images, opened.videos, ImportConflict.keepPhone);
      expect(await fresh.store.imageFile(image).readAsBytes(), coverBytes);
      expect(await fresh.store.videoFile(video.id).exists(), isFalse);
    });

    test('an import brings a file back that the table only remembers as being in the cloud', () async {
      final (:name, missing: _) = await a.export.export(Directory('${a.dir.path}/tmp'));
      final file = File('${a.dir.path}/$name')
        ..writeAsBytesSync(cloud.files.values.singleWhere((f) => f.name == name).bytes);
      // The switch is off; the user deletes the folder in Drive, then the diary by mistake.
      await a.sync.setMediaOn(false);
      await a.sync.setDiariesOn(false);
      cloud.files.removeWhere((_, f) => f.name.endsWith('.jpg') || f.name.endsWith('.mp4'));
      for (final f in a.dir.listSync(recursive: true).whereType<File>()) {
        f.setLastModifiedSync(DateTime.now().subtract(const Duration(hours: 1)));
      }
      await a.store.delete((await a.store.diaryOn(day))!.id);
      expect(await a.store.imageFile(image).exists(), isFalse);
      final opened = await a.export.open(file, Directory('${a.dir.path}/tmp'));
      // The deleted diary is newer than the one in the file: as on a phone where it isn't known.
      await a.store.db.delete(a.store.db.diaries).go();
      await a.export.apply(opened.data, opened.images, opened.videos, ImportConflict.keepPhone);
      expect(await a.store.imageFile(image).readAsBytes(), coverBytes);
      expect(await a.store.videoFile(video.id).readAsBytes(), videoBytes);
    });

    test('one kept for looking at is used, and is not kept longer for it', () async {
      final shown = (await b.sync.resolveImage(image))!;
      final seen = DateTime.now().subtract(const Duration(days: 5));
      await shown.setLastModified(seen);
      var downloads = 0;
      cloud.beforeDownload = (_) async => downloads++;
      await b.export.export(Directory('${b.dir.path}/tmp'));
      expect(downloads, 2, reason: 'only the cover and the video');
      expect((await shown.lastModified()).difference(seen).inMinutes, 0);
    });
  });

  test('an image the sync frees between being found and being packed is in the export all the same', () async {
    final id = Store.newId();
    final file = a.store.imageFile(id);
    await file.parent.create(recursive: true);
    await file.writeAsBytes([1, 2, 3]);
    await a.store.addImage(id);
    cloud.files['up'] = FakeEntry('$id.jpg', [1, 2, 3], {}, appData: false, folder: 'folder:全心日記/圖片');
    await a.store.setMediaCloud(id, fileId: 'up', md5: null);
    final zip = '${a.dir.path}/out.zip';
    final encoder = ZipFileEncoder()..create(zip);
    final done = await a.sync.withFile(id, MediaKind.image, Directory('${a.dir.path}/tmp'), (found) async {
      if (found.path == file.path) await file.delete();
      await encoder.addFile(found, 'images/$id.jpg');
    });
    await encoder.close();
    expect(done, Fetched.ok);
    final input = InputFileStream(zip);
    final archive = ZipDecoder().decodeStream(input);
    expect([for (final f in archive) f.name], ['images/$id.jpg'], reason: 'the failed attempt left no half entry');
    expect(archive.first.content, [1, 2, 3]);
    await input.close();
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
    expect(opened.data['format_version'], ExportService.formatVersion);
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

  test('imported images don\'t stay on the phone once the cloud has them: nobody looked at them yet', () async {
    final from = Directory('${b.dir.path}/from')..createSync();
    Map<String, Object?> diary(int n) {
      File('${from.path}/i$n.jpg').writeAsBytesSync([1, 2, n]);
      return {
        'id': 'd$n',
        'day': '${day.addDays(n)}',
        'title': '圖 $n',
        'body': jsonEncode([
          {'insert': {DiaryBody.imageType: ImageRef('i$n', 1, 1).encode()}},
          {'insert': '\n'},
        ]),
        'created_at': 1,
        'updated_at': 2,
      };
    }

    final data = {
      'format_version': ExportService.formatVersion,
      'diaries': [for (var n = 0; n < 3; n++) diary(n)],
    };
    await b.export.apply(data, from, from, ImportConflict.keepPhone);
    from.deleteSync(recursive: true);
    await b.sync.resolveImage('i1'); // this one was opened before it went up
    await b.sync.setDiariesOn(true);
    await b.sync.setMediaOn(true);
    expect(cloud.files.values.where((f) => f.name.endsWith('.jpg')), hasLength(3));
    expect(filesOn(b), ['cache/i1.jpg']);
  });

  test('an image that can\'t be put on the phone leaves no half file behind', () async {
    final from = Directory('${b.dir.path}/from')..createSync();
    File('${from.path}/i1.jpg').writeAsBytesSync([1, 2, 3]);
    // Something in its place: the copy arrives, but can't get its name.
    await Directory(b.store.imageFile('i1').path).create(recursive: true);
    final data = {
      'format_version': ExportService.formatVersion,
      'diaries': [
        {
          'id': 'd1',
          'day': '$day',
          'title': '圖',
          'body': jsonEncode([
            {'insert': {DiaryBody.imageType: const ImageRef('i1', 1, 1).encode()}},
            {'insert': '\n'},
          ]),
          'created_at': 1,
          'updated_at': 2,
        }
      ],
    };
    await expectLater(b.export.apply(data, from, from, ImportConflict.keepPhone), throwsA(isA<FileSystemException>()));
    expect(b.store.imagesDir.listSync().whereType<File>(), isEmpty);
  });

  test('a video the other phone hasn\'t uploaded yet is left out and counted', () async {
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
    final (name: _, :missing) = await a.export.export(Directory('${a.dir.path}/tmp'));
    expect(missing, 1);
  });

  test('a day that already has another diary: keep the phone one, or replace it', () async {
    await a.store.save(DiaryInput(day: day, title: '匯出的', body: DiaryBody.empty));
    final file = await exportFrom(a);
    await b.store.save(DiaryInput(day: day, title: '手機上的', body: DiaryBody.empty));
    final opened = await b.export.open(file, Directory('${b.dir.path}/tmp'));
    expect(await b.export.conflicts(opened.data), [day]);
    expect((await b.export.apply(opened.data, opened.images, opened.videos, ImportConflict.keepPhone)).kept, 1);
    expect((await b.store.diaryOn(day))!.title, '手機上的');
    // An image that was just taken out of a diary still open for editing: undo can bring it back.
    final taken = b.store.imageFile('taken-out');
    await taken.parent.create(recursive: true);
    await taken.writeAsBytes([1]);
    await taken.setLastModified(DateTime.now().subtract(const Duration(minutes: 5)));
    expect((await b.export.apply(opened.data, opened.images, opened.videos, ImportConflict.useImported)).replaced, 1);
    expect((await b.store.diaryOn(day))!.title, '匯出的');
    expect(await taken.exists(), isTrue);
  });

  group('the sync brings a diary in while it is being imported', () {
    late _Meanwhile store;
    late ExportService export;
    late Directory empty;

    setUp(() async {
      store = _Meanwhile(AppDb(NativeDatabase.memory()), imagesDir: Directory('${a.dir.path}/m_images'));
      empty = Directory('${a.dir.path}/empty')..createSync();
      export = ExportService(
          store: store,
          sync: a.sync,
          appVersion: () => '0.1.0',
          cloud: ({required interactive}) => cloud,
          api: a.api,
          keepAwake: (on) async {});
    });
    tearDown(() => store.db.close());

    Map<String, Object?> data(String id, String dayText, String title, int updatedAt) => {
          'format_version': ExportService.formatVersion,
          'diaries': [
            {'id': id, 'day': dayText, 'title': title, 'body': DiaryBody.empty, 'created_at': 1, 'updated_at': updatedAt},
          ],
        };

    DiaryRow remote(String id, String title, int updatedAt) => DiaryRow(
        id: id,
        day: '$day',
        title: title,
        body: DiaryBody.empty,
        bodyPlain: '',
        createdAt: 1,
        updatedAt: updatedAt,
        deleted: false,
        dirty: false);

    test('a newer version of the same diary that came meanwhile is not overwritten', () async {
      store.whenRead = () => store.applyRemote(remote('d1', '雲端較新的', 500));
      final result = await export.apply(data('d1', '$day', '匯入的', 100), empty, empty, ImportConflict.keepPhone);
      expect((await store.diaryOn(day))!.title, '雲端較新的');
      expect(result.added, 0);
    });

    test('replacing the diary the user was asked about: one that the sync put on that day meanwhile is kept', () async {
      await store.save(DiaryInput(day: day, title: '被問到的', body: DiaryBody.empty));
      // While the files come in, the sync replaces it on this day with another diary, Q.
      store.whenDayRead = () async {
        await store.tombstone((await store.diaryOn(day))!.id);
        return store.applyRemote(remote('q', '同步帶來的 Q', 500));
      };
      final result = await export.apply(data('d1', '$day', '匯入的', 100), empty, empty, ImportConflict.useImported);
      final alive = [for (final r in await store.allDiaryRows()) if (!r.deleted && r.day == '$day') r.title];
      expect(alive, ['同步帶來的 Q'], reason: 'the user chose to replace another diary, not this one');
      expect((result.kept, result.replaced), (1, 0));
    });

    test('another diary that took the day meanwhile is kept, as the user chose for the days asked about', () async {
      store.whenDayRead = () => store.applyRemote(remote('other', '雲端的另一篇', 500));
      final result = await export.apply(data('d1', '$day', '匯入的', 100), empty, empty, ImportConflict.keepPhone);
      final alive = [for (final r in await store.allDiaryRows()) if (!r.deleted && r.day == '$day') r.title];
      expect(alive, ['雲端的另一篇'], reason: 'one diary a day');
      expect(result.kept, 1);
    });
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

  group('files in an older format', () {
    const uuid = '6f1c2a9e-3b4d-4e8f-9a1b-2c3d4e5f6a71';
    File oldPackage(int version, {String? name}) {
      final bytes = utf8.encode(jsonEncode({
        'format_version': version,
        'user_name': '小明',
        'diaries': [
          {'id': uuid, 'day': '$day', 'title': '舊的', 'body': DiaryBody.empty, 'created_at': 1, 'updated_at': 2},
        ],
      }));
      final archive = Archive()
        ..addFile(ArchiveFile('data.json', bytes.length, bytes))
        ..addFile(ArchiveFile('images/i-old.jpg', 3, [1, 2, 3]));
      return File('${b.dir.path}/${name ?? 'old$version.zip'}')..writeAsBytesSync(ZipEncoder().encode(archive));
    }

    test('are converted by the server before importing; only data.json is sent', () async {
      for (final version in [1, 2]) {
        final opened = await b.export.open(oldPackage(version), Directory('${b.dir.path}/tmp$version'), allowPlain: true);
        expect(opened.data['format_version'], ExportService.formatVersion);
        expect(((opened.data['diaries']! as List).single as Map)['mood'], isNull);
      }
      expect(b.api.sent.map((d) => d['format_version']), [1, 2]);
      expect(b.api.sent.every((d) => d.keys.toSet().containsAll({'format_version', 'user_name', 'diaries'}) && d.length == 3),
          isTrue, reason: 'data.json only: images and videos never go to the server');
      final opened = await b.export.open(oldPackage(2, name: 'again.zip'), Directory('${b.dir.path}/tmp3'), allowPlain: true);
      await b.export.apply(opened.data, opened.images, opened.videos, ImportConflict.keepPhone);
      final d = (await b.store.diaryOn(day))!;
      expect((d.title, d.mood), ('舊的', null));
    });

    test('a file in the current format is not sent', () async {
      await a.store.save(DiaryInput(day: day, title: '新的', body: DiaryBody.empty, mood: Mood.nervous));
      final opened = await b.export.open(await exportFrom(a), Directory('${b.dir.path}/tmp'));
      await b.export.apply(opened.data, opened.images, opened.videos, ImportConflict.keepPhone);
      expect(b.api.sent, isEmpty);
      expect((await b.store.diaryOn(day))!.mood, Mood.nervous);
    });

    test('what the server refuses becomes a sentence for the user', () async {
      Future<void> expectSays(Object error, String words) async {
        b.api.error = error;
        await expectLater(b.export.open(oldPackage(2), Directory('${b.dir.path}/tmp'), allowPlain: true),
            throwsA(isA<ExportProblem>().having((e) => e.message, 'message', contains(words))));
      }

      await expectSays(const ApiError(429, 'daily_limit', '今天的轉換次數已經用完'), '明天再試');
      await expectSays(const ApiError(422, 'invalid_file', '檔案內容不符合格式'), '不符合格式');
      await expectSays(const ApiError(0, 'network', '無法連線到伺服器，請確認網路後再試'), '無法連線');
      await expectSays(const NotSignedIn(), '登入');
      expect(await b.store.diaryOn(day), isNull);
    });
  });

  test('the export matches the format the server checks (its sample of format 3 is test/fixtures/export_v3.json)',
      () async {
    final sample = (jsonDecode(File('test/fixtures/export_v3.json').readAsStringSync()) as Map).cast<String, Object?>();
    expect(sample['format_version'], ExportService.formatVersion);
    final bytes = utf8.encode(jsonEncode(sample));
    final archive = Archive()..addFile(ArchiveFile('data.json', bytes.length, bytes));
    final pkg = File('${b.dir.path}/sample.zip')..writeAsBytesSync(ZipEncoder().encode(archive));
    final opened = await b.export.open(pkg, Directory('${b.dir.path}/tmp'), allowPlain: true);
    await b.export.apply(opened.data, opened.images, opened.videos, ImportConflict.keepPhone);
    expect(b.api.sent, isEmpty);
    final diaries = (sample['diaries']! as List).cast<Map>();
    for (final d in diaries) {
      final mine = (await b.store.diaryOn(Day.parse(d['day'] as String)))!;
      expect((mine.id, mine.title, mine.mood?.code), (d['id'], d['title'], d['mood']));
    }

    // Exporting them again writes the same fields, in the same order.
    final data = await b.export.buildData();
    expect(data.keys.toList(), sample.keys.toList());
    for (final (i, d) in (data['diaries']! as List).cast<Map>().indexed) {
      expect(d.keys.toList(), diaries[i].keys.toList());
      expect(d, diaries[i]);
    }
  });

  group('several files at once', () {
    File package(String name, Map<String, Object?> diary) {
      final bytes = utf8.encode(jsonEncode({
        'format_version': ExportService.formatVersion,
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
        plainApproved: {for (final f in files) f.path},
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
        plainApproved: {for (final f in files) f.path},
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
        plainApproved: {for (final f in files) f.path},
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
      'data.json': utf8.encode(jsonEncode(data(ExportService.formatVersion))),
      'images/i-pkg.jpg': [1, 2, 3],
      'images/c-pkg.jpg': [4, 5],
      'videos/v-pkg.mp4': List.generate(5000, (i) => i % 251),
    });

    final opened = await b.export.open(pkg, Directory('${b.dir.path}/tmp'), allowPlain: true);
    final result = await b.export.apply(opened.data, opened.images, opened.videos, ImportConflict.keepPhone);
    expect((result.added, result.images, result.videos), (1, 2, 1));
    expect((await b.store.diaryOn(day))!.title, '搬家');
    expect(await b.store.videoFile(ref.id).readAsBytes(), List.generate(5000, (i) => i % 251));
    expect(pkg.existsSync(), isTrue, reason: 'open() leaves the file alone: the import page removes a picker\'s copy');

    final notOurs = zipOf('photos.zip', {'a.jpg': [1, 2]});
    await expectLater(b.export.open(notOurs, Directory('${b.dir.path}/tmp2'), allowPlain: true),
        throwsA(isA<ExportProblem>().having((e) => e.message, 'message', contains('不是'))));
    final newer = zipOf('newer.zip', {'data.json': utf8.encode(jsonEncode(data(ExportService.formatVersion + 1)))});
    await expectLater(b.export.open(newer, Directory('${b.dir.path}/tmp3'), allowPlain: true),
        throwsA(isA<ExportProblem>().having((e) => e.message, 'message', contains('更新'))));
  });

  group('the export that isn\'t encrypted', () {
    /// Saves the zip as a user's file next to the phone's folder, as the system's save screen would.
    Future<bool> Function(File zip, String name) saveTo(List<File> saved, Directory where) => (zip, name) async {
          saved.add(await zip.copy('${where.path}/$name'));
          return true;
        };

    /// Puts an image (and a video) of the phone in a diary on [on].
    Future<(String, VideoRef)> withMedia(_Phone phone, Day on) async {
      final image = Store.newId();
      final video = VideoRef(id: Store.newId(), coverId: Store.newId(), width: 10, height: 10, durationMs: 4000);
      for (final (file, bytes) in [
        (phone.store.imageFile(image), List.generate(2000, (i) => i % 199)),
        (phone.store.imageFile(video.coverId), List.generate(700, (i) => i % 233)),
        (phone.store.videoFile(video.id), List.generate(40000, (i) => i % 239)),
      ]) {
        await file.parent.create(recursive: true);
        await file.writeAsBytes(bytes);
      }
      await phone.store.addImage(image);
      await phone.store.addImage(video.coverId);
      await phone.store.addVideo(video.id);
      await phone.store.save(DiaryInput(
          day: on,
          title: '都有',
          mood: Mood.calm,
          body: jsonEncode([
            {'insert': '都有\n'},
            {'insert': {DiaryBody.imageType: ImageRef(image, 10, 10).encode()}},
            {'insert': {DiaryBody.videoType: video.encode()}},
            {'insert': '\n'},
          ])));
      return (image, video);
    }

    test('needs no sign-in and never asks for the cloud; the file imports on a phone that has nothing', () async {
      var asked = 0;
      CloudStore refuse({required bool interactive}) {
        asked++;
        throw const NotSignedIn();
      }

      final phone = await _Phone.create(cloud, signedIn: false, cloudFor: refuse);
      addTearDown(phone.dispose);
      await phone.store.setSetting(Keys.userName, '小明');
      final (image, video) = await withMedia(phone, day);
      await phone.store.save(DiaryInput(day: day.addDays(1), title: '第二篇', body: DiaryBody.empty));
      expect(await phone.export.roomNeeded(), 1024 * 1024 + 2000 + 700 + 40000, reason: 'the files it will hold');
      final said = <String>[];
      phone.export.step.addListener(() => said.add(phone.export.step.value ?? ''));
      phone.export.begin('開始');
      final saved = <File>[];
      final tmp = Directory('${phone.dir.path}/tmp');
      final before = ExportService.plainFileName(TimeRules.now().toLocal());
      final out = await phone.export.exportPlain(tmp, download: true, save: saveTo(saved, phone.dir));
      final after = ExportService.plainFileName(TimeRules.now().toLocal());
      phone.export.end();
      expect((out.missing, out.saved), (0, true));
      expect(out.name, anyOf(before, after), reason: 'named after the moment it was made');
      expect(out.name, matches(RegExp(r'^全心日記_不加密_\d{8}_\d{6}\.zip$')));
      expect(asked, 0, reason: 'no key, no Drive folder, no upload');
      expect(cloud.files, isEmpty);
      expect(said.where((s) => s.contains('共 2 步')), isNotEmpty);
      expect(tmp.listSync(recursive: true).whereType<File>(), isEmpty, reason: 'the scratch zip is gone');
      final file = saved.single;
      expect(await ExportService.kindOf(file), TransferKind.plain);

      // The same zip as inside an export: its data.json is buildData().
      final entries = {for (final e in ZipDecoder().decodeBytes(file.readAsBytesSync())) e.name: e};
      expect(jsonDecode(utf8.decode(entries['data.json']!.content as List<int>)), await phone.export.buildData());
      expect(entries.keys.toSet(),
          {'data.json', 'images/$image.jpg', 'images/${video.coverId}.jpg', 'videos/${video.id}.mp4'});

      final fresh = await _Phone.create(cloud, signedIn: false, cloudFor: refuse);
      addTearDown(fresh.dispose);
      final opened = await fresh.export.open(file, Directory('${fresh.dir.path}/tmp'), allowPlain: true);
      final result = await fresh.export.apply(opened.data, opened.images, opened.videos, ImportConflict.keepPhone);
      expect((result.added, result.images, result.videos), (2, 2, 1));
      expect(await fresh.export.buildData(), await phone.export.buildData());
      for (final (mine, theirs) in [
        (fresh.store.imageFile(image), phone.store.imageFile(image)),
        (fresh.store.imageFile(video.coverId), phone.store.imageFile(video.coverId)),
        (fresh.store.videoFile(video.id), phone.store.videoFile(video.id)),
      ]) {
        expect(await mine.readAsBytes(), await theirs.readAsBytes());
      }
      expect(fresh.api.sent, isEmpty, reason: 'the current format: nothing to convert, no sign-in');
      expect(asked, 0);
    });

    test('images and videos only in the cloud: left out and counted without a sign-in, packed with one', () async {
      // Phone A uploads a diary with an image and a video; B has only its text.
      final (image, video) = await withMedia(a, day);
      for (final f in [a.store.imageFile(image), a.store.imageFile(video.coverId), a.store.videoFile(video.id)]) {
        await f.setLastModified(DateTime.now().subtract(const Duration(days: 30)));
      }
      await a.sync.setDiariesOn(true);
      await a.sync.setMediaOn(true);
      await b.sync.setDiariesOn(true);
      expect(await b.store.imageFile(image).exists(), isFalse);

      // The same text on a phone nobody is signed in on.
      final out = await _Phone.create(cloud, signedIn: false, cloudFor: ({required interactive}) => throw const NotSignedIn());
      addTearDown(out.dispose);
      await out.store.save(DiaryInput(day: day, title: '都有', body: (await b.store.diaryOn(day))!.body));
      final saved = <File>[];
      final none = await out.export.exportPlain(Directory('${out.dir.path}/tmp'), download: true, save: saveTo(saved, out.dir));
      expect((none.missing, none.saved), (3, true));
      expect([for (final e in ZipDecoder().decodeBytes(saved.single.readAsBytesSync())) e.name], ['data.json']);

      // Signed in with the account they are in: they come down, and don't stay.
      final whole = await b.export.exportPlain(Directory('${b.dir.path}/tmp'), download: true, save: saveTo(saved, b.dir));
      expect(whole.missing, 0);
      expect(ZipDecoder().decodeBytes(saved.last.readAsBytesSync()).length, 4);
      expect(filesOn(b).where((f) => f.endsWith('.jpg') || f.endsWith('.mp4')), isEmpty);

      // Signed in with another account than the one they are in: left out too.
      await b.store.setSetting(SyncKeys.account, 'someone-else');
      final other = await b.export.exportPlain(Directory('${b.dir.path}/tmp'), download: true, save: saveTo(saved, b.dir));
      expect(other.missing, 3);
    });

    test('signed in, but the account can\'t reach Drive any more: what is only in the cloud is left out, '
        'the rest is exported', () async {
      await withMedia(a, day);
      await a.sync.setDiariesOn(true);
      await a.sync.setMediaOn(true);
      await b.sync.setDiariesOn(true);
      for (final refusal in <Object>[const DriveNotAuthorized(), const NotSignedIn()]) {
        cloud.beforeDownload = (_) async => throw refusal;
        final saved = <File>[];
        final out = await b.export.exportPlain(Directory('${b.dir.path}/tmp'), download: true, save: saveTo(saved, b.dir));
        expect((out.missing, out.saved), (3, true), reason: '$refusal');
        expect([for (final e in ZipDecoder().decodeBytes(saved.single.readAsBytesSync())) e.name], ['data.json']);
      }
    });

    test('the images and videos only in the cloud are counted from the phone alone', () async {
      final (image, video) = await withMedia(a, day);
      expect(await a.export.onlyInCloud(), 0);
      await a.store.imageFile(image).delete();
      await a.store.videoFile(video.id).delete();
      expect(await a.export.onlyInCloud(), 2);
      // One kept for looking at is on the phone.
      final cached = a.store.cachedMediaFile(video.id, MediaKind.video);
      await cached.parent.create(recursive: true);
      await cached.writeAsBytes([1, 2, 3]);
      expect(await a.export.onlyInCloud(), 1);
      expect(cloud.files, isEmpty);
    });

    test('only what is on the phone: the cloud isn\'t asked at all, and the rest is counted', () async {
      final (image, video) = await withMedia(a, day);
      await a.sync.setDiariesOn(true);
      await a.sync.setMediaOn(true);
      await b.sync.setDiariesOn(true);
      var asked = 0;
      final phone = await _Phone.create(cloud, cloudFor: ({required interactive}) {
        asked++;
        return cloud;
      });
      addTearDown(phone.dispose);
      await phone.store.save(DiaryInput(day: day, title: '都有', body: (await b.store.diaryOn(day))!.body));
      // The cover is on this phone; the image and the video only in the cloud.
      final cover = phone.store.imageFile(video.coverId);
      await cover.parent.create(recursive: true);
      await cover.writeAsBytes([7, 7, 7]);
      expect(await phone.export.onlyInCloud(), 2);
      cloud.beforeDownload = (_) async => fail('nothing is downloaded');
      final saved = <File>[];
      final out =
          await phone.export.exportPlain(Directory('${phone.dir.path}/tmp'), download: false, save: saveTo(saved, phone.dir));
      expect((out.missing, out.saved), (2, true));
      expect(asked, 0, reason: 'no token, no download');
      expect({for (final e in ZipDecoder().decodeBytes(saved.single.readAsBytesSync())) e.name},
          {'data.json', 'images/${video.coverId}.jpg'});
      expect(image, isNot(video.coverId));
    });

    test('downloading, a sign-in failure nobody knows stops it, and says it can be done without them', () async {
      await withMedia(a, day);
      await a.sync.setDiariesOn(true);
      await a.sync.setMediaOn(true);
      await b.sync.setDiariesOn(true);
      cloud.beforeDownload =
          (_) async => throw const GoogleSignInException(code: GoogleSignInExceptionCode.unknownError);
      final tmp = Directory('${b.dir.path}/tmp');
      await expectLater(
          b.export.exportPlain(tmp, download: true, save: (_, _) async => fail('nothing to save')),
          throwsA(isA<ExportProblem>().having((e) => e.message, 'message', endsWith(ExportService.tryPhoneOnly))));
      expect(tmp.listSync(recursive: true).whereType<File>(), isEmpty);
    });

    test('a full phone still stops it, and its zip is gone', () async {
      final (image, _) = await withMedia(a, day);
      await a.sync.setDiariesOn(true);
      await a.sync.setMediaOn(true);
      await b.sync.setDiariesOn(true);
      cloud.beforeDownload = (_) async => throw const FileSystemException('full', null, OSError('No space left on device', 28));
      final tmp = Directory('${b.dir.path}/tmp');
      var asked = false;
      await expectLater(
          b.export.exportPlain(tmp, download: true, save: (_, _) async => asked = true),
          throwsA(isA<ExportProblem>().having((e) => e.message, 'message', contains('空間不足'))));
      expect(asked, isFalse);
      expect(tmp.listSync(recursive: true).whereType<File>(), isEmpty);
      expect(await b.store.imageFile(image).exists(), isFalse);
    });

    test('backing out of the save screen saves nothing, and a save that fails too: the zip is gone either way',
        () async {
      await a.store.save(DiaryInput(day: day, title: '一篇', body: DiaryBody.empty));
      final tmp = Directory('${a.dir.path}/tmp');
      File? offered;
      final out = await a.export.exportPlain(tmp, download: true, save: (zip, _) async {
        offered = zip;
        expect(zip.existsSync(), isTrue);
        return false;
      });
      expect(out.saved, isFalse);
      expect(offered!.existsSync(), isFalse);
      expect(tmp.listSync(recursive: true).whereType<File>(), isEmpty);

      await expectLater(
          a.export.exportPlain(tmp, download: true, save: (zip, _) async => throw const FileSystemException('cannot write')),
          throwsA(isA<FileSystemException>()));
      expect(tmp.listSync(recursive: true).whereType<File>(), isEmpty);
    });

    test('import refuses a file that isn\'t encrypted unless the caller says it was confirmed', () async {
      await a.store.save(DiaryInput(day: day, title: '一篇', body: DiaryBody.empty));
      final saved = <File>[];
      await a.export.exportPlain(Directory('${a.dir.path}/tmp'), download: true, save: saveTo(saved, a.dir));
      final file = saved.single;
      await expectLater(b.export.open(file, Directory('${b.dir.path}/tmp')),
          throwsA(isA<ExportProblem>().having((e) => e.message, 'message', '這是不加密的匯出檔，需要先確認才能匯入')));

      var folders = 0;
      Future<ImportAllResult> importIt(Set<String> approved) => b.export.importAll([file],
          plainApproved: approved,
          scratch: () async => Directory('${b.dir.path}/scratch/${folders++}'),
          reason: (e) => e is ExportProblem ? e.message : '$e',
          onConflict: (_, _) async => fail('no day has another diary'));
      final refused = await importIt({});
      expect([for (final s in refused.skipped) s.reason], ['這是不加密的匯出檔，需要先確認才能匯入']);
      expect(await b.store.diaryOn(day), isNull);
      final done = await importIt({file.path});
      expect((done.files, done.added), (1, 1));
      expect((await b.store.diaryOn(day))!.title, '一篇');

      // What each kind of file is taken for.
      expect(await ExportService.kindOf(await exportFrom(a)), TransferKind.encrypted);
      final text = File('${b.dir.path}/note.txt')..writeAsStringSync('hello');
      expect(await ExportService.kindOf(text), TransferKind.other);
      expect(await ExportService.kindOf(File('${b.dir.path}/nothing-here')), TransferKind.other);
    });
  });

  group('what a file may put on the phone while it is taken apart', () {
    File zipOf(String name, Map<String, List<int>> entries) {
      final archive = Archive();
      entries.forEach((n, bytes) => archive.addFile(ArchiveFile(n, bytes.length, bytes)));
      return File('${b.dir.path}/$name')..writeAsBytesSync(ZipEncoder().encode(archive));
    }

    List<int> dataJson() => utf8.encode(jsonEncode({
          'format_version': ExportService.formatVersion,
          'user_name': null,
          'diaries': [
            {'id': 'd1', 'day': '$day', 'title': '一篇', 'body': DiaryBody.empty, 'created_at': 1, 'updated_at': 2},
          ],
        }));

    test('a data.json that comes out bigger than the most it may be is refused', () async {
      // Spaces: it compresses to almost nothing, and is still valid JSON.
      final huge = [...dataJson(), ...List.filled(ExportService.dataJsonMax, 0x20)];
      final file = zipOf('huge.zip', {'data.json': huge});
      expect(file.lengthSync(), lessThan(1024 * 1024));
      await expectLater(b.export.open(file, Directory('${b.dir.path}/tmp'), allowPlain: true),
          throwsA(isA<ExportProblem>().having((e) => e.message, 'message', '檔案太大，無法匯入')));
    });

    test('everything in it together may not take more than the phone has free', () async {
      final room = ExportService.importMargin + 6000;
      final phone = await _Phone.create(cloud, freeBytes: () async => room);
      addTearDown(phone.dispose);
      final fits = zipOf('fits.zip', {'data.json': dataJson(), 'images/i1.jpg': List.filled(5000, 1)});
      final opened = await phone.export.open(fits, Directory('${phone.dir.path}/tmp1'), allowPlain: true);
      expect(File('${opened.images.path}/i1.jpg').lengthSync(), 5000);

      final tooMuch = zipOf('much.zip', {
        'data.json': dataJson(),
        'images/i1.jpg': List.filled(5000, 1),
        'videos/v1.mp4': List.filled(8000, 2),
      });
      await expectLater(phone.export.open(tooMuch, Directory('${phone.dir.path}/tmp2'), allowPlain: true),
          throwsA(isA<ExportProblem>().having((e) => e.message, 'message', '手機的空間不足，請先騰出空間再試')));

      // The phone can't tell its room: nothing more than a full phone stops it.
      final unknown = await _Phone.create(cloud, freeBytes: () async => throw StateError('no answer'));
      addTearDown(unknown.dispose);
      final all = await unknown.export.open(tooMuch, Directory('${unknown.dir.path}/tmp'), allowPlain: true);
      expect(File('${all.videos.path}/v1.mp4').lengthSync(), 8000);
    });
    test('no more entries than data.json, the files it names and a few to spare; empty ones count too', () async {
      final image = jsonEncode([
        {'insert': {DiaryBody.imageType: const ImageRef('i1', 1, 1).encode()}},
        {'insert': '\n'},
      ]);
      List<int> naming() => utf8.encode(jsonEncode({
            'format_version': ExportService.formatVersion,
            'user_name': null,
            'diaries': [
              {'id': 'd1', 'day': '$day', 'title': '一篇', 'body': image, 'created_at': 1, 'updated_at': 2},
            ],
          }));
      Map<String, List<int>> withEmpty(int n) => {
            'data.json': naming(),
            'images/i1.jpg': [1, 2, 3],
            for (var i = 0; i < n; i++) 'extra/$i': const <int>[],
          };
      final fits = zipOf('fits.zip', withEmpty(ExportService.entriesSpare));
      await b.export.open(fits, Directory('${b.dir.path}/tmp1'), allowPlain: true);
      final over = zipOf('over.zip', withEmpty(ExportService.entriesSpare + 1));
      await expectLater(b.export.open(over, Directory('${b.dir.path}/tmp2'), allowPlain: true),
          throwsA(isA<ExportProblem>().having((e) => e.message, 'message', ExportService.incomplete)));
    });

    test('a zip made by a Mac\'s Finder, with `__MACOSX/._<name>` beside every file, imports', () async {
      final ids = [for (var i = 0; i < 150; i++) 'img-$i'];
      final body = jsonEncode([
        for (final id in ids) {'insert': {DiaryBody.imageType: ImageRef(id, 1, 1).encode()}},
        {'insert': '\n'},
      ]);
      final data = utf8.encode(jsonEncode({
        'format_version': ExportService.formatVersion,
        'user_name': null,
        'diaries': [
          {'id': 'd1', 'day': '$day', 'title': '很多圖', 'body': body, 'created_at': 1, 'updated_at': 2},
        ],
      }));
      final file = zipOf('finder.zip', {
        'data.json': data,
        '__MACOSX/._data.json': [0, 5, 22, 7],
        for (final id in ids) ...{
          'images/$id.jpg': [1, 2, 3],
          '__MACOSX/images/._$id.jpg': [0, 5, 22, 7],
        },
      });
      final opened = await b.export.open(file, Directory('${b.dir.path}/tmp'), allowPlain: true);
      final result = await b.export.apply(opened.data, opened.images, opened.videos, ImportConflict.keepPhone);
      expect((result.added, result.images), (1, 150));
    });

    test('more entries than any export could have are refused before anything is taken out', () async {
      final archive = Archive()..addFile(ArchiveFile('data.json', dataJson().length, dataJson()));
      for (var i = 0; i < ExportService.entriesMost; i++) {
        archive.addFile(ArchiveFile('e/$i', 0, const <int>[]));
      }
      final file = File('${b.dir.path}/many.zip')..writeAsBytesSync(ZipEncoder().encode(archive));
      final tmp = Directory('${b.dir.path}/tmp');
      await expectLater(b.export.open(file, tmp, allowPlain: true),
          throwsA(isA<ExportProblem>().having((e) => e.message, 'message', ExportService.incomplete)));
      expect(tmp.listSync(recursive: true).whereType<File>(), isEmpty);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('an entry that comes out bigger than the zip says it is is refused', () async {
      for (final (name, bytes, says) in [
        ('images/i1.jpg', List.filled(5000, 7), 10),
        ('data.json', [...dataJson(), ...List.filled(ExportService.dataJsonMax, 0x20)], 100),
      ]) {
        final zip = zipOf('lies.zip', {if (name != 'data.json') 'data.json': dataJson(), name: bytes}).readAsBytesSync();
        // What the zip says of the entry's size, in its local header and in the central directory.
        final view = ByteData.sublistView(zip);
        final nameBytes = utf8.encode(name);
        var patched = 0;
        for (var i = 0; i + 4 <= zip.length; i++) {
          final sig = view.getUint32(i, Endian.little);
          final (sizeAt, nameLenAt, nameAt) = switch (sig) {
            0x04034b50 => (22, 26, 30),
            0x02014b50 => (24, 28, 46),
            _ => (-1, 0, 0),
          };
          if (sizeAt < 0 || i + nameAt + nameBytes.length > zip.length) continue;
          if (view.getUint16(i + nameLenAt, Endian.little) != nameBytes.length) continue;
          if (utf8.decode(zip.sublist(i + nameAt, i + nameAt + nameBytes.length), allowMalformed: true) != name) continue;
          view.setUint32(i + sizeAt, says, Endian.little);
          patched++;
        }
        expect(patched, 2, reason: name);
        final file = File('${b.dir.path}/lies-$says.zip')..writeAsBytesSync(zip);
        final tmp = Directory('${b.dir.path}/tmp-$says');
        await expectLater(b.export.open(file, tmp, allowPlain: true), throwsA(isA<ExportProblem>()), reason: name);
        final written = tmp.existsSync() ? tmp.listSync(recursive: true).whereType<File>() : <File>[];
        expect(written.every((f) => f.lengthSync() <= says), isTrue, reason: '$name: nothing past what it says');
      }
    });
  });

  test('a file goes to the save screen in pieces of 1 MiB', () async {
    final file = File('${a.dir.path}/big.zip')..writeAsBytesSync(List.filled(1024 * 1024 * 5 ~/ 2, 3));
    expect([await for (final c in ExportService.chunks(file)) c.length], [1 << 20, 1 << 20, 1 << 19]);
  });
}

/// A store where something else writes right after the import first reads a diary (once).
class _Meanwhile extends Store {
  _Meanwhile(super.db, {required super.imagesDir});

  /// Run once, right after the import has read the diary of that id, or of that day.
  Future<Object?> Function()? whenRead, whenDayRead;

  @override
  Future<Diary?> byId(String id) async {
    final found = await super.byId(id);
    final run = whenRead;
    whenRead = null;
    await run?.call();
    return found;
  }

  @override
  Future<Diary?> diaryOn(Day day) async {
    final found = await super.diaryOn(day);
    final run = whenDayRead;
    whenDayRead = null;
    await run?.call();
    return found;
  }
}
