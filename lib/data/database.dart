import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

part 'database.g.dart';

/// The local database. Diaries always live on the phone first; the cloud holds a copy when sync is on.
///
/// - A diary has a UUID and a last-modified stamp; deleting marks it (a tombstone) so a later
///   sync can't bring it back from another phone.
/// - The file is files/db/diary.sqlite. Android auto-backup only backs up that folder
///   (android/app/src/main/res/xml/); images are too big for its 25 MB cap.

/// One diary. At most one live (not deleted) diary per day: a partial unique index enforces it.
@DataClassName('DiaryRow')
class Diaries extends Table {
  TextColumn get id => text()();

  /// The day it belongs to, 2026-11-10 (Taiwan calendar day).
  TextColumn get day => text()();
  TextColumn get title => text()();

  /// The body as a Quill Delta (JSON). Images and videos are embeds that name a file in
  /// files/images/ or files/videos/.
  TextColumn get body => text()();

  /// The body's plain text, kept for search so search never parses JSON.
  TextColumn get bodyPlain => text()();

  /// Mood.code, or null when none is chosen.
  TextColumn get mood => text().nullable()();
  IntColumn get createdAt => integer()();
  IntColumn get updatedAt => integer()();
  BoolColumn get deleted => boolean().withDefault(const Constant(false))();

  /// Changed since the last upload.
  BoolColumn get dirty => boolean().withDefault(const Constant(true))();

  @override
  Set<Column> get primaryKey => {id};
}

/// Unsaved writing, kept every few seconds so a killed app loses nothing.
/// Never synced, never shown on the calendar.
@DataClassName('DraftRow')
class Drafts extends Table {
  /// 'new:2026-11-10' for a new diary, 'edit:' + the diary id for editing an existing one.
  TextColumn get key => text()();
  TextColumn get diaryId => text().nullable()();
  TextColumn get day => text()();
  TextColumn get title => text()();
  TextColumn get body => text()();

  /// Mood.code, or null when none is chosen.
  TextColumn get mood => text().nullable()();
  IntColumn get updatedAt => integer()();

  @override
  Set<Column> get primaryKey => {key};
}

/// Where each diary image or video is: the file on the phone (`files/images/<id>.jpg`,
/// `files/videos/<id>.mp4`), a copy in the user's Drive folder (「全心日記/圖片」, 「全心日記/影片」), or
/// both. With 「圖片與影片存到雲端」 on, the phone's copy is deleted once the cloud copy's MD5 matches;
/// showing it later downloads it to the cache.
@DataClassName('MediaRow')
class Media extends Table {
  @override
  String get tableName => 'media';

  TextColumn get id => text()();

  /// 'image' or 'video' (MediaKind.code).
  TextColumn get kind => text().withDefault(const Constant('image'))();
  BoolColumn get hasLocal => boolean().withDefault(const Constant(true))();
  TextColumn get cloudFileId => text().nullable()();

  /// What the cloud reported when the file went up, null when it reported nothing. ★ Nothing is decided
  /// by it: the cloud is asked again before a phone's copy is deleted (SyncEngine._cloudCopy).
  TextColumn get cloudMd5 => text().nullable()();
  IntColumn get createdAt => integer()();

  @override
  Set<Column> get primaryKey => {id};
}

/// The images and videos this phone has seen in a diary that is in the cloud.
///
/// Only these does it ever clear from the user's Drive (SyncEngine._reconcile): one it knows nothing of
/// may belong to a phone whose diaries aren't synced (app versions up to 2.2.1 allowed that).
@DataClassName('SyncedMediaRow')
class SyncedMedia extends Table {
  TextColumn get id => text()();

  /// Since when the phone's own file, which the cloud doesn't have, is used by nothing (ms); see
  /// Timing.onlyCopyKeep.
  IntColumn get unusedAt => integer().nullable()();

  @override
  Set<Column> get primaryKey => {id};
}

@DataClassName('SettingRow')
class Settings extends Table {
  TextColumn get key => text()();
  TextColumn get value => text()();

  @override
  Set<Column> get primaryKey => {key};
}

@DriftDatabase(tables: [Diaries, Drafts, Settings, Media, SyncedMedia])
class AppDb extends _$AppDb {
  AppDb(super.e);

  factory AppDb.open() => AppDb(driftDatabase(
        name: 'diary',
        native: DriftNativeOptions(databasePath: () async {
          final dir = Directory(p.join((await getApplicationSupportDirectory()).path, 'db'));
          await dir.create(recursive: true);
          return p.join(dir.path, 'diary.sqlite');
        }),
      ));

  @override
  int get schemaVersion => 7;

  @override
  MigrationStrategy get migration => MigrationStrategy(
        onCreate: (m) async {
          await m.createAll();
          // One live diary per day. Deleted ones stay as tombstones and don't count.
          await customStatement('CREATE UNIQUE INDEX diaries_one_per_day ON diaries (day) WHERE deleted = 0');
        },
        onUpgrade: (m, from, to) async {
          if (from < 2) {
            // Version 2 (cloud) added the table of image files. Existing image files get rows on
            // first use (Store.recordLocalFiles), so nothing written by version 1 is lost.
            await m.createTable(media);
          } else if (from < 3) {
            // Version 3 (videos): the table of image files also holds videos, so it is renamed
            // from `images` and gets a kind; every existing row is an image.
            await m.renameTable(media, 'images');
            await m.addColumn(media, media.kind);
          }
          if (from < 3) {
            // The cloud switch covers videos too; its setting follows the new name.
            await customStatement("UPDATE settings SET key = 'sync_media' WHERE key = 'sync_images'");
          }
          if (from < 4) {
            // Version 4 (moods): existing diaries and drafts have none.
            await m.addColumn(diaries, diaries.mood);
            await m.addColumn(drafts, drafts.mood);
          }
          if (from < 7) {
            // Versions 5 and 7 change no table. An older app may have downloaded a diary with a mood it
            // doesn't know (any mood before app 2.0.0; the six added in schema 7 before that) and stored
            // it without one, as up to date as the cloud copy. The next sync downloads every such diary
            // once more (SyncKeys.refetchDiaries).
            await customStatement(
                "INSERT INTO settings (key, value) VALUES ('sync_refetch_diaries', '1') ON CONFLICT (key) DO NOTHING");
          }
          if (from < 6) {
            // Version 6: what this phone uploaded itself while its diaries were synced was in one of them.
            // What the diaries use now is noted by the next sync.
            await m.createTable(syncedMedia);
            await customStatement('INSERT INTO synced_media (id) SELECT id FROM media WHERE cloud_file_id IS NOT NULL '
                "AND EXISTS (SELECT 1 FROM settings WHERE key = 'sync_diaries' AND value = '1')");
          }
        },
      );
}
