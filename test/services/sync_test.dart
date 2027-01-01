import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:allmodiary/core/constants.dart';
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
import 'package:flutter/foundation.dart' show debugPrint;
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

/// The sign-in of [sub], as the phone remembers it.
Future<AuthService> _signedIn(String sub) async {
  final storage = _MemoryStorage()
    ..values['auth_user'] = jsonEncode({'sub': sub, 'email': '$sub@example.com', 'name': null, 'photo': null});
  final auth = AuthService(storage);
  await auth.init();
  return auth;
}

/// One simulated phone: its own database and folders, the shared fake cloud, a signed-in account.
class _Phone {
  _Phone._(this.store, this.sync, this.dir, this.long);

  /// What the phone was told about long work.
  final List<String?> long;

  final Store store;
  final SyncEngine sync;
  final Directory dir;

  static Future<_Phone> create(FakeCloud cloud, {String sub = 'u1', Duration? imageLimit, Duration? videoLimit}) async {
    final dir = Directory.systemTemp.createTempSync('amd_sync_');
    final store = Store(AppDb(NativeDatabase.memory()),
        imagesDir: Directory('${dir.path}/images'), cacheDir: Directory('${dir.path}/cache'));
    final storage = _MemoryStorage()
      ..values['auth_user'] = jsonEncode({'sub': sub, 'email': '$sub@example.com', 'name': null, 'photo': null});
    final auth = AuthService(storage);
    await auth.init();
    final long = <String?>[];
    return _Phone._(
        store,
        SyncEngine(
            store: store,
            auth: auth,
            cloud: ({required interactive}) => cloud,
            onWifi: () async => onWifi,
            imageLimit: imageLimit ?? ImageSpec.loadTimeout,
            videoLimit: videoLimit ?? VideoSpec.loadTimeout,
            onLongWork: long.add),
        dir,
        long);
  }

  /// Every file on this phone (the database is in memory).
  List<File> get files => dir.listSync(recursive: true).whereType<File>().toList();

  /// The phone as it is [time] later: every file was last touched that much earlier.
  Future<void> later(Duration time) async {
    for (final f in files) {
      await f.setLastModified((await f.lastModified()).subtract(time));
    }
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

  /// What the app logs while [body] runs (the log lines it prints in tests).
  Future<List<Map<String, Object?>>> logged(Future<void> Function() body) async {
    final lines = <Map<String, Object?>>[];
    final print = debugPrint;
    debugPrint = (message, {wrapWidth}) {
      if (message != null && message.startsWith('[amd] ')) {
        lines.add((jsonDecode(message.substring(6)) as Map).cast<String, Object?>());
      }
    };
    try {
      await body();
    } finally {
      debugPrint = print;
    }
    return lines;
  }

  test('a change not sent yet that a newer one from another phone replaces leaves a line in the log, without the '
      'diary\'s text', () async {
    final d = await a.store.save(DiaryInput(day: day, title: '原文', body: DiaryBody.empty));
    await a.sync.setDiariesOn(true);
    await b.sync.setDiariesOn(true);
    await b.store.save(DiaryInput(id: d.id, day: day, title: '乙還沒送出的', body: DiaryBody.empty));
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await a.store.save(DiaryInput(id: d.id, day: day, title: '甲較新的', body: DiaryBody.empty));
    await a.sync.syncNow();
    final lines = await logged(() => b.sync.syncNow());
    expect((await b.store.diaryOn(day))!.title, '甲較新的', reason: 'newer wins');
    expect(lines.where((l) => l['c'] == 'sync.unsent_replaced'), hasLength(1));
    expect(jsonEncode(lines), isNot(contains('乙還沒送出的')));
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

  /// An image added to the phone, some weeks ago unless [justNow]: the cloud switch was off, or there was
  /// no Wi‑Fi. One that old doesn't stay on the phone once the cloud has it.
  /// The next day's first pass on [p], with everything in the cloud uploaded long ago: it compares the
  /// cloud with the diaries.
  Future<void> reconcile(_Phone p) async {
    for (final f in cloud.files.values) {
      f.createdAt = f.createdAt.subtract(const Duration(days: 8));
    }
    await p.store.setSetting(SyncKeys.reconciledDay, null);
    await p.sync.syncNow();
  }

  /// The names of what is in the user's Drive and not in its trash.
  List<String> shown() => [
        for (final MapEntry(:key, :value) in cloud.files.entries)
          if (!value.appData && !cloud.trashed.contains(key)) value.name,
      ];

  Future<String> addImage(_Phone p, {bool justNow = false}) async {
    final id = Store.newId();
    final f = p.store.imageFile(id);
    await f.parent.create(recursive: true);
    await f.writeAsBytes(List.generate(2000, (i) => i % 251));
    if (!justNow) await f.setLastModified(DateTime.now().subtract(const Duration(days: 30)));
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
    expect(a.files, isEmpty, reason: 'no copy stays anywhere on the phone');
    final again = await a.sync.resolveImage(id);
    expect(await again!.readAsBytes(), List.generate(2000, (i) => i % 251), reason: 'downloaded again to be shown');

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
    await a.sync.setMediaOn(false);
    expect(await a.store.imageFile(id).exists(), isTrue);
    expect((await a.store.mediaRow(id))!.hasLocal, isTrue);
    expect(await a.sync.mediaOn, isFalse);
  });

  test('a sync pass started while turning images off waits, so no image ends up only in the cloud', () async {
    final first = await addImage(a);
    await a.store.save(DiaryInput(day: day, title: '一', body: bodyWithImage(first)));
    final second = await addImage(a);
    await a.store.save(DiaryInput(day: day.addDays(1), title: '二', body: bodyWithImage(second)));
    await a.sync.setDiariesOn(true);
    await a.sync.setMediaOn(true);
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
    await a.sync.whenIdle(); // the pass that was asked for meanwhile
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
    await reconcile(a);
    expect(shown(), isEmpty);
    expect(cloud.trashed, hasLength(1), reason: 'in the trash, not gone for good');
    expect(await a.store.mediaRow(id), isNull);
  });

  /// A video with its cover on phone [p]; returns the body that embeds it.
  /// A video added like [addImage].
  Future<({VideoRef ref, String body})> addVideo(_Phone p, {bool justNow = false}) async {
    final ref = VideoRef(id: Store.newId(), coverId: Store.newId(), width: 10, height: 10, durationMs: 4000);
    final video = p.store.videoFile(ref.id), cover = p.store.imageFile(ref.coverId);
    await video.parent.create(recursive: true);
    await cover.parent.create(recursive: true);
    await video.writeAsBytes(List.generate(70000, (i) => i % 253));
    await cover.writeAsBytes(List.generate(900, (i) => i % 247));
    for (final f in [video, cover]) {
      if (!justNow) await f.setLastModified(DateTime.now().subtract(const Duration(days: 30)));
    }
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
    expect(a.files, isEmpty, reason: 'no copy stays anywhere on the phone');
    expect(await a.sync.resolveVideo(v.ref.id), isNotNull, reason: 'downloaded again to be played');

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
    await reconcile(a);
    expect(shown(), isEmpty);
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

  // ── The phone's copy goes only when the cloud's is known to be whole ──

  final bytes = List.generate(2000, (i) => i % 251);

  /// One diary with one image on phone A, both switches on.
  Future<String> oneImage() async {
    final id = await addImage(a);
    await a.store.save(DiaryInput(day: day, title: '圖', body: bodyWithImage(id)));
    await a.sync.setDiariesOn(true);
    await a.sync.setMediaOn(true);
    return id;
  }

  /// The id of [name] in the cloud.
  String inCloud(String name) => cloud.files.entries.singleWhere((e) => e.value.name == name).key;

  test('the cloud tells no MD5: the phone keeps its copy until the cloud does, and uploads only once', () async {
    cloud.tellsNoMd5 = true;
    final id = await oneImage();
    expect(a.sync.state, SyncState.ok);
    expect(await a.store.imageFile(id).readAsBytes(), bytes, reason: 'nothing says the cloud copy is whole');
    await a.sync.syncNow();
    expect(await a.store.imageFile(id).exists(), isTrue);
    expect(cloud.files.values.where((f) => f.name == '$id.jpg'), hasLength(1));

    cloud.tellsNoMd5 = false;
    await a.sync.syncNow();
    expect(await a.store.imageFile(id).exists(), isFalse);
    expect(cloud.files.values.where((f) => f.name == '$id.jpg'), hasLength(1));
  });

  for (final (how, remove) in [
    ('deleted', (String fileId) => cloud.files.remove(fileId)),
    ('moved to the trash', (String fileId) => cloud.trashed.add(fileId)),
  ]) {
    test('switched off, $how in Drive by the user, switched on again: it uploads again', () async {
      final id = await oneImage();
      await a.sync.setMediaOn(false);
      final old = inCloud('$id.jpg');
      remove(old);
      await a.sync.setMediaOn(true);
      expect(a.sync.state, SyncState.ok);
      final now = (await a.store.mediaRow(id))!.cloudFileId!;
      expect(now, isNot(old));
      expect(cloud.files[now]!.bytes, bytes, reason: 'the phone had the only copy');
      expect(await a.store.imageFile(id).exists(), isFalse, reason: 'in the cloud again, so freed');
    });
  }

  test('only the file that is gone from Drive uploads again; the others keep their place', () async {
    final gone = await oneImage(), there = await addImage(a);
    await a.store.save(DiaryInput(day: day.addDays(1), title: '圖二', body: bodyWithImage(there)));
    await a.sync.syncNow();
    await a.sync.setMediaOn(false);
    final place = (await a.store.mediaRow(there))!.cloudFileId;
    cloud.files.remove(inCloud('$gone.jpg'));
    await a.sync.setMediaOn(true);
    expect((await a.store.mediaRow(there))!.cloudFileId, place);
    expect(cloud.files.values.where((f) => f.name == '$there.jpg'), hasLength(1));
    expect(await a.sync.setMediaOn(false), 0);
    expect(a.files, hasLength(2));
  });

  test('what has to upload again waits for Wi‑Fi like any other upload', () async {
    final id = await oneImage();
    await a.sync.setMediaOn(false);
    cloud.files.remove(inCloud('$id.jpg'));
    await a.store.setSetting(SyncKeys.mediaWifiOnly, '1');
    onWifi = false;
    await a.sync.setMediaOn(true);
    expect(a.sync.heldForWifi, 1);
    expect(await a.store.imageFile(id).readAsBytes(), bytes);
    onWifi = true;
    await a.sync.syncNow();
    expect(cloud.files[inCloud('$id.jpg')]!.bytes, bytes);
    expect(await a.store.imageFile(id).exists(), isFalse);
  });

  test('the cloud copy is another file: the phone\'s goes up again; the cloud can\'t be asked: the phone keeps its copy',
      () async {
    final id = await oneImage();
    await a.sync.setMediaOn(false);
    final entry = cloud.files[inCloud('$id.jpg')]!;
    entry.bytes = [1, 2, 3];
    await a.sync.setMediaOn(true);
    expect(cloud.files.values.where((f) => f.name == '$id.jpg').map((f) => f.bytes), anyElement(equals(bytes)),
        reason: 'the phone\'s was the only copy of it: it goes up, and isn\'t kept on the phone for ever');
    expect(await a.store.imageFile(id).exists(), isFalse, reason: 'given up once the cloud has it');
    expect(await (await a.sync.resolveImage(id))!.readAsBytes(), bytes);

    await a.sync.setMediaOn(false);
    expect(await a.store.imageFile(id).readAsBytes(), bytes);
    cloud.offline = true;
    await a.sync.setMediaOn(true);
    expect(a.sync.state, SyncState.error);
    expect(await a.store.imageFile(id).readAsBytes(), bytes);
    cloud.offline = false;
    await a.sync.syncNow();
    expect(await a.store.imageFile(id).exists(), isFalse);
  });

  test('the cloud told no MD5 when it went up, and its file of that name turns out to be another one: the phone\'s '
      'goes up again', () async {
    cloud.tellsNoMd5 = true;
    final id = await oneImage();
    expect(await a.store.imageFile(id).readAsBytes(), bytes);
    cloud.files[inCloud('$id.jpg')]!.bytes = [1, 2, 3];
    cloud.tellsNoMd5 = false;
    await a.sync.syncNow();
    expect(cloud.files.values.where((f) => f.name == '$id.jpg').map((f) => f.bytes), anyElement(equals(bytes)));
    await a.sync.syncNow();
    expect(await a.store.imageFile(id).exists(), isFalse, reason: 'given up once the cloud has it');
    expect(await (await a.sync.resolveImage(id))!.readAsBytes(), bytes);
  });

  test('a download that is due, while the cloud\'s file of that name is another one: it is the last copy, and goes '
      'up again', () async {
    final id = await addImage(a, justNow: true);
    await a.store.save(DiaryInput(day: day, title: '圖', body: bodyWithImage(id)));
    await a.sync.setDiariesOn(true);
    await a.sync.setMediaOn(true);
    expect(await a.store.cachedImageFile(id).readAsBytes(), bytes, reason: 'just added: kept at hand for 7 days');
    cloud.files[inCloud('$id.jpg')]!.bytes = [1, 2, 3];
    await a.later(const Duration(days: 8));
    await a.sync.syncNow();
    expect(cloud.files.values.where((f) => f.name == '$id.jpg').map((f) => f.bytes), anyElement(equals(bytes)));
    expect(await (await a.sync.resolveImage(id))!.readAsBytes(), bytes);
  });

  test('the folders are looked up once, not on every pass; again, in the same pass, once one is gone', () async {
    await oneImage();
    final first = cloud.folderLookups;
    final second = await addImage(a);
    await a.store.save(DiaryInput(day: day.addDays(1), title: '二', body: bodyWithImage(second)));
    await a.sync.syncNow();
    await a.sync.syncNow();
    expect(cloud.folderLookups, first, reason: 'the same folder');

    // Deleted for good in Drive: looked up (and made) again, and the upload goes on in the same pass.
    cloud.goneFolders.add('folder:全心日記/圖片');
    final third = await addImage(a);
    await a.store.save(DiaryInput(day: day.addDays(2), title: '三', body: bodyWithImage(third)));
    await a.sync.syncNow();
    expect(a.sync.state, SyncState.ok);
    expect(inFolder('$third.jpg', ['全心日記', '圖片 (new)']), isTrue);
    expect(a.files, isEmpty, reason: 'in the cloud now, so given up on the phone');
  });

  test('an ordinary pass asks the cloud about no file', () async {
    await oneImage();
    await a.sync.syncNow();
    expect(cloud.asked, 0);
  });

  test('freeing the phone\'s copy needs no room for another one', () async {
    // A file where the cache folder would be: nothing can be written there, as on a full phone.
    await File('${a.dir.path}/cache').writeAsString('');
    final id = await oneImage();
    expect(a.sync.state, SyncState.ok);
    expect(await a.store.imageFile(id).exists(), isFalse);
  });

  test('closed while a file came back to the phone, before that was noted: the next pass frees it', () async {
    final id = await oneImage();
    await a.store.imageFile(id).writeAsBytes(bytes);
    expect((await a.store.mediaRow(id))!.hasLocal, isFalse);
    await a.sync.syncNow();
    expect(await a.store.imageFile(id).exists(), isFalse);
    expect(cloud.files.values.where((f) => f.name == '$id.jpg'), hasLength(1));
  });

  test('closed right after the phone\'s copy was deleted, before that was noted: the next pass notes it', () async {
    final id = await oneImage();
    await a.store.setMediaLocal(id, true);
    await a.sync.syncNow();
    expect((await a.store.mediaRow(id))!.hasLocal, isFalse);
  });

  test('a file on the phone that the table doesn\'t know of uploads, videos too', () async {
    final v = await addVideo(a);
    await a.store.save(DiaryInput(day: day, title: '影片', body: v.body));
    await a.store.deleteMediaRow(v.ref.id);
    await a.store.deleteMediaRow(v.ref.coverId);
    await a.sync.setDiariesOn(true);
    await a.sync.setMediaOn(true);
    expect(inFolder('${v.ref.id}.mp4', SyncEngine.videoFolder), isTrue);
    expect(inFolder('${v.ref.coverId}.jpg', SyncEngine.imageFolder), isTrue);
    expect(a.files, isEmpty);
  });

  test('a video stays on the phone while it is played, and goes with the next pass', () async {
    final v = await addVideo(a);
    await a.store.save(DiaryInput(day: day, title: '影片', body: v.body));
    await a.sync.setDiariesOn(true);
    a.sync.playing.add(v.ref.id);
    await a.sync.setMediaOn(true);
    expect(a.sync.state, SyncState.ok);
    expect(inFolder('${v.ref.id}.mp4', SyncEngine.videoFolder), isTrue);
    expect(await a.store.videoFile(v.ref.id).exists(), isTrue);
    expect(await a.store.imageFile(v.ref.coverId).exists(), isFalse, reason: 'only the video is in use');
    a.sync.playing.remove(v.ref.id);
    await a.sync.syncNow();
    expect(a.files, isEmpty);
    expect(cloud.files.values.where((f) => f.name == '${v.ref.id}.mp4'), hasLength(1), reason: 'not uploaded again');
  });

  /// A diary with one video on phone A, uploaded, then opened and played: cover and video are cached.
  Future<VideoRef> watchedVideo() async {
    final v = await addVideo(a);
    await a.store.save(DiaryInput(day: day, title: '影片', body: v.body));
    await a.sync.setDiariesOn(true);
    await a.sync.setMediaOn(true);
    await a.sync.resolveImage(v.ref.coverId);
    await a.sync.resolveVideo(v.ref.id);
    expect(a.files, hasLength(2));
    return v.ref;
  }

  // ── What was just added stays for a while, as what was downloaded does ──

  test('what was just added stays at hand for 7 days once the cloud has it, then goes', () async {
    await a.sync.setDiariesOn(true);
    await a.sync.setMediaOn(true);
    final v = await addVideo(a, justNow: true);
    await a.store.save(DiaryInput(day: day, title: '影片', body: v.body));
    await a.sync.syncNow();
    expect(inFolder('${v.ref.id}.mp4', SyncEngine.videoFolder), isTrue);
    expect(a.files.map((f) => f.path).toSet(),
        {a.store.cachedVideoFile(v.ref.id).path, a.store.cachedImageFile(v.ref.coverId).path},
        reason: 'one copy, where it has an end');
    expect((await a.store.mediaRow(v.ref.id))!.hasLocal, isFalse);

    cloud.offline = true;
    expect(await (await a.sync.resolveVideo(v.ref.id))!.readAsBytes(), List.generate(70000, (i) => i % 253));
    cloud.offline = false;
    await a.later(const Duration(days: 6));
    await a.sync.syncNow();
    expect(a.files, hasLength(2));
    await a.later(const Duration(days: 2));
    await a.sync.syncNow();
    expect(a.files, isEmpty);
    expect(cloud.files.values.where((f) => f.name.endsWith('.mp4')), hasLength(1));
  });

  test('an image looked at while it waited to be uploaded stays for a while too', () async {
    final id = await addImage(a);
    final other = await addImage(a);
    await a.store.save(DiaryInput(day: day, title: '圖', body: bodyWithImage(id)));
    await a.store.save(DiaryInput(day: day.addDays(1), title: '沒看的', body: bodyWithImage(other)));
    await a.sync.resolveImage(id);
    await a.sync.setDiariesOn(true);
    await a.sync.setMediaOn(true);
    expect(a.files.map((f) => f.path), [a.store.cachedImageFile(id).path]);
  });

  test('turning the switch off and on again leaves nothing for a while: nobody looked at them', () async {
    final id = await oneImage();
    await a.sync.setMediaOn(false);
    expect(await a.store.imageFile(id).exists(), isTrue);
    await a.sync.setMediaOn(true);
    expect(a.files, isEmpty);
  });

  test('however many are due, they all go with one pass', () async {
    await a.sync.setDiariesOn(true);
    final ids = [for (var i = 0; i < 450; i++) 'old$i'];
    for (final id in ids) {
      final f = a.store.cachedImageFile(id);
      await f.parent.create(recursive: true);
      await f.writeAsBytes([1]);
      cloud.files['f$id'] = FakeEntry('$id.jpg', [1], {}, appData: false, folder: 'folder:全心日記/圖片');
    }
    await a.store.save(DiaryInput(
        day: day,
        title: '很多圖',
        body: jsonEncode([
          for (final id in ids) {'insert': {DiaryBody.imageType: ImageRef(id, 1, 1).encode()}},
          {'insert': '\n'},
        ])));
    await a.later(const Duration(days: 8));
    await a.sync.syncNow();
    expect(a.files, isEmpty);
  });

  test('they go on time although the sync itself fails', () async {
    final v = await watchedVideo();
    await a.later(const Duration(days: 8));
    final fresh = await addImage(a);
    await a.store.save(DiaryInput(day: day.addDays(1), title: '新的', body: bodyWithImage(fresh)));
    cloud.beforeUpload = (_) async => throw const CloudError('storage_full', '你的 Google 雲端硬碟空間不足');
    cloud.beforeList = () async => throw const CloudError('other', '雲端硬碟回應錯誤（500）');
    await a.sync.syncNow();
    expect(a.sync.state, SyncState.error);
    expect(await a.store.cachedVideoFile(v.id).exists(), isFalse);
    expect(a.files.map((f) => f.path), [a.store.imageFile(fresh).path], reason: 'the cloud doesn\'t have this one');
  });

  // ── What was downloaded to be looked at has an end ──

  test('a downloaded file goes after 7 days without being looked at; looking starts the 7 days again', () async {
    final v = await watchedVideo();
    await a.later(const Duration(days: 6));
    await a.sync.syncNow();
    expect(a.files, hasLength(2));
    await a.sync.resolveImage(v.coverId); // the diary is opened, the video isn't played

    await a.later(const Duration(days: 2));
    await a.sync.syncNow();
    expect(a.files.map((f) => f.path), [a.store.cachedImageFile(v.coverId).path]);

    await a.later(const Duration(days: 6));
    await a.sync.syncNow();
    expect(a.files, isEmpty);
    expect(await a.sync.resolveVideo(v.id), isNotNull, reason: 'the cloud still has it');
  });

  test('also with only the diaries in the cloud, as on a second phone', () async {
    final id = await oneImage();
    await b.sync.setDiariesOn(true);
    await b.sync.resolveImage(id);
    await b.later(const Duration(days: 8));
    await b.sync.syncNow();
    expect(b.files, isEmpty);
  });

  test('a file last looked at while the phone\'s clock was ahead counts from now', () async {
    final id = await oneImage();
    final shown = (await a.sync.resolveImage(id))!;
    await shown.setLastModified(DateTime.now().add(const Duration(days: 900)));
    await a.sync.syncNow();
    expect(await shown.exists(), isTrue);
    await a.later(const Duration(days: 8));
    await a.sync.syncNow();
    expect(await shown.exists(), isFalse);
  });

  for (final (how, remove) in [
    ('deleted', (String fileId) => cloud.files.remove(fileId)),
    ('moved to the trash', (String fileId) => cloud.trashed.add(fileId)),
  ]) {
    test('when the cloud\'s copy was $how by the user, the download is the last one: it uploads again', () async {
      final id = await oneImage();
      await a.sync.resolveImage(id);
      remove(inCloud('$id.jpg'));
      await a.later(const Duration(days: 8));
      await a.sync.syncNow();
      expect(a.sync.state, SyncState.ok);
      final now = (await a.store.mediaRow(id))!.cloudFileId!;
      expect(cloud.files[now]!.bytes, bytes);
      expect(cloud.trashed, isNot(contains(now)));
      expect(a.files, isEmpty, reason: 'in the cloud again, so freed');
    });
  }

  test('the last copy of another phone\'s image becomes this phone\'s own, also with the switch off', () async {
    final id = await oneImage();
    await b.sync.setDiariesOn(true);
    await b.sync.resolveImage(id);
    cloud.files.remove(inCloud('$id.jpg'));
    await b.later(const Duration(days: 8));
    await b.sync.syncNow();
    expect(b.files.map((f) => f.path), [b.store.imageFile(id).path]);
    expect(await b.store.imageFile(id).readAsBytes(), bytes);
  });

  test('what 2.1.0 left: freed without asking the cloud, which had lost it; only the cache has it', () async {
    final id = await oneImage();
    await a.store.cacheDir.create(recursive: true);
    await a.store.cachedImageFile(id).writeAsBytes(bytes);
    cloud.files.remove(inCloud('$id.jpg'));
    await a.later(const Duration(days: 30));
    await a.store.cleanupMedia(); // the start after the update
    expect(a.files, hasLength(1));
    await a.sync.syncNow();
    expect(cloud.files[inCloud('$id.jpg')]!.bytes, bytes);
  });

  test('Android emptying the cache folder doesn\'t break off a download under way', () async {
    final id = await oneImage();
    await a.store.dropCached(id, MediaKind.image);
    await a.store.cacheDir.create(recursive: true);
    cloud.beforeDownload = (_) async => a.store.cacheDir.deleteSync(recursive: true);
    final file = await a.sync.resolveImage(id);
    cloud.beforeDownload = null;
    expect(await file!.readAsBytes(), bytes);
    expect(a.store.downloadDir.listSync(), isEmpty);
  });

  test('while the cloud can\'t be asked, a download stays', () async {
    await watchedVideo();
    await a.later(const Duration(days: 8));
    cloud.offline = true;
    await a.sync.syncNow();
    expect(a.files, hasLength(2));
    cloud.offline = false;
    await a.sync.syncNow();
    expect(a.files, isEmpty);
  });

  for (final kind in ['other', 'network']) {
    test('a download that can\'t be ended ($kind) keeps nothing from being uploaded', () async {
      final id = await oneImage();
      await a.sync.resolveImage(id);
      await a.later(const Duration(days: 8));
      final later = await addImage(a);
      await a.store.save(DiaryInput(day: day.addDays(1), title: '圖二', body: bodyWithImage(later)));
      cloud.refuses[inCloud('$id.jpg')] = kind;
      await a.sync.syncNow();
      expect(a.sync.state, SyncState.ok);
      expect(cloud.files.values.where((f) => f.name == '$later.jpg'), hasLength(1));
      expect(await a.store.cachedImageFile(id).exists(), isTrue);
    });
  }

  test('a download opened or played while the cloud is being asked about it stays', () async {
    final v = await watchedVideo();
    await a.later(const Duration(days: 8));
    cloud.beforeAnswer = (_) async {
      await a.sync.resolveImage(v.coverId); // the diary is opened
      a.sync.playing.add(v.id);
    };
    await a.sync.syncNow();
    expect(a.files, hasLength(2));
  });

  test('downloads end with both switches off too, without a sync showing', () async {
    final id = await oneImage();
    await b.sync.setDiariesOn(true);
    await b.sync.resolveImage(id);
    await b.sync.setDiariesOn(false);
    await b.later(const Duration(days: 8));
    final states = <SyncState>[];
    b.sync.addListener(() => states.add(b.sync.state));
    await b.sync.syncNow();
    expect(b.files, isEmpty);
    expect(states, isNot(contains(SyncState.running)));
    cloud.offline = true;
    await b.sync.syncNow();
    expect(states, isNot(contains(SyncState.error)));
  });

  test('one file the cloud gives no answer about doesn\'t keep the others from ending', () async {
    final ids = [await oneImage()];
    for (var i = 1; i < 8; i++) {
      ids.add(await addImage(a));
      await a.store.save(DiaryInput(day: day.addDays(i), title: '圖 $i', body: bodyWithImage(ids.last)));
    }
    await a.sync.syncNow();
    for (final id in ids) {
      await a.sync.resolveImage(id);
    }
    await a.later(const Duration(days: 8));
    // Two of them, so that one is refused early in whatever order the folder is listed.
    for (final id in ids.take(2)) {
      cloud.refuses[inCloud('$id.jpg')] = 'other';
    }
    await a.sync.syncNow();
    expect(a.files.map((f) => f.path).toSet(), {for (final id in ids.take(2)) a.store.cachedImageFile(id).path});
  });

  test('what the app was closed during downloading goes; a download under way stays', () async {
    final half = File('${a.store.cacheDir.path}/${Store.newId()}.jpg.${Store.newId()}.part');
    await half.parent.create(recursive: true);
    await half.writeAsBytes([1, 2, 3]);
    await a.store.dropAbandonedDownloads();
    expect(await half.exists(), isTrue);
    await a.later(const Duration(hours: 2));
    await a.store.dropAbandonedDownloads();
    expect(await half.exists(), isFalse);
  });

  test('a download the cloud only answers after it was given up on leaves nothing', () async {
    final id = await oneImage();
    final slow = await _Phone.create(cloud, imageLimit: const Duration(milliseconds: 50));
    addTearDown(slow.dispose);
    await slow.sync.setDiariesOn(true);
    final answer = Completer<void>();
    cloud.beforeDownload = (_) => answer.future;
    expect(await slow.sync.resolveImage(id), isNull);
    expect(slow.sync.notHad, {id: Fetched.unreachable}, reason: 'slow is not gone');
    expect(slow.files, isEmpty);
    answer.complete();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(slow.files, isEmpty);
  });

  test('a diary deleted on this phone takes its downloads with it, whoever uploaded them, switch on or off', () async {
    final id = await oneImage();
    await b.sync.setDiariesOn(true);
    for (final phone in [a, b]) {
      expect(await phone.sync.resolveImage(id), isNotNull);
    }
    await b.store.delete((await b.store.diaryOn(day))!.id);
    expect(b.files, isEmpty);
    await b.sync.syncNow();
    await a.sync.syncNow();
    await a.store.cleanupMedia(); // the next start, or saving something
    expect(a.files, isEmpty, reason: 'the deletion reached the phone that uploaded it');
  });

  test('a change from another phone leaves the downloads alone: the diary may be open for editing', () async {
    final id = await oneImage();
    await b.sync.setDiariesOn(true);
    expect(await b.sync.resolveImage(id), isNotNull);
    await a.store.save(DiaryInput(id: (await a.store.diaryOn(day))!.id, day: day, title: '圖拿掉了', body: DiaryBody.empty));
    await a.sync.syncNow();
    await b.sync.syncNow();
    expect(b.files, hasLength(1));
    await b.store.cleanupMedia(); // the next start, or saving something
    expect(b.files, isEmpty);
  });

  test('a start: the download of an image the phone has its own copy of goes', () async {
    final id = await addImage(a);
    await a.store.save(DiaryInput(day: day, title: '圖', body: bodyWithImage(id)));
    await a.store.cacheDir.create(recursive: true);
    await a.store.cachedImageFile(id).writeAsBytes(bytes);
    await a.store.cleanupMedia();
    expect(a.files.map((f) => f.path), [a.store.imageFile(id).path]);
  });

  test('saving or deleting a diary leaves a download under way alone', () async {
    final half = File('${a.store.cachedImageFile(Store.newId()).path}.${Store.newId()}.part');
    await half.parent.create(recursive: true);
    await half.writeAsBytes([1, 2, 3]);
    final d = await a.store.save(DiaryInput(day: day, title: '無圖', body: DiaryBody.empty));
    await a.store.delete(d.id);
    expect(await half.exists(), isTrue);
  });

  test('diaries coming down leave alone what only a draft uses: it may be the last copy', () async {
    final id = await oneImage();
    await b.sync.setDiariesOn(true);
    await b.sync.resolveImage(id);
    // Being edited on b while a deletes the diary, and the cloud's copy goes too.
    await b.store.saveDraft(key: 'edit:x', day: day.addDays(1), title: '', body: bodyWithImage(id));
    await a.store.delete((await a.store.diaryOn(day))!.id);
    await a.sync.syncNow();
    cloud.files.remove(inCloud('$id.jpg'));
    await b.later(const Duration(days: 8));
    await b.sync.syncNow();
    expect(await b.store.diaryOn(day), isNull);
    expect(await b.store.imageFile(id).readAsBytes(), bytes, reason: 'the phone\'s own now');
  });

  test('diaries coming down leave alone an image just taken out of an open diary: undo can bring it back', () async {
    await a.store.save(DiaryInput(day: day, title: '另一支手機寫的', body: DiaryBody.empty));
    await a.sync.setDiariesOn(true);
    final undone = await addImage(b); // in no diary and no draft any more
    await b.later(const Duration(minutes: 5));
    await b.sync.setDiariesOn(true);
    expect((await b.store.diaryOn(day))!.title, '另一支手機寫的');
    expect(await b.store.imageFile(undone).exists(), isTrue);
  });

  test('a video may take longer to download than an image', () async {
    final v = await watchedVideo();
    final slow = await _Phone.create(cloud,
        imageLimit: const Duration(milliseconds: 20), videoLimit: const Duration(seconds: 20));
    addTearDown(slow.dispose);
    await slow.sync.setDiariesOn(true);
    cloud.beforeDownload = (_) => Future<void>.delayed(const Duration(milliseconds: 300));
    expect(await slow.sync.resolveImage(v.coverId), isNull);
    expect(await slow.sync.resolveVideo(v.id), isNotNull);
  });

  test('a download a draft uses stays although its diary is gone', () async {
    final id = await oneImage();
    final diary = (await a.store.diaryOn(day))!;
    await a.sync.resolveImage(id);
    await a.store.saveDraft(key: 'edit:other', day: day, title: '', body: bodyWithImage(id));
    await a.store.delete(diary.id);
    expect(a.files, hasLength(1));
  });

  // ── Getting everything back: switching off ──

  test('turning the switch off leaves one copy on the phone, not two', () async {
    final v = await watchedVideo();
    expect(await a.sync.setMediaOn(false), 0);
    expect(a.files.map((f) => f.path).toSet(), {a.store.videoFile(v.id).path, a.store.imageFile(v.coverId).path});
  });

  test('a video being played from the cache keeps its file while the switch is turned off', () async {
    final v = await watchedVideo();
    final played = a.store.cachedVideoFile(v.id);
    a.sync.playing.add(v.id);
    await a.sync.setMediaOn(false);
    expect(await played.exists(), isTrue, reason: 'the player reads it again when the user moves about in it');
    expect(await a.store.videoFile(v.id).exists(), isTrue);
    a.sync.playing.remove(v.id);
    await a.store.cleanupMedia(); // the next start
    expect(a.files.map((f) => f.path).toSet(), {a.store.videoFile(v.id).path, a.store.imageFile(v.coverId).path});
  });

  test('turning it off brings back what another phone uploaded too; on again doesn\'t upload it twice', () async {
    final id = await oneImage();
    await b.sync.setDiariesOn(true);
    await b.sync.setMediaOn(true);
    expect(await b.store.mediaRow(id), isNull);
    expect(await b.sync.setMediaOn(false), 0);
    expect(await b.store.imageFile(id).readAsBytes(), bytes);
    expect((await b.store.mediaRow(id))!.hasLocal, isTrue);

    await b.sync.setMediaOn(true);
    expect(cloud.files.values.where((f) => f.name == '$id.jpg'), hasLength(1));
    expect(b.files, isEmpty);
  });

  test('with the diaries not synced, each phone has a copy of its own in the cloud', () async {
    final id = await oneImage();
    await b.sync.setDiariesOn(true);
    await b.sync.setMediaOn(true);
    await b.sync.setMediaOn(false);
    await b.sync.setDiariesOn(false);
    await b.store.setSetting(SyncKeys.media, '1'); // app 2.2.1 allowed it
    await b.sync.syncNow();
    expect(cloud.files.values.where((f) => f.name == '$id.jpg'), hasLength(2));
    await b.store.delete((await b.store.diaryOn(day))!.id);
    await b.sync.syncNow();
    expect(await a.sync.resolveImage(id), isNotNull, reason: 'phone A still has the diary');
  });

  test('one that the cloud lost doesn\'t keep the others from coming back, nor another account from being used', () async {
    final first = await oneImage();
    final second = await addImage(a);
    await a.store.save(DiaryInput(day: day.addDays(1), title: '圖二', body: bodyWithImage(second)));
    await a.sync.syncNow();
    cloud.files.remove(inCloud('$first.jpg'));
    expect(await a.sync.setMediaOn(false), 1);
    expect(await a.sync.mediaOn, isFalse);
    expect(await a.store.imageFile(second).readAsBytes(), bytes);
    // What setDiariesOn/setMediaOn refuse while files are only in the other account's Drive.
    await a.store.setSetting(SyncKeys.account, 'someone else');
    await a.sync.setDiariesOn(true);
    expect(a.sync.state, SyncState.ok);
  });

  test('another account is refused while images are only in the first one\'s Drive, whoever uploaded them', () async {
    await oneImage();
    await b.sync.setDiariesOn(true);
    for (final phone in [a, b]) {
      await phone.store.setSetting(SyncKeys.account, 'someone else');
      await expectLater(phone.sync.setMediaOn(true), throwsA(isA<SyncProblem>()));
      expect(await phone.store.getSetting(SyncKeys.account), 'someone else');
    }
  });

  test('no room on the phone for all of them: it stays on, and what had come back is freed at once', () async {
    final ids = [await oneImage()];
    for (var i = 1; i < 4; i++) {
      ids.add(await addImage(a));
      await a.store.save(DiaryInput(day: day.addDays(i), title: '圖 $i', body: bodyWithImage(ids.last)));
    }
    await a.sync.syncNow();
    var downloads = 0;
    cloud.beforeDownload = (_) async {
      if (++downloads == 3) throw const FileSystemException('No space left on device');
    };
    await expectLater(
        a.sync.setMediaOn(false), throwsA(isA<SyncProblem>().having((e) => e.message, 'message', contains('空間'))));
    await a.sync.whenIdle();
    expect(await a.sync.mediaOn, isTrue);
    expect(a.files, isEmpty);
    expect(cloud.files.values.where((f) => f.name.endsWith('.jpg')), hasLength(4));
  });

  // Drive answers "not found" for another account's files.
  test('signed in with another account, files are out of reach, not gone: nothing is given up', () async {
    final id = await oneImage();
    await a.store.setSetting(SyncKeys.account, 'the account it was uploaded with');
    final files = Map.of(cloud.files);
    cloud.files.clear();
    expect(await a.sync.resolveImage(id), isNull);
    expect(a.sync.notHad, {id: Fetched.otherAccount});
    expect(await a.sync.withFile(id, MediaKind.image, a.dir, (_) async {}), Fetched.otherAccount);
    await expectLater(a.sync.setMediaOn(false), throwsA(isA<SyncProblem>()));
    expect(await a.sync.mediaOn, isTrue);
    expect((await a.store.mediaRow(id))!.cloudFileId, isNotNull);

    cloud.files.addAll(files);
    await a.store.setSetting(SyncKeys.account, 'u1');
    expect(await a.sync.setMediaOn(false), 0);
    expect(await a.store.imageFile(id).readAsBytes(), bytes);
  });

  test('broken off part-way, it goes on from there: a pass in between doesn\'t free what is back', () async {
    final ids = [await oneImage()];
    for (var i = 1; i < 4; i++) {
      ids.add(await addImage(a));
      await a.store.save(DiaryInput(day: day.addDays(i), title: '圖 $i', body: bodyWithImage(ids.last)));
    }
    await a.sync.syncNow();
    expect(a.files, isEmpty);
    var downloads = 0;
    cloud.beforeDownload = (_) async {
      if (++downloads == 3) throw const CloudError('network', '連不上');
    };
    await expectLater(a.sync.setMediaOn(false), throwsA(isA<CloudError>()));
    expect(await a.sync.mediaOn, isTrue);
    await a.sync.syncNow();
    expect(a.files, hasLength(2));
    await a.sync.setMediaOn(false);
    expect(downloads, 5, reason: 'the two that were back are not downloaded again');
    expect(a.files, hasLength(4));
  });

  test('broken off, new images still go up; they and those that are back stay on the phone for now', () async {
    final first = await oneImage(), second = await addImage(a);
    await a.store.save(DiaryInput(day: day.addDays(1), title: '圖二', body: bodyWithImage(second)));
    await a.sync.syncNow();
    var downloads = 0;
    cloud.beforeDownload = (_) async {
      if (++downloads == 2) throw const CloudError('network', '連不上');
    };
    await expectLater(a.sync.setMediaOn(false), throwsA(isA<CloudError>()));
    final fresh = await addImage(a);
    await a.store.save(DiaryInput(day: day.addDays(2), title: '新的', body: bodyWithImage(fresh)));
    await a.sync.syncNow();
    expect(cloud.files.values.where((f) => f.name == '$fresh.jpg'), hasLength(1));
    expect(cloud.files.values.where((f) => f.name == '$first.jpg' || f.name == '$second.jpg'), hasLength(2));
    expect(a.files, hasLength(2));
  });

  test('broken off before anything was back: new images are freed as ever', () async {
    await oneImage();
    cloud.beforeDownload = (_) async => throw const CloudError('network', '連不上');
    await expectLater(a.sync.setMediaOn(false), throwsA(isA<CloudError>()));
    final fresh = await addImage(a);
    await a.store.save(DiaryInput(day: day.addDays(1), title: '新的', body: bodyWithImage(fresh)));
    await a.sync.syncNow();
    expect(cloud.files.values.where((f) => f.name == '$fresh.jpg'), hasLength(1));
    expect(a.files, isEmpty);
  });

  test('bringing them back took longer than a day before it broke off: what is back stays', () async {
    for (var i = 0; i < 3; i++) {
      final id = await addImage(a);
      await a.store.save(DiaryInput(day: day.addDays(i), title: '圖 $i', body: bodyWithImage(id)));
    }
    await a.sync.setDiariesOn(true);
    await a.sync.setMediaOn(true);
    expect(a.files, isEmpty);
    var downloads = 0;
    cloud.beforeDownload = (_) async {
      if (++downloads == 3) throw const CloudError('network', '連不上');
      if (downloads == 2) {
        // The first one came back 25 hours ago.
        final then = int.parse((await a.store.getSetting(SyncKeys.mediaSwitchingOff))!) - 25 * 3600 * 1000;
        await a.store.setSetting(SyncKeys.mediaSwitchingOff, '$then');
      }
    };
    await expectLater(a.sync.setMediaOn(false), throwsA(isA<CloudError>()));
    await a.sync.syncNow();
    expect(a.files, hasLength(2));
  });

  test('broken off and left like that, the files are freed again after a day', () async {
    final id = await oneImage();
    final second = await addImage(a);
    await a.store.save(DiaryInput(day: day.addDays(1), title: '圖二', body: bodyWithImage(second)));
    await a.sync.syncNow();
    var downloads = 0;
    cloud.beforeDownload = (_) async {
      if (++downloads == 2) throw const CloudError('network', '連不上');
    };
    await expectLater(a.sync.setMediaOn(false), throwsA(isA<CloudError>()));
    expect(a.files, hasLength(1));
    final yesterday = DateTime.now().subtract(const Duration(hours: 25)).millisecondsSinceEpoch;
    await a.store.setSetting(SyncKeys.mediaSwitchingOff, '$yesterday');
    await a.sync.syncNow();
    expect(a.files, isEmpty);
    expect(cloud.files.values.where((f) => f.name == '$id.jpg'), hasLength(1));
  });

  // ── The folder in the user's Drive ──

  for (final when in ['before its image is read', 'when the cloud just has its image']) {
    test('a diary deleted while uploading, $when, leaves nothing and fails nothing', () async {
      await a.sync.setDiariesOn(true);
      await a.sync.setMediaOn(true);
      final id = await addImage(a);
      final d = await a.store.save(DiaryInput(day: day, title: '有圖', body: bodyWithImage(id)));
      final other = await addImage(a);
      await a.store.save(DiaryInput(day: day.addDays(1), title: '另一篇', body: bodyWithImage(other)));
      await a.later(const Duration(minutes: 5));
      Future<void> delete(String name) async {
        if (name == '$id.jpg') await a.store.delete(d.id);
      }

      when.startsWith('before') ? cloud.beforeUpload = delete : cloud.beforeUploadAnswer = delete;
      await a.sync.syncNow();
      expect(a.sync.state, SyncState.ok);
      expect(a.files, isEmpty);
      await reconcile(a); // it may have gone up all the same
      expect(shown(), ['$other.jpg']);
      expect(await a.store.mediaRow(id), isNull);
    });
  }

  test('one file the cloud gives no answer about stays on the phone and keeps nothing from being uploaded', () async {
    final id = await oneImage();
    await a.sync.setMediaOn(false);
    cloud.refuses[inCloud('$id.jpg')] = 'unauthorized';
    final fresh = await addImage(a);
    await a.store.save(DiaryInput(day: day.addDays(1), title: '新的', body: bodyWithImage(fresh)));
    await a.sync.setMediaOn(true);
    expect(a.sync.state, SyncState.ok);
    expect(cloud.files.values.where((f) => f.name == '$fresh.jpg'), hasLength(1));
    expect(a.files.map((f) => f.path), [a.store.imageFile(id).path]);
  });

  test('one file the cloud refuses to move to the trash keeps nothing from being settled, and is tried again', () async {
    final id = await oneImage(), second = await addImage(a);
    final d = await a.store.save(DiaryInput(day: day.addDays(1), title: '圖二', body: bodyWithImage(second)));
    await a.sync.syncNow();
    await a.store.delete((await a.store.diaryOn(day))!.id);
    await a.store.delete(d.id);
    cloud.refuses[inCloud('$id.jpg')] = 'unauthorized';
    await reconcile(a);
    expect(a.sync.state, SyncState.ok);
    expect(shown(), ['$id.jpg']);

    cloud.refuses.clear();
    await reconcile(a);
    expect(shown(), isEmpty);
    expect(await a.store.mediaRows(), isEmpty);
  });

  test('moved or renamed by the user: what another phone uploaded is still found', () async {
    final id = await oneImage();
    final key = inCloud('$id.jpg');
    final entry = cloud.files.remove(key)!;
    cloud.files[key] = FakeEntry(entry.name, entry.bytes, {}, appData: false, folder: 'folder:我的日記照片');
    await b.sync.setDiariesOn(true);
    expect(await b.sync.resolveImage(id), isNotNull);
  });

  test('uploaded into a folder that went to the trash meanwhile: the user is told to take it out, no new folder is made', () async {
    final id = await addImage(a);
    await a.store.save(DiaryInput(day: day, title: '圖', body: bodyWithImage(id)));
    await a.sync.setDiariesOn(true);
    cloud.beforeUpload = (_) async => cloud.trashedFolders.add('folder:全心日記/圖片');
    await a.sync.setMediaOn(true);
    cloud.beforeUpload = null;
    expect(a.sync.state, SyncState.error);
    expect(a.sync.lastError, '雲端硬碟的「全心日記」資料夾在垃圾桶裡，圖片與影片只剩那裡的一份。請到雲端硬碟的垃圾桶把它還原');
    expect(cloud.folders, isNot(contains('folder:全心日記/圖片 (new)')), reason: 'only the user decides');
    // The copy that went into the trash with the folder was this pass's own: gone. The phone keeps its file.
    expect(cloud.files.values.where((f) => f.name == '$id.jpg'), isEmpty);
    expect(a.files.map((f) => f.path), [a.store.imageFile(id).path]);
  });

  test('the folder put in the trash: the user is told until they take it out, a pass into a new folder or not', () async {
    await oneImage();
    const old = 'folder:全心日記/圖片';
    cloud.trashedFolders.add(old);
    final second = await addImage(a);
    await a.store.save(DiaryInput(day: day.addDays(1), title: '二', body: bodyWithImage(second)));
    await a.sync.syncNow();
    expect(await a.store.getSetting(SyncKeys.folderTrashed), isNotNull);
    await a.sync.syncNow(); // into a new folder this time, and it succeeds
    expect(a.sync.state, SyncState.ok);
    expect(inFolder('$second.jpg', ['全心日記', '圖片 (new)']), isTrue);
    expect(await a.store.getSetting(SyncKeys.folderTrashed), isNotNull, reason: 'the old folder is still in the trash');
    cloud.refuses[old] = 'network';
    await a.sync.syncNow();
    expect(await a.store.getSetting(SyncKeys.folderTrashed), isNotNull, reason: 'no answer is no news');
    cloud.refuses.clear();
    cloud.trashedFolders.remove(old); // the user took it out
    await a.sync.syncNow();
    expect(a.sync.state, SyncState.ok);
    expect(await a.store.getSetting(SyncKeys.folderTrashed), isNull);
  });

  test('the folder in the trash, then the trash emptied: the notice goes', () async {
    await oneImage();
    const old = 'folder:全心日記/圖片';
    cloud.trashedFolders.add(old);
    final second = await addImage(a);
    await a.store.save(DiaryInput(day: day.addDays(1), title: '二', body: bodyWithImage(second)));
    await a.sync.syncNow();
    expect(await a.store.getSetting(SyncKeys.folderTrashed), isNotNull);
    cloud.goneFolders.add(old); // emptied by the user
    await a.sync.syncNow();
    expect(await a.store.getSetting(SyncKeys.folderTrashed), isNull);
  });

  test('the folder put in the trash between passes: the next upload stops there, however many go up at once', () async {
    await oneImage();
    cloud.trashedFolders.add('folder:全心日記/圖片');
    final more = <String>[];
    for (var i = 0; i < SyncEngine.imageUploadsAtOnce + 2; i++) {
      more.add(await addImage(a));
      await a.store.save(DiaryInput(day: day.addDays(i + 1), title: '$i', body: bodyWithImage(more.last)));
    }
    // The uploads alongside the first come to their folder only after it found the folder in the trash.
    String? first;
    final answered = <String>{};
    cloud.beforeUploadAnswer = (name) async => answered.add(name);
    cloud.beforeFind = (name) async {
      if ((first ??= name) == name) return;
      for (var i = 0; i < 2000 && !(answered.contains(first) && !cloud.files.values.any((f) => f.name == first)); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    };
    await a.sync.syncNow();
    cloud.beforeFind = cloud.beforeUploadAnswer = null;
    expect(a.sync.state, SyncState.error);
    expect(a.sync.lastError, contains('垃圾桶'));
    expect(cloud.folders, isNot(contains('folder:全心日記/圖片 (new)')));
    for (final id in more) {
      expect(cloud.files.values.where((f) => f.name == '$id.jpg'), isEmpty, reason: 'nothing left in the trash');
      expect(await a.store.imageFile(id).exists(), isTrue);
    }

    // As in all-know-note: the pass after that looks the folder up again, and Drive makes a new one.
    await a.sync.syncNow();
    expect(a.sync.state, SyncState.ok);
    expect(inFolder('${more.first}.jpg', ['全心日記', '圖片 (new)']), isTrue);
    // The first image is still only in the trash: comparing with the diaries tells the user again.
    await a.sync.syncNow(interactive: true);
    expect(a.sync.lastError, contains('垃圾桶'));
  });

  test('the id in the table is old but the folder has the file: it shows, and the new id is kept', () async {
    final id = await oneImage();
    final old = inCloud('$id.jpg');
    cloud.files['moved'] = cloud.files.remove(old)!;
    expect(await a.sync.resolveImage(id), isNotNull);
    expect((await a.store.mediaRow(id))!.cloudFileId, 'moved');
  });

  test('why an image can\'t be had is told apart, and forgotten once it is there', () async {
    final id = await oneImage();
    cloud.offline = true;
    expect(await a.sync.resolveImage(id), isNull);
    expect(a.sync.notHad, {id: Fetched.unreachable});
    cloud.offline = false;

    for (final (error, why) in [
      (const FileSystemException('writeFrom failed', 'a.jpg', OSError('No space left on device', 28)), Fetched.noRoom),
      (const FileSystemException('Cannot open file', 'a.jpg', OSError('No such file or directory', 2)), Fetched.unreachable),
      (const CloudError('unauthorized', '雲端硬碟的權限不足，請重新登入'), Fetched.noPermission),
      (const DriveNotAuthorized(), Fetched.noPermission),
      (const NotSignedIn(), Fetched.signedOut),
    ]) {
      cloud.beforeDownload = (_) async => throw error;
      expect(await a.sync.resolveImage(id), isNull);
      expect(a.sync.notHad, {id: why}, reason: '$error');
    }
    cloud.beforeDownload = null;

    final entry = cloud.files.remove(inCloud('$id.jpg'))!;
    expect(await a.sync.resolveImage(id), isNull);
    expect(a.sync.notHad, {id: Fetched.gone});
    cloud.files['back'] = entry;
    expect(await a.sync.resolveImage(id), isNotNull);
    expect(a.sync.notHad, isEmpty);

    await a.later(const Duration(days: 8));
    await a.sync.syncNow();
    expect(a.files, isEmpty);
    await a.sync.auth.signOut();
    expect(await a.sync.resolveImage(id), isNull);
    expect(a.sync.notHad, {id: Fetched.signedOut});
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

  // ── What the user just wrote ──

  for (final what in ['an edit', 'a deletion']) {
    test('$what made while a newer version comes down is kept, and reaches the other phone', () async {
      final d = await a.store.save(DiaryInput(day: day, title: '一', body: DiaryBody.empty));
      await a.sync.setDiariesOn(true);
      await b.sync.setDiariesOn(true);
      await a.store.save(DiaryInput(id: d.id, day: day, title: '甲改的', body: DiaryBody.empty));
      await a.sync.syncNow();
      cloud.beforeRead = () async {
        cloud.beforeRead = null;
        await Future<void>.delayed(const Duration(milliseconds: 5));
        what == 'an edit'
            ? await b.store.save(DiaryInput(id: d.id, day: day, title: '乙剛寫的', body: DiaryBody.empty))
            : await b.store.delete(d.id);
      };
      await b.sync.syncNow();
      await a.sync.syncNow();
      for (final p in [a, b]) {
        expect((await p.store.diaryOn(day))?.title, what == 'an edit' ? '乙剛寫的' : null);
      }
    });
  }

  test('an edit of a diary from a phone whose clock is ahead isn\'t taken back by the next sync', () async {
    addTearDown(() => TimeRules.now = DateTime.now);
    TimeRules.now = () => DateTime.now().add(const Duration(hours: 1));
    final d = await a.store.save(DiaryInput(day: day, title: '快一小時', body: DiaryBody.empty));
    await a.sync.setDiariesOn(true);
    TimeRules.now = DateTime.now;
    await b.sync.setDiariesOn(true);
    await b.store.save(DiaryInput(id: d.id, day: day, title: '乙改的', body: DiaryBody.empty));
    await b.sync.syncNow();
    await a.sync.syncNow();
    expect((await b.store.diaryOn(day))!.title, '乙改的');
    expect((await a.store.diaryOn(day))!.title, '乙改的');
  });

  test('another phone sends a newer version right before this one overwrites it: that one stays', () async {
    final d = await a.store.save(DiaryInput(day: day, title: '一', body: DiaryBody.empty));
    await a.sync.setDiariesOn(true);
    await b.sync.setDiariesOn(true);
    await b.store.save(DiaryInput(id: d.id, day: day, title: '乙較早', body: DiaryBody.empty));
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await a.store.save(DiaryInput(id: d.id, day: day, title: '甲較晚', body: DiaryBody.empty));
    cloud.beforeAnswer = (_) async {
      cloud.beforeAnswer = null;
      await a.sync.syncNow();
    };
    await b.sync.syncNow();
    expect((await b.store.diaryOn(day))!.title, '甲較晚');
    expect((await a.store.diaryOn(day))!.title, '甲較晚');
  });

  test('two phones write the same diary at once and the older write lands last: the phone whose write was '
      'overwritten finds out, and the newer version wins on both', () async {
    final d = await a.store.save(DiaryInput(day: day, title: '原文', body: DiaryBody.empty));
    await a.sync.setDiariesOn(true);
    await b.sync.setDiariesOn(true);
    final entry = cloud.files.values.singleWhere((f) => f.name == 'amd_diary_${d.id}.json');
    await b.store.save(DiaryInput(id: d.id, day: day, title: '乙較早', body: DiaryBody.empty));
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await a.store.save(DiaryInput(id: d.id, day: day, title: '甲較晚', body: DiaryBody.empty));
    final before = (bytes: List.of(entry.bytes), props: Map.of(entry.props));
    cloud.afterWrite = (name) async {
      if (name != entry.name) return;
      cloud.afterWrite = null;
      // b had checked the cloud before a wrote, and writes now: its older version replaces a's unseen.
      entry
        ..bytes = before.bytes
        ..props.addAll(before.props);
      await b.sync.syncNow();
    };
    await a.sync.syncNow();
    await a.sync.syncNow();
    await b.sync.syncNow();
    expect((await a.store.diaryOn(day))!.title, '甲較晚');
    expect((await b.store.diaryOn(day))!.title, '甲較晚', reason: 'a\'s newer version must not stay only on a');
  });

  for (final ours in ['later', 'earlier']) {
    test('a diary sent as a new file by two phones at once, this phone\'s file the $ours: every phone reads the '
        'newer one, whatever order Drive lists them in', () async {
      final d = await a.store.save(DiaryInput(day: day, title: '這支的', body: DiaryBody.empty));
      await a.sync.setDiariesOn(true);
      final entry = cloud.files.values.singleWhere((f) => f.name == 'amd_diary_${d.id}.json');
      final m = (jsonDecode(utf8.decode(entry.bytes)) as Map).cast<String, Object?>();
      final u = int.parse(entry.props['u']!) + (ours == 'later' ? -1000 : 1000);
      m
        ..['title'] = '另一支的'
        ..['updated_at'] = u;
      // Listed after this phone's file, as Drive may.
      cloud.files['double'] = FakeEntry(entry.name, utf8.encode(jsonEncode(m)), {...entry.props, 'u': '$u'}, appData: true);
      final newer = ours == 'later' ? '這支的' : '另一支的';
      final lines = await logged(() => a.sync.syncNow());
      expect(lines.where((l) => l['c'] == 'sync.double_dropped'), hasLength(1), reason: 'the one that lost leaves a trace');
      expect(jsonEncode(lines), isNot(anyOf(contains('這支的'), contains('另一支的'))));
      await b.sync.setDiariesOn(true);
      expect((await a.store.diaryOn(day))!.title, newer);
      expect((await b.store.diaryOn(day))!.title, newer);
      expect(cloud.files.values.where((f) => f.name == entry.name), hasLength(1), reason: 'the one nobody reads goes');
      // An edit goes to the file every phone reads.
      await b.store.save(DiaryInput(id: d.id, day: day, title: '乙改的', body: DiaryBody.empty));
      await b.sync.syncNow();
      await a.sync.syncNow();
      expect((await a.store.diaryOn(day))!.title, '乙改的');
      // Deleted: no file keeps its text.
      await a.store.delete(d.id);
      await a.sync.syncNow();
      final left = [for (final f in cloud.files.values) if (f.name == entry.name) utf8.decode(f.bytes)];
      expect(left, hasLength(1));
      expect(left.single, isNot(anyOf(contains('這支的'), contains('另一支的'), contains('乙改的'))));
    });
  }

  test('a file that always reads as changed doesn\'t keep the sync going round', () async {
    final d = await a.store.save(DiaryInput(day: day, title: '一', body: DiaryBody.empty));
    await a.sync.setDiariesOn(true);
    // Its time in the listing is newer than this phone's version, what is in it older (broken, or written
    // by something else): it never comes down, and always reads as changed.
    final entry = cloud.files.values.singleWhere((f) => f.name == 'amd_diary_${d.id}.json');
    final m = (jsonDecode(utf8.decode(entry.bytes)) as Map).cast<String, Object?>();
    entry
      ..bytes = utf8.encode(jsonEncode({...m, 'updated_at': (m['updated_at']! as int) - 1000}))
      ..props['u'] = '${int.parse(entry.props['u']!) + 100000}';
    final before = cloud.listings;
    await a.sync.syncNow();
    expect(cloud.listings - before, lessThanOrEqualTo(4));
  });

  test('the user name: one saved while it goes up goes up too', () async {
    await a.store.setSetting(Keys.userName, '甲');
    await a.store.setSetting(SyncKeys.profileUpdatedAt, '${TimeRules.nowMs()}');
    cloud.beforeWrite = (name) async {
      if (name != 'amd_profile.json') return;
      cloud.beforeWrite = null;
      await a.store.setSetting(Keys.userName, '甲改名');
      await a.store.setSetting(SyncKeys.profileUpdatedAt, '${TimeRules.nowMs() + 1000}');
    };
    await a.sync.setDiariesOn(true);
    await a.sync.syncNow();
    await b.sync.setDiariesOn(true);
    expect(await b.store.getSetting(Keys.userName), '甲改名');
  });

  test('the user name: one saved while the cloud\'s comes down stays, and goes up', () async {
    await b.store.setSetting(Keys.userName, '乙');
    await b.store.setSetting(SyncKeys.profileUpdatedAt, '${TimeRules.nowMs()}');
    await b.sync.setDiariesOn(true);
    await a.store.setSetting(Keys.userName, '甲');
    await a.store.setSetting(SyncKeys.profileUpdatedAt, '${TimeRules.nowMs() - 1000}');
    await a.sync.setDiariesOn(true);
    await b.store.setSetting(Keys.userName, '乙改名');
    await b.store.setSetting(SyncKeys.profileUpdatedAt, '${TimeRules.nowMs() + 1000}');
    await b.sync.syncNow();
    cloud.beforeRead = () async {
      cloud.beforeRead = null;
      await a.store.setSetting(Keys.userName, '甲剛改的');
      await a.store.setSetting(SyncKeys.profileUpdatedAt, '${TimeRules.nowMs() + 5000}');
    };
    await a.sync.syncNow();
    expect(await a.store.getSetting(Keys.userName), '甲剛改的');
    await a.sync.syncNow();
    await b.sync.syncNow();
    expect(await b.store.getSetting(Keys.userName), '甲剛改的');
  });

  test('back on the first account\'s Drive after another\'s: nothing deleted comes back, nothing is doubled', () async {
    final d1 = await a.store.save(DiaryInput(day: day, title: '要刪的', body: DiaryBody.empty));
    final d2 = await a.store.save(DiaryInput(day: day.addDays(1), title: '要改的', body: DiaryBody.empty));
    await a.sync.setDiariesOn(true);
    await b.sync.setDiariesOn(true);
    // a turns the sync off and on again under another account, with that account's Drive.
    final other = FakeCloud();
    await a.sync.setDiariesOn(false);
    final asOther = SyncEngine(store: a.store, auth: await _signedIn('u2'), cloud: ({required interactive}) => other);
    await asOther.setDiariesOn(true);
    expect(other.files.values.where((f) => f.name.startsWith('amd_diary_')), hasLength(2));
    // Meanwhile, on the first account: b deletes one and edits the other.
    await b.store.delete(d1.id);
    await b.store.save(DiaryInput(id: d2.id, day: day.addDays(1), title: '乙改過', body: DiaryBody.empty));
    await b.sync.syncNow();
    // a comes back to the first account.
    await asOther.setDiariesOn(false);
    await a.sync.setDiariesOn(true);
    expect(await a.store.byId(d1.id), isNull, reason: 'deleted meanwhile: it doesn\'t come back');
    expect((await a.store.byId(d2.id))!.title, '乙改過');
    await b.sync.syncNow();
    expect(await b.store.byId(d1.id), isNull);
    expect((await b.store.byId(d2.id))!.title, '乙改過');
    expect(cloud.files.values.where((f) => f.name.startsWith('amd_diary_')), hasLength(2), reason: 'nothing doubled');
  });

  // ── The two switches ──

  test('images only with the diaries: not on without them, and the diaries not off before them', () async {
    await expectLater(a.sync.setMediaOn(true), throwsA(isA<SyncProblem>()));
    expect(await a.sync.mediaOn, isFalse);
    await a.sync.setDiariesOn(true);
    await a.sync.setMediaOn(true);
    await expectLater(a.sync.setDiariesOn(false), throwsA(isA<SyncProblem>()));
    expect(await a.sync.diariesOn, isTrue);
    await a.sync.setMediaOn(false);
    await a.sync.setDiariesOn(false);
    expect(await a.sync.diariesOn, isFalse);
  });

  test('how much turning it off downloads: what isn\'t on the phone, whoever uploaded it', () async {
    final id = await oneImage();
    await b.sync.setDiariesOn(true);
    for (final p in [a, b]) {
      expect(await p.sync.bytesToBringBack(), bytes.length);
      await p.sync.resolveImage(id);
      expect(await p.sync.bytesToBringBack(), 0);
    }
  });

  test('a damaged download is no file', () async {
    final id = await oneImage();
    cloud.files[inCloud('$id.jpg')]!.bytes = [1];
    expect(await a.sync.resolveImage(id), isNull);
    expect(a.files, isEmpty);
  });

  // ── Once a day, in step with the diaries ──

  test('any phone clears what no diary uses, and only once', () async {
    final id = await oneImage();
    await b.sync.setDiariesOn(true);
    await b.store.delete((await b.store.diaryOn(day))!.id);
    await reconcile(b);
    expect(cloud.trashed, {inCloud('$id.jpg')});
    cloud.trashed.clear(); // the user wants to keep it
    await reconcile(b);
    expect(cloud.trashed, isEmpty);
  });

  test('what the user takes out of the trash is left alone by every phone, until a diary used it again', () async {
    final id = await oneImage();
    await b.sync.setDiariesOn(true);
    await a.store.delete((await a.store.diaryOn(day))!.id);
    await reconcile(a);
    await b.sync.syncNow();
    cloud.trashed.clear(); // the user, in their Drive
    for (final p in [a, b]) {
      await reconcile(p);
      expect(shown(), ['$id.jpg']);
    }
    final again = await a.store.save(DiaryInput(day: day.addDays(1), title: '又用到', body: bodyWithImage(id)));
    await reconcile(a);
    await a.store.delete(again.id);
    await reconcile(a);
    expect(shown(), isEmpty);
  });

  test('diaries on their way from the cloud are counted', () async {
    for (var i = 0; i < 3; i++) {
      await a.store.save(DiaryInput(day: day.addDays(i), title: '$i', body: DiaryBody.empty));
    }
    await a.sync.setDiariesOn(true);
    final seen = <(int, int)?>[];
    b.sync.arriving.addListener(() {
      final v = b.sync.arriving.value;
      seen.add(v == null ? null : (v.done, v.total));
    });
    await b.sync.setDiariesOn(true);
    expect(seen, [(0, 3), (1, 3), (2, 3), null]);
  });

  test('much to upload or to bring back is told to the phone until it is over, a little isn\'t', () async {
    final id = await oneImage();
    expect(a.long, isEmpty);
    final big = await addImage(a);
    await a.store.imageFile(big).writeAsBytes(List.filled(21 * 1024 * 1024, 1));
    await a.store.save(DiaryInput(day: day.addDays(1), title: '大', body: bodyWithImage(big)));
    cloud.beforeUpload = (_) async => throw const CloudError('network', '連不上');
    await a.sync.syncNow();
    expect(a.long, ['正在上傳圖片與影片（0／1）', null], reason: 'also over when it broke off');
    cloud.beforeUpload = null;
    a.long.clear();
    await a.sync.syncNow();
    expect(a.long, ['正在上傳圖片與影片（0／1）', '正在上傳圖片與影片（1／1）', null]);
    a.long.clear();
    await a.later(const Duration(days: 8));
    await a.sync.syncNow();
    await a.sync.setMediaOn(false);
    expect(a.long.length, 3);
    expect(a.long.last, isNull);
    expect(await a.store.imageFile(id).exists(), isTrue);
  });

  test('uploaded lately, or compared today already: it waits', () async {
    await oneImage();
    await a.store.delete((await a.store.diaryOn(day))!.id);
    await a.store.setSetting(SyncKeys.reconciledDay, null);
    await a.sync.syncNow();
    for (final f in cloud.files.values) {
      f.createdAt = f.createdAt.subtract(const Duration(days: 8));
    }
    await a.sync.syncNow();
    expect(cloud.trashed, isEmpty);
  });

  test('「現在同步」 compares right away although today\'s is done, by the same rules', () async {
    final id = await oneImage();
    await a.sync.syncNow();
    cloud.trashed.add(inCloud('$id.jpg'));
    await a.sync.syncNow();
    expect(shown(), isEmpty, reason: 'by itself only once a day');
    await a.sync.syncNow(interactive: true);
    expect(shown(), ['$id.jpg']);

    await a.store.delete((await a.store.diaryOn(day))!.id);
    await a.sync.syncNow(interactive: true);
    expect(shown(), ['$id.jpg'], reason: 'still not before 7 days');
    cloud.files[inCloud('$id.jpg')]!.createdAt = DateTime.now().subtract(const Duration(days: 8));
    await a.sync.syncNow(interactive: true);
    expect(shown(), isEmpty);
  });

  test('never what this phone hasn\'t seen in a synced diary, nor other files', () async {
    await oneImage();
    final theirs = await addImage(b);
    await b.store.save(DiaryInput(day: day.addDays(3), title: '沒有同步的', body: bodyWithImage(theirs)));
    await b.store.setSetting(SyncKeys.account, 'u1');
    await b.store.setSetting(SyncKeys.media, '1'); // app 2.2.1 allowed it
    await b.sync.syncNow();
    cloud.files['e'] = FakeEntry('全心日記_匯出_1.amd', [1], {}, appData: false);
    await reconcile(a);
    expect(cloud.trashed, isEmpty);
    expect(shown(), contains('$theirs.jpg'));
  });

  test('a phone that syncs only images takes its own out of the trash and clears nothing', () async {
    final id = await oneImage();
    await b.sync.setDiariesOn(true);
    await b.sync.setMediaOn(true);
    await b.store.setSetting(SyncKeys.diaries, null); // app 2.2.1 allowed it
    final unused = await addImage(a);
    final d = await a.store.save(DiaryInput(day: day.addDays(1), title: '圖二', body: bodyWithImage(unused)));
    await a.sync.syncNow();
    await a.store.delete(d.id);
    await a.store.delete((await a.store.diaryOn(day))!.id);
    await reconcile(a);
    expect(cloud.trashed, hasLength(2));
    await reconcile(b);
    expect(shown(), ['$id.jpg']);
  });

  test('a diary whose day is taken here still uses its images', () async {
    final id = await oneImage();
    await b.store.save(DiaryInput(day: day, title: '乙的同一天', body: DiaryBody.empty));
    await b.sync.setDiariesOn(true);
    await reconcile(b);
    await reconcile(b);
    expect(shown(), ['$id.jpg']);
  });

  test('never while a diary from a newer app can\'t be read', () async {
    await oneImage();
    await a.store.delete((await a.store.diaryOn(day))!.id);
    cloud.files['new'] = FakeEntry('amd_diary_x.json', utf8.encode('{"v":2}'), {'u': '5'}, appData: true);
    await reconcile(a);
    expect(a.sync.state, SyncState.ok);
    expect(cloud.trashed, isEmpty);
  });

  test('used, and gone from the cloud: up again from the phone that has it', () async {
    final id = await oneImage();
    await b.sync.setDiariesOn(true);
    await b.sync.setMediaOn(true);
    await b.sync.resolveImage(id);
    cloud.files.remove(inCloud('$id.jpg'));
    await reconcile(a);
    expect(shown(), isEmpty);
    await reconcile(b);
    expect(shown(), ['$id.jpg']);
  });

  test('the whole folder in the trash: the user is told', () async {
    await oneImage();
    cloud.trashedFolders.add('folder:全心日記/圖片');
    await reconcile(a);
    expect(a.sync.lastError, contains('垃圾桶'));
    expect(await a.store.getSetting(SyncKeys.folderTrashed), isNotNull, reason: 'told until it is out of the trash');
    cloud.trashedFolders.clear();
    await a.sync.syncNow();
    expect(await a.store.getSetting(SyncKeys.folderTrashed), isNull);
  });

  test('replaced before it ever went up, while another phone kept the version that has it: it isn\'t lost', () async {
    await a.sync.setDiariesOn(true);
    await a.store.setSetting(SyncKeys.mediaWifiOnly, '1');
    await a.sync.setMediaOn(true);
    onWifi = false;
    final id = await addImage(a);
    final d = await a.store.save(DiaryInput(day: day, title: '圖', body: bodyWithImage(id)));
    await a.sync.syncNow();
    await b.sync.setDiariesOn(true);
    await a.store.save(DiaryInput(id: d.id, day: day, title: '甲拿掉圖', body: DiaryBody.empty));
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await b.store.save(DiaryInput(id: d.id, day: day, title: '乙改標題', body: bodyWithImage(id)));
    expect(await a.store.imageFile(id).exists(), isTrue);
    onWifi = true;
    await b.sync.syncNow();
    await a.sync.syncNow();
    expect(shown(), ['$id.jpg']);
  });

  test('that only copy goes after 7 days when nothing uses it again', () async {
    await a.sync.setDiariesOn(true);
    final id = await addImage(a);
    final d = await a.store.save(DiaryInput(day: day, title: '圖', body: bodyWithImage(id)));
    await a.sync.syncNow();
    await a.store.delete(d.id);
    await a.store.cleanupMedia(onlyOld: true);
    expect(a.files, hasLength(1));
    final eightDays = DateTime.now().subtract(const Duration(days: 8)).millisecondsSinceEpoch;
    await a.store.db.customStatement('UPDATE synced_media SET unused_at = $eightDays');
    await a.store.cleanupMedia(onlyOld: true);
    expect(a.files, isEmpty);
  });
}
