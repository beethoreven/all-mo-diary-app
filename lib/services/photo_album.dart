import 'dart:io';

import 'package:flutter/services.dart';

import '../core/log.dart';

/// What came of saving a file to the phone's album.
enum AlbumSave {
  saved,

  /// The file can't be had now: it is only in the cloud, and there is no network, say.
  notHad,

  /// The phone is full.
  noRoom,
  failed,
}

/// Puts a copy of a file into the phone's photo album (AlbumChannel.kt), byte for byte.
class PhotoAlbum {
  const PhotoAlbum([this._copy = _toPhone]);

  static const _channel = MethodChannel('tw.com.tutorarthur.allmodiary/album');

  static Future<void> _toPhone(Map<String, String> file) => _channel.invokeMethod<void>('save', file);

  final Future<void> Function(Map<String, String> file) _copy;

  /// [find] hands over the file: the phone's, or downloaded for this.
  ///
  /// ★ The sync may delete or move the file between finding and opening it: then it is looked up once more.
  Future<AlbumSave> save(Future<File?> Function() find, {required String ext, required String mime}) async {
    for (var again = true;; again = false) {
      final file = await find();
      if (file == null) return AlbumSave.notHad;
      try {
        await _copy({'path': file.path, 'name': '${nameAt(DateTime.now())}.$ext', 'mime': mime});
        AppLog.info('album.saved', {'mime': mime});
        return AlbumSave.saved;
      } catch (e) {
        final code = e is PlatformException ? e.code : 'error';
        if (code == 'gone' && again) continue;
        AppLog.warn('album.save_failed', {'code': code, 'type': e is PlatformException ? e.message : '${e.runtimeType}'});
        return code == 'no_room' ? AlbumSave.noRoom : AlbumSave.failed;
      }
    }
  }

  /// The name of a file saved at [t], as this phone's clock shows it. Android adds a number to a second one of
  /// the same name.
  static String nameAt(DateTime t) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '全心日記_${t.year}${two(t.month)}${two(t.day)}_${two(t.hour)}${two(t.minute)}${two(t.second)}';
  }
}
