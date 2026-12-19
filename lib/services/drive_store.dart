import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:googleapis/drive/v3.dart' as drive;
import 'package:googleapis_auth/googleapis_auth.dart' as gauth;
import 'package:http/io_client.dart';

import '../core/constants.dart';
import '../core/log.dart';
import 'auth_service.dart';
import 'resumable_upload.dart';

/// 雲端檔案的基本資料。
class CloudFile {
  const CloudFile(
      {required this.id, required this.name, this.size, this.md5, this.createdAt, this.trashed = false, this.props = const {}});

  final String id;
  final String name;
  final int? size;
  final String? md5;

  /// 上傳的時間(雲端的時鐘)。
  final DateTime? createdAt;

  /// 在垃圾桶裡(還查得到,但過一陣子會被 Google 刪掉)。
  final bool trashed;

  /// 檔案的 appProperties(同步用:不必下載內容就知道紀錄的版本)。
  final Map<String, String> props;
}

class CloudError implements Exception {
  const CloudError(this.kind, this.message);

  /// network / unauthorized / not_found / storage_full / folder_trashed / other
  final String kind;
  final String message;

  @override
  String toString() => message;
}

/// 雲端硬碟的操作,包成介面方便測試(測試用 test/services/fake_cloud.dart)。
///
/// - App 專用區(`drive.appdata`,使用者看不到):紀錄同步、匯出檔的金鑰。
/// - 使用者看得到的「全心日記」資料夾(`drive.file`):匯出檔、雲端的圖片
///   (照片放這裡:手機遺失時照片還看得到)。
abstract class CloudStore {
  Future<List<CloudFile>> listAppData(String namePrefix);

  Future<Uint8List> readAppData(String fileId);

  Future<CloudFile> createAppData(String name, Uint8List bytes, {Map<String, String> props = const {}});

  Future<CloudFile> updateAppData(String fileId, Uint8List bytes, {Map<String, String> props = const {}});

  /// 使用者看得到的資料夾(沒有就建立),例如 ['全心日記', '圖片']。
  Future<String> folder(List<String> path);

  /// 上傳一個檔案。大檔斷線後會從中斷的地方繼續,換了網路也一樣;[patience] 內完全沒有進度才放棄。
  /// [onProgress]:已送出的位元組數與總數。[onBreak]:連線斷了、正在重試時是 true,恢復時是 false。
  Future<CloudFile> upload(String folderId, String name, File file, String mime,
      {Duration patience = Timing.uploadPatience,
      void Function(int sent, int total)? onProgress,
      void Function(bool broken)? onBreak});

  /// 下載到檔案(邊收邊寫,匯出檔可能有幾百 MB,不能整份放進記憶體)。
  /// [onProgress]:已收到的位元組數與總數(雲端沒有回報大小時總數是 null)。
  Future<void> downloadToFile(String fileId, File target, {void Function(int received, int? total)? onProgress});

  /// 這個檔案現在的資料;雲端已經沒有了就回 null。在垃圾桶裡的也查得到(見 [CloudFile.trashed])。
  Future<CloudFile?> metadata(String fileId);

  /// 用檔名找使用者看得到的檔案(例如另一支手機上傳的照片),不含垃圾桶裡的。不管它在哪個資料夾:
  /// 使用者可能把資料夾改名或搬走;App 只看得到自己建立的檔案,檔名又是隨機編號,不會找錯。
  Future<CloudFile?> findByName(String name);

  /// 這個 App 放進使用者雲端硬碟的所有檔案,包含垃圾桶裡的,不含資料夾與 App 專用區。
  Future<List<CloudFile>> listFiles();

  /// 丟進使用者雲端硬碟的垃圾桶,或從垃圾桶還原。已經不在了就什麼都不做。
  /// 丟的時候在檔案上記下 [clearedMark],每一支手機都看得到;還原時拿掉。
  Future<void> setTrashed(String fileId, bool trashed);

  /// 永久刪除。只用在剛上傳就發現不對的檔案與匯出失敗的半成品;日記用過的檔案一律用 [setTrashed]。
  Future<void> delete(String fileId);
}

/// The property on a file that the app has put into the trash once (SyncEngine._reconcile).
const clearedMark = 'amd_cleared';

class GoogleDriveStore implements CloudStore {
  GoogleDriveStore(this.auth, {required this.interactive});

  final AuthService auth;

  /// true:使用者按了按鈕,沒有權限時可以跳出授權畫面。
  final bool interactive;

  static const _fields = 'id,name,size,md5Checksum,createdTime,trashed,appProperties';
  final Map<String, String> _folderCache = {};

  /// One set of connections and one access token for everything this object does (one sync pass, one
  /// export): a new connection per request meant a new TLS handshake, and a new token asked for, every
  /// time. Idle connections close by themselves. Made on first use, not when this object is.
  IOClient? _pool;
  IOClient get _connections => _pool ??= IOClient(HttpClient()
    ..connectionTimeout = const Duration(seconds: 20)
    ..idleTimeout = const Duration(seconds: 15));
  Future<String>? _token;

  /// ★ A request given up on (timed out, or broken off by the network) is stopped by closing its
  ///   connections, as closing a client of its own did. Merely no longer waited for, it would go on: an
  ///   update arriving after the retry that replaced it would put the older text back in the cloud.
  ///   Other requests on them fail too and are retried like any lost connection (they are likely stuck
  ///   on the same network anyway); the next request opens new ones. Not for errors of the phone's own
  ///   (no room for a download): those end their request and leave the others alone.
  void _abandon(IOClient connections) {
    if (identical(_pool, connections)) _pool = null;
    connections.close();
  }

  /// The access token, asked for once; again after a failure or a 401 ([_dropToken]).
  Future<String> _accessToken() {
    final had = _token;
    if (had != null) return had;
    // 不跳授權畫面時,拿權杖也要有時間上限(系統沒有回應時不要讓呼叫的人一直等);
    // 要跳畫面時是等使用者操作,不設上限。
    final request = auth.driveAccessToken(interactive: interactive);
    final token = interactive ? request : request.timeout(_normalTimeout);
    _token = token;
    token.then((_) {}, onError: (Object _) {
      if (identical(_token, token)) _token = null;
    });
    return token;
  }

  /// Drive refused [token] (expired): the system gives a new one next time, and so does this object.
  Future<void> _dropToken(String token) async {
    final had = _token;
    if (had != null && await had.then((t) => t == token, onError: (Object _) => true)) {
      if (identical(_token, had)) _token = null;
    }
    await auth.dropDriveToken(token);
  }

  /// 一般操作(列表、讀寫小檔)的時間上限
  /// (同步一次只跑一個,一個沒有上限的請求卡住,之後的同步就全部排在它後面)。
  static const _normalTimeout = Duration(seconds: 60);

  /// What [_normalTimeout] stands for in [_call]; shorter in tests.
  @visibleForTesting
  Duration requestTimeout = _normalTimeout;

  /// 小檔上傳整個的時間上限。
  static const _smallUploadTimeout = Duration(minutes: 10);

  /// 超過這個大小就分段上傳,斷線可以續傳。
  static const _smallUpload = 5 * 1024 * 1024;

  /// How much of a large file goes up in one request. Each piece waits for Drive's answer before
  /// the next one starts, so with the library's 1 MB a video spends most of its upload waiting,
  /// worst on a mobile network. A piece is held in memory while it is sent. Drive wants a multiple
  /// of 256 KB.
  static const uploadChunkSize = 8 * 1024 * 1024;

  Future<T> _call<T>(Future<T> Function(drive.DriveApi api) action,
      {bool retried = false, Duration? timeout = _normalTimeout}) async {
    final token = await _accessToken();
    final connections = _connections;
    final client = gauth.authenticatedClient(
      connections,
      gauth.AccessCredentials(
        gauth.AccessToken('Bearer', token, DateTime.now().toUtc().add(const Duration(minutes: 50))),
        null,
        DriveScopes.all,
      ),
      // The connections stay for the next request.
      closeUnderlyingClient: false,
    );
    try {
      final running = action(drive.DriveApi(client));
      final limit = identical(timeout, _normalTimeout) ? requestTimeout : timeout;
      return await (limit == null ? running : running.timeout(limit));
    } on drive.DetailedApiRequestError catch (e) {
      if (e.status == 401 && !retried) {
        await _dropToken(token);
        return _call(action, retried: true, timeout: timeout);
      }
      final reason = e.errors.isNotEmpty ? e.errors.first.reason : null;
      AppLog.warn('drive.error', {'status': e.status, 'reason': reason});
      throw _refused(e.status, reason);
    } on CloudError {
      rethrow;
    } on FileSystemException {
      rethrow; // 手機這邊的檔案讀不到或寫不進去(例如空間不足),不是網路的問題
    } on NotSignedIn {
      rethrow;
    } on DriveNotAuthorized {
      rethrow;
    } catch (e) {
      AppLog.warn('drive.network_error', {'type': e.runtimeType.toString()});
      _abandon(connections);
      throw _noNetwork;
    } finally {
      client.close();
    }
  }

  static const _noNetwork = CloudError('network', '無法連上 Google 雲端硬碟，請確認網路後再試');

  static CloudError _refused(int? status, String? reason) {
    if (status == 404) return const CloudError('not_found', '雲端硬碟上找不到這個檔案');
    if (reason == 'storageQuotaExceeded') return const CloudError('storage_full', '你的 Google 雲端硬碟空間不足');
    if (status == 401 || status == 403) return const CloudError('unauthorized', '雲端硬碟的權限不足，請重新登入');
    return CloudError('other', '雲端硬碟回應錯誤（$status）');
  }

  static CloudFile _file(drive.File f) => CloudFile(
        id: f.id!,
        name: f.name ?? '',
        size: f.size == null ? null : int.tryParse(f.size!),
        md5: f.md5Checksum,
        createdAt: f.createdTime,
        trashed: f.trashed ?? false,
        props: {
          for (final e in (f.appProperties ?? const <String, String?>{}).entries)
            if (e.value != null) e.key: e.value!,
        },
      );

  @override
  Future<List<CloudFile>> listAppData(String namePrefix) => _call((api) async {
        final out = <CloudFile>[];
        String? page;
        do {
          final list = await api.files.list(
            spaces: 'appDataFolder',
            q: "name contains '${namePrefix.replaceAll("'", "\\'")}' and trashed = false",
            pageSize: 1000,
            pageToken: page,
            $fields: 'nextPageToken,files($_fields)',
          );
          // 「contains」是前綴比對(Drive 的規則),這裡再確認一次。
          out.addAll([for (final f in list.files ?? const <drive.File>[]) if ((f.name ?? '').startsWith(namePrefix)) _file(f)]);
          page = list.nextPageToken;
        } while (page != null);
        return out;
      });

  @override
  Future<Uint8List> readAppData(String fileId) => _call((api) async {
        final media = await api.files.get(fileId, downloadOptions: drive.DownloadOptions.fullMedia) as drive.Media;
        final builder = BytesBuilder(copy: false);
        await for (final chunk in media.stream) {
          builder.add(chunk);
        }
        return builder.takeBytes();
      });

  @override
  Future<CloudFile> createAppData(String name, Uint8List bytes, {Map<String, String> props = const {}}) =>
      _call((api) async => _file(await api.files.create(
            drive.File(name: name, parents: ['appDataFolder'], appProperties: props),
            uploadMedia: drive.Media(Stream.value(bytes), bytes.length, contentType: 'application/json'),
            $fields: _fields,
          )));

  @override
  Future<CloudFile> updateAppData(String fileId, Uint8List bytes, {Map<String, String> props = const {}}) =>
      _call((api) async => _file(await api.files.update(
            drive.File(appProperties: props),
            fileId,
            uploadMedia: drive.Media(Stream.value(bytes), bytes.length, contentType: 'application/json'),
            $fields: _fields,
          )));

  /// Folder lookups and creations run one at a time in this app: an export (「全心日記」) and the
  /// first image upload (「全心日記/圖片」) at the same moment would otherwise both create 「全心日記」.
  static Future<void> _folderQueue = Future.value();

  @override
  Future<String> folder(List<String> path) {
    final run = _folderQueue.then((_) => _resolveFolder(path));
    _folderQueue = run.then((_) {}, onError: (Object _) {});
    return run;
  }

  Future<String> _resolveFolder(List<String> path) async {
    final key = path.join('/');
    final cached = _folderCache[key];
    if (cached != null) return cached;
    var parent = 'root';
    for (final name in path) {
      final under = parent;
      parent = await _call<String>((api) async {
        final escaped = name.replaceAll("'", "\\'");
        final found = await api.files.list(
          q: "mimeType = 'application/vnd.google-apps.folder' and name = '$escaped' and '$under' in parents and trashed = false",
          $fields: 'files(id)',
          pageSize: 10,
        );
        final existing = found.files ?? const <drive.File>[];
        if (existing.isNotEmpty) return existing.first.id!;
        final created = await api.files.create(
          drive.File(name: name, mimeType: 'application/vnd.google-apps.folder', parents: [under]),
          $fields: 'id',
        );
        return created.id!;
      });
    }
    return _folderCache[key] = parent;
  }

  @override
  Future<CloudFile> upload(String folderId, String name, File file, String mime,
      {Duration patience = Timing.uploadPatience,
      void Function(int sent, int total)? onProgress,
      void Function(bool broken)? onBreak}) async {
    final length = await file.length();
    if (length > _smallUpload) return _uploadInPieces(folderId, name, file, mime, patience, onProgress, onBreak);
    return _call((api) async => _file(await api.files.create(
          drive.File(name: name, parents: [folderId]),
          uploadMedia: drive.Media(file.openRead(), length, contentType: mime),
          $fields: _fields,
        )), timeout: _smallUploadTimeout);
  }

  Future<CloudFile> _uploadInPieces(String folderId, String name, File file, String mime, Duration patience,
      void Function(int sent, int total)? onProgress, void Function(bool broken)? onBreak) async {
    // 第一次拿權杖可以跳授權畫面;之後都不跳,使用者可能已經離開這個畫面。
    if (interactive) await auth.driveAccessToken(interactive: true);
    final Map<String, Object?> m;
    try {
      m = await ResumableUpload(
        start: Uri.https('www.googleapis.com', '/upload/drive/v3/files', {'uploadType': 'resumable', 'fields': _fields}),
        file: file,
        metadata: {'name': name, 'parents': [folderId]},
        mime: mime,
        token: () async {
          try {
            return await auth.driveAccessToken(interactive: false).timeout(_normalTimeout);
          } on NotSignedIn {
            rethrow;
          } on DriveNotAuthorized {
            rethrow;
          } catch (_) {
            // 權杖過期時要連網路換新的,斷線時拿不到:當成斷線,稍後再試。
            throw TimeoutException('token');
          }
        },
        tokenRefused: _dropToken,
        patience: patience,
        chunkSize: uploadChunkSize,
        onProgress: onProgress,
        onBreak: onBreak,
      ).run();
    } on UploadRefused catch (e) {
      AppLog.warn('drive.error', {'status': e.status, 'reason': e.reason});
      throw _refused(e.status, e.reason);
    } on UploadStalled {
      AppLog.warn('drive.upload_stalled');
      throw _noNetwork;
    }
    if (m['id'] is String) return _file(drive.File.fromJson(m));
    // 最後一段的回覆沒有收到,之後問到的只有「全部收到了」:用檔名找回來。
    final found = await findByName(name);
    if (found == null) throw _noNetwork;
    return found;
  }

  @override
  Future<void> downloadToFile(String fileId, File target, {void Function(int received, int? total)? onProgress}) =>
      _call((api) async {
        final media = await api.files
            .get(fileId, downloadOptions: drive.DownloadOptions.fullMedia)
            .timeout(_normalTimeout) as drive.Media;
        final sink = target.openWrite();
        var received = 0;
        try {
          // 不限總共多久,只限多久沒有收到東西:大檔在慢的網路上可能要很久。
          await sink.addStream(media.stream.timeout(Timing.transferQuiet).map((chunk) {
            received += chunk.length;
            onProgress?.call(received, media.length);
            return chunk;
          }));
        } finally {
          await sink.close();
        }
      }, timeout: null);

  @override
  Future<CloudFile?> metadata(String fileId) async {
    try {
      return await _call((api) async => _file(await api.files.get(fileId, $fields: _fields) as drive.File));
    } on CloudError catch (e) {
      if (e.kind == 'not_found') return null;
      rethrow;
    }
  }

  @override
  Future<CloudFile?> findByName(String name) => _call((api) async {
        final escaped = name.replaceAll("'", "\\'");
        final found = await api.files.list(
          q: "name = '$escaped' and trashed = false",
          $fields: 'files($_fields)',
          pageSize: 5,
        );
        // Looked at again here: a file can also be in the trash with its folder, and what is found here
        // may be the reason to delete the phone's copy (SyncEngine._cloudCopy).
        for (final f in found.files ?? const <drive.File>[]) {
          if (f.trashed != true) return _file(f);
        }
        return null;
      });

  @override
  Future<List<CloudFile>> listFiles() => _call((api) async {
        final out = <CloudFile>[];
        String? page;
        do {
          final list = await api.files.list(
            q: "mimeType != 'application/vnd.google-apps.folder'",
            pageSize: 1000,
            pageToken: page,
            $fields: 'nextPageToken,files($_fields)',
          );
          out.addAll([for (final f in list.files ?? const <drive.File>[]) _file(f)]);
          page = list.nextPageToken;
        } while (page != null);
        return out;
      });

  @override
  Future<void> setTrashed(String fileId, bool trashed) async {
    try {
      await _call((api) => api.files.update(
          drive.File(trashed: trashed, appProperties: {clearedMark: trashed ? '1' : null}), fileId,
          $fields: 'id'));
    } on CloudError catch (e) {
      if (e.kind != 'not_found') rethrow;
    }
  }

  @override
  Future<void> delete(String fileId) async {
    try {
      await _call((api) => api.files.delete(fileId));
    } on CloudError catch (e) {
      if (e.kind != 'not_found') rethrow; // 已經不在了,就是我們要的結果
    }
  }
}
