import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:allmodiary/core/time.dart';
import 'package:allmodiary/data/database.dart';
import 'package:allmodiary/data/store.dart';
import 'package:allmodiary/domain/diary.dart';
import 'package:allmodiary/domain/mood.dart';
import 'package:allmodiary/services/auth_service.dart';
import 'package:allmodiary/services/drive_store.dart';
import 'package:allmodiary/services/sync_engine.dart';
import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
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

/// One simulated phone: its own database and folders, the shared fake cloud, a signed-in account.
class _Phone {
  _Phone._(this.store, this.sync, this.dir);

  final Store store;
  final SyncEngine sync;
  final Directory dir;

  static Future<_Phone> create(FakeCloud cloud, {String sub = 'u1'}) async {
    final dir = Directory.systemTemp.createTempSync('amd_sync_');
    final store = Store(AppDb(NativeDatabase.memory()),
        imagesDir: Directory('${dir.path}/images'), cacheDir: Directory('${dir.path}/cache'));
    final storage = _MemoryStorage()
      ..values['auth_user'] = jsonEncode({'sub': sub, 'email': '$sub@example.com', 'name': null, 'photo': null});
    final auth = AuthService(storage);
    await auth.init();
    return _Phone._(
        store, SyncEngine(store: store, auth: auth, cloud: ({required interactive}) => cloud, onWifi: () async => onWifi), dir);
  }

  Future<void> dispose() async {
    await store.db.close();
    dir.deleteSync(recursive: true);
  }
}

/// Whether the phones in these tests are on Wi‑Fi.
var onWifi = true;

String bodyWithImage(String id) =>
    jsonEncode([
      {'insert': '有圖\n'},
      {'insert': {DiaryBody.imageType: ImageRef(id, 10, 10).encode()}},
      {'insert': '\n'},
    ]);

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late FakeCloud cloud;
  late _Phone a, b;
  const day = Day(2026, 11, 11);

  setUp(() async {
    GoogleSignInPlatform.instance = FakeGoogle();
    onWifi = true;
    cloud = FakeCloud();
    a = await _Phone.create(cloud);
    b = await _Phone.create(cloud);
  });

  tearDown(() async {
    await a.dispose();
    await b.dispose();
  });

  test('a diary written on one phone reaches the other, edits and deletions follow', () async {
    final d = await a.store.save(DiaryInput(day: day, title: '第一篇', body: DiaryBody.empty));
    await a.sync.setDiariesOn(true);
    expect(a.sync.state, SyncState.ok);
    expect(cloud.files.values.where((f) => f.name.startsWith('amd_diary_')), hasLength(1));

    await b.sync.setDiariesOn(true);
    expect((await b.store.diaryOn(day))!.title, '第一篇');

    await b.store.save(DiaryInput(id: d.id, day: day, title: '改過了', body: DiaryBody.empty));
    await b.sync.syncNow();
    await a.sync.syncNow();
    expect((await a.store.diaryOn(day))!.title, '改過了');

    await a.store.delete(d.id);
    await a.sync.syncNow();
    await b.sync.syncNow();
    expect(await b.store.diaryOn(day), isNull, reason: 'a deletion is a tombstone, so it reaches the other phone');
    final tombstone = utf8.decode(cloud.files.values.singleWhere((f) => f.name.startsWith('amd_diary_')).bytes);
    expect(tombstone, isNot(contains('改過了')), reason: 'the copy left in Drive keeps no title or text');
  });

  test('the mood syncs, and so does taking it away', () async {
    final d = await a.store.save(DiaryInput(day: day, title: '心情', body: DiaryBody.empty, mood: Mood.angry));
    await a.sync.setDiariesOn(true);
    final json = jsonDecode(utf8.decode(cloud.files.values.singleWhere((f) => f.name.startsWith('amd_diary_')).bytes));
    expect((json['v'], json['mood']), (1, 'angry'), reason: 'same format version, so older apps still read it');
    await b.sync.setDiariesOn(true);
    expect((await b.store.diaryOn(day))!.mood, Mood.angry);

    await b.store.save(DiaryInput(id: d.id, day: day, title: '心情', body: DiaryBody.empty));
    await b.sync.syncNow();
    await a.sync.syncNow();
    expect((await a.store.diaryOn(day))!.mood, isNull);
    final again = jsonDecode(utf8.decode(cloud.files.values.singleWhere((f) => f.name.startsWith('amd_diary_')).bytes));
    expect((again as Map).containsKey('mood'), isFalse);
  });

  test('after the upgrade, moods an older app dropped come down once; changes here are kept', () async {
    final d1 = await a.store.save(DiaryInput(day: day, title: '開心的', body: DiaryBody.empty, mood: Mood.happy));
    final d2 = await a.store.save(DiaryInput(day: day.addDays(1), title: '緊張的', body: DiaryBody.empty, mood: Mood.nervous));
    await a.sync.setDiariesOn(true);
    await b.sync.setDiariesOn(true);
    // What the older app on b did: it stored both diaries without the mood, as new as the cloud copy.
    for (final r in await b.store.allDiaryRows()) {
      await b.store.applyRemote(r.copyWith(mood: const Value(null)));
    }
    await b.sync.syncNow();
    expect((await b.store.byId(d1.id))!.mood, isNull, reason: 'without the upgrade, nothing comes down again');

    await b.store.save(DiaryInput(id: d2.id, day: d2.day, title: '在 b 改過', body: DiaryBody.empty));
    await b.store.setSetting(SyncKeys.refetchDiaries, '1'); // what the database upgrade sets
    await b.sync.syncNow();
    expect((await b.store.byId(d1.id))!.mood, Mood.happy);
    expect((await b.store.byId(d2.id))!.title, '在 b 改過', reason: 'a diary changed here is not replaced');
    expect(await b.store.getSetting(SyncKeys.refetchDiaries), isNull, reason: 'only once');
  });

  test('the user name syncs, newer wins', () async {
    await a.store.setSetting(Keys.userName, '小明');
    await a.store.setSetting(SyncKeys.profileUpdatedAt, '${TimeRules.nowMs()}');
    await a.sync.setDiariesOn(true);
    await b.sync.setDiariesOn(true);
    expect(await b.store.getSetting(Keys.userName), '小明');
  });

  test('offline: the sync fails with a message and nothing on the phone is lost', () async {
    await a.store.save(DiaryInput(day: day, title: '離線', body: DiaryBody.empty));
    await a.sync.setDiariesOn(true);
    cloud.offline = true;
    await a.store.save(DiaryInput(day: day.addDays(1), title: '第二篇', body: DiaryBody.empty));
    await a.sync.syncNow();
    expect(a.sync.state, SyncState.error);
    expect(a.sync.lastError, isNotNull);
    expect((await a.store.diaryOn(day.addDays(1)))!.title, '第二篇');
    cloud.offline = false;
    await a.sync.syncNow();
    expect(cloud.files.values.where((f) => f.name.startsWith('amd_diary_')), hasLength(2));
  });

  Future<String> addImage(_Phone p) async {
    final id = Store.newId();
    final f = p.store.imageFile(id);
    await f.parent.create(recursive: true);
    await f.writeAsBytes(List.generate(2000, (i) => i % 251));
    await p.store.addImage(id);
    return id;
  }

  test('images go to the cloud, the phone copy is freed after the MD5 matches, another phone downloads it', () async {
    final id = await addImage(a);
    await a.store.save(DiaryInput(day: day, title: '圖', body: bodyWithImage(id)));
    await a.sync.setDiariesOn(true);
    await a.sync.setMediaOn(true);
    expect(cloud.files.values.where((f) => f.name == '$id.jpg'), hasLength(1));
    expect(await a.store.imageFile(id).exists(), isFalse, reason: 'freed on the phone');
    expect((await a.store.mediaRow(id))!.hasLocal, isFalse);
    expect(await a.sync.resolveImage(id), isNotNull, reason: 'still shows (cached copy)');

    await b.sync.setDiariesOn(true);
    final shown = await b.sync.resolveImage(id);
    expect(shown, isNotNull);
    expect(await shown!.readAsBytes(), List.generate(2000, (i) => i % 251));
  });

  test('with「只在 Wi‑Fi 上傳圖片與影片」on, images stay on the phone on mobile data and go up on Wi‑Fi', () async {
    final id = await addImage(a);
    await a.store.save(DiaryInput(day: day, title: '圖', body: bodyWithImage(id)));
    onWifi = false;
    await a.sync.setDiariesOn(true);
    await a.sync.setMediaOn(true);
    expect(cloud.files.values.where((f) => f.name == '$id.jpg'), hasLength(1), reason: 'off unless turned on');

    final later = await addImage(a);
    await a.store.save(DiaryInput(day: day.addDays(1), title: '圖二', body: bodyWithImage(later)));
    await a.store.setSetting(SyncKeys.mediaWifiOnly, '1');
    await a.sync.syncNow();
    expect(a.sync.state, SyncState.ok);
    expect(a.sync.heldForWifi, 1);
    expect(cloud.files.values.where((f) => f.name == '$later.jpg'), isEmpty);
    expect(await a.store.imageFile(later).exists(), isTrue, reason: 'still on the phone');
    expect(cloud.files.values.where((f) => f.name.startsWith('amd_diary_')), hasLength(2), reason: 'diaries still sync');

    onWifi = true;
    await a.sync.syncNow();
    expect(a.sync.heldForWifi, 0);
    expect(cloud.files.values.where((f) => f.name == '$later.jpg'), hasLength(1));
    expect(await a.store.imageFile(later).exists(), isFalse);
  });

  group('many images', () {
    Future<List<String>> tenImages() async {
      final ids = <String>[];
      for (var i = 0; i < 10; i++) {
        ids.add(await addImage(a));
        await a.store.save(DiaryInput(day: day.addDays(i), title: '圖 $i', body: bodyWithImage(ids.last)));
      }
      return ids;
    }

    test('go up several at a time, and each is freed on the phone only once it is in the cloud', () async {
      final ids = await tenImages();
      // The first uploads wait for each other: they only go on once as many are under way as may
      // be at the same time.
      final together = Completer<void>();
      var arrived = 0;
      cloud.beforeUpload = (_) {
        if (++arrived == SyncEngine.imageUploadsAtOnce) together.complete();
        return together.future.timeout(const Duration(seconds: 10));
      };
      await a.sync.setDiariesOn(true);
      await a.sync.setMediaOn(true);
      expect(a.sync.state, SyncState.ok);
      expect(cloud.mostUploadsAtOnce, SyncEngine.imageUploadsAtOnce);
      for (final id in ids) {
        expect(cloud.files.values.where((f) => f.name == '$id.jpg'), hasLength(1));
        expect(await a.store.imageFile(id).exists(), isFalse);
      }
    });

    test('one upload failing stops the pass without losing an image; the next pass sends the rest once', () async {
      final ids = await tenImages();
      var started = 0;
      cloud.beforeUpload = (_) async {
        final nth = ++started;
        await Future<void>.delayed(const Duration(milliseconds: 5));
        if (nth == 3) throw const CloudError('network', '連不上');
      };
      await a.sync.setDiariesOn(true);
      await a.sync.setMediaOn(true);
      expect(a.sync.state, SyncState.error);
      expect(started, lessThan(ids.length), reason: 'nothing new starts after a failure');
      final sent = cloud.files.values.where((f) => f.name.endsWith('.jpg')).length;
      expect(sent, greaterThan(0), reason: 'the uploads under way when one failed still finish');
      for (final id in ids) {
        final inCloud = cloud.files.values.any((f) => f.name == '$id.jpg');
        expect(await a.store.imageFile(id).exists(), !inCloud, reason: 'on the phone until it is in the cloud');
      }

      cloud.beforeUpload = null;
      await a.sync.syncNow();
      expect(a.sync.state, SyncState.ok);
      for (final id in ids) {
        expect(cloud.files.values.where((f) => f.name == '$id.jpg'), hasLength(1));
        expect(await a.store.imageFile(id).exists(), isFalse);
      }
    });
  });

  test('an image is shown from the cloud only while it can be fetched; offline it is null, not a hang', () async {
    final id = await addImage(a);
    await a.store.save(DiaryInput(day: day, title: '圖', body: bodyWithImage(id)));
    await a.sync.setDiariesOn(true);
    await a.sync.setMediaOn(true);
    await b.sync.setDiariesOn(true);
    cloud.offline = true;
    expect(await b.sync.resolveImage(id), isNull);
    cloud.offline = false;
    expect(await b.sync.resolveImage(id), isNotNull);
  });

  test('turning images off brings every image back to the phone first', () async {
    final id = await addImage(a);
    await a.store.save(DiaryInput(day: day, title: '圖', body: bodyWithImage(id)));
    await a.sync.setDiariesOn(true);
    await a.sync.setMediaOn(true);
    await a.store.cachedImageFile(id).delete();
    await a.sync.setMediaOn(false);
    expect(await a.store.imageFile(id).exists(), isTrue);
    expect((await a.store.mediaRow(id))!.hasLocal, isTrue);
    expect(await a.sync.mediaOn, isFalse);
  });

  test('a sync pass started while turning images off waits, so no image ends up only in the cloud', () async {
    final first = await addImage(a), second = await addImage(a);
    await a.store.save(DiaryInput(day: day, title: '一', body: bodyWithImage(first)));
    await a.store.save(DiaryInput(day: day.addDays(1), title: '二', body: bodyWithImage(second)));
    await a.sync.setDiariesOn(true);
    await a.sync.setMediaOn(true);
    for (final id in [first, second]) {
      await a.store.cachedImageFile(id).delete(); // so turning off has to download them
    }
    final gate = Completer<void>();
    var downloads = 0;
    cloud.beforeDownload = (_) async {
      if (++downloads == 2) await gate.future; // hold the second download open
    };
    final off = a.sync.setMediaOn(false);
    while (downloads < 2) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    // One image is back on the phone, the other still downloading: now a pass starts (returning to
    // the app, the retry timer, saving a diary). It must not free the image just brought back.
    await a.sync.syncNow();
    gate.complete();
    await off;
    while (a.sync.state == SyncState.running) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(await a.sync.mediaOn, isFalse);
    for (final id in [first, second]) {
      expect(await a.store.imageFile(id).exists(), isTrue, reason: 'image $id must be on the phone');
      expect((await a.store.mediaRow(id))!.hasLocal, isTrue);
    }
  });

  test('turning images off with a download that breaks part-way leaves no half file on the phone', () async {
    final id = await addImage(a);
    await a.store.save(DiaryInput(day: day, title: '圖', body: bodyWithImage(id)));
    await a.sync.setDiariesOn(true);
    await a.sync.setMediaOn(true);
    await a.store.cachedImageFile(id).delete();
    cloud.failDownloadsHalfway = true;
    await expectLater(a.sync.setMediaOn(false), throwsA(isA<CloudError>()));
    expect(await a.store.imageFile(id).exists(), isFalse,
        reason: 'a half file at the real path would be shown and exported instead of the cloud copy');
    expect(await a.sync.mediaOn, isTrue, reason: 'stays on until every image is back');
    cloud.failDownloadsHalfway = false;
    await a.sync.setMediaOn(false);
    expect(await a.store.imageFile(id).readAsBytes(), List.generate(2000, (i) => i % 251));
  });

  test('showing a diary whose image is not in the cloud never creates folders in Drive', () async {
    final id = await addImage(a); // images stay on phone A only (images switch off)
    await a.store.save(DiaryInput(day: day, title: '圖', body: bodyWithImage(id)));
    await a.sync.setDiariesOn(true);
    await b.sync.setDiariesOn(true);
    expect(await b.sync.resolveImage(id), isNull);
    expect(cloud.folders, isEmpty);
  });

  test('an image no diary uses any more is removed from the cloud', () async {
    final id = await addImage(a);
    final d = await a.store.save(DiaryInput(day: day, title: '圖', body: bodyWithImage(id)));
    await a.sync.setDiariesOn(true);
    await a.sync.setMediaOn(true);
    await a.store.save(DiaryInput(id: d.id, day: day, title: '圖拿掉了', body: DiaryBody.empty));
    await a.sync.syncNow();
    expect(cloud.files.values.where((f) => f.name == '$id.jpg'), isEmpty);
    expect(await a.store.mediaRow(id), isNull);
  });

  /// A video with its cover on phone [p]; returns the body that embeds it.
  Future<({VideoRef ref, String body})> addVideo(_Phone p) async {
    final ref = VideoRef(id: Store.newId(), coverId: Store.newId(), width: 10, height: 10, durationMs: 4000);
    final video = p.store.videoFile(ref.id), cover = p.store.imageFile(ref.coverId);
    await video.parent.create(recursive: true);
    await cover.parent.create(recursive: true);
    await video.writeAsBytes(List.generate(70000, (i) => i % 253));
    await cover.writeAsBytes(List.generate(900, (i) => i % 247));
    await p.store.addVideo(ref.id);
    await p.store.addImage(ref.coverId);
    final body = jsonEncode([
      {'insert': '有影片\n'},
      {'insert': {DiaryBody.videoType: ref.encode()}},
      {'insert': '\n'},
    ]);
    return (ref: ref, body: body);
  }

  bool inFolder(String name, List<String> folder) =>
      cloud.files.values.any((f) => f.name == name && f.folder == 'folder:${folder.join('/')}');

  test('a video goes to 「全心日記/影片」, its cover to 「全心日記/圖片」; both are freed on the phone and play elsewhere', () async {
    final v = await addVideo(a);
    await a.store.save(DiaryInput(day: day, title: '影片', body: v.body));
    await a.sync.setDiariesOn(true);
    await a.sync.setMediaOn(true);
    expect(inFolder('${v.ref.id}.mp4', SyncEngine.videoFolder), isTrue);
    expect(inFolder('${v.ref.coverId}.jpg', SyncEngine.imageFolder), isTrue);
    expect(await a.store.videoFile(v.ref.id).exists(), isFalse, reason: 'freed on the phone');
    expect(await a.store.imageFile(v.ref.coverId).exists(), isFalse);
    expect((await a.store.mediaRow(v.ref.id))!.hasLocal, isFalse);
    expect(await a.sync.resolveVideo(v.ref.id), isNotNull, reason: 'still plays (cached copy)');

    await b.sync.setDiariesOn(true);
    // Showing the diary only needs the cover.
    expect(await b.sync.resolveImage(v.ref.coverId), isNotNull);
    expect(await b.store.cachedVideoFile(v.ref.id).exists(), isFalse, reason: 'not downloaded until it is played');
    final seen = <double?>[];
    final progress = b.sync.videoProgress(v.ref.id);
    progress.addListener(() => seen.add(progress.value));
    final played = await b.sync.resolveVideo(v.ref.id);
    expect(await played!.readAsBytes(), List.generate(70000, (i) => i % 253));
    expect(seen, contains(1.0));
    expect(progress.value, isNull, reason: 'nothing to tell once the download is over');
  });

  test('a user without videos gets no 「全心日記/影片」 folder', () async {
    final id = await addImage(a);
    await a.store.save(DiaryInput(day: day, title: '圖', body: bodyWithImage(id)));
    await a.sync.setDiariesOn(true);
    await a.sync.setMediaOn(true);
    expect(cloud.folders, {'folder:全心日記/圖片'});
  });

  test('an upload damaged on the way is thrown away and the phone copy is kept', () async {
    final v = await addVideo(a);
    await a.store.save(DiaryInput(day: day, title: '影片', body: v.body));
    await a.sync.setDiariesOn(true);
    cloud.corruptUploads = true;
    await a.sync.setMediaOn(true);
    expect(cloud.files.values.where((f) => f.name == '${v.ref.id}.mp4'), isEmpty);
    expect(await a.store.videoFile(v.ref.id).exists(), isTrue);
    expect((await a.store.mediaRow(v.ref.id))!.cloudFileId, isNull);
    cloud.corruptUploads = false;
    await a.sync.syncNow();
    expect(cloud.files.values.where((f) => f.name == '${v.ref.id}.mp4'), hasLength(1));
    expect(await a.store.videoFile(v.ref.id).exists(), isFalse);
  });

  test('turning the switch off brings videos back to the phone too', () async {
    final v = await addVideo(a);
    await a.store.save(DiaryInput(day: day, title: '影片', body: v.body));
    await a.sync.setDiariesOn(true);
    await a.sync.setMediaOn(true);
    await a.store.cachedVideoFile(v.ref.id).delete();
    await a.store.cachedImageFile(v.ref.coverId).delete();
    await a.sync.setMediaOn(false);
    expect(await a.store.videoFile(v.ref.id).readAsBytes(), List.generate(70000, (i) => i % 253));
    expect(await a.store.imageFile(v.ref.coverId).exists(), isTrue);
    expect(await a.sync.mediaOn, isFalse);
  });

  test('a video no diary uses any more is removed from the cloud, with its cover', () async {
    final v = await addVideo(a);
    final d = await a.store.save(DiaryInput(day: day, title: '影片', body: v.body));
    await a.sync.setDiariesOn(true);
    await a.sync.setMediaOn(true);
    await a.store.delete(d.id);
    await a.sync.syncNow();
    expect(cloud.files.values.where((f) => f.name.endsWith('.mp4') || f.name.endsWith('.jpg')), isEmpty);
    expect(await a.store.mediaRows(), isEmpty);
  });

  test('a video is only in the cloud and the phone is offline: no file, no hang', () async {
    final v = await addVideo(a);
    await a.store.save(DiaryInput(day: day, title: '影片', body: v.body));
    await a.sync.setDiariesOn(true);
    await a.sync.setMediaOn(true);
    await b.sync.setDiariesOn(true);
    cloud.offline = true;
    expect(await b.sync.resolveVideo(v.ref.id), isNull);
    cloud.offline = false;
    expect(await b.sync.resolveVideo(v.ref.id), isNotNull);
  });

  test('a different account than the one the cloud data belongs to stops the sync with a message', () async {
    await a.sync.setDiariesOn(true);
    final other = await _Phone.create(cloud, sub: 'u2');
    addTearDown(other.dispose);
    await other.store.setSetting(SyncKeys.diaries, '1');
    await other.store.setSetting(SyncKeys.account, 'u1');
    await other.sync.syncNow();
    expect(other.sync.state, SyncState.error);
    expect(other.sync.lastError, contains('帳號'));
  });
}
