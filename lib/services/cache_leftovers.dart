import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/files.dart';
import '../core/log.dart';
import '../core/text.dart';

/// Where files are while the app works on them, and how what pickers and transfers leave is cleared.
///
/// ★ A file being worked on (a picked picture that waits its turn, a file to import, the scratch files of an
///   export or import) is in [workDir], never in the cache folder: when storage runs low, Android empties
///   every app's cache folder about once a minute, also of the app in use and of files seconds old. The
///   cache folder is only for what can be had again. Downloads under way: Store.downloadDir.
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
/// So a copy is moved to [workDir] as soon as it is picked ([take]) and removed as soon as it has been
/// read ([removePicked]), and whatever an earlier run left behind goes at start-up ([sweep]): the app was
/// closed mid-way, or an earlier version didn't clean up. Only things inside the cache folder and
/// [workDir] are ever moved or removed; the user's own file is never touched.
///
/// The layouts are the plugins' own (android_file_picker 2.4.1, image_picker_android 0.8.13):
/// check them when upgrading either.
class CacheLeftovers {
  const CacheLeftovers([this._cache, this._support]);

  /// The app's cache folder (`Context.getCacheDir` on Android, where both pickers put their copies).
  /// Tests pass their own.
  final Future<Directory> Function()? _cache;

  /// The app's own folder (`Context.getFilesDir` on Android). Tests pass their own.
  final Future<Directory> Function()? _support;

  /// The pickers' copies, each in a folder of its own.
  static const pickedFolder = 'picked';

  /// The scratch folder of an export or import (import_export_page.dart): the plain zip and the
  /// images and videos taken out of it.
  static const transferFolder = 'amd_transfer';

  static const _filePickerFolder = 'file_picker';
  static const _filePickerSaveFolder = 'file_picker_save';

  static final _uuid = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$', caseSensitive: false);

  Future<Directory> _root() => (_cache ?? getTemporaryDirectory)();

  /// The folder [name] for files being worked on: the app's own, which Android never empties and which isn't
  /// in its automatic backup (only files/db/ is).
  Future<Directory> workDir(String name) async =>
      Directory(p.join((await (_support ?? getApplicationSupportDirectory)()).path, 'work', name)).create(recursive: true);

  /// Moves the picker's copy at [path] out of the cache folder, and gives the path to use from now on, with
  /// the same file name. A file anywhere else is the user's own: it stays, and [path] comes back. Never
  /// throws: [path] comes back too when the copy can't be moved (or is gone already, which reading it tells).
  Future<String> take(String path) async {
    try {
      final root = await (await _root()).resolveSymbolicLinks();
      final copy = await File(path).resolveSymbolicLinks();
      if (!p.isWithin(root, copy)) return path;
      final to = File(p.join((await workDir(pickedFolder)).path, newId(), p.basename(copy)));
      try {
        await moveFile(File(copy), to);
      } catch (_) {
        await _removeEmptyAbove(to.path, p.dirname(p.dirname(to.path)));
        rethrow;
      }
      await _removeEmptyAbove(copy, root);
      return to.path;
    } catch (e) {
      AppLog.warn('cache.picked_not_moved', {'type': e.runtimeType.toString()});
      return path;
    }
  }

  /// Removes the folders [path] was in, up to [root]. Not recursive: one that holds anything else stays.
  static Future<void> _removeEmptyAbove(String path, String root) async {
    for (var dir = p.dirname(path); p.isWithin(root, dir); dir = p.dirname(dir)) {
      try {
        await Directory(dir).delete();
      } on FileSystemException {
        break;
      }
    }
  }

  /// Removes [path] when it is a picker's copy: a file inside the cache folder, or one [take] moved. The
  /// folders made for that one file go with it. A path anywhere else is the user's own file and stays. Never
  /// throws: a copy that can't be removed now goes with the next [sweep].
  Future<void> removePicked(String path) async {
    try {
      final file = File(path);
      if (!await file.exists()) return;
      // Compared after resolving links: Android reaches the app's folders through one
      // (/data/user/0 → /data/data), and file_picker reports its copy by the resolved path.
      final copy = await file.resolveSymbolicLinks();
      for (final folder in [_root, () => workDir(pickedFolder)]) {
        final String root;
        try {
          root = await (await folder()).resolveSymbolicLinks();
        } catch (_) {
          continue; // Not there: then the copy isn't in it either.
        }
        if (!p.isWithin(root, copy)) continue;
        await File(copy).delete();
        await _removeEmptyAbove(copy, root);
        return;
      }
    } catch (e) {
      AppLog.warn('cache.picked_not_removed', {'type': e.runtimeType.toString()});
    }
  }

  /// Removes what earlier runs left behind: the pickers' copies and the scratch folder of an export
  /// or import. For start-up, when no picker is open and nothing is being transferred; at any other
  /// time only with [olderThan], so that nothing in use is among them. Never throws.
  Future<void> sweep({Duration? olderThan}) async {
    // Listed in full before anything is removed: what is made after this moment belongs to this run and
    // isn't in the list.
    final found = [...await _listed(_ofWork), ...await _listed(_ofCache)];
    var removed = 0, failed = 0;
    for (final entry in found) {
      try {
        if (olderThan != null && DateTime.now().difference((await entry.stat()).modified) <= olderThan) continue;
        await entry.delete(recursive: true);
        removed++;
      } on FileSystemException {
        failed++;
      }
    }
    if (removed > 0 || failed > 0) AppLog.info('cache.swept', {'removed': removed, 'failed': failed});
  }

  Future<List<FileSystemEntity>> _listed(Future<List<FileSystemEntity>> Function() list) async {
    try {
      return await list();
    } catch (e) {
      AppLog.warn('cache.sweep_failed', {'type': e.runtimeType.toString()});
      return const [];
    }
  }

  Future<List<FileSystemEntity>> _ofWork() async => [
        for (final name in [transferFolder, pickedFolder]) ...await (await workDir(name)).list(followLinks: false).toList(),
      ];

  /// The plugins' own folders, and the scratch folder where older versions had it.
  Future<List<FileSystemEntity>> _ofCache() async {
    final root = await _root();
    if (!await root.exists()) return const [];
    bool ours(String name) =>
        name == transferFolder || name == _filePickerFolder || name == _filePickerSaveFolder || _uuid.hasMatch(name);
    return [
      for (final entry in await root.list(followLinks: false).toList())
        if (entry is Directory && ours(p.basename(entry.path))) entry,
    ];
  }
}
