import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:allmodiary/services/drive_store.dart';
import 'package:crypto/crypto.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

/// 測試用的假雲端硬碟:App 專用區與使用者看得到的資料夾都放在記憶體裡。
class FakeCloud implements CloudStore {
  final Map<String, FakeEntry> files = {};
  var _next = 0;
  bool offline = false;

  /// 下載永遠不回應(模擬網路卡住)。
  bool hangDownloads = false;

  /// Every request the app made, answered or not.
  int calls = 0;

  /// Everything the cloud holds as it is now, to compare with later: each file's name, folder, content and
  /// properties, and whether it is in the trash.
  Map<String, String> get snapshot => {
        for (final e in files.entries)
          e.key: '${e.value.name}|${e.value.folder}|${md5.convert(e.value.bytes)}|${e.value.props}|'
              '${trashed.contains(e.key) || trashedFolders.contains(e.value.folder)}',
      };

  void _check() {
    calls++;
    if (offline) throw const CloudError('network', '無法連上 Google 雲端硬碟，請確認網路後再試');
  }

  String _id() => 'f${_next++}';

  /// What happens while a diary is being downloaded, or written to the cloud.
  Future<void> Function()? beforeRead;

  /// Listings wait for this (when set): lets a test hold a sync pass open.
  Future<void> Function()? beforeList;

  /// How many times the hidden area was listed (one per pass over the diaries).
  int listings = 0;

  /// What happens right before a file in the hidden area is written (by its name), and right after.
  Future<void> Function(String name)? beforeWrite, afterWrite;

  @override
  Future<List<CloudFile>> listAppData(String namePrefix) async {
    _check();
    listings++;
    await beforeList?.call();
    return [
      for (final e in files.entries)
        if (e.value.appData && e.value.name.startsWith(namePrefix)) e.value.toCloud(e.key),
    ];
  }

  @override
  Future<Uint8List> readAppData(String fileId) async {
    _check();
    await beforeRead?.call();
    final e = files[fileId];
    if (e == null) throw const CloudError('not_found', 'not found');
    return Uint8List.fromList(e.bytes);
  }

  @override
  Future<CloudFile> createAppData(String name, Uint8List bytes, {Map<String, String> props = const {}}) async {
    _check();
    await beforeWrite?.call(name);
    final id = _id();
    files[id] = FakeEntry(name, bytes, Map.of(props), appData: true);
    await afterWrite?.call(name);
    return files[id]!.toCloud(id);
  }

  @override
  Future<CloudFile> updateAppData(String fileId, Uint8List bytes, {Map<String, String> props = const {}}) async {
    _check();
    final e = files[fileId];
    if (e == null) throw const CloudError('not_found', 'not found');
    await beforeWrite?.call(e.name);
    e.bytes = bytes;
    e.props.addAll(props);
    // What the writer is told is what it wrote, whatever comes after.
    final told = e.toCloud(fileId);
    await afterWrite?.call(e.name);
    return told;
  }

  /// Folders created so far.
  final Set<String> folders = {};

  /// How many times a folder was looked up.
  int folderLookups = 0;

  /// Folders the user deleted for good: uploading into one fails as Drive's "not found".
  final Set<String> goneFolders = {};

  @override
  Future<String> folder(List<String> path) async {
    _check();
    folderLookups++;
    var id = 'folder:${path.join('/')}';
    while (trashedFolders.contains(id) || goneFolders.contains(id)) {
      id = '$id (new)';
    }
    folders.add(id);
    return id;
  }

  /// Downloads wait for this (when set) before writing: lets a test hold one download open.
  Future<void> Function(String fileId)? beforeDownload;

  /// Downloads write half the file, then fail (a connection dropped part-way).
  bool failDownloadsHalfway = false;

  /// Uploads arrive with their last byte changed (damaged on the way).
  bool corruptUploads = false;

  /// The cloud tells no MD5 of the files in the user's folders.
  bool tellsNoMd5 = false;

  /// Ids of files the user moved to the trash: still found by id, no longer by name.
  final Set<String> trashed = {};

  /// Folders the user moved to the trash: what is uploaded into one is in the trash too, and they are no
  /// longer found.
  final Set<String> trashedFolders = {};

  /// Files the cloud gives no answer about when asked, nor deletes, with the kind of error
  /// (CloudError.kind).
  final Map<String, String> refuses = {};

  /// What happens while the cloud is being asked about a file.
  Future<void> Function(String fileId)? beforeAnswer;

  /// How often [metadata] was asked.
  int asked = 0;

  CloudFile _told(String id) {
    final f = files[id]!.toCloud(id);
    return CloudFile(
        id: id,
        name: f.name,
        size: f.size,
        md5: tellsNoMd5 ? null : f.md5,
        createdAt: files[id]!.createdAt,
        trashed: trashed.contains(id) || trashedFolders.contains(files[id]!.folder),
        props: f.props);
  }

  /// Uploads wait for this (when set) before anything is stored; it may throw to fail one.
  Future<void> Function(String name)? beforeUpload;

  /// The same once the file is stored, before the app is told.
  Future<void> Function(String name)? beforeUploadAnswer;

  /// The most uploads that were under way at the same moment.
  int mostUploadsAtOnce = 0;
  int _uploading = 0;

  @override
  Future<CloudFile> upload(String folderId, String name, File file, String mime,
      {Duration patience = Duration.zero,
      void Function(int sent, int total)? onProgress,
      void Function(bool broken)? onBreak}) async {
    _check();
    if (goneFolders.contains(folderId)) throw const CloudError('not_found', '雲端硬碟上找不到這個檔案');
    _uploading++;
    if (_uploading > mostUploadsAtOnce) mostUploadsAtOnce = _uploading;
    try {
      await beforeUpload?.call(name);
    } finally {
      _uploading--;
    }
    final bytes = <int>[];
    await for (final chunk in file.openRead()) {
      bytes.addAll(chunk);
      onProgress?.call(bytes.length, bytes.length);
    }
    if (corruptUploads && bytes.isNotEmpty) bytes[bytes.length - 1] ^= 1;
    final id = _id();
    files[id] = FakeEntry(name, bytes, {}, appData: false, folder: folderId);
    await beforeUploadAnswer?.call(name);
    return _told(id);
  }

  @override
  Future<void> downloadToFile(String fileId, File target, {void Function(int received, int? total)? onProgress}) async {
    _check();
    if (hangDownloads) await Completer<void>().future;
    await beforeDownload?.call(fileId);
    final e = files[fileId];
    if (e == null) throw const CloudError('not_found', 'not found');
    if (failDownloadsHalfway) {
      await target.writeAsBytes(e.bytes.sublist(0, e.bytes.length ~/ 2));
      onProgress?.call(e.bytes.length ~/ 2, e.bytes.length);
      throw const CloudError('network', '無法連上 Google 雲端硬碟，請確認網路後再試');
    }
    await target.writeAsBytes(e.bytes);
    onProgress?.call(e.bytes.length, e.bytes.length);
  }

  @override
  Future<CloudFile?> metadata(String fileId) async {
    _check();
    asked++;
    await beforeAnswer?.call(fileId);
    final refusal = refuses[fileId];
    if (refusal != null) throw CloudError(refusal, '問不到這個檔案');
    // A folder is asked about like a file; one deleted for good (the trash emptied) is not found.
    if (folders.contains(fileId) && !goneFolders.contains(fileId)) {
      return CloudFile(id: fileId, name: fileId.split('/').last, trashed: trashedFolders.contains(fileId));
    }
    return files.containsKey(fileId) ? _told(fileId) : null;
  }

  /// Looking a file up by its name waits for this (when set).
  Future<void> Function(String name)? beforeFind;

  @override
  Future<CloudFile?> findByName(String name) async {
    _check();
    await beforeFind?.call(name);
    for (final e in files.entries) {
      if (e.value.appData || e.value.name != name) continue;
      final found = _told(e.key);
      if (!found.trashed) return found;
    }
    return null;
  }

  @override
  Future<List<CloudFile>> listFiles() async {
    _check();
    await beforeList?.call();
    return [for (final e in files.entries) if (!e.value.appData) _told(e.key)];
  }

  @override
  Future<void> setTrashed(String fileId, bool trash) async {
    _check();
    if (refuses[fileId] case final kind?) throw CloudError(kind, 'refused');
    final file = files[fileId];
    if (file == null) return;
    trash ? trashed.add(fileId) : trashed.remove(fileId);
    trash ? file.props[clearedMark] = '1' : file.props.remove(clearedMark);
  }

  @override
  Future<void> delete(String fileId) async {
    _check();
    if (refuses[fileId] case final kind?) throw CloudError(kind, 'refused');
    files.remove(fileId);
  }
}

class FakeEntry {
  FakeEntry(this.name, this.bytes, this.props, {required this.appData, this.folder});

  final String name;
  List<int> bytes;
  final Map<String, String> props;
  final bool appData;
  final String? folder;
  DateTime createdAt = DateTime.now();

  /// Like Drive, files in the user's folders report the MD5 of what arrived.
  CloudFile toCloud(String id) => CloudFile(
      id: id, name: name, size: bytes.length, md5: appData ? null : md5.convert(bytes).toString(), props: Map.of(props));
}

/// 測試用的假 Google 登入：不會自動登入，Drive 權限直接給。
class FakeGoogle extends GoogleSignInPlatform with MockPlatformInterfaceMixin {
  @override
  Future<void> init(InitParameters params) async {}

  @override
  Future<AuthenticationResults?>? attemptLightweightAuthentication(AttemptLightweightAuthenticationParameters p) =>
      Future.value(null);

  @override
  bool supportsAuthenticate() => true;

  @override
  Future<AuthenticationResults> authenticate(AuthenticateParameters params) => throw UnimplementedError();

  @override
  bool authorizationRequiresUserInteraction() => false;

  @override
  Future<ClientAuthorizationTokenData?> clientAuthorizationTokensForScopes(
          ClientAuthorizationTokensForScopesParameters params) async =>
      const ClientAuthorizationTokenData(accessToken: 'drive');

  @override
  Future<ServerAuthorizationTokenData?> serverAuthorizationTokensForScopes(
          ServerAuthorizationTokensForScopesParameters params) async =>
      null;

  @override
  Future<void> clearAuthorizationToken(ClearAuthorizationTokenParams params) async {}

  @override
  Future<void> signOut(SignOutParams params) async {}

  @override
  Future<void> disconnect(DisconnectParams params) async {}
}

/// Google that signs in as [next] when 登入 is tapped (no ID token: no backend in these tests), grants Drive,
/// and counts its sign-outs (dropping the account it keeps for the account picker).
class SigningGoogle extends FakeGoogle {
  SigningGoogle(this.next);

  ({String sub, String email}) next;
  int signOuts = 0;

  @override
  Future<AuthenticationResults> authenticate(AuthenticateParameters params) async => AuthenticationResults(
      user: GoogleSignInUserData(email: next.email, id: next.sub, displayName: '小明'),
      authenticationTokens: const AuthenticationTokenData(idToken: null));

  @override
  Future<void> signOut(SignOutParams params) async => signOuts++;
}
