import 'dart:io';

import 'package:allmodiary/services/photo_album.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Saving a copy to the phone's album: the copying itself is AlbumChannel.kt's.
void main() {
  /// An album that answers with [codes] in turn (null: it worked), and what it was given.
  (PhotoAlbum, List<Map<String, String>>) album(List<String?> codes) {
    final given = <Map<String, String>>[];
    return (
      PhotoAlbum((file) async {
        given.add(file);
        final code = codes[given.length - 1];
        if (code != null) throw PlatformException(code: code);
      }),
      given
    );
  }

  Future<AlbumSave> save(PhotoAlbum a, {Future<File?> Function()? find}) =>
      a.save(find ?? () async => File('/files/a.png'), ext: 'png', mime: 'image/png');

  test('hands over the file itself, named after the app and the moment', () async {
    final (a, given) = album([null]);
    expect(await save(a), AlbumSave.saved);
    expect(given.single['path'], '/files/a.png');
    expect(given.single['mime'], 'image/png');
    expect(given.single['name'], matches(RegExp(r'^全心日記_\d{8}_\d{6}\.png$')));
    expect(PhotoAlbum.nameAt(DateTime(2026, 1, 2, 3, 4, 5)), '全心日記_20260102_030405');
  });

  test('looks once more for a file the sync moved meanwhile, not for ever', () async {
    var asked = 0;
    Future<File?> find() async => File('/files/${++asked}.png');
    final (a, given) = album(['gone', null]);
    expect(await save(a, find: find), AlbumSave.saved);
    expect([for (final f in given) f['path']], ['/files/1.png', '/files/2.png']);
    final (b, more) = album(['gone', 'gone']);
    expect(await save(b, find: find), AlbumSave.failed);
    expect(more, hasLength(2));
  });

  test('tells a full phone from any other failure, and a file that can\'t be had', () async {
    expect(await save(album(['no_room']).$1), AlbumSave.noRoom);
    expect(await save(album(['save_failed']).$1), AlbumSave.failed);
    final (a, given) = album([]);
    expect(await save(a, find: () async => null), AlbumSave.notHad);
    expect(given, isEmpty);
  });
}
