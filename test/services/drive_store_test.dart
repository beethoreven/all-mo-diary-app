import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:allmodiary/services/auth_service.dart';
import 'package:allmodiary/services/drive_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';

import 'fake_cloud.dart';

class _SignedIn implements AuthStorage {
  @override
  Future<String?> read(String key) async =>
      key == 'auth_user' ? jsonEncode({'sub': 'u1', 'email': 'u1@example.com', 'name': null, 'photo': null}) : null;

  @override
  Future<void> write(String key, String? value) async {}
}

/// Every connection goes to a server of this test instead of Google.
class _ToLocal extends HttpOverrides {
  _ToLocal(this.port);

  final int port;

  @override
  HttpClient createHttpClient(SecurityContext? context) => super.createHttpClient(context)
    ..connectionFactory = (uri, _, _) => Socket.startConnect(InternetAddress.loopbackIPv4, port);
}

void main() {
  late HttpServer server;
  late GoogleDriveStore drive;

  /// The requests that arrived.
  final asked = <HttpRequest>[];

  /// The phone's end of the connection each request came on.
  final ports = <int>[];

  /// Completes once the phone closed the request that never got an answer.
  var hungUp = Completer<void>();

  /// What Drive has, by id, as it would answer with every field.
  const files = {
    'old': {'id': 'old', 'name': 'a.jpg', 'size': '3', 'md5Checksum': 'abc', 'trashed': true},
    'kept': {'id': 'kept', 'name': 'a.jpg', 'size': '3', 'md5Checksum': 'abc', 'trashed': false},
    'trashed': {'id': 'trashed', 'name': 'b.jpg', 'size': '3', 'md5Checksum': 'def', 'trashed': true},
  };

  /// What arrived of an upload, and whether the connection breaks during the first piece.
  final got = BytesBuilder();
  var breaks = false, tellsFile = true;

  Future<void> takeUpload(HttpRequest request) async {
    final response = request.response;
    if (request.method == 'POST') {
      got.clear();
      response.headers.set('location', 'https://www.googleapis.com/upload/drive/v3/files?upload_id=1');
      await request.drain<void>();
      return response.close();
    }
    final body = BytesBuilder();
    if (breaks && request.contentLength > 0) {
      breaks = false;
      final enough = Completer<void>();
      request.listen((b) {
        body.add(b);
        if (body.length > 1024 * 1024 && !enough.isCompleted) enough.complete();
      }, onError: (Object _) {});
      await enough.future;
      got.add(body.takeBytes().sublist(0, 1024 * 1024));
      (await response.detachSocket(writeHeaders: false)).destroy();
      return;
    }
    await for (final b in request) {
      body.add(b);
    }
    got.add(body.takeBytes());
    final total = int.parse(request.headers.value('content-range')!.split('/').last);
    if (got.length < total) {
      response
        ..statusCode = 308
        ..headers.set('range', 'bytes=0-${got.length - 1}');
    } else if (tellsFile) {
      response.write(jsonEncode(files['kept']));
    }
    return response.close();
  }

  setUp(() async {
    GoogleSignInPlatform.instance = FakeGoogle();
    final auth = AuthService(_SignedIn());
    await auth.init();
    drive = GoogleDriveStore(auth, interactive: false);
    asked.clear();
    ports.clear();
    hungUp = Completer<void>();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      asked.add(request);
      ports.add(request.connectionInfo!.remotePort);
      if (request.uri.path.startsWith('/upload/')) return takeUpload(request);
      if (request.uri.pathSegments.last == 'hang') {
        // Never answers; says when the phone has hung up.
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.listen(null, onError: (Object _) {}, onDone: () {
          if (!hungUp.isCompleted) hungUp.complete();
          socket.destroy();
        });
        return;
      }
      if (request.uri.pathSegments.last == 'needs-new-token' &&
          request.headers.value(HttpHeaders.authorizationHeader) == 'Bearer drive') {
        // The first token has expired.
        request.response
          ..statusCode = 401
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'error': {
              'code': 401,
              'message': 'x',
              'errors': [
                {'reason': 'authError'}
              ]
            }
          }));
        return request.response.close();
      }
      final response = request.response..headers.contentType = ContentType.json;
      if (request.uri.path == '/drive/v3/files') {
        // Every file of that name, whatever the question says about the trash.
        final name = RegExp(r"name = '([^']*)'").firstMatch(request.uri.queryParameters['q']!)!.group(1);
        response.write(jsonEncode({
          'files': [for (final f in files.values) if (f['name'] == name) f]
        }));
        return response.close();
      }
      if (request.uri.queryParameters['alt'] == 'media') {
        response
          ..headers.contentType = ContentType.binary
          ..add([1, 2, 3]);
        return response.close();
      }
      final id = request.uri.pathSegments.last;
      final file = files[id == 'needs-new-token' ? 'kept' : id];
      if (file == null) {
        final status = id == 'broken' ? 500 : 404;
        response
          ..statusCode = status
          ..write(jsonEncode({
            'error': {
              'code': status,
              'message': 'x',
              'errors': [
                {'reason': 'x'}
              ]
            }
          }));
      } else {
        // Like Drive: only the fields that were asked for.
        final wanted = request.uri.queryParameters['fields']!.split(',');
        response.write(jsonEncode({
          for (final e in file.entries)
            if (wanted.contains(e.key)) e.key: e.value
        }));
      }
      await response.close();
    });
  });

  tearDown(() => server.close(force: true));

  Future<T> local<T>(Future<T> Function() body) => HttpOverrides.runWithHttpOverrides(body, _ToLocal(server.port));

  for (final told in [true, false]) {
    test('a large upload whose connection breaks goes on, ${told ? 'and tells the file' : 'the file is found by its name'}',
        () async {
      final dir = Directory.systemTemp.createTempSync('amd_drive_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final bytes = List.generate(9 * 1024 * 1024, (i) => i % 251);
      final file = File('${dir.path}/a')..writeAsBytesSync(bytes);
      breaks = true;
      tellsFile = told;
      final broken = <bool>[];
      final up = await local(() => drive.upload('folder', 'a.jpg', file, 'image/jpeg', onBreak: broken.add));
      expect((up.id, up.md5), ('kept', 'abc'));
      expect(got.toBytes(), bytes);
      expect(broken, [true, false]);
      expect(asked.where((r) => r.method == 'POST'), hasLength(1), reason: 'not from the start');
    });
  }

  // What decides whether the phone's only copy of an image may be deleted (SyncEngine._cloudCopy).
  test('a file\'s metadata says whether it is in the trash, and its MD5', () async {
    final kept = (await local(() => drive.metadata('kept')))!;
    expect((kept.trashed, kept.md5), (false, 'abc'));
    final trashed = (await local(() => drive.metadata('trashed')))!;
    expect((trashed.trashed, trashed.md5), (true, 'def'));
    expect(asked.map((r) => r.method).toSet(), {'GET'});
  });

  test('one pass asks for its token once and keeps its connection; an expired token is replaced once', () async {
    final google = _CountingGoogle();
    GoogleSignInPlatform.instance = google;
    for (final id in ['kept', 'trashed', 'old']) {
      await local(() => drive.metadata(id));
    }
    expect(google.asked, 1);
    expect(ports.toSet(), hasLength(1), reason: 'no new handshake per request');

    expect((await local(() => drive.metadata('needs-new-token')))!.id, 'kept');
    expect(google.cleared, ['drive']);
    expect(google.asked, 2);
    await local(() => drive.metadata('kept'));
    expect(google.asked, 2, reason: 'the new token is kept too');
    expect(asked.last.headers.value(HttpHeaders.authorizationHeader), 'Bearer drive-2');
  });

  test('a request given up on is stopped, not left to arrive later; the next one opens a new connection', () async {
    drive.requestTimeout = const Duration(milliseconds: 300);
    await local(() => drive.metadata('kept'));
    await expectLater(local(() => drive.metadata('hang')), throwsA(isA<CloudError>()));
    await hungUp.future.timeout(const Duration(seconds: 5));
    await local(() => drive.metadata('kept'));
    expect(ports.last, isNot(ports.first));
  });

  test('requests at the same time share the connections and the token', () async {
    final google = _CountingGoogle();
    GoogleSignInPlatform.instance = google;
    final found = await local(() => Future.wait([for (final id in ['kept', 'trashed', 'old', 'kept']) drive.metadata(id)]));
    expect([for (final f in found) f!.id], ['kept', 'trashed', 'old', 'kept']);
    expect(google.asked, 1);
  });

  test('a file Drive doesn\'t have is null; an error is an error, not "doesn\'t have"', () async {
    expect(await local(() => drive.metadata('never-there')), isNull);
    await expectLater(local(() => drive.metadata('broken')), throwsA(isA<CloudError>()));
  });

  test('a file is looked for by its name alone, wherever it is, but not in the trash', () async {
    final found = await local(() => drive.findByName('a.jpg'));
    expect(found!.id, 'kept');
    expect(asked.single.uri.queryParameters['q'], "name = 'a.jpg' and trashed = false");
    expect(await local(() => drive.findByName('b.jpg')), isNull, reason: 'only one in the trash');
    expect(await local(() => drive.findByName('never-there.jpg')), isNull);
  });

  test('no room on the phone for a download is the phone\'s error, not the network\'s', () async {
    final dir = Directory.systemTemp.createTempSync('amd_drive_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final whole = File('${dir.path}/a.jpg');
    await local(() => drive.downloadToFile('kept', whole));
    expect(await whole.readAsBytes(), [1, 2, 3]);
    // A folder that isn't there: the file can't be written, as on a full phone.
    await expectLater(local(() => drive.downloadToFile('kept', File('${dir.path}/none/a.jpg'))),
        throwsA(isA<FileSystemException>()));
    // The phone's own error ends that request alone; the next one goes through.
    expect((await local(() => drive.metadata('kept')))!.id, 'kept');
  });

  test('an unreachable Drive is an error too', () async {
    final port = server.port;
    await server.close(force: true);
    await expectLater(
        HttpOverrides.runWithHttpOverrides(() => drive.metadata('kept'), _ToLocal(port)),
        throwsA(isA<CloudError>().having((e) => e.kind, 'kind', 'network')));
  });
}

/// Counts the access tokens asked for; after one is cleared, the system hands out another.
class _CountingGoogle extends FakeGoogle {
  int asked = 0;
  final cleared = <String>[];

  @override
  Future<ClientAuthorizationTokenData?> clientAuthorizationTokensForScopes(
      ClientAuthorizationTokensForScopesParameters params) async {
    asked++;
    return ClientAuthorizationTokenData(accessToken: cleared.isEmpty ? 'drive' : 'drive-${cleared.length + 1}');
  }

  @override
  Future<void> clearAuthorizationToken(ClearAuthorizationTokenParams params) async => cleared.add(params.accessToken);
}
