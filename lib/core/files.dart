import 'dart:io';

/// Deletes [file]. Nothing happens when it isn't there (any more): temporary files also go by
/// themselves, when Android clears the cache folder or another clean-up was first.
Future<void> deleteIfThere(File file) async {
  try {
    await file.delete();
  } on FileSystemException {
    // Not there.
  }
}

/// Whether [error] is a file that couldn't be written because the phone is full (or the app's share of
/// it is used up).
bool isNoRoom(Object error) => error is FileSystemException && const {28, 122}.contains(error.osError?.errorCode);
