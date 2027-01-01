import 'dart:io';

import 'package:drift/drift.dart';

import '../core/constants.dart';
import '../core/files.dart';
import '../core/log.dart';
import '../core/text.dart';
import '../core/text.dart' as text_rules show newId;
import '../core/time.dart';
import '../domain/diary.dart';
import '../domain/mood.dart';
import '../domain/search.dart';
import 'database.dart';

/// Setting keys.
abstract final class Keys {
  static const userName = 'user_name';
  static const weekStart = 'week_start'; // 'monday' (default) | 'sunday'
  static const theme = 'theme'; // 'system' (default) | 'light' | 'dark'

  /// Whose the diaries on this phone are: the Google account (sub) that first signed in with them here, and
  /// its e-mail for telling the user. Another account can't sign in until they are deleted, by signing out
  /// with this one (AuthService.signIn, services/account_wipe.dart). In the database, so they go with the
  /// diaries into Android's backup and come back with them.
  static const dataOwner = 'data_owner';
  static const dataOwnerEmail = 'data_owner_email';
}

/// A user-facing reason a save was refused.
class InputProblem implements Exception {
  const InputProblem(this.message);

  final String message;

  @override
  String toString() => message;
}

/// What became of a diary that came from the cloud (Store.applyRemote).
enum Applied {
  done,

  /// Changed here meanwhile: the next pass looks at it again.
  changedHere,

  /// Another live diary has that day already. Two phones writing the same day isn't handled yet: nothing
  /// is overwritten, and the cloud's stays as it is.
  dayTaken,
}

/// All reads and writes of local data go through here.
class Store {
  Store(this.db,
      {required this.imagesDir, Directory? videosDir, Directory? cacheDir, Directory? videoCacheDir, Directory? downloadDir})
      : videosDir = videosDir ?? Directory('${imagesDir.path}_videos'),
        cacheDir = cacheDir ?? Directory('${imagesDir.path}_cache'),
        videoCacheDir = videoCacheDir ?? Directory('${(videosDir ?? Directory('${imagesDir.path}_videos')).path}_cache'),
        downloadDir = downloadDir ?? Directory('${imagesDir.path}_downloads');

  final AppDb db;

  /// files/images/: one JPEG per image id.
  final Directory imagesDir;

  /// files/videos/: one MP4 per video id.
  final Directory videosDir;

  /// cache/images/: cloud-only images downloaded for display.
  final Directory cacheDir;

  /// cache/videos/: cloud-only videos downloaded for playing.
  final Directory videoCacheDir;

  /// files/work/download/: what is still on its way into the two cache folders. Not in them: Android empties
  /// those whenever storage runs low, even while the app is in use.
  final Directory downloadDir;

  static String newId() => text_rules.newId();

  // ── Settings ───────────────────────────────────────────────

  Stream<Map<String, String>> watchSettings() =>
      db.select(db.settings).watch().map((rows) => {for (final r in rows) r.key: r.value});

  Future<String?> getSetting(String key) async =>
      (await (db.select(db.settings)..where((t) => t.key.equals(key))).getSingleOrNull())?.value;

  /// Stores a setting; null deletes it.
  ///
  /// The same value again isn't written: every write starts over whatever watches the settings (the
  /// screens, the calendar), and the sync and the daily check note down a lot that rarely changes. Read
  /// and written in one transaction, so a later call can't be skipped for an earlier one.
  Future<void> setSetting(String key, String? value) => db.transaction(() async {
        if (await getSetting(key) == value) return;
        value == null
            ? await deleteSetting(key)
            : await db.into(db.settings).insertOnConflictUpdate(SettingsCompanion.insert(key: key, value: value));
      });

  Future<void> deleteSetting(String key) => (db.delete(db.settings)..where((t) => t.key.equals(key))).go();

  Future<Map<String, String>> allSettings() async =>
      {for (final r in await db.select(db.settings).get()) r.key: r.value};

  // ── Diaries ────────────────────────────────────────────────

  Diary _diary(DiaryRow r) => Diary(
        id: r.id,
        day: Day.parse(r.day),
        title: r.title,
        body: r.body,
        bodyPlain: r.bodyPlain,
        mood: Mood.tryParse(r.mood),
        createdAt: r.createdAt,
        updatedAt: r.updatedAt,
      );

  SimpleSelectStatement<$DiariesTable, DiaryRow> _alive() =>
      db.select(db.diaries)..where((t) => t.deleted.equals(false));

  /// Live diaries whose day starts with [prefix] ('2026-', '2026-11-', '2026-11-10'), oldest first.
  Stream<List<Diary>> watchPrefix(String prefix) => (_alive()
        ..where((t) => t.day.like('$prefix%'))
        ..orderBy([(t) => OrderingTerm.asc(t.day)]))
      .watch()
      .map((rows) => rows.map(_diary).toList());

  Stream<List<Diary>> watchMonth(int year, int month) => watchPrefix(DayFilter(year: year, month: month).prefix);

  Stream<List<Diary>> watchAll() =>
      (_alive()..orderBy([(t) => OrderingTerm.asc(t.day)])).watch().map((rows) => rows.map(_diary).toList());

  Future<Diary?> byId(String id) async {
    final r = await (_alive()..where((t) => t.id.equals(id))).getSingleOrNull();
    return r == null ? null : _diary(r);
  }

  Future<Diary?> diaryOn(Day day) async {
    final r = await (_alive()..where((t) => t.day.equals(day.toString()))).getSingleOrNull();
    return r == null ? null : _diary(r);
  }

  /// Saves a new or edited diary and drops its draft. Throws [InputProblem] when the title is
  /// missing or too long, or another diary already has that day.
  Future<Diary> save(DiaryInput input, {String? draftKey}) async {
    final title = TextRules.clean(input.title);
    if (title.isEmpty) throw const InputProblem('請輸入標題');
    if (TextRules.length(title) > Limits.titleMaxChars) {
      throw const InputProblem('標題最多 ${Limits.titleMaxChars} 個字');
    }
    final now = TimeRules.nowMs();
    final id = input.id ?? newId();
    await db.transaction(() async {
      final other = await diaryOn(input.day);
      if (other != null && other.id != id) throw const InputProblem('這天已經有日記了');
      final plain = DiaryBody.plainText(input.body);
      if (input.id == null) {
        await db.into(db.diaries).insert(DiariesCompanion.insert(
              id: id,
              day: input.day.toString(),
              title: title,
              body: input.body,
              bodyPlain: plain,
              mood: Value(input.mood?.code),
              createdAt: now,
              updatedAt: now,
            ));
      } else {
        final n = await (db.update(db.diaries)..where((t) => t.id.equals(id) & t.deleted.equals(false))).write(
          DiariesCompanion(
            day: Value(input.day.toString()),
            title: Value(title),
            body: Value(input.body),
            bodyPlain: Value(plain),
            mood: Value(input.mood?.code),
            updatedAt: Value(await _laterThan(id, now)),
            dirty: const Value(true),
          ),
        );
        if (n == 0) throw const InputProblem('這篇日記已經被刪除了');
      }
      if (draftKey != null) await deleteDraft(draftKey);
    });
    await _tidyUp();
    return (await (db.select(db.diaries)..where((t) => t.id.equals(id))).map(_diary).getSingle());
  }

  /// [now], or just after the version it replaces: that may come from a phone whose clock is ahead, and a
  /// change made here would then count as the older one and be replaced by the next sync.
  Future<int> _laterThan(String id, int now) async {
    final before = (await (db.select(db.diaries)..where((t) => t.id.equals(id))).getSingleOrNull())?.updatedAt ?? 0;
    return now > before ? now : before + 1;
  }

  /// Deletes a diary: marks it deleted (kept as a tombstone for sync) and removes its images and videos.
  Future<void> delete(String id) async {
    await tombstone(id);
    await _tidyUp();
  }

  /// Once a diary is saved or deleted: the images and videos it no longer uses.
  ///
  /// ★ Never fails. The diary is stored by now, and an error here would say that it isn't (saving it
  ///   again would then find its day taken).
  Future<void> _tidyUp() async {
    try {
      await cleanupMedia();
    } catch (e) {
      AppLog.warn('store.tidy_up_failed', {'type': e.runtimeType.toString()});
    }
  }

  /// Marks a diary deleted and drops its draft, nothing else (the caller cleans up images and videos).
  Future<void> tombstone(String id) async {
    final now = await _laterThan(id, TimeRules.nowMs());
    await (db.update(db.diaries)..where((t) => t.id.equals(id))).write(DiariesCompanion(
      deleted: const Value(true),
      dirty: const Value(true),
      updatedAt: Value(now),
      // The tombstone syncs to Drive: it keeps only the id and day, never the title, text or mood
      // (privacy policy: deleting a diary deletes it from the user's Drive too).
      title: const Value(''),
      body: const Value(DiaryBody.empty),
      bodyPlain: const Value(''),
      mood: const Value(null),
    ));
    await deleteDraft('edit:$id');
  }

  // ── Drafts ─────────────────────────────────────────────────

  static String newDraftKey(Day day) => 'new:$day';

  static String editDraftKey(String diaryId) => 'edit:$diaryId';

  Future<void> saveDraft(
          {required String key, String? diaryId, required Day day, required String title, required String body, Mood? mood}) =>
      db.into(db.drafts).insertOnConflictUpdate(DraftsCompanion.insert(
            key: key,
            diaryId: Value(diaryId),
            day: day.toString(),
            title: title,
            body: body,
            mood: Value(mood?.code),
            updatedAt: TimeRules.nowMs(),
          ));

  Future<DraftRow?> draft(String key) => (db.select(db.drafts)..where((t) => t.key.equals(key))).getSingleOrNull();

  Future<List<DraftRow>> drafts() => (db.select(db.drafts)..orderBy([(t) => OrderingTerm.desc(t.updatedAt)])).get();

  Future<void> deleteDraft(String key) => (db.delete(db.drafts)..where((t) => t.key.equals(key))).go();

  /// Counts for the feedback snapshot (numbers only, never titles or text).
  Future<Map<String, int>> counts() async {
    final alive = await _alive().get();
    final media = await mediaRows();
    final images = media.where((r) => r.kind == MediaKind.image.code);
    final videos = media.where((r) => r.kind == MediaKind.video.code);
    return {
      'diaries': alive.length,
      'diaries_unsynced': alive.where((r) => r.dirty).length,
      'images': images.length,
      'images_cloud_only': images.where((r) => !r.hasLocal).length,
      'videos': videos.length,
      'videos_cloud_only': videos.where((r) => !r.hasLocal).length,
      'drafts': (await db.select(db.drafts).get()).length,
    };
  }

  // ── Signing out ────────────────────────────────────────────

  /// What this phone has written that the cloud doesn't have yet: live diaries changed since they last went
  /// up, and every draft (drafts never sync). Deleted ones aren't counted: what would be lost is a deletion,
  /// not something written.
  Future<({int diaries, int drafts})> notSentToCloud() async {
    final r = await db.customSelect(
      'SELECT (SELECT COUNT(*) FROM diaries WHERE deleted = 0 AND dirty = 1) AS diaries, '
      '(SELECT COUNT(*) FROM drafts) AS drafts',
    ).getSingle();
    return (diaries: r.read<int>('diaries'), drafts: r.read<int>('drafts'));
  }

  /// The images and videos that would be lost with the phone's own files, for signing out: those a diary
  /// or a draft uses, and those whose diary went to the cloud as text while they never went up themselves
  /// (kept for another phone's version, see [cleanupMedia]). The cloud isn't asked: a file that is still the
  /// phone's own wasn't given up, so the cloud's copy was never found to be this one.
  Future<List<(String id, MediaKind kind)>> ownMediaToKeep() async {
    final used = await mediaInUse();
    final synced = await syncedMedia();
    final rows = {for (final r in await mediaRows()) r.id: r};
    return [
      for (final kind in MediaKind.values)
        for (final (id, _) in await _mediaIn(_dir(kind), kind))
          if (used.containsKey(id) || synced.containsKey(id) && rows[id]?.cloudFileId == null) (id, kind),
    ];
  }

  /// The images and videos a diary or a draft uses that are on the phone only as a cached copy. The cloud is
  /// to have them; whether it does has to be asked (SyncEngine.beforeSignOut).
  Future<List<(String id, MediaKind kind)>> cachedMediaInUse() async {
    final used = await mediaInUse();
    return [
      for (final kind in MediaKind.values)
        for (final (id, _) in await _mediaIn(_cacheDir(kind), kind))
          if (used.containsKey(id) && !await mediaFile(id, kind).exists()) (id, kind),
    ];
  }

  /// Deletes every diary (deleted ones too), draft and media record, and every setting but [keep], in one
  /// transaction. Signing out only (services/account_wipe.dart), and only once nothing can sync any more.
  ///
  /// ★ Rows are taken out, not marked deleted ([delete] leaves a mark that a sync would carry to the cloud).
  ///   Through drift's own delete, so that what watches the tables hears of it: the gate goes back to the
  ///   first-launch page.
  Future<void> deleteAllLocalData({required Set<String> keep}) => db.transaction(() async {
        await db.delete(db.drafts).go();
        await db.delete(db.diaries).go();
        await db.delete(db.media).go();
        await db.delete(db.syncedMedia).go();
        await (db.delete(db.settings)..where((t) => t.key.isNotIn(keep))).go();
      });

  /// The phone's own images and videos and the cached ones, with whatever work under way left there (`.part`
  /// files). Throws when one can't be deleted.
  Future<void> deleteAllLocalFiles() async {
    for (final dir in [imagesDir, videosDir, cacheDir, videoCacheDir, downloadDir]) {
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  }

  // ── Sync (lib/services/sync_engine.dart) ──────────────────

  /// Every diary row, deleted ones (tombstones) included.
  Future<List<DiaryRow>> allDiaryRows() => db.select(db.diaries).get();

  /// After an upload: clean, unless the diary changed again meanwhile (then it uploads next time).
  Future<void> markClean(String id, int uploadedUpdatedAt) =>
      (db.update(db.diaries)..where((t) => t.id.equals(id) & t.updatedAt.equals(uploadedUpdatedAt)))
          .write(const DiariesCompanion(dirty: Value(false)));

  /// Marks every diary as needing upload (sync turned on, or now syncing to a different account).
  Future<void> markAllDirty() => db.update(db.diaries).write(const DiariesCompanion(dirty: Value(true)));

  /// A diary as it is now, to be uploaded. What it uses counts as seen in the cloud from here on
  /// ([syncedMedia]).
  ///
  /// ★ Read and noted in one: between the two the diary could be saved without an image, and the image
  ///   deleted ([cleanupMedia]), while this text goes to the cloud naming it.
  Future<DiaryRow> takeForUpload(String id) => db.transaction(() async {
        final row = await (db.select(db.diaries)..where((t) => t.id.equals(id))).getSingle();
        await noteSynced(DiaryBody.mediaIds(row.body));
        return row;
      });

  /// Applies a diary that came from the cloud, unless the one here is newer by now or changed here.
  ///
  /// ★ Asked in the same transaction that writes it: downloading took a while, and the user may have saved
  ///   the diary meanwhile. What was just written must never be replaced by an older text.
  Future<Applied> applyRemote(DiaryRow remote) async {
    return db.transaction(() async {
      final mine = await (db.select(db.diaries)..where((t) => t.id.equals(remote.id))).getSingleOrNull();
      if (mine != null && (mine.updatedAt > remote.updatedAt || mine.updatedAt == remote.updatedAt && mine.dirty)) {
        return Applied.changedHere;
      }
      await noteSynced(DiaryBody.mediaIds(remote.body));
      if (!remote.deleted) {
        final other = await (_alive()..where((t) => t.day.equals(remote.day) & t.id.equals(remote.id).not()))
            .getSingleOrNull();
        if (other != null) return Applied.dayTaken;
      }
      // Newer wins: a change made here that hadn't gone up yet is replaced. Left in the log (never the text),
      // so that a lost edit can be traced.
      if (mine != null && mine.dirty) AppLog.warn('sync.unsent_replaced', {'deleted': remote.deleted});
      // toCompanion(false): a row object leaves its null columns out of the update, so a mood taken
      // away on the other phone would otherwise stay here.
      await db.into(db.diaries).insertOnConflictUpdate(remote.copyWith(dirty: false).toCompanion(false));
      return Applied.done;
    });
  }

  // ── Images and videos ──────────────────────────────────────

  Directory _dir(MediaKind kind) => kind == MediaKind.video ? videosDir : imagesDir;

  Directory _cacheDir(MediaKind kind) => kind == MediaKind.video ? videoCacheDir : cacheDir;

  File mediaFile(String id, MediaKind kind) => File('${_dir(kind).path}/$id.${kind.ext}');

  /// The download of a cloud-only file, see [dueCached] (Android may clear it too; it downloads again).
  File cachedMediaFile(String id, MediaKind kind) => File('${_cacheDir(kind).path}/$id.${kind.ext}');

  File imageFile(String id) => mediaFile(id, MediaKind.image);

  File cachedImageFile(String id) => cachedMediaFile(id, MediaKind.image);

  File videoFile(String id) => mediaFile(id, MediaKind.video);

  File cachedVideoFile(String id) => cachedMediaFile(id, MediaKind.video);

  Future<void> addMedia(String id, MediaKind kind) => db.into(db.media).insertOnConflictUpdate(
      MediaCompanion.insert(id: id, kind: Value(kind.code), createdAt: TimeRules.nowMs(), hasLocal: const Value(true)));

  Future<void> addImage(String id) => addMedia(id, MediaKind.image);

  Future<void> addVideo(String id) => addMedia(id, MediaKind.video);

  Future<MediaRow?> mediaRow(String id) => (db.select(db.media)..where((t) => t.id.equals(id))).getSingleOrNull();

  Future<List<MediaRow>> mediaRows() => db.select(db.media).get();

  /// Notes where a file is in the cloud. [md5] is what the cloud reported for its copy; null when it
  /// reported none. false when the file has no row (any more).
  Future<bool> setMediaCloud(String id, {required String fileId, required String? md5}) async =>
      await (db.update(db.media)..where((t) => t.id.equals(id)))
          .write(MediaCompanion(cloudFileId: Value(fileId), cloudMd5: Value(md5))) >
      0;

  Future<void> setMediaLocal(String id, bool hasLocal) =>
      (db.update(db.media)..where((t) => t.id.equals(id))).write(MediaCompanion(hasLocal: Value(hasLocal)));

  /// Forgets where files are in the cloud: every file's place, or only that of [id].
  Future<void> forgetMediaCloud([String? id]) {
    final rows = db.update(db.media);
    if (id != null) rows.where((t) => t.id.equals(id));
    return rows.write(const MediaCompanion(cloudFileId: Value(null), cloudMd5: Value(null)));
  }

  /// Notes that an image or video is nowhere: not on the phone, and looked for in the cloud in vain.
  Future<void> markLost(String id, MediaKind kind) async {
    await addMedia(id, kind);
    await forgetMediaCloud(id);
    await setMediaLocal(id, false);
  }

  /// The images and videos seen in a diary that is in the cloud, with since when they are unused here.
  Future<Map<String, int?>> syncedMedia() async =>
      {for (final r in await db.select(db.syncedMedia).get()) r.id: r.unusedAt};

  Future<void> noteSynced(Iterable<String> ids) => db.batch((b) => b.insertAll(
      db.syncedMedia, [for (final id in ids) SyncedMediaCompanion.insert(id: id)],
      mode: InsertMode.insertOrIgnore));

  /// Notes what the diaries that are up to date with the cloud use.
  Future<void> noteAllSynced() async {
    final rows = await (_alive()..where((t) => t.dirty.equals(false))).get();
    final known = await syncedMedia();
    await noteSynced({for (final r in rows) ...DiaryBody.mediaIds(r.body)}.difference(known.keys.toSet()));
  }

  /// Forgets one of them, or all (another account's Drive).
  Future<void> forgetSynced([String? id]) {
    final rows = db.delete(db.syncedMedia);
    if (id != null) rows.where((t) => t.id.equals(id));
    return rows.go();
  }

  /// Whether an image or video nothing here uses any more has to stay for now; see [Timing.onlyCopyKeep].
  Future<bool> _onlyCopy(String id, Map<String, int?> synced) async {
    if (!synced.containsKey(id) || (await mediaRow(id))?.cloudFileId != null) return false;
    final now = DateTime.now().millisecondsSinceEpoch, since = synced[id];
    // Later than now: the phone's clock was ahead then.
    if (since != null && since <= now) return now - since <= Timing.onlyCopyKeep.inMilliseconds;
    await _setUnusedAt(id, now);
    return true;
  }

  Future<void> _setUnusedAt(String id, int? at) =>
      (db.update(db.syncedMedia)..where((t) => t.id.equals(id))).write(SyncedMediaCompanion(unusedAt: Value(at)));

  Future<void> deleteMediaRow(String id) => (db.delete(db.media)..where((t) => t.id.equals(id))).go();

  /// The bodies of the live diaries and of the drafts.
  ///
  /// ★ Both as of the same moment. Saving a diary moves its text out of the draft: read one after the
  ///   other, a new diary could be in neither, and its images would count as unused.
  Future<({List<String> diaries, List<String> drafts})> _bodies() => db.transaction(() async => (
        diaries: [for (final r in await _alive().get()) r.body],
        drafts: [for (final d in await db.select(db.drafts).get()) d.body],
      ));

  /// Image and video ids used by live diaries and by drafts.
  Future<({Set<String> diaries, Set<String> drafts})> usedMediaIds() async {
    final bodies = await _bodies();
    return (
      diaries: {for (final body in bodies.diaries) ...DiaryBody.mediaIds(body)},
      drafts: {for (final body in bodies.drafts) ...DiaryBody.mediaIds(body)},
    );
  }

  /// Every image and video a live diary or a draft uses.
  Future<Map<String, MediaKind>> mediaInUse() async {
    final bodies = await _bodies();
    return {
      for (final body in bodies.diaries.followedBy(bodies.drafts)) ...{
        for (final id in DiaryBody.imageIds(body)) id: MediaKind.image,
        for (final id in DiaryBody.videoIds(body)) id: MediaKind.video,
      },
    };
  }

  /// Makes the table say what really is in files/images and files/videos: a file without a row gets
  /// one (images written before the table existed, an import the app was closed during), and a row
  /// that says "only in the cloud" although the file is here is corrected (the app was closed while
  /// bringing it back). Otherwise the sync would never upload such a file, or never free it.
  Future<void> recordLocalFiles() async {
    final known = {for (final r in await mediaRows()) r.id: r};
    for (final kind in MediaKind.values) {
      for (final (id, _) in await _mediaIn(_dir(kind), kind)) {
        final row = known[id];
        if (row == null) {
          await addMedia(id, kind);
        } else if (!row.hasLocal) {
          await setMediaLocal(id, true);
        }
      }
    }
  }

  /// Deletes phone copies of images and videos no live diary or draft uses. Files touched in the last
  /// minute are kept: the editor may hold a just-added one that isn't in a draft yet. So is, for a while,
  /// the only copy of one whose diary is in the cloud ([Timing.onlyCopyKeep]). Rows of files that also
  /// have a cloud copy stay: the sync clears the cloud copy, then the row.
  ///
  /// Files in the cache folder that nothing uses go too, however new they are.
  ///
  /// ★ Not for a moment when a diary may be open for editing (returning to the app, a sync pass, the end
  ///   of an import): an image taken out of the text is in no draft any more, but undo can still bring
  ///   it back. With [onlyOld] it is safe then too: it leaves everything that was added or looked at
  ///   within [Timing.cacheKeep], as what an open diary shows was.
  Future<void> cleanupMedia({bool onlyOld = false}) async {
    final cutoff = DateTime.now().subtract(onlyOld ? Timing.cacheKeep : const Duration(minutes: 1));
    final abandoned = DateTime.now().subtract(Timing.partAbandoned);
    // ★ The folders first, then what is in use: a file that came after this list isn't touched, and
    //   whatever came before is in a diary or a draft by the time they are read, or too new. Their
    //   times are read now for the same reason: an imported one gets an old time once a diary uses it
    //   (markUnseen), and must not look unused and old because of it.
    final files = <(MediaKind, File, DateTime)>[];
    for (final kind in MediaKind.values) {
      for (final file in await _filesIn(_dir(kind))) {
        try {
          files.add((kind, file, await file.lastModified()));
        } on FileSystemException {
          // Gone meanwhile: an import or a download under way gave its `.part` file the final name.
        }
      }
    }
    final cached = [
      for (final kind in MediaKind.values)
        for (final (id, file) in await _mediaIn(_cacheDir(kind), kind)) (id, kind, file),
    ];
    final keep = (await mediaInUse()).keys.toSet();
    // With the diaries not synced no other phone's version can ask for a file again.
    final synced = await getSetting('sync_diaries') == '1' ? await syncedMedia() : const <String, int?>{};
    for (final MapEntry(key: id, value: unusedAt) in synced.entries) {
      if (unusedAt != null && keep.contains(id)) await _setUnusedAt(id, null);
    }
    for (final (kind, file, modified) in files) {
      try {
        if (file.path.endsWith('.part')) {
          // Left by a download back to the phone (SyncEngine._bringBack) or by shrinking a video
          // (VideoService.add) that the app was closed during.
          if (modified.isBefore(abandoned)) await file.delete();
          continue;
        }
        final id = _idOf(file, kind);
        if (id == null || keep.contains(id)) continue;
        // ★ Asked first: its time starts when it is found unused, not only once the file is old as well.
        if (await _onlyCopy(id, synced) || modified.isAfter(cutoff)) continue;
        await file.delete();
        // ★ Whether the cloud has it is asked in the statement itself: an upload may be writing that into
        //   the row right now, and a row deleted after that would leave the cloud's copy there for good.
        await (db.delete(db.media)..where((t) => t.id.equals(id) & t.cloudFileId.isNull())).go();
        await setMediaLocal(id, false);
      } on FileSystemException {
        // Gone meanwhile.
      }
    }
    for (final (id, kind, file) in cached) {
      // The phone's own copy is always used first.
      if (keep.contains(id) && !await mediaFile(id, kind).exists()) continue;
      if (onlyOld && !await isDue(id, kind)) continue;
      await deleteIfThere(file);
    }
  }

  // ── Copies of images and videos that are in the cloud ──────
  //
  // What was just uploaded, and what was downloaded to be looked at, stays in the cache folder for a
  // while. Android clears that folder when storage runs low, or when the app wasn't opened for months;
  // that is no end to rely on, so the app ends these files itself. It goes by the files in the folder,
  // not by the media table: a file another phone uploaded has no row here.

  /// Notes that the phone's file of an image or video is being looked at now (its modified time is
  /// when it was added or last looked at). false when it isn't there any more.
  Future<bool> markSeen(File file) async {
    try {
      await file.setLastModified(DateTime.now());
      return true;
    } on FileSystemException {
      return file.exists();
    }
  }

  /// Notes that nobody has looked at the phone's own file: it came in with many others (an import, the
  /// cloud switch turned off). Once the cloud has it, it doesn't stay for a while like one just added.
  Future<void> markUnseen(String id, MediaKind kind) async {
    try {
      await mediaFile(id, kind).setLastModified(DateTime(2000));
    } on FileSystemException {
      // Gone, or it keeps its time: then it stays a while after all.
    }
  }

  /// Gives up the phone's own file, which the cloud has: it becomes a cached one, or goes at once when
  /// nobody has looked at it for [Timing.cacheKeep].
  ///
  /// A move, so no room is needed: a full phone is what the cloud switch is turned on for. Where the
  /// cache folder is storage of its own and nothing can be moved there, the file just goes.
  Future<void> giveUpOwn(String id, MediaKind kind) async {
    final own = mediaFile(id, kind), cached = cachedMediaFile(id, kind);
    try {
      if (DateTime.now().difference(await own.lastModified()) <= Timing.cacheKeep) {
        await cached.parent.create(recursive: true);
        await own.rename(cached.path);
      }
    } on FileSystemException catch (e) {
      AppLog.warn('store.not_kept_cached', {'type': e.runtimeType.toString()});
    }
    if (await own.exists()) await own.delete();
    await setMediaLocal(id, false);
  }

  /// The cached images and videos nobody has looked at for [Timing.cacheKeep].
  ///
  /// ★ Being old is no reason to delete one that a diary uses: it may be the last copy there is. The
  ///   sync asks the cloud first (SyncEngine).
  Future<List<(String id, MediaKind kind)>> dueCached() async {
    final now = DateTime.now();
    final due = <(String, MediaKind)>[];
    for (final kind in MediaKind.values) {
      for (final (id, file) in await _mediaIn(_cacheDir(kind), kind)) {
        try {
          final unseen = now.difference(await file.lastModified());
          if (unseen > Timing.cacheKeep) due.add((id, kind));
          // The phone's clock was ahead then: counts from now, or it would stay until that day.
          if (unseen < const Duration(minutes: -1)) await file.setLastModified(now);
        } on FileSystemException {
          // Gone meanwhile.
        }
      }
    }
    return due;
  }

  /// Whether that (still) holds for one of them: somebody may have opened it since.
  Future<bool> isDue(String id, MediaKind kind) async {
    try {
      return DateTime.now().difference(await cachedMediaFile(id, kind).lastModified()) > Timing.cacheKeep;
    } on FileSystemException {
      return false;
    }
  }

  Future<void> dropCached(String id, MediaKind kind) => deleteIfThere(cachedMediaFile(id, kind));

  /// Gives the phone a file of its own from the cached one. false when none is cached. With [move] the
  /// cached one is gone afterwards, and no room is needed for a second one. Without, it stays until the
  /// next clean-up ([cleanupMedia]).
  Future<bool> takeFromCache(String id, MediaKind kind, {bool move = false}) async {
    final cached = cachedMediaFile(id, kind), own = mediaFile(id, kind);
    if (!await cached.exists()) return false;
    await own.parent.create(recursive: true);
    if (move) {
      try {
        await cached.rename(own.path);
        await addMedia(id, kind);
        return true;
      } on FileSystemException {
        // Android may count the cache folder as storage of its own, where nothing moves out of.
      }
    }
    // Under a temporary name until it is whole, like every other file that comes in.
    final part = File('${own.path}.${newId()}.part');
    try {
      await cached.copy(part.path);
      await part.rename(own.path);
    } on PathNotFoundException {
      return false; // Android cleared the folder just now.
    } finally {
      await deleteIfThere(part);
    }
    await addMedia(id, kind);
    if (move) await deleteIfThere(cached);
    return true;
  }

  /// Where to write a download for [target] until it is whole.
  File downloadFile(File target) {
    final cached = MediaKind.values.any((k) => target.parent.path == _cacheDir(k).path);
    return File('${(cached ? downloadDir : target.parent).path}/${target.uri.pathSegments.last}.${newId()}.part');
  }

  /// Deletes what downloads left that the app was closed during. In the cache folders too: older versions
  /// wrote there, and a finished one may have to be copied there ([moveFile]).
  Future<void> dropAbandonedDownloads() async {
    final abandoned = DateTime.now().subtract(Timing.partAbandoned);
    for (final dir in [downloadDir, for (final kind in MediaKind.values) _cacheDir(kind)]) {
      for (final file in await _filesIn(dir)) {
        if (!file.path.endsWith('.part')) continue;
        try {
          if ((await file.lastModified()).isBefore(abandoned)) await file.delete();
        } on FileSystemException {
          // Gone meanwhile: a download got its final name, or Android cleared the folder.
        }
      }
    }
  }

  /// The images or videos in [dir] with their ids. Not the `.part` files of work under way.
  static Future<List<(String id, File file)>> _mediaIn(Directory dir, MediaKind kind) async => [
        for (final file in await _filesIn(dir))
          if (_idOf(file, kind) case final id?) (id, file),
      ];

  /// The id an image or video file is named after; null when it isn't one.
  static String? _idOf(File file, MediaKind kind) {
    final name = file.uri.pathSegments.last, suffix = '.${kind.ext}';
    return name.endsWith(suffix) ? name.substring(0, name.length - suffix.length) : null;
  }

  /// The files in [dir]; none when it isn't there.
  static Future<List<File>> _filesIn(Directory dir) async {
    try {
      return [await for (final e in dir.list(followLinks: false)) if (e is File) e];
    } on FileSystemException {
      return const [];
    }
  }
}
