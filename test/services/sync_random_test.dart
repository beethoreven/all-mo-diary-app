import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:allmodiary/core/time.dart';
import 'package:allmodiary/data/database.dart';
import 'package:allmodiary/data/store.dart';
import 'package:allmodiary/domain/diary.dart';
import 'package:allmodiary/services/auth_service.dart';
import 'package:allmodiary/services/drive_store.dart';
import 'package:allmodiary/services/sync_engine.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';

import 'fake_cloud.dart';

/// How many random runs: `--dart-define=RUNS=2000` for a long one, `SEED` for where to start.
const runs = int.fromEnvironment('RUNS', defaultValue: 40);
const seed = int.fromEnvironment('SEED', defaultValue: 1);

class _Storage implements AuthStorage {
  final values = <String, String>{
    'auth_user': jsonEncode({'sub': 'u1', 'email': 'u1@example.com', 'name': null, 'photo': null}),
  };

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String? value) async => value == null ? values.remove(key) : values[key] = value;
}

class _Phone {
  _Phone(this.store, this.sync, this.dir);

  final Store store;
  final SyncEngine sync;
  final Directory dir;

  static Future<_Phone> create(FakeCloud cloud) async {
    final dir = Directory.systemTemp.createTempSync('amd_random_');
    final store = Store(AppDb(NativeDatabase.memory()),
        imagesDir: Directory('${dir.path}/images'), cacheDir: Directory('${dir.path}/cache'));
    final auth = AuthService(_Storage());
    await auth.init();
    return _Phone(
        store,
        SyncEngine(store: store, auth: auth, cloud: ({required interactive}) => cloud, retryPause: Duration.zero),
        dir);
  }

  List<File> get files => dir.listSync(recursive: true).whereType<File>().toList();

  /// The phone as it is [time] later: every file was last touched that much earlier. [unused]: and went out
  /// of use. Not while the phones are still at it: an image that never went up, taken out here for more than
  /// Timing.onlyCopyKeep before the other phone sends a version that has it, is gone by design.
  Future<void> later(Duration time, {bool unused = false}) async {
    for (final f in files) {
      try {
        await f.setLastModified((await f.lastModified()).subtract(time));
      } on FileSystemException {
        // Moved meanwhile.
      }
    }
    if (unused) await store.db.customStatement('UPDATE synced_media SET unused_at = unused_at - ${time.inMilliseconds}');
  }

  Future<List<DiaryRow>> diaries() async =>
      [for (final r in await store.allDiaryRows()) if (!r.deleted) r]..sort((a, b) => a.day.compareTo(b.day));
}

/// Two phones and one cloud, everything at random and overlapping: writing, editing, deleting, syncing,
/// looking at images, clean-ups, the image switch, days going by, the network failing, Android clearing the
/// cache. In the end both phones hold the same diaries, each the version written last, with every image;
/// and nothing is left behind that nobody will clear.
///
/// The phones write on days of their own: two new diaries for one day isn't handled yet.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  for (var run = seed; run < seed + runs; run++) {
    test('run $run', () async {
      final r = Random(run);
      GoogleSignInPlatform.instance = FakeGoogle();
      var clock = DateTime.now();
      TimeRules.now = () => clock = clock.add(const Duration(milliseconds: 7));
      addTearDown(() => TimeRules.now = DateTime.now);
      final cloud = FakeCloud();
      final phones = [await _Phone.create(cloud), await _Phone.create(cloud)];
      for (final p in phones) {
        addTearDown(() async {
          await p.sync.whenIdle();
          p.sync.dispose();
          await p.store.db.close();
          p.dir.deleteSync(recursive: true);
        });
        await p.sync.setDiariesOn(true);
        await p.sync.setMediaOn(true);
      }
      Future<void> hiccup() async {
        if (r.nextInt(3) == 0) await Future<void>.delayed(Duration(microseconds: r.nextInt(800)));
        if (r.nextInt(25) == 0) throw const CloudError('network', 'no');
      }

      cloud
        ..beforeList = hiccup
        ..beforeRead = hiccup
        ..beforeAnswer = ((_) => hiccup())
        ..beforeDownload = ((_) => hiccup())
        ..beforeUpload = ((_) => hiccup())
        ..beforeUploadAnswer = (_) => hiccup();

      /// What was written last in each diary: its text, or null once deleted. With its time, as the phones
      /// count it.
      final last = <String, (int, String?)>{};
      final contents = <String, String>{};
      var marks = 0;
      final days = [0, 1000];

      Future<void> note(_Phone p, String id) async {
        final row = (await p.store.allDiaryRows()).singleWhere((x) => x.id == id);
        if (row.updatedAt >= (last[id]?.$1 ?? 0)) last[id] = (row.updatedAt, row.deleted ? null : row.title);
      }

      Future<String> body(_Phone p, String? before) async {
        final ids = [if (before != null && r.nextBool()) ...DiaryBody.imageIds(before)];
        for (var i = r.nextInt(3); i > 0; i--) {
          final id = Store.newId();
          contents[id] = 'picture $id';
          final f = p.store.imageFile(id);
          await f.parent.create(recursive: true);
          await f.writeAsString(contents[id]!);
          await p.store.addImage(id);
          ids.add(id);
        }
        return jsonEncode([
          for (final id in ids) {'insert': {DiaryBody.imageType: ImageRef(id, 1, 1).encode()}},
          {'insert': '\n'},
        ]);
      }

      Future<void> act(int i) async {
        final p = phones[i];
        final all = await p.diaries();
        final pick = all.isEmpty ? null : all[r.nextInt(all.length)];
        switch (r.nextInt(14)) {
          case 0 || 1:
            final d = await p.store.save(DiaryInput(
                day: const Day(2026, 1, 1).addDays(days[i]++), title: 'm${marks++}', body: await body(p, null)));
            await note(p, d.id);
          case 2 || 3 || 4 when pick != null:
            final text = await body(p, pick.body);
            try {
              await p.store.save(
                  DiaryInput(id: pick.id, day: Day.parse(pick.day), title: 'm${marks++}', body: text));
              await note(p, pick.id);
            } on InputProblem {
              // Deleted by the other phone while it was open.
            }
          case 5 when pick != null:
            await p.store.delete(pick.id);
            await note(p, pick.id);
          case 6 || 7 when pick != null:
            for (final id in DiaryBody.imageIds(pick.body)) {
              final got = await p.sync.resolveImage(id);
              try {
                if (got != null) expect(await got.readAsString(), contents[id]);
              } on PathNotFoundException {
                // Given up or cleared right after.
              }
            }
          case 8:
            await p.store.cleanupMedia(onlyOld: true);
          case 9:
            await p.later(const Duration(days: 3));
          case 10:
            for (final f in cloud.files.values) {
              f.createdAt = f.createdAt.subtract(const Duration(days: 3));
            }
            clock = clock.add(const Duration(days: 1));
          case 11 when p.store.cacheDir.existsSync():
            p.store.cacheDir.deleteSync(recursive: true); // Android
          case 12:
            try {
              await p.sync.setMediaOn(!await p.sync.mediaOn);
            } on CloudError {
              // Broken off: it stays on.
            }
          default:
            await p.sync.syncNow();
        }
      }

      for (var step = 0; step < 60; step++) {
        // One person per phone: their own actions follow each other, the rest overlaps.
        final i = r.nextInt(2);
        await Future.wait([act(i), if (r.nextBool()) act(1 - i), if (r.nextInt(3) == 0) phones[i].sync.syncNow()]);
      }

      // Quiet again: both settle.
      cloud
        ..beforeList = null
        ..beforeRead = null
        ..beforeAnswer = null
        ..beforeDownload = null
        ..beforeUpload = null
        ..beforeUploadAnswer = null;
      for (final p in phones) {
        await p.sync.whenIdle();
        await p.sync.setMediaOn(true);
      }
      for (var i = 0; i < 4; i++) {
        clock = clock.add(const Duration(days: 1));
        for (final p in phones) {
          await p.sync.whenIdle();
          await p.sync.syncNow();
          expect(p.sync.state, SyncState.ok);
        }
      }

      final wanted = {for (final e in last.entries) if (e.value.$2 != null) e.key: e.value.$2};
      for (final p in phones) {
        expect({for (final d in await p.diaries()) d.id: d.title}, wanted);
        for (final id in (await p.store.mediaInUse()).keys) {
          expect(await (await p.sync.resolveImage(id))?.readAsString(), contents[id], reason: '$id lost');
        }
      }

      // A fortnight later nothing is left: on the phones only text, in the cloud only what diaries use.
      for (final f in cloud.files.values) {
        f.createdAt = f.createdAt.subtract(const Duration(days: 14));
      }
      for (var i = 0; i < 2; i++) {
        clock = clock.add(const Duration(days: 1));
        for (final p in phones) {
          await p.store.cleanupMedia();
          await p.later(const Duration(days: 8), unused: true);
          await p.store.cleanupMedia();
          await p.sync.syncNow();
          expect(p.files, isEmpty);
        }
      }
      expect({
        for (final e in cloud.files.entries)
          if (!e.value.appData && !cloud.trashed.contains(e.key)) e.value.name.split('.').first,
      }, (await phones[0].store.mediaInUse()).keys.toSet());
    });
  }
}
