import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:allmodiary/core/time.dart';
import 'package:allmodiary/data/database.dart';
import 'package:allmodiary/data/store.dart';
import 'package:allmodiary/domain/diary.dart';
import 'package:allmodiary/domain/mood.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// A phone where nothing can be moved out of the cache folder.
base class _NothingMovesOut extends IOOverrides {
  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path.contains('_cache/') ? _CannotMove(file) : file;
  }
}

class _CannotMove extends Fake implements File {
  _CannotMove(this._file);

  final File _file;

  @override
  Future<bool> exists() => _file.exists();

  @override
  Future<File> copy(String newPath) => _file.copy(newPath);

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) => _file.delete(recursive: recursive);

  @override
  Future<File> rename(String newPath) async =>
      throw FileSystemException('Cannot rename file', _file.path, const OSError('Cross-device link', 18));
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late Store store;
  late Directory images;

  setUp(() {
    images = Directory.systemTemp.createTempSync('amd_images_');
    store = Store(AppDb(NativeDatabase.memory()), imagesDir: images);
  });

  tearDown(() async {
    await store.db.close();
    images.deleteSync(recursive: true);
  });

  const nov10 = Day(2026, 11, 10);
  const nov11 = Day(2026, 11, 11);

  DiaryInput input(Day day, String title, {String? id, String body = DiaryBody.empty}) =>
      DiaryInput(id: id, day: day, title: title, body: body);

  test('a setting set to what it is already isn\'t written again: nothing watching starts over', () async {
    final seen = <Map<String, String>>[];
    final watching = store.watchSettings().listen(seen.add);
    await pumpEventQueue();
    await store.setSetting('k', 'v');
    await pumpEventQueue();
    final after = seen.length;
    await store.setSetting('k', 'v');
    await store.setSetting('missing', null);
    await pumpEventQueue();
    expect(seen.length, after);
    await store.setSetting('k', 'w');
    await pumpEventQueue();
    expect(seen.last, {'k': 'w'});
    await watching.cancel();
  });

  test('saves a diary and finds it by day', () async {
    final d = await store.save(input(nov10, '  第一天  '));
    expect(d.title, '第一天');
    expect((await store.diaryOn(nov10))!.id, d.id);
  });

  test('one diary per day', () async {
    await store.save(input(nov10, 'A'));
    expect(() => store.save(input(nov10, 'B')), throwsA(isA<InputProblem>()));
  });

  test('moving a diary onto a day that has one is refused', () async {
    await store.save(input(nov10, 'A'));
    final b = await store.save(input(nov11, 'B'));
    expect(() => store.save(input(nov10, 'B', id: b.id)), throwsA(isA<InputProblem>()));
  });

  test('title is required and at most 20 characters', () async {
    expect(() => store.save(input(nov10, '   ')), throwsA(isA<InputProblem>()));
    expect(() => store.save(input(nov10, '一' * 21)), throwsA(isA<InputProblem>()));
    await store.save(input(nov10, '一' * 20));
  });

  test('deleting frees the day and leaves a tombstone', () async {
    final a = await store.save(input(nov10, 'A'));
    await store.delete(a.id);
    expect(await store.diaryOn(nov10), isNull);
    await store.save(input(nov10, 'again'));
    final rows = await store.db.select(store.db.diaries).get();
    expect(rows.where((r) => r.deleted), hasLength(1));
  });

  test('saving drops the draft', () async {
    final key = Store.newDraftKey(nov10);
    await store.saveDraft(key: key, day: nov10, title: 't', body: DiaryBody.empty);
    expect(await store.draft(key), isNotNull);
    await store.save(input(nov10, 't'), draftKey: key);
    expect(await store.draft(key), isNull);
  });

  test('month and prefix queries are oldest first', () async {
    await store.save(input(nov11, 'B'));
    await store.save(input(nov10, 'A'));
    await store.save(input(const Day(2026, 12, 1), 'C'));
    final month = await store.watchMonth(2026, 11).first;
    expect(month.map((d) => d.title), ['A', 'B']);
    final year = await store.watchPrefix('2026-').first;
    expect(year.map((d) => d.title), ['A', 'B', 'C']);
  });

  test('image cleanup keeps referenced and fresh files, deletes old orphans', () async {
    File img(String id, {bool old = true}) {
      final f = store.imageFile(id)..writeAsBytesSync([1, 2, 3]);
      if (old) f.setLastModifiedSync(DateTime.now().subtract(const Duration(hours: 1)));
      return f;
    }

    final kept = img('kept');
    final orphan = img('orphan');
    final fresh = img('fresh', old: false);
    final inDraft = img('draft');
    final body = '[{"insert":{"diary_image":"${const ImageRef('kept', 1, 1).encode().replaceAll('"', r'\"')}"}},{"insert":"\\n"}]';
    final draftBody = body.replaceAll('kept', 'draft');
    await store.saveDraft(key: 'new:2026-11-12', day: const Day(2026, 11, 12), title: '', body: draftBody);
    // Saving runs the cleanup too.
    await store.save(input(nov10, 'with image', body: body));
    expect(kept.existsSync(), isTrue);
    expect(inDraft.existsSync(), isTrue);
    expect(fresh.existsSync(), isTrue);
    expect(orphan.existsSync(), isFalse);
  });

  test('video cleanup: a used video and its cover stay, an unused video goes, a half-made one is left alone', () async {
    final old = DateTime.now().subtract(const Duration(hours: 2));
    File aged(File f, {DateTime? at}) {
      f.parent.createSync(recursive: true);
      f.writeAsBytesSync([1, 2, 3]);
      f.setLastModifiedSync(at ?? old);
      return f;
    }

    final used = aged(store.videoFile('v-used')), cover = aged(store.imageFile('c-used'));
    final orphan = aged(store.videoFile('v-orphan'));
    final working = aged(File('${store.videoFile('v-new').path}.part'), at: DateTime.now());
    final abandoned = aged(File('${store.videoFile('v-dead').path}.part'));
    await store.addVideo('v-used');
    await store.addVideo('v-orphan');
    const ref = VideoRef(id: 'v-used', coverId: 'c-used', width: 10, height: 10, durationMs: 1000);
    final body = jsonEncode([
      {'insert': {DiaryBody.videoType: ref.encode()}},
      {'insert': '\n'},
    ]);
    final d = await store.save(input(nov10, 'with video', body: body));
    expect(used.existsSync(), isTrue);
    expect(cover.existsSync(), isTrue);
    expect(orphan.existsSync(), isFalse);
    expect(await store.mediaRow('v-orphan'), isNull);
    expect(working.existsSync(), isTrue, reason: 'a video being shrunk right now');
    expect(abandoned.existsSync(), isFalse, reason: 'left by an app closed while shrinking');

    await store.delete(d.id);
    expect(used.existsSync(), isFalse);
    expect(cover.existsSync(), isFalse);
    expect(await store.counts(), containsPair('videos', 0));
  });

  String bodyWith(String imageId) => jsonEncode([
        {'insert': {DiaryBody.imageType: ImageRef(imageId, 1, 1).encode()}},
        {'insert': '\n'},
      ]);

  File oldImage(String id) => store.imageFile(id)
    ..writeAsBytesSync([1, 2, 3])
    ..setLastModifiedSync(DateTime.now().subtract(const Duration(hours: 1)));

  // An import, and bringing images back from the cloud, write `<name>.part` and then rename it.
  test('files that get their final name while a diary is being saved don\'t make the save fail', () async {
    var done = false;
    Future<void> import(int n) async {
      final whole = store.imageFile('in$n'), part = File('${whole.path}.part');
      await part.writeAsBytes([1]);
      while (!done) {
        await part.rename(whole.path);
        await whole.rename(part.path);
      }
    }

    final imports = [for (var n = 0; n < 4; n++) import(n)];
    for (var i = 0; i < 100; i++) {
      await store.save(input(nov10.addDays(i), '$i'));
      final orphan = oldImage('orphan$i');
      await store.cleanupMedia();
      expect(orphan.existsSync(), isFalse, reason: 'the clean-up goes on to the other files');
    }
    done = true;
    await Future.wait(imports);
    expect(await store.counts(), containsPair('diaries', 100));
  });

  test('a saved diary is saved, whatever becomes of the clean-up after it', () async {
    await store.db.customStatement('ALTER TABLE media RENAME TO media_elsewhere');
    final d = await store.save(input(nov10, 'A'));
    expect((await store.diaryOn(nov10))!.id, d.id);
    await store.delete(d.id);
    expect(await store.diaryOn(nov10), isNull);
    await store.db.customStatement('ALTER TABLE media_elsewhere RENAME TO media');
  });

  test('what is in use is read as of one moment: a diary being saved is in it, or its draft', () async {
    final key = Store.newDraftKey(nov10);
    await store.saveDraft(key: key, day: nov10, title: 't', body: bodyWith('i'));
    final (used, inUse, _) = await (
      store.usedMediaIds(),
      store.mediaInUse(),
      store.save(input(nov10, 't', body: bodyWith('i')), draftKey: key),
    ).wait;
    expect({...used.diaries, ...used.drafts}, {'i'});
    expect(inUse.keys, ['i']);
  });

  test('an image put back into a draft while the clean-up is on its way stays', () async {
    final f = oldImage('back');
    final cleaning = store.cleanupMedia();
    await store.saveDraft(key: 'new:$nov10', day: nov10, title: '', body: bodyWith('back'));
    await cleaning;
    expect(f.existsSync(), isTrue);
  });

  test('an upload that ends while the clean-up is on its way keeps its row: the sync deletes the cloud copy', () async {
    // Many, so that the clean-up is still at it when the uploads end.
    for (var i = 0; i < 40; i++) {
      oldImage('up$i');
      await store.addImage('up$i');
    }
    final cleaning = store.cleanupMedia();
    final kept = <String>{};
    for (var i = 39; i >= 0; i--) {
      if (await store.setMediaCloud('up$i', fileId: 'f$i', md5: null)) kept.add('up$i');
    }
    await cleaning;
    final rows = await store.mediaRows();
    expect({for (final r in rows) r.id}, kept);
    expect(rows.where((r) => r.hasLocal), isEmpty);
    expect(images.listSync(), isEmpty);
  });

  test('images an import puts into a diary while the clean-up is on its way stay', () async {
    for (var i = 0; i < 300; i++) {
      oldImage('orphan$i');
    }
    for (var i = 0; i < 30; i++) {
      store.imageFile('in$i').writeAsBytesSync([1]); // just copied, in no diary yet
    }
    final cleaning = store.cleanupMedia();
    while (images.listSync().length == 330) {
      await Future<void>.delayed(Duration.zero); // until it knows what is in use and begins to delete
    }
    for (var i = 0; i < 30; i++) {
      await store.markUnseen('in$i', MediaKind.image); // the diary is stored now
    }
    await cleaning;
    expect(images.listSync(), hasLength(30));
  });

  test('giving up the phone\'s own file: one just added is moved to the cache, an old one goes', () async {
    final fresh = store.imageFile('fresh')..writeAsBytesSync([1, 2, 3]);
    final old = oldImage('old')..setLastModifiedSync(DateTime.now().subtract(const Duration(days: 8)));
    final added = DateTime.now().subtract(const Duration(days: 3));
    fresh.setLastModifiedSync(added);
    for (final id in ['fresh', 'old']) {
      await store.addImage(id);
      await store.giveUpOwn(id, MediaKind.image);
      expect((await store.mediaRow(id))!.hasLocal, isFalse);
    }
    expect((fresh.existsSync(), old.existsSync()), (false, false));
    expect(store.cachedImageFile('old').existsSync(), isFalse);
    expect(store.cachedImageFile('fresh').readAsBytesSync(), [1, 2, 3]);
    expect(store.cachedImageFile('fresh').lastModifiedSync().difference(added).inMinutes, 0,
        reason: 'its 7 days go on, they don\'t start again');
  });

  test('a file that can\'t be moved to the cache folder just goes: the cloud has it', () async {
    final own = store.imageFile('x')..writeAsBytesSync([1]);
    await store.addImage('x');
    // Something in the way of the folder.
    File(store.cachedImageFile('x').parent.path).writeAsBytesSync([0]);
    await store.giveUpOwn('x', MediaKind.image);
    expect(own.existsSync(), isFalse);
    expect((await store.mediaRow('x'))!.hasLocal, isFalse);
    File(store.cachedImageFile('x').parent.path).deleteSync();
  });

  test('a download that can\'t be moved out of the cache folder is copied, and doesn\'t stay there', () async {
    final cached = store.cachedImageFile('c')
      ..createSync(recursive: true)
      ..writeAsBytesSync([1, 2, 3]);
    expect(
        await IOOverrides.runWithIOOverrides(
            () => store.takeFromCache('c', MediaKind.image, move: true), _NothingMovesOut()),
        isTrue);
    expect(store.imageFile('c').readAsBytesSync(), [1, 2, 3]);
    expect((await store.mediaRow('c'))!.hasLocal, isTrue);
    expect(cached.existsSync(), isFalse);
    expect(images.listSync(), hasLength(1), reason: 'no half copy either');
  });

  test('deleting a diary removes its images (once old enough)', () async {
    final f = store.imageFile('x')..writeAsBytesSync([1]);
    f.setLastModifiedSync(DateTime.now().subtract(const Duration(hours: 1)));
    final body = '[{"insert":{"diary_image":"${const ImageRef('x', 1, 1).encode().replaceAll('"', r'\"')}"}},{"insert":"\\n"}]';
    final d = await store.save(input(nov10, 'img', body: body));
    expect(f.existsSync(), isTrue);
    await store.delete(d.id);
    expect(f.existsSync(), isFalse);
  });

  test('the mood is saved, changed, taken away, and kept in drafts; a tombstone keeps none', () async {
    final d = await store.save(DiaryInput(day: nov10, title: 'A', body: DiaryBody.empty, mood: Mood.happy));
    expect(d.mood, Mood.happy);
    expect((await store.diaryOn(nov10))!.mood, Mood.happy);
    expect((await store.save(DiaryInput(id: d.id, day: nov10, title: 'A', body: DiaryBody.empty, mood: Mood.upset))).mood,
        Mood.upset);
    expect((await store.save(DiaryInput(id: d.id, day: nov10, title: 'A', body: DiaryBody.empty))).mood, isNull);
    expect((await store.save(input(nov11, 'B'))).mood, isNull, reason: 'no mood unless one is chosen');

    final key = Store.editDraftKey(d.id);
    await store.saveDraft(key: key, diaryId: d.id, day: nov10, title: 'A', body: DiaryBody.empty, mood: Mood.gloomy);
    expect(Mood.tryParse((await store.draft(key))!.mood), Mood.gloomy);

    await store.save(DiaryInput(id: d.id, day: nov10, title: 'A', body: DiaryBody.empty, mood: Mood.calm));
    await store.delete(d.id);
    final row = (await store.allDiaryRows()).singleWhere((r) => r.id == d.id);
    expect(row.mood, isNull);
  });
}
