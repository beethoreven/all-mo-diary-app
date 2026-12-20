import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/log.dart';

/// What picking a file and transferring diaries leave in the app's cache folder.
///
/// On Android a picker never hands over the user's own file: it copies it into the cache folder and
/// gives that copy's path, and nothing removes the copy afterwards.
///
/// - Picking a file to import (file_picker): `<cache>/file_picker/<uuid>/<name>`. A transfer package
///   isn't encrypted, so its copy would keep every diary in it readable, including diaries deleted
///   later.
/// - Picking a picture (image_picker): `<cache>/<uuid>/<name>`, the full-size original with its
///   EXIF; a diary keeps only the shrunk picture without it.
/// - Saving the unencrypted export over a file that is already there (file_picker's
///   saveFileFromStream): `<cache>/file_picker_save/save<n>.tmp`, a whole readable copy until the
///   save is done. The plugin removes it then, but not when the app is closed mid-way.
///
/// So a copy is removed as soon as it has been read ([removePicked]), and whatever an earlier run
/// left behind goes at start-up ([sweep]): the app was closed mid-way, or an earlier version didn't
/// clean up. Only things inside the cache folder are ever removed, and Android may clear that folder
/// at any time anyway; the user's own file is never touched.
///
/// The layouts are the plugins' own (android_file_picker 2.4.1, image_picker_android 0.8.13):
/// check them when upgrading either.
class CacheLeftovers {
  const CacheLeftovers([this._cache]);

  /// The app's cache folder (`Context.getCacheDir` on Android, where both pickers put their copies).
  /// Tests pass their own.
  final Future<Directory> Function()? _cache;

  /// The scratch folder of an export or import (import_export_page.dart): the plain zip and the
  /// images and videos taken out of it.
  static const transferFolder = 'amd_transfer';

  static const _filePickerFolder = 'file_picker';
  static const _filePickerSaveFolder = 'file_picker_save';

  static final _uuid = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$', caseSensitive: false);

  Future<Directory> _root() => (_cache ?? getTemporaryDirectory)();

  /// Removes [path] when it is a picker's copy: a file inside the cache folder. The folders the
  /// picker made for that one file go with it. A path outside the cache folder is the user's own
  /// file and stays. Never throws: a copy that can't be removed now goes with the next [sweep].
  Future<void> removePicked(String path) async {
    try {
      final file = File(path);
      if (!await file.exists()) return;
      // Compared after resolving links: Android reaches the cache folder through one
      // (/data/user/0 → /data/data), and file_picker reports its copy by the resolved path.
      final root = await (await _root()).resolveSymbolicLinks();
      final copy = await file.resolveSymbolicLinks();
      if (!p.isWithin(root, copy)) return;
      await File(copy).delete();
      for (var dir = p.dirname(copy); p.isWithin(root, dir); dir = p.dirname(dir)) {
        // Not recursive: a folder that holds anything else stays.
        try {
          await Directory(dir).delete();
        } on FileSystemException {
          break;
        }
      }
    } catch (e) {
      AppLog.warn('cache.picked_not_removed', {'type': e.runtimeType.toString()});
    }
  }

  /// Removes what earlier runs left behind: the pickers' copies and the scratch folder of an export
  /// or import. For start-up, when no picker is open and nothing is being transferred; at any other
  /// time only with [olderThan], so that nothing in use is among them. Never throws.
  Future<void> sweep({Duration? olderThan}) async {
    try {
      final root = await _root();
      if (!await root.exists()) return;
      // Listed in full before anything is removed: a copy made after this moment belongs to this
      // run and isn't in the list.
      final found = await root.list(followLinks: false).toList();
      // The scratch folder first, right at start-up: an export or import started later makes a new
      // one under the same name, which must not be the one removed here.
      int late(FileSystemEntity e) => p.basename(e.path) == transferFolder ? 0 : 1;
      found.sort((a, b) => late(a) - late(b));
      var removed = 0, failed = 0;
      for (final entry in found) {
        if (entry is! Directory) continue;
        final name = p.basename(entry.path);
        if (name != transferFolder && name != _filePickerFolder && name != _filePickerSaveFolder && !_uuid.hasMatch(name)) {
          continue;
        }
        try {
          if (olderThan != null && DateTime.now().difference((await entry.stat()).modified) <= olderThan) continue;
          await entry.delete(recursive: true);
          removed++;
        } on FileSystemException {
          failed++;
        }
      }
      if (removed > 0 || failed > 0) AppLog.info('cache.swept', {'removed': removed, 'failed': failed});
    } catch (e) {
      AppLog.warn('cache.sweep_failed', {'type': e.runtimeType.toString()});
    }
  }
}
