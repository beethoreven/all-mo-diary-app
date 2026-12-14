import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// What the server answered, when it is a refusal that trying again doesn't change.
class UploadRefused implements Exception {
  const UploadRefused(this.status, this.reason);

  final int status;
  final String? reason;

  @override
  String toString() => 'UploadRefused($status, $reason)';
}

/// No progress for too long.
class UploadStalled implements Exception {
  const UploadStalled();
}

/// Uploads a large file to Google Drive in pieces (Drive's resumable upload), and goes on after the
/// connection broke or the phone changed networks: the server is asked how much it has, and the rest is
/// sent over a new connection.
///
/// ★ Not the library's own resumable upload: that one tries a piece again only when the server answers
///   with an error. A connection that breaks ends it, and a long upload on a mobile network is sure to see
///   one.
///
/// There is no limit on how long it takes, only on how long nothing moves ([patience]).
class ResumableUpload {
  ResumableUpload({
    required this.start,
    required this.file,
    required this.metadata,
    required this.mime,
    required this.token,
    required this.tokenRefused,
    required this.patience,
    this.chunkSize = 8 * 1024 * 1024,
    this.quiet = const Duration(minutes: 2),
    this.firstPause = const Duration(seconds: 2),
    this.onProgress,
    this.onBreak,
  });

  /// Where an upload is started (a POST that answers with the address the pieces go to).
  final Uri start;
  final File file;
  final Map<String, Object?> metadata;
  final String mime;

  /// An access token for Drive, and what to do with one the server doesn't take.
  final Future<String> Function() token;
  final Future<void> Function(String token) tokenRefused;

  /// How long to go on trying without the server getting any further.
  final Duration patience;

  /// How much goes up in one request. Each piece waits for the server's answer before the next one starts,
  /// so small ones spend most of the time waiting. A multiple of 256 KB, which Drive asks for.
  final int chunkSize;

  /// A request during which nothing moves for this long is given up, and the connection with it.
  final Duration quiet;

  /// The wait before the first new try; longer each time, at most [_longestPause].
  final Duration firstPause;
  static const _longestPause = Duration(seconds: 30);

  /// Tries without progress that have to fail before [patience] counts: a phone that stopped the app for a
  /// while (screen off) would otherwise find its time over without having tried.
  static const _leastTries = 5;

  /// How much has been sent, of how much.
  final void Function(int sent, int total)? onProgress;

  /// true when the connection broke and it is being tried again, false once something moves again.
  final void Function(bool broken)? onBreak;

  /// Uploads everything. Returns what the server says about the finished file; empty when it only said that
  /// it has it all. Throws [UploadRefused], [UploadStalled] or, when the file can't be read,
  /// [FileSystemException]; whatever [token] throws when it isn't the network's doing comes through too.
  Future<Map<String, Object?>> run() async {
    final total = await file.length();
    var client = _client();
    Uri? session;
    var sent = 0, reached = 0, told = 0, tries = 0, sure = true, broken = false;
    var refusedTokens = 0;
    final still = Stopwatch()..start();
    try {
      while (true) {
        try {
          _lastToken = await _watched(client, (_) => token());
          if (session == null) {
            session = await _watched(client, (moved) => _begin(client, total));
            sent = 0;
            sure = true;
          }
          // After a break the server is asked first what it has.
          final asking = !sure;
          final answer = await _watched(client, (moved) {
            if (asking) return _send(client, session!, total);
            final from = sent, to = from + chunkSize < total ? from + chunkSize : total;
            return _send(client, session!, total, from, to, (n) {
              moved();
              // A piece sent again after a break starts behind where it was before: that isn't told.
              if (from + n > told) onProgress?.call(told = from + n, total);
            });
          });
          if (answer.$1 != 308) {
            if (told < total) onProgress?.call(total, total);
            return answer.$2;
          }
          sent = answer.$3;
          sure = true;
          if (sent > reached) {
            reached = sent;
            still.reset();
            tries = refusedTokens = 0;
            if (broken) onBreak?.call(broken = false);
            if (sent > told) onProgress?.call(told = sent, total);
            continue;
          }
          if (asking) continue;
          // It took nothing of a piece: like a break.
        } on UploadRefused catch (e) {
          if (e.status == 401 && refusedTokens++ < 3) {
            await tokenRefused(_lastToken);
          } else if (session != null && (e.status == 404 || e.status == 410)) {
            // The server gave this upload up (after a week, or on a whim): from the start.
            session = null;
            reached = told = 0;
          } else if (e.status != 408 && e.status != 429 && e.status < 500 && !_slowDown.contains(e.reason)) {
            rethrow;
          }
        } on FileSystemException {
          rethrow;
        } on _Broken {
          // Tried again below.
        }
        tries++;
        sure = false;
        if (tries >= _leastTries && still.elapsed > patience) throw const UploadStalled();
        if (!broken) onBreak?.call(broken = true);
        // A new connection: after a change of networks the old one leads nowhere.
        client.close(force: true);
        client = _client();
        final pause = firstPause * (1 << (tries > 5 ? 4 : tries - 1));
        await Future<void>.delayed(pause < _longestPause ? pause : _longestPause);
      }
    } finally {
      client.close(force: true);
    }
  }

  static const _slowDown = {'rateLimitExceeded', 'userRateLimitExceeded'};

  static HttpClient _client() => HttpClient()..connectionTimeout = const Duration(seconds: 20);

  var _lastToken = '';

  /// Runs one request, and gives it up when nothing moves for [quiet]. What the network does wrong comes out
  /// as [_Broken].
  Future<T> _watched<T>(HttpClient client, Future<T> Function(void Function() moved) request) async {
    final gaveUp = Completer<T>();
    Timer? timer;
    void moved() {
      timer?.cancel();
      timer = Timer(quiet, () {
        if (!gaveUp.isCompleted) gaveUp.completeError(const _Broken());
      });
    }

    moved();
    final running = request(moved);
    // Given up on, it still ends some time, with an error nobody waits for.
    running.ignore();
    try {
      return await Future.any([running, gaveUp.future]);
    } on SocketException {
      throw const _Broken();
    } on HttpException {
      throw const _Broken();
    } on TlsException {
      throw const _Broken();
    } on TimeoutException {
      throw const _Broken();
    } finally {
      timer?.cancel();
    }
  }

  void _authorize(HttpClientRequest request) {
    request
      ..followRedirects = false
      ..headers.set(HttpHeaders.authorizationHeader, 'Bearer $_lastToken');
  }

  Future<Uri> _begin(HttpClient client, int total) async {
    final body = utf8.encode(jsonEncode(metadata));
    final request = await client.postUrl(start);
    _authorize(request);
    request
      ..headers.set('X-Upload-Content-Type', mime)
      ..headers.set('X-Upload-Content-Length', '$total')
      ..headers.contentType = ContentType('application', 'json', charset: 'utf-8')
      ..contentLength = body.length
      ..add(body);
    final response = await request.close();
    final text = await _text(response);
    final to = response.headers.value(HttpHeaders.locationHeader);
    if (response.statusCode != 200 || to == null) throw _refusal(response.statusCode, text);
    return start.resolve(to);
  }

  /// Sends the bytes [from]–[to], or with none only asks how much the server has. Returns its status, what
  /// it says about the file when it has it all, and how much it has.
  Future<(int, Map<String, Object?>, int)> _send(HttpClient client, Uri session, int total,
      [int from = 0, int to = 0, void Function(int sent)? onSent]) async {
    final request = await client.putUrl(session);
    _authorize(request);
    request
      ..contentLength = to - from
      ..headers.set(HttpHeaders.contentRangeHeader, to > from ? 'bytes $from-${to - 1}/$total' : 'bytes */$total');
    if (to > from) {
      var n = 0;
      await request.addStream(file.openRead(from, to).map((piece) {
        onSent?.call(n += piece.length);
        return piece;
      }));
    }
    final response = await request.close();
    final text = await _text(response);
    switch (response.statusCode) {
      case 308:
        // 'bytes=0-1048575'; nothing at all when it has nothing.
        final last = RegExp(r'-(\d+)$').firstMatch(response.headers.value(HttpHeaders.rangeHeader) ?? '')?.group(1);
        return (308, const <String, Object?>{}, last == null ? 0 : int.parse(last) + 1);
      case 200 || 201:
        return (response.statusCode, _json(text), total);
      default:
        throw _refusal(response.statusCode, text);
    }
  }

  static Future<String> _text(HttpClientResponse response) =>
      response.transform(const Utf8Decoder(allowMalformed: true)).join();

  static Map<String, Object?> _json(String text) {
    try {
      final m = jsonDecode(text);
      return m is Map ? m.cast<String, Object?>() : const {};
    } on FormatException {
      return const {};
    }
  }

  static UploadRefused _refusal(int status, String text) {
    final error = _json(text)['error'];
    final errors = error is Map ? error['errors'] : null;
    final first = errors is List && errors.isNotEmpty ? errors.first : null;
    return UploadRefused(status, first is Map && first['reason'] is String ? first['reason'] as String : null);
  }
}

class _Broken implements Exception {
  const _Broken();
}
