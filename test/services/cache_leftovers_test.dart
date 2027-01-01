import 'dart:io';

import 'package:allmodiary/services/cache_leftovers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory dir, cache;
  late CacheLeftovers leftovers;
  // Folder names the way the pickers make them (java.util.UUID).
  const uuid = '3f2b8c1e-9a4d-4c7b-8e21-0d5f6a7b8c9d', uuid2 = '0a1b2c3d-4e5f-4a6b-9c8d-7e6f5a4b3c2d';

  setUp(() {
    dir = Directory.systemTemp.createTempSync('amd_leftovers_');
    cache = Directory(p.join(dir.path, 'cache'))..createSync();
    leftovers = CacheLeftovers(() async => cache, () async => dir);
  });

  tearDown(() => dir.deleteSync(recursive: true));

  /// A file at [relative] under the cache folder (or under [under]).
  File put(String relative, {Directory? under}) => File(p.joinAll([(under ?? cache).path, ...relative.split('/')]))
    ..createSync(recursive: true)
    ..writeAsBytesSync([1, 2, 3]);

  bool has(String relative) =>
      FileSystemEntity.typeSync(p.joinAll([cache.path, ...relative.split('/')])) != FileSystemEntityType.notFound;

  group('removePicked', () {
    test('a file picker copy goes, with the folders made for it', () async {
      final copy = put('file_picker/$uuid/transfer.zip');
      await leftovers.removePicked(copy.path);
      expect(has('file_picker'), isFalse);
      expect(cache.existsSync(), isTrue);
    });

    test('an image picker copy goes with its folder; the rest of the cache folder stays', () async {
      final copy = put('$uuid/IMG_0001.jpg');
      put('images/cloud.jpg');
      await leftovers.removePicked(copy.path);
      expect(has(uuid), isFalse);
      expect(has('images/cloud.jpg'), isTrue);
    });

    test('a folder that still holds another copy stays', () async {
      final copy = put('file_picker/$uuid/a.amd');
      put('file_picker/$uuid2/b.amd');
      await leftovers.removePicked(copy.path);
      expect(has('file_picker/$uuid'), isFalse);
      expect(has('file_picker/$uuid2/b.amd'), isTrue);
    });

    test('a file outside the cache folder is the user\'s own and stays', () async {
      final own = put('Download/transfer.zip', under: dir);
      await leftovers.removePicked(own.path);
      expect(own.existsSync(), isTrue);
      // Not through a path that passes by the cache folder either.
      await leftovers.removePicked(p.join(cache.path, '..', 'Download', 'transfer.zip'));
      expect(own.existsSync(), isTrue);
    });

    test('a copy is recognised whichever way its path reaches the cache folder', () async {
      // On Android the cache folder is /data/user/0/<app>/cache, where /data/user/0 is a link to
      // /data/data, and file_picker reports its copy by the resolved path.
      final link = Link(p.join(dir.path, 'user0'))..createSync(cache.path);
      final resolved = put('file_picker/$uuid/transfer.zip');
      await CacheLeftovers(() async => Directory(link.path)).removePicked(resolved.path);
      expect(resolved.existsSync(), isFalse);

      final throughLink = File(p.join(link.path, uuid2, 'IMG_0001.jpg'))..createSync(recursive: true);
      await leftovers.removePicked(throughLink.path);
      expect(has(uuid2), isFalse);
    }, skip: Platform.isWindows ? 'making a link needs a permission on Windows' : null);

    test('nothing to remove, or no cache folder to compare with, is not an error', () async {
      await leftovers.removePicked(p.join(cache.path, uuid, 'gone.jpg'));
      final copy = put('$uuid/IMG_0001.jpg');
      await CacheLeftovers(() async => Directory(p.join(dir.path, 'missing'))).removePicked(copy.path);
      await CacheLeftovers(() async => throw StateError('no cache folder')).removePicked(copy.path);
      expect(copy.existsSync(), isTrue, reason: 'not known to be inside the cache folder, so left alone');
    });
  });

  group('take', () {
    List<File> work() => Directory(p.join(dir.path, 'work')).listSync(recursive: true).whereType<File>().toList();

    test('a picker\'s copy leaves the cache folder with its name, and is removed like one', () async {
      final paths = [
        for (final id in [uuid, uuid2]) await leftovers.take(put('file_picker/$id/a.amd').path),
      ];
      expect(cache.listSync(), isEmpty);
      expect([for (final path in paths) p.basename(path)], ['a.amd', 'a.amd']);
      expect(File(paths.first).readAsBytesSync(), [1, 2, 3]);
      for (final path in paths) {
        await leftovers.removePicked(path);
      }
      expect(work(), isEmpty);
    });

    test('the user\'s own file stays where it is, and so does one that can\'t be moved', () async {
      final own = put('Download/transfer.zip', under: dir);
      expect(await leftovers.take(own.path), own.path);
      expect(own.existsSync(), isTrue);
      final copy = put('$uuid/IMG_0001.jpg');
      expect(await CacheLeftovers(() async => cache, () async => throw StateError('no folder')).take(copy.path), copy.path);
      expect(copy.existsSync(), isTrue);
      final gone = p.join(cache.path, uuid, 'gone.jpg');
      expect(await leftovers.take(gone), gone);
    });
  });

  group('sweep', () {
    test('what earlier runs left goes: the pickers\' copies, a save cut off and the transfer scratch folder; the rest stays',
        () async {
      put('file_picker/$uuid/old.amd');
      put('$uuid/IMG_0001.jpg');
      put('${uuid2.toUpperCase()}/IMG_0002.heic');
      put('${CacheLeftovers.transferFolder}/run1/import.zip');
      put('${CacheLeftovers.transferFolder}/run1/images/i1.jpg');
      put('file_picker_save/save123.tmp'); // an unencrypted export saved over a file, cut off
      // Downloads of cloud-only pictures and videos (Store.cachedMediaFile), and anything else.
      put('work/picked/$uuid/a.amd', under: dir);
      put('work/${CacheLeftovers.transferFolder}/run1/import.zip', under: dir);
      final arriving = put('work/download/cloud.mp4.part', under: dir); // Store.dropAbandonedDownloads
      put('images/cloud.jpg');
      put('videos/cloud.mp4');
      put('not-a-picker-folder/file');
      put('$uuid.jpg'); // a file, not a picker's folder

      await leftovers.sweep();

      expect([for (final e in cache.listSync()) p.basename(e.path)]..sort(),
          ['$uuid.jpg', 'images', 'not-a-picker-folder', 'videos']);
      expect(has('images/cloud.jpg'), isTrue);
      expect(has('videos/cloud.mp4'), isTrue);
      expect(Directory(p.join(dir.path, 'work')).listSync(recursive: true).whereType<File>().map((f) => f.path), [arriving.path]);
    });

    test('no cache folder, or no way to find it, is not an error', () async {
      await CacheLeftovers(() async => Directory(p.join(dir.path, 'missing'))).sweep();
      await CacheLeftovers(() async => throw StateError('no cache folder')).sweep();
    });
  });
}
