import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../core/constants.dart';
import '../core/files.dart';
import '../core/log.dart';
import '../core/parallel.dart';
import '../core/time.dart';
import '../data/database.dart';
import '../data/store.dart';
import '../domain/diary.dart';
import '../domain/mood.dart';
import 'api_client.dart';
import 'auth_service.dart';
import 'drive_store.dart';
import 'export_crypto.dart';
import 'export_keys.dart';
import 'sync_engine.dart';
import 'work_notice.dart';

class ExportProblem implements Exception {
  const ExportProblem(this.message);

  final String message;

  @override
  String toString() => message;
}

/// What an import found and did.
class ImportResult {
  const ImportResult(
      {required this.added, required this.replaced, required this.kept, required this.images, required this.videos});

  final int added;
  final int replaced;

  /// Days where the phone already had a diary and the phone's was kept.
  final int kept;
  final int images;
  final int videos;
}

/// How to handle days that already have a diary on the phone.
enum ImportConflict { keepPhone, useImported }

/// A file of [ExportService.importAll] that was left out, and why (a sentence for the user).
class ImportSkipped {
  const ImportSkipped(this.name, this.reason);

  /// The reason when the user answered the question about days that already have a diary by
  /// leaving the file out.
  static const declined = '你選擇不匯入這個檔案';

  final String name;
  final String reason;
}

/// What a picked file looks like, told before anything is read from it (ExportService.kindOf): the import
/// page asks for a sign-in only for an encrypted one, and warns about a plain one before it is opened.
enum TransferKind {
  /// Starts with the header of an export (export_crypto.dart): needs the account that exported it.
  encrypted,

  /// Starts like a zip: the zip an export holds, not encrypted (see ExportService.open).
  plain,

  /// Neither: ExportService.open refuses it with its reason.
  other,
}

/// What [ExportService.importAll] did with the files it was given.
class ImportAllResult {
  const ImportAllResult(
      {required this.files, required this.added, required this.replaced, required this.kept, required this.skipped});

  /// Files that were imported.
  final int files;

  /// Diaries, over all the imported files (see [ImportResult]).
  final int added;
  final int replaced;
  final int kept;
  final List<ImportSkipped> skipped;
}

/// Export and import:
///
/// - One file holds every diary on the phone, the user name, the images and the videos, **encrypted as a whole**
///   (export_crypto.dart). It goes to the user's own Drive folder 「全心日記」. The key lives in the
///   app's hidden Drive area (export_keys.dart); we never see it, so only the same Google account can
///   import the file.
/// - The file name has no personal information (a leaked file wouldn't reveal a name).
/// - The file inside is a zip: `data.json` + `images/<id>.jpg` + `videos/<id>.mp4`.
/// - Import also takes that zip unencrypted (a transfer package, see [ExportService.open]), for diaries
///   brought from another app, or written by [ExportService.exportPlain].
/// - [ExportService.exportPlain] writes that zip unencrypted to a place the user picks, without a
///   sign-in: a hidden way out of the import/export page for when the account that holds the key can't
///   be signed in to any more. Its scratch copy is removed however it ends.
class ExportService {
  ExportService(
      {required this.store,
      required this.sync,
      required this.appVersion,
      required this.cloud,
      required this.api,
      this.keepAwake,
      this.notice,
      this.freeBytes,
      this.patience = Timing.exportPatience});

  /// How much room the phone has left, null when it can't tell. An import takes apart at most this much.
  final Future<int?> Function()? freeBytes;

  /// Keeps the screen on while an export or import runs: a phone whose screen goes off may stop the app, and
  /// the transfer with it.
  final Future<void> Function(bool on)? keepAwake;

  /// Lets it go on when another app is in front.
  final WorkNotice? notice;

  /// How long an export goes on trying while the cloud can't be reached.
  final Duration patience;

  final Store store;

  /// Converts files in an older format (the server holds the conversions, one per version step).
  final ApiClient api;
  final SyncEngine sync;
  final String Function() appVersion;
  final CloudStore Function({required bool interactive}) cloud;

  static const folder = ['全心日記'];

  /// How many images come down at the same time. An image is a few hundred KB: one after another, most of the
  /// time goes to waiting for Drive's answers, and a library of thousands takes an hour.
  static const imagesAtOnce = 6;

  /// The format of data.json, counted apart from the app version. An app refuses a newer file and asks
  /// for an update; an older file is converted by the server, one version at a time
  /// (router-backend apps/all_mo_diary/export_formats/, whose samples/v3.json this export matches).
  /// - 1: app 1.0.0.
  /// - 2: app 1.1.0. Diaries may hold videos (`videos/` in the zip); data.json is unchanged.
  /// - 3: app 2.0.0. Each diary has a mood (a Mood code, or null for none).
  static const formatVersion = 3;

  /// The most a file's data.json may hold once taken out of the zip: what the zip says of it isn't trusted.
  static const dataJsonMax = 64 * 1024 * 1024;

  /// What an import keeps free on the phone while it takes a file apart.
  static const importMargin = 100 * 1024 * 1024;

  /// What [open] says of a file it can't take apart as an export: entries it can't read, or more of them
  /// than its data.json names.
  static const incomplete = '檔案內容不完整，無法匯入';

  /// What [open] says of a data.json bigger than [dataJsonMax].
  static const tooLarge = '檔案太大，無法匯入';

  /// What [open] says when taking a file apart would leave less than [importMargin] free on the phone.
  static const noRoom = '手機的空間不足，請先騰出空間再試';

  /// The most entries a zip may have at all (folders and empty ones too), and how many more than data.json and
  /// the files it names (each counted once).
  static const entriesMost = 100000;
  static const entriesSpare = 100;

  /// What [exportPlain] adds when a download it was asked for fails.
  static const tryPhoneOnly = '也可以改選「只匯出手機上有的」。';

  /// What export or import is doing now (null when neither runs), for the page to show. Kept here,
  /// not in the page: the work goes on after the page is left, and a page opened again must show it
  /// and not start a second run over the same scratch folder.
  final ValueNotifier<String?> step = ValueNotifier(null);

  /// Starts an export or import (app-wide, one at a time). false when one is already running.
  bool begin(String label) {
    if (step.value != null) return false;
    step.value = label;
    _awake(true);
    _note(label);
    return true;
  }

  void update(String label) {
    if (step.value == null) return;
    step.value = label;
    _note(label);
  }

  void end() {
    if (step.value == null) return;
    step.value = null;
    _awake(false);
    _note(null);
  }

  /// The notification has one line: what is being done, without what the page asks of the user above it.
  void _note(String? label) => notice?.say('transfer', label?.split('\n').last);

  /// Best effort: a phone that refuses only lets its screen time out as usual.
  void _awake(bool on) => unawaited(keepAwake?.call(on).catchError((Object _) {}));

  /// What the page says while an export runs: always what it is doing and how far it is.
  void _tell(int part, String doing, [int of = 3]) => update('正在匯出，請勿關閉 App\n第 $part 步，共 $of 步：$doing');

  static String _mb(int bytes) => (bytes / 1024 / 1024).toStringAsFixed(bytes < 10 * 1024 * 1024 ? 1 : 0);

  static String _of(int done, int total) =>
      '${_mb(done)}／${_mb(total)} MB（${total == 0 ? 100 : done * 100 ~/ total}%）';

  static String fileName(DateTime local) => _named('匯出', local, 'amd');

  /// The name offered for [exportPlain]'s file.
  static String plainFileName(DateTime local) => _named('不加密', local, 'zip');

  static String _named(String what, DateTime local, String ext) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '全心日記_${what}_${local.year}${two(local.month)}${two(local.day)}_'
        '${two(local.hour)}${two(local.minute)}${two(local.second)}.$ext';
  }

  Future<Map<String, Object?>> buildData() async {
    final settings = await store.allSettings();
    final rows = (await store.allDiaryRows()).where((r) => !r.deleted).toList()..sort((a, b) => a.day.compareTo(b.day));
    return {
      'format_version': formatVersion,
      'user_name': settings[Keys.userName],
      'diaries': [
        for (final r in rows)
          {
            'id': r.id,
            'day': r.day,
            'title': r.title,
            'body': r.body,
            'mood': r.mood,
            'created_at': r.createdAt,
            'updated_at': r.updatedAt,
          },
      ],
    };
  }

  /// Exports to the user's Drive. [tmpDir] is a scratch folder. Returns the file's name and how many
  /// images and videos aren't in it because the cloud, where they should be, doesn't have them: that
  /// can't be helped by trying again, and must not keep everything else from being exported.
  Future<({String name, int missing})> export(Directory tmpDir) async {
    final drive = cloud(interactive: true);
    final key = await ExportKeys(drive).getOrCreate();
    final data = await buildData();
    final zipFile = File(p.join(tmpDir.path, 'export.zip'));
    final missing = await _zip(data, tmpDir, zipFile, steps: 3, lenient: false);
    final name = fileName(TimeRules.now().toLocal());
    final out = File(p.join(tmpDir.path, name));
    final header = AmdHeader(
      formatVersion: formatVersion,
      appVersion: appVersion(),
      exportedAt: DateTime.now().toUtc().toIso8601String(),
      keyId: key.id,
      noncePrefix: base64.encode(AmdCrypto.randomBytes(8)),
    );
    await AmdCrypto.encryptFile(
        plain: zipFile,
        out: out,
        header: header,
        key: key.bytes,
        onProgress: (done, total) => _tell(2, '加密 ${_of(done, total)}'));
    await zipFile.delete();
    _tell(3, '準備上傳');
    final folderId = await _patiently(() => drive.folder(folder));
    var line = '準備上傳';
    await drive.upload(folderId, name, out, 'application/octet-stream',
        patience: patience,
        onProgress: (sent, total) => _tell(3, line = '上傳 ${_of(sent, total)}'),
        onBreak: (broken) => _tell(3, broken ? '$line，連線中斷，正在重新連線' : line));
    await out.delete();
    AppLog.info('export.done', {'diaries': (data['diaries']! as List).length, 'missing': missing});
    return (name: name, missing: missing);
  }

  /// Writes [data] with its images and videos into [zipFile], the zip inside an export. Returns how many
  /// images and videos aren't in it because they can't be had: the cloud doesn't have them, or, when
  /// [lenient], nobody signed in can reach them. Told as step 1 of [steps].
  ///
  /// Without [download] nothing is asked of the cloud: what isn't on the phone is counted.
  Future<int> _zip(Map<String, Object?> data, Directory tmpDir, File zipFile,
      {required int steps, required bool lenient, bool download = true}) async {
    await tmpDir.create(recursive: true);
    final encoder = ZipFileEncoder()..create(zipFile.path);
    var missing = 0;
    try {
      final json = utf8.encode(jsonEncode(data));
      encoder.addArchiveFile(ArchiveFile('data.json', json.length, json));
      final images = <String>{}, videos = <String>{};
      for (final d in data['diaries']! as List) {
        final body = (d as Map)['body'] as String;
        images.addAll(DiaryBody.imageIds(body));
        videos.addAll(DiaryBody.videoIds(body));
      }
      var packed = 0;
      void tell() => _tell(1, '整理圖片與影片 $packed／${images.length + videos.length}', steps);
      final inTurn = OneAtATime();
      // One that is only in the cloud is downloaded next to the zip and goes as soon as it is packed: the
      // phone never holds more of them for the export than come down at the same time, and none once it is over.
      Future<void> pack(String id, MediaKind kind, String name, [int? level]) async {
        final what = kind == MediaKind.video ? '影片' : '圖片';
        if (!download) {
          if (!await _packLocal(id, kind, (file) => inTurn(() => encoder.addFile(file, name, level)))) missing++;
          packed++;
          tell();
          return;
        }
        // ★ They arrive side by side, but go into the zip one after another: two at once would write into
        //   each other.
        switch (await sync.withFile(id, kind, tmpDir, (file) => inTurn(() => encoder.addFile(file, name, level)),
            onProgress: kind == MediaKind.video
                ? (got, total) => _tell(
                    1,
                    '整理圖片與影片 $packed／${images.length + videos.length}，'
                    '正在下載影片 ${total == null ? '${_mb(got)} MB' : _of(got, total)}',
                    steps)
                : null)) {
          case Fetched.ok:
            break;
          case Fetched.gone:
            missing++;
          // Without a sign-in, or with an account that can't reach it: what is on the phone still goes.
          case Fetched.signedOut || Fetched.otherAccount || Fetched.noPermission when lenient:
            missing++;
          case Fetched.otherAccount:
            throw ExportProblem('有$what在另一個 Google 帳號的雲端硬碟裡，請換回原本的帳號再匯出');
          case Fetched.noRoom:
            throw const ExportProblem('手機的空間不足，請先騰出空間再試');
          case Fetched.unreachable when lenient:
            throw ExportProblem('有$what只在雲端、現在下載不到，請確認網路後再試。$tryPhoneOnly');
          case Fetched.signedOut || Fetched.noPermission || Fetched.unreachable:
            throw ExportProblem('有$what只在雲端、現在下載不到，請確認網路後再試');
        }
        packed++;
        tell();
      }

      tell();
      await together(images.toList(), imagesAtOnce, (id) => pack(id, MediaKind.image, 'images/$id.jpg'));
      // One at a time: a video fills the connection by itself, and takes the phone's room.
      for (final id in videos) {
        // Stored, not compressed again: an MP4 is already compressed, and deflating tens of
        // megabytes per video would only make the export slower.
        await pack(id, MediaKind.video, 'videos/$id.mp4', ZipFileEncoder.store);
      }
    } finally {
      await encoder.close();
    }
    return missing;
  }

  /// [file] in pieces of 1 MiB, for a save screen: each piece is one call across to Android, and a file
  /// stream's own 64 KB would make thousands of them.
  static Stream<Uint8List> chunks(File file) async* {
    final raf = await file.open();
    try {
      while (true) {
        final chunk = await raf.read(1024 * 1024);
        if (chunk.isEmpty) break;
        yield chunk;
      }
    } finally {
      await raf.close();
    }
  }

  /// Runs [use] on the phone's copy of an image or video, or the cached one; false when there is neither.
  Future<bool> _packLocal(String id, MediaKind kind, Future<void> Function(File file) use) async {
    for (final file in [store.mediaFile(id, kind), store.cachedMediaFile(id, kind)]) {
      if (!await file.exists()) continue;
      try {
        await use(file);
        return true;
      } on PathNotFoundException {
        // Deleted between being found and being opened (see SyncEngine.withFile): the next place.
      }
    }
    return false;
  }

  /// The images and videos of the diaries [exportPlain] holds.
  Future<({Set<String> images, Set<String> videos})> _media() async {
    final images = <String>{}, videos = <String>{};
    for (final d in (await buildData())['diaries']! as List) {
      final body = (d as Map)['body'] as String;
      images.addAll(DiaryBody.imageIds(body));
      videos.addAll(DiaryBody.videoIds(body));
    }
    return (images: images, videos: videos);
  }

  /// How many images and videos [exportPlain] would have to download: neither on the phone nor in its cache.
  /// Only the phone is looked at.
  Future<int> onlyInCloud() async {
    final (:images, :videos) = await _media();
    var n = 0;
    for (final (ids, kind) in [(images, MediaKind.image), (videos, MediaKind.video)]) {
      for (final id in ids) {
        if (!await store.mediaFile(id, kind).exists() && !await store.cachedMediaFile(id, kind).exists()) n++;
      }
    }
    return n;
  }

  /// About how much room [exportPlain] needs on the phone while it is made: the zip, as big as the images
  /// and videos in it. One that isn't on the phone counts as a typical size, as it comes down for the
  /// export (an image 200 KB, a video 20 MB).
  Future<int> roomNeeded() async {
    final (:images, :videos) = await _media();
    var bytes = 1024 * 1024;
    for (final (ids, kind, typical) in [
      (images, MediaKind.image, 200 * 1024),
      (videos, MediaKind.video, 20 * 1024 * 1024),
    ]) {
      for (final id in ids) {
        bytes += await _length(store.mediaFile(id, kind)) ?? await _length(store.cachedMediaFile(id, kind)) ?? typical;
      }
    }
    return bytes;
  }

  static Future<int?> _length(File file) async {
    try {
      return await file.length();
    } on FileSystemException {
      return null;
    }
  }

  /// The hidden way out (import_export_page.dart): the same zip as inside an export, **not encrypted**,
  /// saved by [save] to a place the user picks. Needs no sign-in: no key, no Drive folder, no upload.
  ///
  /// Images and videos only in the cloud, as the user chose:
  /// - not [download]: the cloud isn't asked at all (no token, no download); they are counted in `missing`.
  /// - [download]: they come down when the account signed in can have them; the ones it can't (nobody
  ///   signed in, another account, no permission, not in the cloud) are counted. A full phone stops it; any
  ///   other failure too, with [tryPhoneOnly] added: an account removed from the phone may fail in ways
  ///   that look like a network that is gone.
  ///
  /// [save] gets the zip and the name to offer, and answers whether it was saved (false: the user backed
  /// out). The zip is removed however this ends.
  Future<({String name, int missing, bool saved})> exportPlain(Directory tmpDir,
      {required bool download, required Future<bool> Function(File zip, String name) save}) async {
    final zipFile = File(p.join(tmpDir.path, 'plain.zip'));
    try {
      final data = await buildData();
      final int missing;
      try {
        missing = await _zip(data, tmpDir, zipFile, steps: 2, lenient: true, download: download);
      } on ExportProblem {
        rethrow;
      } catch (e) {
        if (!download || isNoRoom(e)) rethrow;
        AppLog.warn('export.plain_download_failed', {'type': e.runtimeType.toString()});
        throw const ExportProblem('有圖片或影片沒有下載成功。$tryPhoneOnly');
      }
      final name = plainFileName(TimeRules.now().toLocal());
      _tell(2, '存檔', 2);
      final saved = await save(zipFile, name);
      if (saved) AppLog.info('export.plain_done', {'diaries': (data['diaries']! as List).length, 'missing': missing});
      return (name: name, missing: missing, saved: saved);
    } finally {
      await deleteIfThere(zipFile);
    }
  }

  /// Goes on trying [ask] while the cloud can't be reached, for [patience]: by now the export has taken long
  /// enough that it shouldn't start over for a moment without a network.
  Future<T> _patiently<T>(Future<T> Function() ask) async {
    final trying = Stopwatch()..start();
    while (true) {
      try {
        return await ask();
      } on CloudError catch (e) {
        if (e.kind != 'network' || trying.elapsed >= patience) rethrow;
        _tell(3, '連線中斷，正在重新連線');
        await Future<void>.delayed(const Duration(seconds: 5));
      }
    }
  }

  /// What [file] looks like from its first bytes; [TransferKind.other] when it can't be read.
  static Future<TransferKind> kindOf(File file) async {
    try {
      if (await AmdCrypto.readHeader(file) != null) return TransferKind.encrypted;
      if (await _isZip(file)) return TransferKind.plain;
    } on FileSystemException {
      // Left to open(), which says why.
    }
    return TransferKind.other;
  }

  /// Whether [file] starts like a zip: a transfer package (see [open]).
  static Future<bool> _isZip(File file) async {
    final raf = await file.open();
    try {
      final head = await raf.read(4);
      return head.length == 4 && head[0] == 0x50 && head[1] == 0x4B && head[2] == 0x03 && head[3] == 0x04;
    } finally {
      await raf.close();
    }
  }

  /// Reads an export file. Returns the parsed data and the folders holding its images and videos.
  ///
  /// Also takes a **transfer package**: the same zip an export holds, not encrypted. Made on a computer
  /// to bring diaries from another app (it can't encrypt: the key is only in the user's Drive), or by
  /// [exportPlain]. Only when [allowPlain]: anybody may have written one, so the user is warned first and
  /// has to confirm (import_export_page.dart); every way in goes through that.
  Future<({Map<String, Object?> data, Directory images, Directory videos})> open(File file, Directory tmpDir,
      {bool allowPlain = false}) async {
    final parsed = await AmdCrypto.readHeader(file);
    final File zipFile;
    final bool decrypted;
    if (parsed == null) {
      if (!await _isZip(file)) throw const ExportProblem('這不是全心日記的匯出檔');
      if (!allowPlain) throw const ExportProblem('這是不加密的匯出檔，需要先確認才能匯入');
      // Read in place and left where it is. When it is a picker's copy and not the user's own file,
      // the import page removes it (cache_leftovers.dart).
      zipFile = file;
      decrypted = false;
      await tmpDir.create(recursive: true);
    } else {
      final (header, _) = parsed;
      if (header.formatVersion > formatVersion) throw const ExportProblem('這個檔案是新版 App 匯出的，請先更新 App');
      final key = await ExportKeys(cloud(interactive: true)).find(header.keyId);
      if (key == null) throw const ExportProblem('這個檔案是用另一個 Google 帳號匯出的，請改用匯出時的帳號登入');
      await tmpDir.create(recursive: true);
      zipFile = File(p.join(tmpDir.path, 'import.zip'));
      decrypted = true;
      try {
        await AmdCrypto.decryptFile(amd: file, out: zipFile, key: key.bytes);
      } on AmdCorrupted {
        throw const ExportProblem('檔案損壞或被修改過，無法匯入');
      }
    }
    final imagesDir = Directory(p.join(tmpDir.path, 'images'));
    final videosDir = Directory(p.join(tmpDir.path, 'videos'));
    await imagesDir.create(recursive: true);
    await videosDir.create(recursive: true);
    Map<String, Object?>? data;
    // ★ Counted as they come out, not taken from what the zip says of them: anybody may have made a file
    //   that isn't encrypted, and a few KB can say they are small and come out as gigabytes.
    final free = await _free();
    final budget = _Budget(free == null ? null : free - importMargin);
    final input = InputFileStream(zipFile.path);
    try {
      final archive = ZipDecoder().decodeStream(input);
      // Every entry counts, empty ones and folders too: each costs the phone something to go through.
      if (archive.length > entriesMost) throw const ExportProblem(incomplete);
      final json = archive.find('data.json');
      if (json != null && json.isFile) {
        final out = _Capped(OutputMemoryStream(), budget, most: dataJsonMax);
        json.writeContent(out);
        data = (jsonDecode(utf8.decode(out.getBytes())) as Map).cast<String, Object?>();
        // No more entries than data.json and the files its diaries name, and some to spare. What a Mac's
        // Finder adds (`__MACOSX/._<name>` beside every file) counts only against [entriesMost].
        final counted = archive.where((e) => !e.name.startsWith('__MACOSX/')).length;
        if (counted > 1 + _filesNamed(data) + entriesSpare) throw const ExportProblem(incomplete);
        for (final entry in archive) {
          if (!entry.isFile || entry.name.contains('..') || entry.name == 'data.json') continue;
          if ((entry.name.startsWith('images/') && entry.name.endsWith('.jpg')) ||
              (entry.name.startsWith('videos/') && entry.name.endsWith('.mp4'))) {
            // Straight to a file: a video is tens of megabytes.
            final dir = entry.name.startsWith('images/') ? imagesDir : videosDir;
            final out = _Capped(OutputFileStream(p.join(dir.path, p.basename(entry.name))), budget);
            try {
              entry.writeContent(out);
            } finally {
              await out.close();
            }
          }
        }
      }
    } on _TooBig catch (e) {
      throw e.problem;
    } on ArchiveException {
      // What the zip says of an entry and what comes out of it disagree, or it can't be read.
      throw const ExportProblem(incomplete);
    } finally {
      await input.close();
    }
    if (decrypted) await zipFile.delete();
    if (!decrypted && data == null) throw const ExportProblem('這不是全心日記的匯出檔');
    if (data == null || data['format_version'] is! int || data['diaries'] is! List) {
      throw const ExportProblem(incomplete);
    }
    // An export's version is checked from its header, before decrypting; a package has only this one.
    if ((data['format_version']! as int) > formatVersion) throw const ExportProblem('這個檔案是新版 App 匯出的，請先更新 App');
    return (data: await _upgrade(data), images: imagesDir, videos: videosDir);
  }

  /// How many images and videos the diaries of [data] name (a video's cover is an image).
  static int _filesNamed(Map<String, Object?> data) {
    final ids = <String>{};
    final diaries = data['diaries'];
    if (diaries is! List) return 0;
    for (final d in diaries) {
      final body = d is Map ? d['body'] : null;
      if (body is! String) continue;
      try {
        ids
          ..addAll(DiaryBody.imageIds(body))
          ..addAll(DiaryBody.videoIds(body));
      } catch (_) {
        // A body that can't be read names nothing.
      }
    }
    return ids.length;
  }

  Future<int?> _free() async {
    try {
      return await freeBytes?.call();
    } catch (e) {
      AppLog.warn('import.free_unknown', {'type': e.runtimeType.toString()});
      return null;
    }
  }

  /// A file in an older format: only its data.json goes to the server, which converts it one version
  /// at a time and keeps nothing (images and videos never leave the phone). Needs the network and a
  /// signed-in account; five a day per account.
  Future<Map<String, Object?>> _upgrade(Map<String, Object?> data) async {
    if (data['format_version'] == formatVersion) return data;
    update('轉換舊格式');
    final Map<String, dynamic> res;
    try {
      res = await api.convert(data);
    } on NotSignedIn {
      throw const ExportProblem('匯入舊格式的檔案需要先登入');
    } on ApiError catch (e) {
      AppLog.warn('import.convert_failed', {'status': e.status, 'code': e.code});
      if (e.isDailyLimit) throw const ExportProblem('今天的格式轉換次數已經用完，請明天再試');
      if (e.code == 'invalid_file') throw const ExportProblem('檔案內容不符合格式，無法匯入');
      throw ExportProblem(e.message);
    }
    if ((res['missing'] as List? ?? const []).isNotEmpty) {
      // No format has such a field yet; when one does, the app asks the user for it.
      throw const ExportProblem('這個檔案缺少新版需要的資料，請更新 App 後再試');
    }
    final converted = res['data'];
    if (res['format_version'] != formatVersion || converted is! Map || converted['diaries'] is! List) {
      throw const ExportProblem('格式轉換的結果不對，請把這個問題回報給我們');
    }
    return converted.cast<String, Object?>();
  }

  /// Imports [files] one after another. A file that can't be imported is left out with its reason
  /// and the next one goes on: one bad file doesn't cost the others.
  ///
  /// - [scratch] gives a fresh folder for one file; it is removed before the next file is read, so
  ///   the phone never holds more than one file taken apart.
  /// - [afterRead] runs once a file has been read or refused, before its diaries are brought in:
  ///   the caller removes the picker's copy of it there (cache_leftovers.dart).
  /// - [onConflict] is asked for each file with days where the phone already has another diary;
  ///   null leaves that file out.
  /// - [reason] turns what went wrong into the sentence kept in [ImportAllResult.skipped].
  /// - [onFile] is told which file is next (0-based), for a progress line.
  /// - [plainApproved]: the paths of the files that aren't encrypted and that the user confirmed; any other
  ///   such file is refused (see [open]).
  Future<ImportAllResult> importAll(
    List<File> files, {
    required Set<String> plainApproved,
    required Future<Directory> Function() scratch,
    required Future<ImportConflict?> Function(File file, List<Day> days) onConflict,
    required String Function(Object error) reason,
    Future<void> Function(File file)? afterRead,
    void Function(int index)? onFile,
  }) async {
    var done = 0, added = 0, replaced = 0, kept = 0;
    final skipped = <ImportSkipped>[];
    for (var i = 0; i < files.length; i++) {
      final file = files[i];
      onFile?.call(i);
      Directory? tmp;
      try {
        final ({Map<String, Object?> data, Directory images, Directory videos}) opened;
        try {
          tmp = await scratch();
          opened = await open(file, tmp, allowPlain: plainApproved.contains(file.path));
        } finally {
          await afterRead?.call(file);
        }
        final days = await conflicts(opened.data);
        var choice = ImportConflict.keepPhone;
        if (days.isNotEmpty) {
          final picked = await onConflict(file, days);
          if (picked == null) {
            skipped.add(ImportSkipped(p.basename(file.path), ImportSkipped.declined));
            continue;
          }
          choice = picked;
        }
        final result = await apply(opened.data, opened.images, opened.videos, choice);
        done++;
        added += result.added;
        replaced += result.replaced;
        kept += result.kept;
      } catch (e, st) {
        AppLog.error('import.file_skipped', e, st);
        skipped.add(ImportSkipped(p.basename(file.path), reason(e)));
      } finally {
        try {
          if (tmp != null && await tmp.exists()) await tmp.delete(recursive: true);
        } catch (e) {
          AppLog.warn('transfer.tmp_cleanup_failed', {'type': e.runtimeType.toString()});
        }
      }
    }
    AppLog.info('import.all_done', {'files': done, 'skipped': skipped.length});
    return ImportAllResult(files: done, added: added, replaced: replaced, kept: kept, skipped: skipped);
  }

  /// Days in [data] where the phone already has a different diary.
  Future<List<Day>> conflicts(Map<String, Object?> data) async {
    final out = <Day>[];
    for (final d in (data['diaries']! as List).cast<Map>()) {
      final day = Day.parse(d['day'] as String);
      final mine = await store.diaryOn(day);
      if (mine != null && mine.id != d['id']) out.add(day);
    }
    return out;
  }

  /// Merges the imported diaries. Same diary (same id): the newer change wins. A different diary on a
  /// day that has one: [conflict] decides. Imported diaries upload with the next sync.
  Future<ImportResult> apply(Map<String, Object?> data, Directory images, Directory videos, ImportConflict conflict) async {
    var added = 0, replaced = 0, kept = 0, imageCount = 0, videoCount = 0;
    for (final d in (data['diaries']! as List).cast<Map>()) {
      final id = d['id'], dayText = d['day'], updated = d['updated_at'];
      if (id is! String || dayText is! String || updated is! int) continue;
      final body = d['body'] is String ? d['body'] as String : DiaryBody.empty;
      final row = DiaryRow(
        id: id,
        day: dayText,
        title: d['title'] is String ? d['title'] as String : '',
        body: body,
        bodyPlain: DiaryBody.plainText(body),
        // Files exported before moods existed have none.
        mood: Mood.tryParse(d['mood'])?.code,
        createdAt: d['created_at'] is int ? d['created_at'] as int : updated,
        updatedAt: updated,
        deleted: false,
        dirty: true,
      );
      final mineSameId = await store.byId(id);
      if (mineSameId != null) {
        if (mineSameId.updatedAt >= updated) continue;
      }
      final onDay = await store.diaryOn(Day.parse(dayText));
      final replacing = onDay != null && onDay.id != id;
      if (replacing && conflict == ImportConflict.keepPhone) {
        kept++;
        continue;
      }
      final broughtIn = <(String, MediaKind)>[
        for (final imageId in DiaryBody.imageIds(body))
          if (await _bringIn(imageId, MediaKind.image, images)) (imageId, MediaKind.image),
        for (final videoId in DiaryBody.videoIds(body))
          if (await _bringIn(videoId, MediaKind.video, videos)) (videoId, MediaKind.video),
      ];
      imageCount += broughtIn.where((m) => m.$2 == MediaKind.image).length;
      videoCount += broughtIn.where((m) => m.$2 == MediaKind.video).length;
      // Replacing is one step: the phone's diary is never deleted without the imported one taking its day.
      // ★ Read again and written in one: the sync may have brought this diary in, a newer version of it, or
      //   another diary for this day while the files came in. A newer version stays; a diary on this day
      //   that the user wasn't asked about is kept (one diary a day).
      final outcome = await store.db.transaction(() async {
        final mineNow = await store.byId(id);
        if (mineNow != null && mineNow.updatedAt >= updated) return _Imported.skipped;
        final onDayNow = await store.diaryOn(Day.parse(dayText));
        final replacingNow = onDayNow != null && onDayNow.id != id;
        // Replaced only when it is still the very diary the user was asked about.
        if (replacingNow && (conflict == ImportConflict.keepPhone || onDay == null || onDayNow.id != onDay.id)) {
          return _Imported.kept;
        }
        if (replacingNow) await store.tombstone(onDayNow.id);
        // toCompanion(false): null columns (no mood) overwrite too.
        await store.db.into(store.db.diaries).insertOnConflictUpdate(row.toCompanion(false));
        return replacingNow ? _Imported.replaced : _Imported.added;
      });
      switch (outcome) {
        case _Imported.skipped:
          continue;
        case _Imported.kept:
          kept++;
          continue;
        case _Imported.replaced:
          replaced++;
        case _Imported.added:
          added++;
      }
      // Only now that a diary uses them: until then their being new keeps them (Store.cleanupMedia).
      for (final (mediaId, kind) in broughtIn) {
        await store.markUnseen(mediaId, kind);
      }
    }
    // Images and videos of replaced diaries are no longer used. They go with the next saved diary or the
    // next start, not now: a diary may be open for editing meanwhile (Store.cleanupMedia).
    final name = data['user_name'];
    if (name is String && name.trim().isNotEmpty && await store.getSetting(Keys.userName) == null) {
      await store.setSetting(Keys.userName, name);
    }
    AppLog.info('import.done',
        {'added': added, 'replaced': replaced, 'kept': kept, 'images': imageCount, 'videos': videoCount});
    return ImportResult(added: added, replaced: replaced, kept: kept, images: imageCount, videos: videoCount);
  }

  /// Copies one image or video of an export onto the phone, unless the phone has it. true when it was
  /// copied. A row saying that the cloud has it is no reason to leave it out: it may be gone there. When
  /// it isn't, the next sync frees the phone's copy again.
  Future<bool> _bringIn(String id, MediaKind kind, Directory from) async {
    final src = File(p.join(from.path, '$id.${kind.ext}'));
    final dst = store.mediaFile(id, kind);
    if (!await src.exists() || await dst.exists()) return false;
    await dst.parent.create(recursive: true);
    // Under a temporary name until complete: a half-copied file at the real name would be shown
    // (and uploaded) as if it were whole.
    final tmp = File('${dst.path}.part');
    try {
      await src.copy(tmp.path);
      await tmp.rename(dst.path);
    } catch (_) {
      await deleteIfThere(tmp); // Most likely the phone is full: half a file would only take more room.
      rethrow;
    }
    await store.addMedia(id, kind);
    return true;
  }
}

/// What became of one imported diary (ExportService.apply).
enum _Imported { added, replaced, kept, skipped }

/// More came out of a file than [open] takes apart; [problem] says which limit.
class _TooBig implements Exception {
  const _TooBig(this.problem);

  final ExportProblem problem;
}

/// What a file may still put on the phone while it is taken apart: null when the phone can't tell its room,
/// and a full phone says so itself then.
class _Budget {
  _Budget(this.left);

  int? left;

  void take(int n) {
    final had = left;
    if (had == null) return;
    if (n > had) throw const _TooBig(ExportProblem(ExportService.noRoom));
    left = had - n;
  }
}

/// Passes what is taken out of a zip to [inner], counting it against [budget] and, with [most], against
/// that for this entry; throws [_TooBig] before writing past either.
class _Capped implements OutputStream {
  _Capped(this.inner, this.budget, {this.most});

  final OutputStream inner;
  final _Budget budget;
  final int? most;
  int _written = 0;

  void _add(int n) {
    final limit = most;
    if (limit != null && _written + n > limit) throw const _TooBig(ExportProblem(ExportService.tooLarge));
    budget.take(n);
    _written += n;
  }

  @override
  ByteOrder get byteOrder => inner.byteOrder;

  @override
  set byteOrder(ByteOrder value) => inner.byteOrder = value;

  @override
  int get length => inner.length;

  @override
  bool get isOpen => inner.isOpen;

  @override
  void open() => inner.open();

  @override
  Future<void> close() => inner.close();

  @override
  void closeSync() => inner.closeSync();

  @override
  void clear() => inner.clear();

  @override
  void flush() => inner.flush();

  @override
  void writeByte(int value) {
    _add(1);
    inner.writeByte(value);
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    _add(length ?? bytes.length);
    inner.writeBytes(bytes, length: length);
  }

  @override
  void writeRange(Uint8List bytes, int start, int end) {
    _add(end - start);
    inner.writeRange(bytes, start, end);
  }

  @override
  void reserve(int total) {}

  /// In pieces, each counted before it is written: the length of a stream that is still being decoded is
  /// only known by decoding all of it.
  @override
  void writeStream(InputStream stream) {
    final held = stream.position;
    final piece = Uint8List(64 * 1024);
    try {
      while (!stream.isEOS) {
        final got = stream.readInto(piece, 0, piece.length);
        if (got <= 0) return;
        writeBytes(piece, length: got);
      }
    } finally {
      stream.setPosition(held);
    }
  }

  @override
  void writeUint16(int value) {
    _add(2);
    inner.writeUint16(value);
  }

  @override
  void writeUint32(int value) {
    _add(4);
    inner.writeUint32(value);
  }

  @override
  void writeUint64(int value) {
    _add(8);
    inner.writeUint64(value);
  }

  @override
  void writeBackReference(int distance, int count) {
    _add(count);
    inner.writeBackReference(distance, count);
  }

  @override
  Uint8List subset(int start, [int? end]) => inner.subset(start, end);

  @override
  Uint8List getBytes() => inner.getBytes();
}
