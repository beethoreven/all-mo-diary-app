import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_quill/flutter_quill.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants.dart';
import '../../core/log.dart';
import '../../core/text.dart';
import '../../core/time.dart';
import '../../data/database.dart';
import '../../data/store.dart';
import '../../domain/diary.dart';
import '../../domain/font_catalog.dart';
import '../../domain/mood.dart';
import '../../domain/trim.dart';
import '../../services/image_service.dart';
import '../../services/photo_album.dart';
import '../../services/video_service.dart';
import '../../state/providers.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/mood.dart';
import 'body_editor.dart';
import 'picture_progress.dart';
import 'toolbar.dart';
import 'video_player_page.dart';
import 'video_progress.dart';
import 'video_trim_page.dart';

/// Opens the diary screen over everything, bottom bar included.
/// [diaryId] null → a new diary for [day]; otherwise that diary, for viewing.
/// [resume] continues an unsaved draft found at start-up.
Future<void> openDiary(BuildContext context, {required Day day, String? diaryId, DraftRow? resume}) =>
    Navigator.of(context, rootNavigator: true).push(MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (_) => DiaryPage(day: day, diaryId: diaryId, resume: resume),
    ));

enum _Mode { create, view, edit }

class DiaryPage extends ConsumerStatefulWidget {
  const DiaryPage({super.key, required this.day, this.diaryId, this.resume});

  final Day day;
  final String? diaryId;
  final DraftRow? resume;

  /// How many times the draft timer has read what is being written (for tests: not when nothing changed).
  @visibleForTesting
  static int draftReads = 0;

  @override
  ConsumerState<DiaryPage> createState() => _DiaryPageState();
}

class _DiaryPageState extends ConsumerState<DiaryPage> with WidgetsBindingObserver {
  late final Store _store = ref.read(storeProvider);
  final _title = TextEditingController();
  final _focus = FocusNode();
  final _scroll = ScrollController();
  QuillController? _body;
  Timer? _draftTimer;

  _Mode _mode = _Mode.create;
  Diary? _saved;
  late Day _day = widget.day;
  Mood? _mood;
  bool _loading = true;
  bool _busy = false;

  /// A save is in flight. Draft writes stop meanwhile: a draft written after the save's
  /// transaction deleted it would be offered again as "unsaved" next launch.
  bool _saving = false;

  /// What the content was when editing started; "changed" compares against this.
  String _baseTitle = '';
  String _baseBody = DiaryBody.empty;
  late Day _baseDay = widget.day;
  Mood? _baseMood;
  String? _lastDraftSig;

  /// Something may have changed since the draft timer last looked. The timer reads (serializes) the whole
  /// body only then: the 3 seconds stay, an open diary nobody types in costs nothing.
  bool _draftDirty = false;
  StreamSubscription<DocChange>? _bodyChanges;
  String _titleSeen = '';

  /// The app is in the background: no draft timer then (the draft was written on leaving).
  bool _away = false;

  bool get _editing => _mode != _Mode.view;

  String get _draftKey => _mode == _Mode.edit ? Store.editDraftKey(_saved!.id) : Store.newDraftKey(_day);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final now = WidgetsBinding.instance.lifecycleState;
    _away = now == AppLifecycleState.hidden || now == AppLifecycleState.paused;
    _title.addListener(_titleChanged);
    _load();
  }

  void _titleChanged() {
    // The listener also hears the cursor move; only a new text counts.
    if (_title.text == _titleSeen) return;
    _titleSeen = _title.text;
    _draftDirty = true;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _draftTimer?.cancel();
    _typing?.cancel();
    _bodyChanges?.cancel();
    _body?.dispose();
    _title.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.inactive:
        // Leaving the app (home button, a phone call): write the draft now rather than in 3 seconds.
        _writeDraft();
      case AppLifecycleState.hidden || AppLifecycleState.paused:
        _writeDraft();
        // Nothing is typed in the background: no timer until the app is back.
        _away = true;
        _draftTimer?.cancel();
        _draftTimer = null;
      case AppLifecycleState.resumed:
        _away = false;
        if (_draftTimer == null) _startDraftTimer();
      case AppLifecycleState.detached:
        break;
    }
  }

  // ── Fonts ────────────────────────────────────────

  FontCatalog _catalog = FontCatalog.empty;
  final Map<String, FontInfo> _installed = {};
  StreamSubscription<DocChange>? _typing;
  String _lastMissing = '';

  List<(String, String)> get _fontChoices => [
        (EditorSpec.defaultFontFamily, EditorSpec.defaultFontName),
        for (final f in _catalog.fonts)
          if (_installed.containsKey(f.family)) (f.family, f.name),
      ];

  String _fontName(String family) => _catalog.byFamily(family)?.name ?? '已移除的字體';

  Future<void> _loadFonts() async {
    _catalog = await ref.read(dailyCheckProvider).fontCatalog();
    final manager = ref.read(fontManagerProvider);
    for (final f in _catalog.fonts) {
      if (await manager.isInstalled(f)) _installed[f.family] = f;
    }
  }

  /// Loads the installed fonts a body uses; says which ones aren't on this phone.
  Future<void> _prepareFonts(String body) async {
    final used = DiaryBody.fontFamilies(body);
    final missing = <String>[];
    for (final family in used) {
      final f = _installed[family];
      if (f == null || !await ref.read(fontManagerProvider).ensureLoaded(f)) missing.add(_fontName(family));
    }
    if (missing.isNotEmpty && mounted) {
      AppLog.warn('font.not_installed', {'n': missing.length});
      toast(context, '這篇用到未安裝的字體：${missing.join('、')}，先用預設字體顯示', duration: const Duration(seconds: 4));
    }
  }

  /// After a font is picked: load it, and say which selected characters it doesn't have.
  Future<void> _onFontPicked(String? family) async {
    if (family == null) return;
    final f = _installed[family];
    if (f == null) return;
    await ref.read(fontManagerProvider).ensureLoaded(f);
    if (!mounted) return;
    final body = _body;
    if (body == null || body.selection.isCollapsed) return;
    final text = body.document.getPlainText(body.selection.start, body.selection.end - body.selection.start);
    await _reportMissing(f, text);
  }

  Future<void> _reportMissing(FontInfo f, String text) async {
    final coverage = await ref.read(fontManagerProvider).coverage(f);
    final missing = coverage?.missingIn(text) ?? const [];
    if (missing.isEmpty || !mounted) return;
    final shown = missing.take(10).join('、') + (missing.length > 10 ? '…' : '');
    if (shown == _lastMissing) return;
    _lastMissing = shown;
    AppLog.warn('font.missing_glyphs', {'font': f.id, 'n': missing.length});
    toast(context, '「${f.name}」沒有這些字，會用預設字體顯示：$shown', duration: const Duration(seconds: 4));
  }

  /// Typing in a downloaded font: check what was just typed.
  void _watchTyping(QuillController body) {
    _typing?.cancel();
    if (body.readOnly) return;
    _typing = body.document.changes.listen((change) {
      if (change.source != ChangeSource.local) return;
      var index = 0;
      for (final op in change.change.toList()) {
        if (op.isRetain) {
          // A font applied to what was just typed (the toolbar's font, or a selection) arrives as a
          // retain carrying the font attribute.
          final family = op.attributes?['font'];
          final f = family is String ? _installed[family] : null;
          final length = op.length ?? 0;
          if (f != null && length > 0) unawaited(_reportMissing(f, body.document.getPlainText(index, length)));
          index += length;
        }
        if (op.isInsert && op.data is String) {
          final text = op.data as String;
          final family = body.document.collectStyle(index, text.length).attributes['font']?.value;
          final f = family is String ? _installed[family] : null;
          if (f != null) unawaited(_reportMissing(f, text));
          index += text.length;
        }
      }
    });
  }

  Future<void> _load() async {
    await _loadFonts();
    final resume = widget.resume;
    final id = widget.diaryId ?? resume?.diaryId;
    if (id != null) {
      final diary = await _store.byId(id);
      if (!mounted) return;
      if (diary == null) {
        Navigator.pop(context);
        toast(context, '這篇日記已經不存在了');
        return;
      }
      _saved = diary;
      if (resume != null) {
        _enter(_Mode.edit,
            title: resume.title, body: resume.body, day: Day.parse(resume.day), mood: Mood.tryParse(resume.mood));
      } else {
        _enter(_Mode.view, title: diary.title, body: diary.body, day: diary.day, mood: diary.mood);
      }
    } else if (resume != null) {
      _enter(_Mode.create,
          title: resume.title, body: resume.body, day: Day.parse(resume.day), mood: Mood.tryParse(resume.mood));
    } else {
      _enter(_Mode.create, title: '', body: DiaryBody.empty, day: widget.day, mood: null);
      await _offerDraft(Store.newDraftKey(widget.day));
    }
    final body = _body;
    if (body != null) await _prepareFonts(bodyOf(body));
    if (mounted) setState(() => _loading = false);
  }

  /// Switches mode and loads content. In create/edit the baseline is the saved diary (or empty).
  void _enter(_Mode mode, {required String title, required String body, required Day day, required Mood? mood}) {
    _body?.dispose();
    _mode = mode;
    _day = day;
    _mood = mood;
    _title.text = title;
    _body = controllerFor(body, readOnly: mode == _Mode.view);
    _watchTyping(_body!);
    // Every change of the text, typed or not (a picture added, a format applied).
    _bodyChanges?.cancel();
    _bodyChanges = _body!.document.changes.listen((_) => _draftDirty = true);
    _baseTitle = _saved?.title ?? '';
    _baseBody = _saved?.body ?? DiaryBody.empty;
    _baseDay = _saved?.day ?? widget.day;
    _baseMood = _saved?.mood;
    _lastDraftSig = null;
    _draftDirty = true;
    _startDraftTimer();
    if (mounted) setState(() {});
  }

  void _startDraftTimer() {
    _draftTimer?.cancel();
    _draftTimer = _editing && !_away ? Timer.periodic(Timing.draftSaveInterval, (_) => _writeDraft()) : null;
  }

  /// Asks to continue an unsaved draft for this diary, if there is one.
  Future<void> _offerDraft(String key) async {
    final draft = await _store.draft(key);
    if (draft == null || !mounted) return;
    final resume = await confirmDialog(context,
        message: '要接著寫上次沒儲存的內容嗎？', confirm: '接著寫', cancel: '不要');
    if (!mounted) return;
    if (resume) {
      _enter(_mode, title: draft.title, body: draft.body, day: Day.parse(draft.day), mood: Mood.tryParse(draft.mood));
    } else {
      await _store.deleteDraft(key);
    }
  }

  // ── State of the content ────────────────────────────────────

  String get _bodyNow => _body == null ? DiaryBody.empty : bodyOf(_body!);

  /// New diary: anything written. Edit: anything different from the saved diary.
  bool get _hasUnsaved {
    if (!_editing || _body == null) return false;
    if (_mode == _Mode.create) {
      return TextRules.clean(_title.text).isNotEmpty || DiaryBody.hasContent(_bodyNow) || _mood != null;
    }
    return _title.text != _baseTitle || _bodyNow != _baseBody || _day != _baseDay || _mood != _baseMood;
  }

  Future<void> _writeDraft() async {
    if (!_editing || _body == null || _saving || !_draftDirty) return;
    _draftDirty = false;
    DiaryPage.draftReads++;
    final key = _draftKey;
    final body = _bodyNow;
    final sig = '$_day|${_mood?.code}|${_title.text}|$body';
    if (sig == _lastDraftSig) return;
    _lastDraftSig = sig;
    if (_hasUnsaved) {
      await _store.saveDraft(key: key, diaryId: _saved?.id, day: _day, title: _title.text, body: body, mood: _mood);
    } else {
      await _store.deleteDraft(key);
    }
  }

  // ── Buttons ─────────────────────────────────────────────────

  Future<void> _save() async {
    if (_busy) return;
    if (TextRules.clean(_title.text).isEmpty) {
      toast(context, '請輸入標題');
      return;
    }
    setState(() => _busy = true);
    _saving = true;
    try {
      final saved = await _store.save(
        DiaryInput(id: _saved?.id, day: _day, title: _title.text, body: _bodyNow, mood: _mood),
        draftKey: _draftKey,
      );
      if (!mounted) return;
      _saved = saved;
      _enter(_Mode.view, title: saved.title, body: saved.body, day: saved.day, mood: saved.mood);
      toast(context, '已儲存');
      // Upload right away when cloud backup is on (does nothing otherwise).
      unawaited(ref.read(syncEngineProvider).syncNow());
    } on InputProblem catch (e) {
      if (mounted) toast(context, e.message);
    } catch (_) {
      // Any other failure (e.g. the database): say so; the writing stays on screen and in the draft.
      if (mounted) toast(context, '儲存沒有成功，請再試一次');
    } finally {
      // Every exit clears the flags, so a failed save never leaves autosave switched off
      // (the draft timer itself keeps running while still editing).
      _saving = false;
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 『取消』 and the system back gesture while writing.
  Future<void> _cancel() async {
    if (_hasUnsaved) {
      final discard = await confirmDialog(context,
          message: _mode == _Mode.create ? '要放棄這篇還沒儲存的日記嗎？' : '要放棄這次的修改嗎？', confirm: '放棄', cancel: '繼續寫');
      if (!discard || !mounted) return;
    }
    _draftTimer?.cancel();
    await _store.deleteDraft(_draftKey);
    if (!mounted) return;
    if (_mode == _Mode.edit) {
      _enter(_Mode.view, title: _saved!.title, body: _saved!.body, day: _saved!.day, mood: _saved!.mood);
    } else {
      Navigator.pop(context);
    }
  }

  Future<void> _startEdit() async {
    final saved = _saved!;
    _enter(_Mode.edit, title: saved.title, body: saved.body, day: saved.day, mood: saved.mood);
    await _offerDraft(Store.editDraftKey(saved.id));
  }

  Future<void> _delete() async {
    final first = await confirmDialog(context, message: '確定要刪除這篇日記嗎？', confirm: '刪除', danger: true);
    if (!first || !mounted) return;
    final typed = await showDialog<bool>(context: context, builder: (_) => const _TypeToDeleteDialog());
    if (typed != true || !mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    final sync = ref.read(syncEngineProvider);
    await _store.delete(_saved!.id);
    unawaited(sync.syncNow());
    if (!mounted) return;
    Navigator.pop(context);
    messenger.showSnackBar(const SnackBar(content: Text('日記已刪除')));
  }

  Future<void> _changeDay(int year, int? month, int? day) async {
    if (month == null || day == null) return;
    final next = Day(year, month, day);
    if (next == _day) return;
    final other = await _store.diaryOn(next);
    if (!mounted) return;
    if (other != null && other.id != _saved?.id) {
      toast(context, '這天已經有日記了');
      return;
    }
    setState(() => _day = next);
    _draftDirty = true;
  }

  /// Adds pictures from the photo library where the cursor is, in the order they were chosen.
  Future<void> _addImages() async {
    final body = _body;
    if (body == null || _busy) return;
    final mq = MediaQuery.of(context);
    final screen = Size(mq.size.width * mq.devicePixelRatio, mq.size.height * mq.devicePixelRatio);
    final images = ref.read(imageServiceProvider);
    var at = body.selection;
    setState(() => _busy = true);
    var picked = const PickedImages([]);
    try {
      picked = await images.pick();
      if (picked.paths.isEmpty || !mounted) return;
      final added = await runWithPictureProgress(context,
          total: picked.paths.length, work: (onDone) => images.addAll(picked, screen, onDone: onDone));
      if (added == null || !mounted) return;
      for (final image in added) {
        final start = at.isValid ? at.start : body.document.length - 1;
        final length = at.isValid ? at.end - at.start : 0;
        body.replaceText(start, length, CustomBlockEmbed(DiaryBody.imageType, image.encode()),
            TextSelection.collapsed(offset: start + 1));
        at = body.selection;
      }
      final text = picked.summary(failed: picked.paths.length - added.length);
      if (text != null) toast(context, text, duration: const Duration(seconds: 4));
    } catch (e, st) {
      AppLog.error('image.add_failed', e, st);
      if (mounted) toast(context, '加入圖片沒有成功，請再試一次');
    } finally {
      await images.discard(picked);
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Adds a video from the photo library: one longer than the limit is trimmed first, then it is
  /// shrunk (which can take minutes, under a progress dialog) and put where the cursor is.
  Future<void> _addVideo() async {
    final body = _body;
    if (body == null || _busy) return;
    final mq = MediaQuery.of(context);
    final screen = Size(mq.size.width * mq.devicePixelRatio, mq.size.height * mq.devicePixelRatio);
    final at = body.selection;
    final videos = ref.read(videoServiceProvider);
    if (videos.working) {
      // Started from a screen that has since been left; it is still being shrunk.
      toast(context, '上一段影片還在處理，請稍後再試');
      return;
    }
    setState(() => _busy = true);
    try {
      final picked = await videos.pick();
      if (picked == null || !mounted) return;
      TrimWindow? part;
      if (picked.needsTrim) {
        part = await Navigator.of(context, rootNavigator: true).push<TrimWindow>(MaterialPageRoute(
          fullscreenDialog: true,
          builder: (_) => VideoTrimPage(video: picked, platform: videos.platform),
        ));
        if (part == null || !mounted) return;
      }
      final video = await runWithVideoProgress<VideoRef>(
        context,
        work: (onProgress) =>
            videos.add(picked, screen, startMs: part?.startMs, endMs: part?.endMs, onProgress: onProgress),
        cancel: videos.cancel,
      );
      if (video == null || !mounted) return;
      final start = at.isValid ? at.start : body.document.length - 1;
      final length = at.isValid ? at.end - at.start : 0;
      body.replaceText(start, length, CustomBlockEmbed(DiaryBody.videoType, video.encode()),
          TextSelection.collapsed(offset: start + 1));
    } on VideoProblem catch (e) {
      if (!mounted) return;
      toast(context, e.code == VideoProblem.busy ? '上一段影片還在處理，請稍後再試' : '加入影片沒有成功，請再試一次');
    } catch (_) {
      if (mounted) toast(context, '加入影片沒有成功，請再試一次');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Read on every build, so the body always asks the services that are current.
  MediaSource get _media {
    final sync = ref.read(syncEngineProvider);
    return MediaSource(
      image: sync.resolveImage,
      video: sync.resolveVideo,
      videoProgress: sync.videoProgress,
      whyNot: (id) => sync.notHad[id],
      playing: (id, on) => on ? sync.playing.add(id) : sync.playing.remove(id),
      keepScreenOn: ref.read(videoServiceProvider).platform.keepScreenOn,
      copyToAlbum: (id, kind) => const PhotoAlbum().save(
          () => kind == MediaKind.video ? sync.resolveVideo(id) : sync.resolveImage(id),
          ext: kind.ext,
          mime: kind.mime),
    );
  }

  // ── Layout ──────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final t = Theme.of(context).textTheme;
    final body = _body;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        // Back while saving (or adding an image or video): the buttons are disabled then, and so is this —
        // otherwise 「要放棄嗎？」 would appear over a save that is going to succeed anyway.
        if (didPop || _busy) return;
        if (_editing) {
          _cancel();
        } else {
          Navigator.pop(context);
        }
      },
      child: Scaffold(
        backgroundColor: c.surface,
        body: SafeArea(
          child: _loading || body == null
              ? const Center(child: CircularProgressIndicator())
              : Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  _dateRow(context),
                  if (_editing)
                    DiaryToolbar(
                        controller: body,
                        onAddImage: _addImages,
                        onAddVideo: _addVideo,
                        fonts: _fontChoices,
                        onFontPicked: _onFontPicked),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                    child: _editing
                        ? Row(children: [
                            Expanded(
                              child: TextField(
                                controller: _title,
                                maxLines: 1,
                                maxLength: Limits.titleMaxChars,
                                inputFormatters: [TextRules.blockControl],
                                textInputAction: TextInputAction.next,
                                onSubmitted: (_) => _focus.requestFocus(),
                                style: weight(t.titleMedium!, 600),
                                decoration: const InputDecoration(hintText: '標題', counterText: ''),
                              ),
                            ),
                            const SizedBox(width: 8),
                            MoodPicker(
                                mood: _mood,
                                onChanged: (m) => setState(() {
                                      _mood = m;
                                      _draftDirty = true;
                                    })),
                          ])
                        : Padding(
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
                              Expanded(
                                child: Text(_title.text, style: weight(t.titleMedium!.copyWith(fontSize: 18), 600)),
                              ),
                              if (_mood != null) ...[
                                const SizedBox(width: 8),
                                Semantics(
                                  label: '心情：${moodLabel(_mood)}',
                                  excludeSemantics: true,
                                  child: MoodTag(mood: _mood),
                                ),
                              ],
                            ]),
                          ),
                  ),
                  Expanded(
                    child: BodyEditor(controller: body, media: _media, focusNode: _focus, scroll: _scroll),
                  ),
                ]),
        ),
        // In the bottom bar slot (not the body) so toasts float above the buttons instead of covering them.
        bottomNavigationBar: _loading || body == null ? null : SafeArea(top: false, child: _buttons(context)),
      ),
    );
  }

  Widget _dateRow(BuildContext context) {
    final c = context.colors;
    final t = Theme.of(context).textTheme;
    return Container(
      color: c.surface,
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
      child: _mode == _Mode.edit
          ? YearMonthDayPickers(
              year: _day.year,
              month: _day.month,
              day: _day.day,
              yearMin: Limits.yearMin,
              yearMax: Limits.yearMax,
              onChanged: _changeDay,
            )
          : Text(_day.label, textAlign: TextAlign.center, style: weight(t.titleSmall!.copyWith(color: c.text2), 500)),
    );
  }

  Widget _buttons(BuildContext context) {
    final c = context.colors;
    final buttons = _editing
        ? [
            Expanded(child: OutlinedButton(onPressed: _busy ? null : _cancel, child: const Text('取消'))),
            const SizedBox(width: 12),
            Expanded(child: FilledButton(onPressed: _busy ? null : _save, child: const Text('儲存'))),
          ]
        : [
            Expanded(child: OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text('返回'))),
            const SizedBox(width: 12),
            Expanded(child: FilledButton(onPressed: _startEdit, child: const Text('編輯'))),
            const SizedBox(width: 12),
            Expanded(
              child: OutlinedButton(
                style: OutlinedButton.styleFrom(foregroundColor: c.danger, side: BorderSide(color: c.danger)),
                onPressed: _delete,
                child: const Text('刪除'),
              ),
            ),
          ];
    return Container(
      decoration: BoxDecoration(color: c.surface, border: Border(top: BorderSide(color: c.border))),
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
      child: Row(children: buttons),
    );
  }
}

/// The second delete step: type 「刪除日記」 to really delete.
class _TypeToDeleteDialog extends StatefulWidget {
  const _TypeToDeleteDialog();

  static const phrase = '刪除日記';

  @override
  State<_TypeToDeleteDialog> createState() => _TypeToDeleteDialogState();
}

class _TypeToDeleteDialogState extends State<_TypeToDeleteDialog> {
  final _text = TextEditingController();

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final ok = _text.text.trim() == _TypeToDeleteDialog.phrase;
    return AlertDialog(
      content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('刪除後無法復原。\n請輸入「${_TypeToDeleteDialog.phrase}」四個字確認。'),
        const SizedBox(height: 12),
        TextField(
          controller: _text,
          autofocus: true,
          maxLines: 1,
          onChanged: (_) => setState(() {}),
          decoration: const InputDecoration(hintText: _TypeToDeleteDialog.phrase),
        ),
      ]),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: c.danger, foregroundColor: Colors.white),
          onPressed: ok ? () => Navigator.pop(context, true) : null,
          child: const Text('刪除'),
        ),
      ],
    );
  }
}
