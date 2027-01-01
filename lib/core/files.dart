import 'dart:io';

import 'text.dart';

/// Deletes [file]. Nothing happens when it isn't there (any more): temporary files also go by
/// themselves, when Android clears the cache folder or another clean-up was first.
Future<void> deleteIfThere(File file) async {
  try {
    await file.delete();
  } on FileSystemException {
    // Not there.
  }
}

/// Moves [file] to [to], there only once it is whole. Android may count the cache folder as storage of its
/// own, where nothing can be renamed into or out of: it is copied then, next to [to] under a temporary name
/// (`.part`) first.
Future<File> moveFile(File file, File to) async {
  await to.parent.create(recursive: true);
  try {
    return await file.rename(to.path);
  } on PathNotFoundException {
    rethrow;
  } on FileSystemException {
    final part = File('${to.path}.${newId()}.part');
    try {
      await file.copy(part.path);
      await part.rename(to.path);
    } catch (_) {
      await deleteIfThere(part);
      rethrow;
    }
    await deleteIfThere(file);
    return to;
  }
}

/// Whether [error] is a file that couldn't be written because the phone is full (or the app's share of
/// it is used up).
bool isNoRoom(Object error) => error is FileSystemException && const {28, 122}.contains(error.osError?.errorCode);
