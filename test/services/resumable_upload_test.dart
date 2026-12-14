import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:allmodiary/services/resumable_upload.dart';
import 'package:flutter_test/flutter_test.dart';

/// A server that takes uploads the way Drive does, over real connections, and can be made to misbehave.
class _Drive {
  _Drive(this._server) {
    _server.listen((r) => _answer(r).catchError((Object _) {}));
  }

  static Future<_Drive> start() async => _Drive(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  final HttpServer _server;
  late final Uri url = Uri.parse('http://127.0.0.1:${_server.port}/upload?uploadType=resumable');

  final got = BytesBuilder();
  int? total;
  int sessions = 0, pieces = 0, questions = 0;
  final tokens = <String?>[];

  /// How many bytes of a piece arrive before its connection breaks, by the piece's number (from 1).
  final breaksAfter = <int, int>{};

  /// What is answered to a piece instead of taking it.
  final refuses = <int, (int, String)>{};

  /// The last answer never arrives, though the server has everything.
  bool losesLastAnswer = false;

  /// What a finished upload that is asked about answers.
  String finished = '{"id":"f1","name":"a"}';

  /// Connections are accepted and nothing is ever answered.
  bool silent = false;

  /// Like Drive, what arrived of a broken piece is kept in steps of this.
  static const step = 256 * 1024;

  Future<void> close() => _server.close(force: true);

  Future<void> _answer(HttpRequest r) async {
    tokens.add(r.headers.value('authorization'));
    if (silent) return;
    final response = r.response;
    if (r.method == 'POST') {
      sessions++;
      got.clear();
      total = int.parse(r.headers.value('x-upload-content-length')!);
      expect(jsonDecode(await utf8.decodeStream(r)), {'name': 'a'});
      response.headers.set('location', '/session$sessions');
      return response.close();
    }
    final range = r.headers.value('content-range')!;
    if (range == 'bytes */$total') {
      questions++;
      await r.drain<void>();
      return _state(response);
    }
    pieces++;
    if (refuses.remove(pieces) case (final status, final reason)) {
      await r.drain<void>();
      response
        ..statusCode = status
        ..write(jsonEncode({'error': {'errors': [{'reason': reason}]}}));
      return response.close();
    }
    final from = int.parse(RegExp(r'^bytes (\d+)-').firstMatch(range)!.group(1)!);
    expect(from, got.length, reason: 'goes on exactly where the server is');
    final stop = breaksAfter.remove(pieces);
    final piece = BytesBuilder();
    if (stop != null) {
      final socket = Completer<void>();
      r.listen((b) {
        piece.add(b);
        if (piece.length >= stop && !socket.isCompleted) socket.complete();
      }, onError: (Object _) {}, onDone: () {
        if (!socket.isCompleted) socket.complete();
      });
      await socket.future;
      got.add(piece.takeBytes().sublist(0, stop ~/ step * step));
      (await response.detachSocket(writeHeaders: false)).destroy();
      return;
    }
    await for (final b in r) {
      piece.add(b);
    }
    got.add(piece.takeBytes());
    if (losesLastAnswer && got.length == total) {
      (await response.detachSocket(writeHeaders: false)).destroy();
      return;
    }
    return _state(response);
  }

  Future<void> _state(HttpResponse response) {
    if (got.length == total) {
      response
        ..statusCode = 200
        ..write(finished);
    } else {
      response.statusCode = 308;
      if (got.length > 0) response.headers.set('range', 'bytes=0-${got.length - 1}');
    }
    return response.close();
  }
}

void main() {
  late _Drive drive;
  late Directory dir;
  late File file;
  late List<int> bytes;
  var token = 'one';
  final breaks = <bool>[], sent = <int>[];

  setUp(() async {
    drive = await _Drive.start();
    dir = Directory.systemTemp.createTempSync('amd_up_');
    final r = Random(1);
    bytes = List.generate(3 * 1024 * 1024 + 777, (_) => r.nextInt(256));
    file = File('${dir.path}/a')..writeAsBytesSync(bytes);
    token = 'one';
    breaks.clear();
    sent.clear();
  });
  tearDown(() async {
    await drive.close();
    dir.deleteSync(recursive: true);
  });

  Future<Map<String, Object?>> upload(
          {Duration patience = const Duration(seconds: 20), Duration quiet = const Duration(seconds: 5)}) =>
      ResumableUpload(
        start: drive.url,
        file: file,
        metadata: const {'name': 'a'},
        mime: 'application/octet-stream',
        token: () async => token,
        tokenRefused: (_) async => token = 'two',
        patience: patience,
        chunkSize: 1024 * 1024,
        quiet: quiet,
        firstPause: const Duration(milliseconds: 5),
        onProgress: (n, _) => sent.add(n),
        onBreak: breaks.add,
      ).run();

  test('in pieces, whole, with progress up to the end', () async {
    expect((await upload())['id'], 'f1');
    expect(drive.got.toBytes(), bytes);
    expect((drive.sessions, drive.pieces, drive.questions), (1, 4, 0));
    expect(breaks, isEmpty);
    expect(sent, orderedEquals([...sent]..sort()));
  });

  test('the connection breaks in the middle, more than once: it goes on from there', () async {
    drive.breaksAfter.addAll({1: 700 * 1024, 3: 0, 4: 300 * 1024});
    expect((await upload())['id'], 'f1');
    expect(drive.got.toBytes(), bytes);
    expect(drive.sessions, 1, reason: 'never from the start');
    expect(drive.questions, 3);
    expect(breaks.first, isTrue);
    expect(sent, orderedEquals([...sent]..sort()), reason: 'the progress never goes back');
  });

  test('the same piece fails again and again, then works', () async {
    drive.breaksAfter.addAll({for (var i = 2; i < 9; i++) i: 0});
    expect((await upload())['id'], 'f1');
    expect(drive.got.toBytes(), bytes);
    expect(breaks, [true, false]);
  });

  test('the answer to the last piece is lost: nothing is sent twice', () async {
    drive.losesLastAnswer = true;
    expect((await upload())['id'], 'f1');
    expect((drive.sessions, drive.pieces), (1, 4));
    expect(drive.got.toBytes(), bytes);
  });

  test('the server is busy, or the token is over: tried again', () async {
    drive.refuses.addAll({1: (503, 'backendError'), 3: (401, 'authError'), 5: (403, 'userRateLimitExceeded')});
    expect((await upload())['id'], 'f1');
    expect(drive.got.toBytes(), bytes);
    expect(drive.tokens.toSet(), {'Bearer one', 'Bearer two'});
  });

  test('the server gave the upload up: from the start', () async {
    drive.refuses[3] = (404, 'notFound');
    expect((await upload())['id'], 'f1');
    expect(drive.sessions, 2);
    expect(drive.got.toBytes(), bytes);
  });

  test('a full Drive is told at once', () async {
    drive.refuses[2] = (403, 'storageQuotaExceeded');
    await expectLater(upload(), throwsA(isA<UploadRefused>().having((e) => e.reason, 'reason', 'storageQuotaExceeded')));
    expect(drive.pieces, 2);
  });

  test('nothing is ever answered: given up once the patience is over', () async {
    drive.silent = true;
    await expectLater(
        upload(patience: const Duration(milliseconds: 300), quiet: const Duration(milliseconds: 100)),
        throwsA(isA<UploadStalled>()));
  });

  test('no network at all, then there is one again', () async {
    final url = drive.url;
    await drive.close();
    final running = upload();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(breaks, [true]);
    // The same address again, as when the phone is back on a network.
    drive = _Drive(await HttpServer.bind(InternetAddress.loopbackIPv4, url.port));
    expect((await running)['id'], 'f1');
    expect(drive.got.toBytes(), bytes);
  });

  test('the file is gone: the phone\'s error, not tried again', () async {
    final running = upload();
    file.deleteSync();
    await expectLater(running, throwsA(isA<FileSystemException>()));
  });
}
