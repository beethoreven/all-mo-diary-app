import 'dart:io';
import 'dart:ui' as ui;

import 'package:allmodiary/data/database.dart';
import 'package:allmodiary/data/store.dart';
import 'package:allmodiary/services/cache_leftovers.dart';
import 'package:allmodiary/services/image_service.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_pictures.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late Directory dir, cache;
  late Store store;
  late FakeCompress compress;
  late FlutterImageCompressPlatform phone;
  const screen = ui.Size(1080, 2400);

  setUp(() {
    dir = Directory.systemTemp.createTempSync('amd_image_');
    cache = Directory('${dir.path}/cache')..createSync();
    store = Store(AppDb(NativeDatabase.memory()), imagesDir: Directory('${dir.path}/images'));
    phone = FlutterImageCompressPlatform.instance;
    FlutterImageCompressPlatform.instance = compress = FakeCompress();
  });

  tearDown(() async {
    FlutterImageCompressPlatform.instance = phone;
    await store.db.close();
    dir.deleteSync(recursive: true);
  });

  /// Pictures the way Android's picker hands them over: a copy in a folder of its own under the cache
  /// folder for each. A width of 0 makes a file that is no picture.
  Future<List<String>> pickedCopies(List<int> widths) async => [
        for (final (i, width) in widths.indexed)
          (File('${cache.path}/3f2b8c1e-9a4d-4c7b-8e21-0d5f6a7b8c${10 + i}/IMG_0001.png')
                ..createSync(recursive: true)
                ..writeAsBytesSync(width == 0 ? [1, 2, 3] : await pngOf(width, 30)))
              .path,
      ];

  ImageService serviceFor(FakePicker picker) =>
      ImageService(store, picker: picker, leftovers: CacheLeftovers(() async => cache, () async => dir));

  List<File> waiting() => Directory('${dir.path}/work/picked').listSync(recursive: true).whereType<File>().toList();

  test('pictures are stored in the order chosen, one that fails doesn\'t stop the others, no copy stays', () async {
    final picker = FakePicker(await pickedCopies([40, 0, 50]));
    final images = serviceFor(picker);
    final picked = await images.pick();
    expect((picker.limit, picked.paths.length, picked.over), (10, 3, 0));
    // Android empties the cache folder while they wait their turn.
    cache.deleteSync(recursive: true);
    final done = <int>[];
    final added = await images.addAll(picked, screen, onDone: done.add);
    expect([for (final a in added) (a.width, a.height)], [(40, 30), (50, 30)]);
    expect([for (final a in added) store.imageFile(a.id).existsSync()], [true, true]);
    expect(done, [1, 2, 3]);
    expect(picked.summary(failed: 1), '有 1 張沒有加入，請再試一次');
    await images.discard(picked);
    expect(waiting(), isEmpty);
  });

  test('a picker that hands over more than ten: the first ten are taken, and the user is told', () async {
    final paths = await pickedCopies([for (var i = 0; i < 12; i++) 4]);
    final picked = await serviceFor(FakePicker(paths)).pick();
    expect(picked.paths, hasLength(10));
    expect(waiting(), hasLength(10));
    expect(cache.listSync(), isEmpty, reason: 'the copies of the other two are gone');
    expect(picked.summary(failed: 0), '一次最多加入 10 張，多選的 2 張沒有加入');
  });

  test('a picture that can\'t be shrunk isn\'t stored', () async {
    final images = serviceFor(FakePicker(await pickedCopies([40])));
    compress.fail = true;
    final picked = await images.pick();
    expect(await images.addAll(picked, screen), isEmpty);
    expect(await store.mediaRows(), isEmpty);
    expect(picked.summary(failed: 1), '加入圖片沒有成功，請再試一次');
  });
}
