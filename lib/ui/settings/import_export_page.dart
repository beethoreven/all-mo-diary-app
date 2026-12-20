import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/files.dart';
import '../../core/log.dart';
import '../../core/time.dart';
import '../../data/store.dart';
import '../../services/auth_service.dart';
import '../../services/cache_leftovers.dart';
import '../../services/drive_store.dart';
import '../../services/export_service.dart';
import '../../state/providers.dart';
import '../shell.dart';
import '../theme.dart';
import '../widgets/common.dart';

/// A fresh scratch folder for this run. Only one run at a time (ExportService.begin), so whatever
/// an earlier run left behind (the app closed mid-way) can go.
Future<Directory> _tmp() async {
  final parent = Directory('${(await getTemporaryDirectory()).path}/${CacheLeftovers.transferFolder}');
  if (await parent.exists()) await parent.delete(recursive: true);
  return Directory('${parent.path}/${Store.newId()}');
}

/// The decrypted import (zip, images, videos) and the export's plain zip don't stay on the phone.
Future<void> _removeTmp(Directory? dir) async {
  try {
    if (dir != null && await dir.exists()) await dir.delete(recursive: true);
  } catch (e) {
    AppLog.warn('transfer.tmp_cleanup_failed', {'type': e.runtimeType.toString()});
  }
}

String _message(Object e) => switch (e) {
      ExportProblem() => e.message,
      CloudError() => e.message,
      DriveNotAuthorized() => '需要雲端硬碟的權限才能匯出或匯入',
      NotSignedIn() => '請先用 Google 帳號登入',
      _ when isNoRoom(e) => '手機的空間不足，請先騰出空間再試',
      _ => '沒有成功，請稍後再試',
    };

bool _begin(BuildContext context, ExportService service, String label) {
  if (service.begin(label)) return true;
  toast(context, '正在匯出或匯入，請等它完成');
  return false;
}

const _signInFirst = '匯出與匯入需要先登入 Google 帳號（金鑰存在你的雲端硬碟）。要現在登入嗎？';

/// The warning shown before a file that isn't encrypted is imported, word for word.
const plainImportWarning = '這是一個不加密的匯出檔，內容可能不是由你本人撰寫，會不會有危害手機的內容，我們並不知道，是否確定要匯入';

/// What the user is asked to type before a file that isn't encrypted is imported.
const plainImportWord = '匯入';

/// Why a file that isn't encrypted wasn't imported, when the user didn't confirm it.
const plainNotConfirmed = '沒有確認，沒有匯入';

/// Why an encrypted file wasn't imported, when the user didn't sign in.
const signInNeeded = '需要先登入';

/// 從匯出檔匯入: from the 匯入/匯出 page and from the first-launch page. Progress shows through
/// ExportService.step.
///
/// The picker lets several files be picked: they are imported one after another, a file that can't
/// be imported is left out, and the end says which ones and why (ExportService.importAll).
///
/// Before anything is read, each file is told apart by its first bytes (ExportService.kindOf): a sign-in
/// is asked for only when there is an encrypted one (its key is in the Drive of the account that exported
/// it), and the ones that aren't encrypted are imported only after the user has read the warning and typed
/// [plainImportWord] (ExportService.open refuses them otherwise).
Future<void> importFlow(BuildContext context, WidgetRef ref) async {
  final picked = await FilePicker.pickFiles(type: FileType.any);
  final paths = [for (final f in picked) if (f.path != null) f.path!];
  if (paths.isEmpty) return;
  const leftovers = CacheLeftovers();
  try {
    final kinds = {for (final path in paths) path: await ExportService.kindOf(File(path))};
    final skipped = <ImportSkipped>[];
    final left = [...paths];
    void leaveOut(Iterable<String> these, String reason) {
      for (final path in these.toList()) {
        left.remove(path);
        skipped.add(ImportSkipped(p.basename(path), reason));
      }
    }

    final encrypted = [for (final path in paths) if (kinds[path] == TransferKind.encrypted) path];
    if (encrypted.isNotEmpty && context.mounted && !await ensureSignedIn(context, ref, _signInFirst)) {
      leaveOut(encrypted, signInNeeded);
    }
    final plain = [for (final path in paths) if (kinds[path] == TransferKind.plain) path];
    if (plain.isNotEmpty && context.mounted && !await _confirmPlain(context, [for (final path in plain) p.basename(path)])) {
      leaveOut(plain, plainNotConfirmed);
    }
    // The ones left out go now, not after the summary has been read.
    for (final path in paths.where((path) => !left.contains(path))) {
      await leftovers.removePicked(path);
    }
    if (!context.mounted) return;
    await _importPicked(context, ref, [for (final path in left) File(path)], leftovers,
        plainApproved: {...plain.where(left.contains)}, before: skipped, picked: paths.length);
  } finally {
    // What was picked are the picker's copies in the cache folder (cache_leftovers.dart), and a
    // transfer package isn't encrypted: they go however the import ended, the ones it never got to
    // included. The user's own files stay.
    for (final path in paths) {
      await leftovers.removePicked(path);
    }
  }
}

/// The warning about files that aren't encrypted, [names]: true when the user typed [plainImportWord] and
/// confirmed.
Future<bool> _confirmPlain(BuildContext context, List<String> names) async =>
    await showDialog<bool>(context: context, builder: (_) => _PlainImportDialog(names)) ?? false;

class _PlainImportDialog extends StatefulWidget {
  const _PlainImportDialog(this.names);

  final List<String> names;

  @override
  State<_PlainImportDialog> createState() => _PlainImportDialogState();
}

class _PlainImportDialogState extends State<_PlainImportDialog> {
  final _typed = TextEditingController();

  @override
  void dispose() {
    _typed.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final names = widget.names;
    final t = Theme.of(context).textTheme;
    final c = context.colors;
    return AlertDialog(
      // Scrolls: it may name many files, and the keyboard takes half the screen.
      scrollable: true,
      content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (names.length > 1) Text('以下 ${names.length} 個檔案不是加密的：', style: t.bodyMedium),
        for (final n in names) Text('・$n', style: t.bodyMedium),
        const SizedBox(height: 8),
        Text(plainImportWarning, style: t.bodyMedium),
        const SizedBox(height: 12),
        TextField(
          controller: _typed,
          autofocus: true,
          maxLines: 1,
          decoration: const InputDecoration(hintText: '請輸入「$plainImportWord」'),
          onChanged: (_) => setState(() {}),
        ),
      ]),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: c.danger, foregroundColor: Colors.white),
          onPressed: _typed.text.trim() == plainImportWord ? () => Navigator.pop(context, true) : null,
          child: const Text(plainImportWord),
        ),
      ],
    );
  }
}

/// Imports [files]; [before] are the picked files already left out (no sign-in, not confirmed), told
/// with the others at the end. [picked]: how many files were picked in all.
Future<void> _importPicked(BuildContext context, WidgetRef ref, List<File> files, CacheLeftovers leftovers,
    {required Set<String> plainApproved, required List<ImportSkipped> before, required int picked}) async {
  final service = ref.read(exportServiceProvider);
  final many = picked > 1;
  if (files.isEmpty) {
    // Nothing left to import: nothing begins (another run's state isn't touched), but why is still told.
    if (before.isEmpty || !context.mounted) return;
    if (!many) {
      toast(context, before.single.reason, duration: const Duration(seconds: 5));
      return;
    }
    await _summary(context, ImportAllResult(files: 0, added: 0, replaced: 0, kept: 0, skipped: before));
    return;
  }
  if (!_begin(context, service, '正在讀取匯出檔')) return;
  // Taken before the first await: the import goes on when the page is left (the diaries are written
  // either way), and after that `ref` can no longer be read. Without these the diaries and their images
  // and videos would never be synced, and nobody would hear how it ended or which files were left out.
  final sync = ref.read(syncEngineProvider);
  final messenger = ScaffoldMessenger.maybeOf(context);
  void say(String text) => messenger
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text), duration: const Duration(seconds: 8)));
  try {
    final imported = await service.importAll(
      files,
      plainApproved: plainApproved,
      scratch: _tmp,
      reason: _message,
      onFile: (i) => service.update(files.length > 1 ? '正在匯入第 ${i + 1}／${files.length} 個檔案' : '正在讀取匯出檔'),
      // Everything the import needs is in the scratch folder by now. The copy goes before the
      // diaries are brought in, not only at the end: with it, the phone would hold the file's
      // images and videos three times over (the copy, the scratch folder, the diaries).
      afterRead: (file) async {
        await leftovers.removePicked(file.path);
        if (files.length == 1) service.update('正在匯入');
      },
      onConflict: (file, days) async {
        if (!context.mounted) return null;
        return showDialog<ImportConflict>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('有些日子手機上已經有日記'),
            content: Text('${many ? '${p.basename(file.path)}：\n' : ''}'
                '${days.length} 天手機上已經有另一篇日記（例如 ${days.first.label}）。要怎麼處理？'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx), child: Text(many ? '略過這個檔案' : '取消匯入')),
              TextButton(onPressed: () => Navigator.pop(ctx, ImportConflict.useImported), child: const Text('用匯入的取代')),
              FilledButton(onPressed: () => Navigator.pop(ctx, ImportConflict.keepPhone), child: const Text('保留手機上的')),
            ],
          ),
        );
      },
    );
    final result = ImportAllResult(
        files: imported.files,
        added: imported.added,
        replaced: imported.replaced,
        kept: imported.kept,
        skipped: [...before, ...imported.skipped]);
    // Not waited for: with cloud storage on, this pass uploads every imported image and video,
    // which can take hours. The import itself is done; the sync shows its own state.
    if (result.files > 0) unawaited(sync.syncNow());
    final diaries = _diaries(result);
    if (!context.mounted) {
      // The page was left meanwhile: how it ended still has to be told, on whatever screen is showing.
      // Backing out of the question (the page was gone, so nobody could answer) is no news.
      if (many || result.files == 1) {
        say(['匯入完成。', ..._lines(result).where((l) => l.isNotEmpty)].join('\n'));
      } else if (result.skipped.single.reason != ImportSkipped.declined) {
        say('匯入沒有完成。${result.skipped.single.reason}');
      }
      return;
    }
    if (!many) {
      // One file: a line at the bottom, as before. Backing out of the question says nothing.
      if (result.files == 1) {
        toast(context, '匯入完成：$diaries', duration: const Duration(seconds: 4));
      } else if (result.skipped.single.reason != ImportSkipped.declined) {
        toast(context, result.skipped.single.reason, duration: const Duration(seconds: 5));
      }
      return;
    }
    // The work is over: the page stops showing it as running while the summary is read.
    service.end();
    await _summary(context, result);
  } catch (e, st) {
    AppLog.error('import.failed', e, st);
    if (context.mounted) {
      toast(context, _message(e), duration: const Duration(seconds: 5));
    } else {
      say('匯入沒有完成。${_message(e)}');
    }
  } finally {
    service.end();
  }
}

String _diaries(ImportAllResult result) => '新增 ${result.added} 篇'
    '${result.replaced > 0 ? '、取代 ${result.replaced} 篇' : ''}${result.kept > 0 ? '、保留手機上的 ${result.kept} 篇' : ''}';

List<String> _lines(ImportAllResult result) => [
      '匯入了 ${result.files} 個檔案${result.files > 0 ? '：${_diaries(result)}' : ''}。',
      if (result.skipped.isNotEmpty) ...[
        '',
        '沒有匯入的 ${result.skipped.length} 個檔案：',
        for (final s in result.skipped) '・${s.name}：${s.reason}',
      ],
    ];

/// How an import of several files ended, until the user has read it.
Future<void> _summary(BuildContext context, ImportAllResult result) => showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(result.skipped.isEmpty ? '匯入完成' : '匯入完成，有檔案沒有匯入'),
        content: SingleChildScrollView(child: Text(_lines(result).join('\n'))),
        actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('好'))],
      ),
    );

/// 匯入/匯出: exports go to the user's own Drive folder
/// 「全心日記」, encrypted; importing needs the Google account that exported the file.
///
/// ★ Whether an export or import is running lives in ExportService, not in this page: leaving the
///   page doesn't stop the work, and the page opened again must show it rather than offer a second
///   run over the same scratch folder.
class ImportExportPage extends ConsumerStatefulWidget {
  const ImportExportPage({super.key});

  @override
  ConsumerState<ImportExportPage> createState() => _ImportExportPageState();
}

/// The color of the button of the export that isn't encrypted: a wine red, with white text in both themes.
const plainExportColor = Color(0xFF7B1E2B);

/// How many taps on the empty space below the cards, within [_plainTapWindow], show the export that isn't
/// encrypted. Nothing tells about it before.
const _plainTaps = 20;
const _plainTapWindow = Duration(seconds: 10);

String _size(int bytes) => switch (bytes) {
      < 1000 * 1024 => '${(bytes / 1024).ceil()} KB',
      < 1000 * 1024 * 1024 => '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB',
      _ => '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB',
    };

const _plainWarning = '這個檔案不會加密，也不綁任何 Google 帳號：檔案一旦外流，任何人都能打開、拿去用。要用這種方式匯出，請三思。';

class _ImportExportPageState extends ConsumerState<ImportExportPage> {
  /// When the latest taps on the empty space were, at most [_plainTaps] of them.
  final _taps = <DateTime>[];

  /// The export that isn't encrypted shows, until this page is left.
  bool _plainShown = false;

  /// A window that slides: the 20th tap and the one 19 before it are less than 10 seconds apart.
  void _tapped() {
    if (_plainShown) return;
    final now = TimeRules.now();
    _taps.add(now);
    if (_taps.length > _plainTaps) _taps.removeAt(0);
    if (_taps.length == _plainTaps && now.difference(_taps.first) < _plainTapWindow) {
      setState(() => _plainShown = true);
    }
  }

  /// The zip of an export, not encrypted, saved where the user picks (ExportService.exportPlain). No sign-in.
  Future<void> _exportPlain() async {
    final room = await ref.read(exportServiceProvider).roomNeeded();
    if (!mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('不加密匯出'),
        content: SingleChildScrollView(
          child: Text('要把手機上全部的日記匯出成一個不加密的檔案嗎？\n\n$_plainWarning\n\n'
              '製作時手機上大約需要 ${_size(room)} 的空間，完成後會清掉。'),
        ),
        actions: [
          TextButton(autofocus: true, onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: plainExportColor, foregroundColor: Colors.white),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('我了解，仍要匯出'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    // Android's picker can (android_file_picker 2.4.1); the whole file in memory instead could end the app.
    if (!FilePicker.supportsSaveFileFromStream) {
      toast(context, '這支手機不能用這種方式存檔', duration: const Duration(seconds: 5));
      return;
    }
    final service = ref.read(exportServiceProvider);
    // Images and videos only in the cloud: the user chooses. An account that can't be signed in to any more
    // may fail the downloads in ways that look like a network that is gone.
    final inCloud = await service.onlyInCloud();
    if (!mounted) return;
    var download = false;
    if (inCloud > 0) {
      final choice = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          content: Text('有 $inCloud 個圖片或影片只在雲端。要先下載放進來（需要能連上雲端硬碟），還是只匯出手機上有的？'),
          actions: [
            TextButton(autofocus: true, onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('只匯出手機上有的')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('下載後放進來')),
          ],
        ),
      );
      if (choice == null || !mounted) return;
      download = choice;
    }
    if (!_begin(context, service, '正在匯出，請勿關閉 App')) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    void say(String text) => messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text), duration: const Duration(seconds: 8)));
    Directory? tmp;
    try {
      final ({String name, int missing, bool saved}) out;
      try {
        tmp = await _tmp();
        out = await service.exportPlain(tmp, download: download, save: (zip, name) async {
          final uri = await FilePicker.saveFileFromStream(
            fileName: name,
            // Streamed from the file: the whole of it would not fit in memory.
            data: zip.openRead().map((chunk) => chunk is Uint8List ? chunk : Uint8List.fromList(chunk)),
            mimeType: 'application/zip',
          );
          return uri != null;
        });
      } finally {
        // Readable by anybody: it goes before anything is shown.
        await _removeTmp(tmp);
        service.end();
      }
      if (!out.saved) {
        say('沒有存檔');
        return;
      }
      final lacks = out.missing == 0 ? '' : '有 ${out.missing} 個圖片或影片拿不到，沒有放進這個檔案。';
      if (mounted) {
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('匯出完成'),
            content: Text('已存成不加密的檔案：\n${out.name}\n\n請妥善保管，這個檔案任何人都能打開。'
                '${lacks.isEmpty ? '' : '\n\n$lacks'}'),
            actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('好'))],
          ),
        );
      } else {
        say('匯出完成，已存成不加密的檔案。請妥善保管，這個檔案任何人都能打開。$lacks');
      }
    } catch (e, st) {
      AppLog.error('export.plain_failed', e, st);
      say(mounted ? _message(e) : '匯出沒有完成。${_message(e)}');
    }
  }

  Future<void> _export() async {
    if (!await ensureSignedIn(context, ref, _signInFirst) || !mounted) return;
    final service = ref.read(exportServiceProvider);
    if (!_begin(context, service, '正在匯出，請勿關閉 App')) return;
    // Kept from the start: the export goes on when this page is left, and how it ended must be told then
    // too. A file that lacks something, or none at all, would otherwise pass for a complete one.
    final messenger = ScaffoldMessenger.maybeOf(context);
    void say(String text) => messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text), duration: const Duration(seconds: 8)));
    Directory? tmp;
    try {
      final String name;
      final int missing;
      try {
        tmp = await _tmp();
        (:name, :missing) = await service.export(tmp);
      } finally {
        // Before the result is shown: that stays until somebody looks, and the phone would be kept awake, and
        // its room taken, until then.
        await _removeTmp(tmp);
        service.end();
      }
      final lacks = missing == 0 ? '' : '有 $missing 個圖片或影片在雲端硬碟裡找不到，沒有放進這個檔案。';
      if (mounted) {
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('匯出完成'),
            content: Text('已存到你的 Google 雲端硬碟「全心日記」資料夾：\n$name\n\n'
                '這個檔案已加密，只有用這個 Google 帳號登入全心日記才能匯入。'
                '${lacks.isEmpty ? '' : '\n\n$lacks'}'),
            actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('好'))],
          ),
        );
      } else {
        say('匯出完成，已存到你的 Google 雲端硬碟「全心日記」資料夾。$lacks');
      }
    } catch (e, st) {
      AppLog.error('export.failed', e, st);
      say(mounted ? _message(e) : '匯出沒有完成。${_message(e)}');
    }
  }

  Future<void> _import() => importFlow(context, ref);

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return ValueListenableBuilder<String?>(
      valueListenable: ref.watch(exportServiceProvider).step,
      builder: (context, step, _) {
        final busy = step != null;
        return CustomScrollView(slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            sliver: SliverList.list(children: [
              AppCard(
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Text('匯出', style: t.titleSmall),
                  const SizedBox(height: 6),
                  Text('把手機上全部的日記（含圖片、影片與使用者名稱）存成一個加密檔，放到你的 Google 雲端硬碟「全心日記」資料夾。'
                      '只有用同一個 Google 帳號才能匯入。', style: t.bodyMedium),
                  const SizedBox(height: 8),
                  FilledButton.icon(onPressed: busy ? null : _export, icon: const Icon(Icons.upload_rounded), label: const Text('匯出')),
                ]),
              ),
              const SizedBox(height: 12),
              AppCard(
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Text('匯入', style: t.titleSmall),
                  const SizedBox(height: 6),
                  Text('選全心日記的匯出檔（.amd），可以一次選好幾個。選檔畫面可以直接開雲端硬碟的「全心日記」資料夾。'
                      '同一篇日記保留比較新的版本；手機上同一天已經有另一篇時，會問你要保留哪一篇。', style: t.bodyMedium),
                  const SizedBox(height: 8),
                  OutlinedButton.icon(onPressed: busy ? null : _import, icon: const Icon(Icons.download_rounded), label: const Text('匯入')),
                ]),
              ),
              if (_plainShown) ...[
                const SizedBox(height: 12),
                AppCard(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    Text('不加密匯出', style: t.titleSmall),
                    const SizedBox(height: 6),
                    Text('把手機上全部的日記（含圖片、影片與使用者名稱）存成一個不加密的檔案，存到你選的位置。$_plainWarning',
                        style: t.bodyMedium),
                    const SizedBox(height: 8),
                    FilledButton.icon(
                      style: FilledButton.styleFrom(backgroundColor: plainExportColor, foregroundColor: Colors.white),
                      onPressed: busy ? null : _exportPlain,
                      icon: const Icon(Icons.lock_open_rounded),
                      label: const Text('不加密匯出'),
                    ),
                  ]),
                ),
              ],
              if (busy) ...[
                const SizedBox(height: 16),
                Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                  const SizedBox(width: 10),
                  Flexible(child: Text('$step…', style: t.bodyMedium)),
                ]),
              ],
            ]),
          ),
          // The space left below the cards, never less than a thumb's room: taps on it count (_tapped). It
          // looks, feels and reads like nothing: no ink, no sound, nothing for a screen reader.
          SliverFillRemaining(
            hasScrollBody: false,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              excludeFromSemantics: true,
              onTap: _tapped,
              child: const SizedBox(height: 160),
            ),
          ),
        ]);
      },
    );
  }
}
