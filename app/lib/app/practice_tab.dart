import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../omr_symbols.dart';
import '../repeat_editor.dart';
import '../score.dart';
import '../staff_math.dart';
import 'app_settings.dart';
import 'export_sheet.dart';
import 'bar_editor.dart';
import 'bar_model.dart';
import 'clef_key_sheet.dart';
import 'direct_editor_dock.dart';
import 'library.dart';
import 'player_bar.dart';
import 'practice_session.dart';
import 'scope.dart';
import 'side_panel.dart';
import 'score_sheet.dart';
import 'theme.dart';
import 'widgets.dart';

/// Practice: the original score as large as possible, a playback bar below
/// and the mixer in a panel that slides in from the right. Notes are fixed in
/// place: edit mode zooms to a bar and puts the editing tools below.
class PracticeTab extends StatefulWidget {
  const PracticeTab({super.key});
  @override
  State<PracticeTab> createState() => _PracticeTabState();
}

class _PracticeTabState extends State<PracticeTab> {
  final _mixerOpen = ValueNotifier<bool>(false);

  bool _editing = false;
  int _editMeasure = 0;
  /// The chosen note by ID, so it stays chosen while events move.
  String? _noteId;
  int _pitch = 0;
  bool _editPiano = false, _dimOriginal = true, _soloBarPreview = false;
  ScoreDocument? _editScore;
  bool _opacityOpen = false, _peekingOriginal = false;

  @override
  void dispose() { _mixerOpen.dispose(); super.dispose(); }

  // ------------------------------------------------------------ edit mode

  Selection? _selection(ScoreDocument score) {
    final at = _noteId == null ? null : score.identity.whereIs(_noteId!);
    if (at == null || at.measure != _editMeasure) return null;
    final pitches = (score.event(at.staff, at.measure, at.event)['pitches'] as List).length;
    return (staff: at.staff, event: at.event, pitch: pitches == 0 ? 0 : _pitch.clamp(0, pitches - 1));
  }

  bool _placed(PracticeSession s, int m) => s.sourceHash != null && BarView.of(s.score!, s.layout, m).placed;

  /// Edits bar [m] on the page, or in the bar editor when it has no place.
  void _openEditor(PracticeSession s, int m) {
    final score = s.score;
    if (score == null) return;
    if (!_placed(s, m)) { openBarEditor(context, s, m); return; }
    if (s.playing) unawaited(s.togglePlay());
    _mixerOpen.value = false;
    setState(() {
      _editing = true; _editMeasure = m; _noteId = null; _editPiano = false; _editScore = score;
      _opacityOpen = false; _peekingOriginal = false;
    });
  }

  void _closeEditor(PracticeSession s) {
    setState(() { _editing = false; _noteId = null; _opacityOpen = false; _peekingOriginal = false; });
    unawaited(s.stopPreview().then((_) async {
      // Practice goes on from the bar that was just fixed.
      if (!s.loop && s.hasScore) await s.seekToMeasure(_editMeasure);
    }));
  }

  /// Keeps edit mode consistent after the song under it changed.
  void _syncEditing(PracticeSession s) {
    if (!_editing) return;
    final score = s.score;
    if (score == null || score.identity.documentId != _editScore?.identity.documentId) {
      _editing = false; _noteId = null; return;
    }
    if (!identical(score, _editScore)) { _editScore = score; _noteId = null; }
    final count = score.measures(0).length;
    _editMeasure = count == 0 ? 0 : _editMeasure.clamp(0, count - 1);
    if (count == 0 || !_placed(s, _editMeasure)) { _editing = false; _noteId = null; }
  }

  /// Runs one edit, follows the chosen note and plays it when [preview].
  void _apply(PracticeSession s, void Function(ScoreDocument d) change, {int? sounding, bool preview = false}) {
    if (!s.edit(change)) return;
    final score = s.score!;
    final at = _noteId == null ? null : score.identity.whereIs(_noteId!);
    setState(() {
      if (at == null) return;
      _editMeasure = at.measure;
      if (sounding != null) {
        final i = (score.event(at.staff, at.measure, at.event)['pitches'] as List).indexOf(sounding);
        if (i >= 0) _pitch = i;
      }
    });
    final sel = _selection(score);
    if (preview && sel != null) {
      final pitches = score.event(sel.staff, _editMeasure, sel.event)['pitches'] as List;
      if (pitches.isNotEmpty) _audition(s, pitches[sel.pitch] as int, '${score.staves[sel.staff]['role']}'.startsWith('piano'));
    }
  }

  void _audition(PracticeSession s, int pitch, bool piano) => unawaited(s.audition(pitch, piano: piano));

  void _goBar(PracticeSession s, int m) {
    if (m < 0 || m >= s.score!.measures(0).length) return;
    if (!_placed(s, m)) { s.notice('この小節には原譜上の位置がありません。「従来の小節エディタで開く」で直してください。'); return; }
    unawaited(s.stopPreview());
    setState(() { _editMeasure = m; _noteId = null; });
  }

  void _select(PracticeSession s, int staff, int event, int pitch) => setState(() {
    _noteId = s.score!.identity.noteId(staff, _editMeasure, event);
    _pitch = pitch;
  });

  /// The next bar (after this one) with notes that were not found on the image.
  void _nextSuspect(PracticeSession s) {
    final count = s.score!.measures(0).length;
    for (var i = 1; i < count; i++) {
      final m = (_editMeasure + i) % count;
      if (BarView.of(s.score!, s.layout, m).suspectsFor(_editPiano) > 0) return _goBar(s, m);
    }
    s.notice('原譜で見つからなかった音は、ほかの小節にはありません。');
  }

  void _dropPitch(PracticeSession s, Selection sel, int step) {
    final score = s.score!;
    final m = _editMeasure;
    final view = BarView.of(score, s.layout, m);
    final st = view.staffOf(sel.staff);
    final event = score.event(sel.staff, m, sel.event);
    final written = pitchAtStep(step, st.fifths);
    final sounding = st.sounding(written);
    if ((event['pitches'] as List).isEmpty) {
      final x = view.xOf(sel.staff, sel.event);
      final lines = st.lines;
      _apply(s, (d) => d.restToNote(sel.staff, m, sel.event, sounding,
        head: lines == null || x == null ? null : (x: x, y: lines.yOf(step, x, st.bottomStep), written: written)),
        sounding: sounding, preview: true);
      return;
    }
    final current = view.heads(sel.staff, sel.event).where((h) => h.pitch == sel.pitch).firstOrNull;
    if (current != null && current.step == step) return;
    _apply(s, (d) => d.setPitch(sel.staff, m, sel.event, sel.pitch, sounding), preview: true);
  }

  void _addNote(PracticeSession s, int staff, BeatFraction beat, int step, Offset head) {
    final m = _editMeasure;
    final st = BarView.of(s.score!, s.layout, m).staffOf(staff);
    final written = pitchAtStep(step, st.fifths);
    final sounding = st.sounding(written);
    int? added;
    if (!s.edit((d) => added = d.insertNoteAt(staff, m, beat, sounding,
        head: (x: head.dx, y: head.dy, written: written), duration: BeatFraction.of(1)))) {
      return;
    }
    final score = s.score!;
    setState(() {
      _noteId = score.identity.noteId(staff, m, added!);
      _pitch = (score.event(staff, m, added!)['pitches'] as List).indexOf(sounding);
    });
    _audition(s, sounding, '${score.staves[staff]['role']}'.startsWith('piano'));
  }

  void _togglePiano(PracticeSession s) {
    final sel = _selection(s.score!);
    setState(() {
      _editPiano = !_editPiano;
      if (!_editPiano && sel != null && isPianoStaff(s.score!, sel.staff)) _noteId = null;
    });
  }

  void _peek(bool on) {
    if (_peekingOriginal == on) return;
    if (on) HapticFeedback.selectionClick();
    setState(() => _peekingOriginal = on);
  }

  void _playBar(PracticeSession s) {
    if (s.previewMeasure != null) { unawaited(s.stopPreview()); return; }
    final score = s.score!;
    int? staff;
    if (_soloBarPreview) {
      final voice = score.staves.indexWhere((v) => v['role'] == 'voice');
      staff = _selection(score)?.staff ?? (voice < 0 ? 0 : voice);
    }
    unawaited(s.playMeasure(_editMeasure, soloStaff: staff));
  }

  Future<bool> _confirm(String title, String message, String action) async => await showDialog<bool>(context: context,
    builder: (context) => AlertDialog(title: Text(title), content: Text(message), actions: [
      TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('キャンセル')),
      TextButton(onPressed: () => Navigator.pop(context, true), child: Text(action)),
    ])) ?? false;

  /// Bar numbers change, so a loop over performed bars no longer means the same.
  void _restructured(PracticeSession s) {
    if (!s.loop) return;
    s.setLoop(false);
    s.notice('小節の数が変わったため、ループを解除しました。');
  }

  Future<void> _splitBar(PracticeSession s) async {
    final score = s.score!;
    final m = _editMeasure;
    final sel = _selection(score);
    final onset = sel == null ? BeatFraction.zero : BeatFraction.parse(score.event(sel.staff, m, sel.event)['onset']);
    final beforeNote = onset > BeatFraction.zero && onset < score.barLength(0, m);
    // 0: in the middle, 1: before the chosen note.
    final choice = await showDialog<int>(context: context, builder: (context) => AlertDialog(
      title: const Text('この小節を2つに分ける'),
      content: const Text('すべてのパートで小節線を足します。またがる音はタイでつなぎます。'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('キャンセル')),
        if (beforeNote) TextButton(onPressed: () => Navigator.pop(context, 1), child: const Text('選んだ音の前で分ける')),
        TextButton(onPressed: () => Navigator.pop(context, 0), child: const Text('半分で分ける')),
      ]));
    if (choice == null || !mounted || !identical(s.score, score)) return;
    _apply(s, (d) => d.splitMeasure(m, atBeat: choice == 1 ? onset : null));
    _restructured(s);
  }

  Future<void> _mergeBar(PracticeSession s) async {
    final score = s.score!;
    final m = _editMeasure;
    final ok = await _confirm('次の小節と1つにつなぐ', 'すべてのパートで次の小節との小節線を消します。', 'つなぐ');
    if (!ok || !mounted || !identical(s.score, score)) return;
    _apply(s, (d) => d.mergeMeasureWithNext(m));
    _restructured(s);
  }

  // -------------------------------------------------------------- MusicXML

  Future<void> _exportMusicXml(PracticeSession s) async {
    try {
      if (await const Exporter().musicXml(s.score!)) s.notice('MusicXMLを書き出しました。');
    } on PlatformException catch (e) { s.notice(e.message ?? '書き出せませんでした。'); }
    on FormatException catch (e) { s.notice(e.message); }
  }

  Future<void> _importMusicXml(PracticeSession s) async {
    final library = OtotoriScope.of(context).library;
    final score = s.score;
    try {
      // Before anything else: browsers open a file picker only from the tap itself.
      final picked = await library.pickMusicXml();
      if (picked == null || !mounted) return;
      final ok = await _confirm('MusicXML をこの曲に戻す',
        '「${picked.name}」で現在の曲の音符を置き換えますか？原譜PDFとミキサー設定は維持されます（元に戻す履歴はリセットされます）。', '置き換える');
      if (!ok || !mounted || !identical(s.score, score)) return;
      await s.replaceFromMusicXml(picked.text);
    } on PlatformException catch (e) { s.notice(e.message ?? '読み込めませんでした。'); }
    on FormatException catch (e) { s.notice(e.message); }
  }

  Future<void> _export(PracticeSession s) =>
    showExportSheet(context, s.score!, title: s.title, tempo: s.tempo, onImportMusicXml: () => _importMusicXml(s));

  // ----------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    final scope = OtotoriScope.of(context);
    final s = scope.session;
    return ListenableBuilder(listenable: Listenable.merge([s, _mixerOpen, scope.settings]), builder: (context, _) {
      _syncEditing(s);
      if (!s.hasScore) {
        return Scaffold(appBar: AppBar(title: const Text('練習')), body: EmptyState(
          icon: Icons.headphones_rounded,
          title: '練習する曲を開きましょう',
          message: 'ライブラリの曲を開くと、譜面を見ながら自分のパートを聴けます。',
          actions: [
            FilledButton.icon(onPressed: () => scope.select(OtotoriTab.library),
              icon: const Icon(Icons.library_music_rounded), label: const Text('ライブラリから選ぶ')),
            TextButton(onPressed: () => scope.select(OtotoriTab.convert), child: const Text('PDFから音源を作る')),
          ],
        ));
      }
      return LayoutBuilder(builder: (context, constraints) {
        final wide = constraints.maxWidth >= 840;
        final editing = _editing;
        final sel = editing ? _selection(s.score!) : null;
        final sheet = s.sourceHash == null ? _NoSource(session: s) : ScoreSheet(session: s,
          onEditBar: (m) => _openEditor(s, m), showNotes: scope.settings.showRecognized,
          editMode: editing, editMeasure: editing ? _editMeasure : null, editSelection: sel,
          includePiano: _editPiano, dimOriginalInEdit: _dimOriginal,
          overlayOpacity: scope.settings.overlayOpacity, peeking: editing && _peekingOriginal,
          popover: sel == null ? null : DirectNotePopover(session: s, measure: _editMeasure, selection: sel,
            onSelectPitch: (p) => setState(() => _pitch = p),
            onEdit: (change, {sounding, preview = false}) => _apply(s, change, sounding: sounding, preview: preview)),
          onClearSelection: () { if (_noteId != null) setState(() => _noteId = null); },
          onSelectEditMeasure: (m) => _goBar(s, m),
          onSelectNote: (staff, event, pitch) => _select(s, staff, event, pitch),
          onDropPitch: (sel, step) => _dropPitch(s, sel, step),
          onDropDuration: (sel, duration) => _apply(s, (d) => d.setDuration(sel.staff, _editMeasure, sel.event, duration)),
          onAddNoteAt: (staff, beat, step, head) => _addNote(s, staff, beat, step, head),
          onPreviewPitch: (pitch, piano) => _audition(s, pitch, piano));
        // Android back leaves edit mode first, but only while this tab is shown.
        return PopScope(canPop: !editing || !TickerMode.valuesOf(context).enabled,
          onPopInvokedWithResult: (didPop, _) { if (!didPop) _closeEditor(s); },
          child: Scaffold(
            appBar: editing ? _editBar(context, s, constraints.maxWidth) : _PracticeAppBar(session: s,
              showMusicXml: constraints.maxWidth >= 720, onEdit: () => _openEditor(s, s.currentMeasure),
              onExport: () => _export(s), onExportMusicXml: () => _exportMusicXml(s), onImportMusicXml: () => _importMusicXml(s)),
            // The sheet keeps its place in the tree, so switching modes keeps its pages and zoom.
            body: Column(children: [
              if (!editing && s.warnings.isNotEmpty) _WarningBanner(session: s, onOpen: (m) => _openEditor(s, m))
              else const SizedBox.shrink(),
              Expanded(key: const ValueKey('score-area'), child: SidePanel(
                open: _mixerOpen, docked: wide, width: wide ? 380 : 340, edgeEnabled: !editing,
                title: 'ミキサー', edgeLabel: 'ミキサーを開く',
                panel: MixerPanel(session: s, padding: const EdgeInsets.only(top: 4)),
                // Always a stack, so the sheet keeps its state as the pills come and go.
                child: Stack(fit: StackFit.expand, children: [
                  sheet,
                  if (editing && s.sourceHash != null && (_opacityOpen || _peekingOriginal))
                    Positioned(left: 8, right: 8, bottom: 8, child: Center(child: _peekingOriginal
                      ? const IgnorePointer(child: _PeekPill())
                      : _OpacityPill(settings: scope.settings, onClose: () => setState(() => _opacityOpen = false)))),
                ]),
              )),
              if (editing) DirectEditorDock(key: const ValueKey('edit-dock'), session: s, measure: _editMeasure, selection: sel,
                soloBar: _soloBarPreview,
                onToggleSolo: () {
                  HapticFeedback.selectionClick();
                  setState(() => _soloBarPreview = !_soloBarPreview);
                },
                onPlayBar: () => _playBar(s))
              else PlayerBar(session: s, mixerOpen: _mixerOpen.value,
                onMixer: () => _mixerOpen.value = !_mixerOpen.value),
            ]),
          ));
      });
    });
  }

  PreferredSizeWidget _editBar(BuildContext context, PracticeSession s, double width) {
    final narrow = width < 600;
    // Five buttons and the bar number on a small phone.
    final density = width < 380 ? VisualDensity.compact : null;
    final opacity = OtotoriScope.of(context).settings.overlayOpacity;
    final c = OtotoriColors.of(context);
    final text = Theme.of(context).textTheme;
    final score = s.score!;
    final m = _editMeasure;
    final count = score.measures(0).length;
    final number = score.measure(0, m)['number'] ?? m + 1;
    final suspects = BarView.of(score, s.layout, m).suspectsFor(_editPiano);
    final canAddPiano = hasVocalStaff(score) &&
      Iterable<int>.generate(score.staves.length).any((i) => isPianoStaff(score, i));
    final nav = Row(mainAxisSize: narrow ? MainAxisSize.max : MainAxisSize.min, children: [
      IconButton(visualDensity: density, tooltip: '前の小節', onPressed: m > 0 ? () => _goBar(s, m - 1) : null, icon: const Icon(Icons.chevron_left_rounded)),
      Flexible(fit: narrow ? FlexFit.tight : FlexFit.loose, child: Column(mainAxisSize: MainAxisSize.min, children: [
        Text('$number小節', maxLines: 1, overflow: TextOverflow.ellipsis, style: text.titleMedium),
        if (suspects > 0) Text('見つからない音 $suspects', maxLines: 1, overflow: TextOverflow.ellipsis, style: text.labelSmall!.copyWith(color: c.attention)),
      ])),
      IconButton(visualDensity: density, tooltip: '次の小節', onPressed: m + 1 < count ? () => _goBar(s, m + 1) : null, icon: const Icon(Icons.chevron_right_rounded)),
      IconButton(visualDensity: density, tooltip: '次の要確認', onPressed: () => _nextSuspect(s), icon: const Icon(Icons.skip_next_rounded)),
      // A long press peeks, so the tooltip shows on hover only.
      if (s.sourceHash != null) Tooltip(message: '濃さを調整（長押しで原譜）', triggerMode: TooltipTriggerMode.manual,
        child: Listener(
          onPointerUp: (_) => _peek(false),
          onPointerCancel: (_) => _peek(false),
          child: GestureDetector(
            onLongPressStart: (_) => _peek(true),
            child: IconButton(key: const ValueKey('overlay-opacity'), visualDensity: density,
              color: _opacityOpen || opacity < 0.99 ? c.tint : null,
              onPressed: () => setState(() => _opacityOpen = !_opacityOpen),
              icon: const Icon(Icons.opacity_rounded))))),
    ]);
    final playing = s.previewMeasure != null;
    return AppBar(
      toolbarHeight: 52,
      automaticallyImplyLeading: false,
      leadingWidth: 68,
      titleSpacing: 4,
      leading: TextButton(onPressed: () => _closeEditor(s), child: const Text('完了')),
      title: narrow ? const Text('音を直す') : nav,
      bottom: narrow ? PreferredSize(preferredSize: const Size.fromHeight(44),
        child: SizedBox(height: 44, child: Padding(padding: const EdgeInsets.symmetric(horizontal: 4), child: nav))) : null,
      actions: [
        IconButton(tooltip: '元に戻す', onPressed: score.canUndo ? () => _apply(s, (d) => d.undo()) : null, icon: const Icon(Icons.undo_rounded)),
        IconButton(tooltip: 'やり直す', onPressed: score.canRedo ? () => _apply(s, (d) => d.redo()) : null, icon: const Icon(Icons.redo_rounded)),
        IconButton(tooltip: playing ? '小節の再生を止める' : 'この小節を再生', onPressed: () => _playBar(s),
          icon: Icon(playing ? Icons.stop_rounded : Icons.play_arrow_rounded)),
        PopupMenuButton<String>(
          tooltip: 'その他',
          icon: const Icon(Icons.more_horiz_rounded),
          onSelected: (v) {
            switch (v) {
              case 'split': _splitBar(s);
              case 'merge': _mergeBar(s);
              case 'clef': showClefKeySheet(context, s, measure: m, initialStaff: _selection(score)?.staff);
              case 'dim': setState(() => _dimOriginal = !_dimOriginal);
              case 'piano': _togglePiano(s);
              case 'classic': openBarEditor(context, s, _editMeasure);
              case 'export': _exportMusicXml(s);
              case 'import': _importMusicXml(s);
            }
          },
          itemBuilder: (context) => [
            const PopupMenuItem(value: 'split', child: ListTile(leading: Icon(Icons.call_split_rounded), title: Text('この小節を2つに分ける'))),
            PopupMenuItem(value: 'merge', enabled: m + 1 < count,
              child: const ListTile(leading: Icon(Icons.merge_rounded), title: Text('次の小節と1つにつなぐ'))),
            const PopupMenuItem(value: 'clef', child: ListTile(leading: Icon(Icons.music_note_rounded), title: Text('音部記号・調号を直す'))),
            const PopupMenuDivider(),
            CheckedPopupMenuItem(value: 'dim', checked: _dimOriginal, child: const Text('原譜を薄く表示')),
            if (canAddPiano) CheckedPopupMenuItem(value: 'piano', checked: _editPiano, child: const Text('ピアノも編集対象にする')),
            const PopupMenuItem(value: 'classic', child: ListTile(leading: Icon(Icons.edit_note_rounded), title: Text('従来の小節エディタで開く'))),
            const PopupMenuDivider(),
            const PopupMenuItem(value: 'export', child: ListTile(leading: Icon(Icons.description_rounded), title: Text('MusicXML を書き出す（MuseScore用）'))),
            const PopupMenuItem(value: 'import', child: ListTile(leading: Icon(Icons.upload_file_rounded), title: Text('MuseScore から MusicXML を戻す'))),
          ],
        ),
        const SizedBox(width: 4),
      ],
    );
  }
}

class _OpacityPill extends StatelessWidget {
  const _OpacityPill({required this.settings, required this.onClose});
  final AppSettings settings;
  final VoidCallback onClose;
  @override
  Widget build(BuildContext context) {
    final c = OtotoriColors.of(context);
    return Material(key: const ValueKey('overlay-opacity-pill'), color: c.surfaceRaised, elevation: 3,
      shape: StadiumBorder(side: BorderSide(color: c.separator)),
      child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 360), child: SizedBox(height: 44, child: Row(children: [
        const SizedBox(width: 14),
        Icon(Icons.opacity_rounded, size: 18, color: c.tint),
        Expanded(child: Slider(value: settings.overlayOpacity,
          semanticFormatterCallback: (v) => '${(v * 100).round()}%',
          onChanged: (v) => settings.setOverlayOpacity(v, save: false),
          onChangeEnd: (v) => settings.setOverlayOpacity(v))),
        SizedBox(width: 40, child: Text('${(settings.overlayOpacity * 100).round()}%', textAlign: TextAlign.end,
          maxLines: 1, style: Theme.of(context).textTheme.labelMedium)),
        IconButton(tooltip: '閉じる', iconSize: 18, onPressed: onClose, icon: const Icon(Icons.close_rounded)),
      ]))));
  }
}

class _PeekPill extends StatelessWidget {
  const _PeekPill();
  @override
  Widget build(BuildContext context) {
    final c = OtotoriColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(color: c.surfaceRaised.withValues(alpha: 0.92), borderRadius: BorderRadius.circular(20),
        border: Border.all(color: c.separator)),
      child: Text('原譜を表示中', style: Theme.of(context).textTheme.labelMedium),
    );
  }
}

class _PracticeAppBar extends StatelessWidget implements PreferredSizeWidget {
  const _PracticeAppBar({required this.session, required this.showMusicXml, required this.onEdit, required this.onExport,
    required this.onExportMusicXml, required this.onImportMusicXml});
  final PracticeSession session;
  /// Wide screens (PC, tablet) get MusicXML as its own button.
  final bool showMusicXml;
  final VoidCallback onEdit, onExport, onExportMusicXml, onImportMusicXml;
  @override
  Size get preferredSize => const Size.fromHeight(60);

  @override
  Widget build(BuildContext context) {
    final s = session;
    final settings = OtotoriScope.of(context).settings;
    final text = Theme.of(context).textTheme;
    final c = OtotoriColors.of(context);
    final parts = s.parts.map((p) => partAbbreviation(p.id, p.name)).join(' ');
    return AppBar(
      toolbarHeight: 60,
      title: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
        Text(s.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: text.titleLarge),
        Text('$parts・${s.measureCount}小節${s.saving ? '・保存中…' : ''}', maxLines: 1, overflow: TextOverflow.ellipsis, style: text.labelMedium),
      ]),
      actions: [
        if (showMusicXml) PopupMenuButton<String>(
          tooltip: 'MusicXML',
          onSelected: (v) => v == 'export' ? onExportMusicXml() : onImportMusicXml(),
          itemBuilder: (context) => const [
            PopupMenuItem(value: 'export', child: ListTile(leading: Icon(Icons.description_rounded), title: Text('書き出す（MuseScoreで編集）'))),
            PopupMenuItem(value: 'import', child: ListTile(leading: Icon(Icons.upload_file_rounded), title: Text('MuseScore から戻す'))),
          ],
          child: Padding(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10), child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.swap_vert_rounded, size: 20, color: c.tint),
            const SizedBox(width: 4),
            Text('MusicXML', style: text.labelLarge!.copyWith(color: c.tint)),
          ])),
        ),
        IconButton(tooltip: '音を直す', icon: const Icon(Icons.edit_note_rounded), onPressed: onEdit),
        PopupMenuButton<String>(
          tooltip: 'その他',
          icon: const Icon(Icons.more_horiz_rounded),
          onSelected: (v) async {
            switch (v) {
              case 'undo': s.undo();
              case 'redo': s.redo();
              case 'repeats':
                await showDialog<void>(context: context, builder: (context) => RepeatEditor(score: s.score!.data,
                  onSave: (enabled, regions) => s.applyRepeats(enabled, regions)));
              case 'clef': await showClefKeySheet(context, s, measure: s.currentMeasure);
              case 'notes': settings.setShowRecognized(!settings.showRecognized);
              case 'source': await s.attachSource();
              case 'share':
                try { await OtotoriScope.of(context).library.share(s.score!, s.title); }
                on PlatformException catch (e) { s.notice(e.message ?? '共有できませんでした。'); }
              case 'export': onExport();
              case 'rename': if (context.mounted) await renameDialog(context, s.title, s.rename);
            }
          },
          itemBuilder: (context) => [
            PopupMenuItem(value: 'undo', enabled: s.score?.canUndo == true, child: const ListTile(leading: Icon(Icons.undo_rounded), title: Text('元に戻す'))),
            PopupMenuItem(value: 'redo', enabled: s.score?.canRedo == true, child: const ListTile(leading: Icon(Icons.redo_rounded), title: Text('やり直す'))),
            const PopupMenuDivider(),
            CheckedPopupMenuItem(value: 'notes', checked: settings.showRecognized, child: const Text('認識した音符を重ねる')),
            const PopupMenuItem(value: 'clef', child: ListTile(leading: Icon(Icons.music_note_rounded), title: Text('音部記号・調号を直す'))),
            const PopupMenuItem(value: 'repeats', child: ListTile(leading: Icon(Icons.repeat_on_rounded), title: Text('繰り返しを編集'))),
            const PopupMenuItem(value: 'source', child: ListTile(leading: Icon(Icons.picture_as_pdf_rounded), title: Text('原譜PDFを関連付ける'))),
            const PopupMenuItem(value: 'rename', child: ListTile(leading: Icon(Icons.drive_file_rename_outline_rounded), title: Text('名前を変更'))),
            const PopupMenuItem(value: 'share', child: ListTile(leading: Icon(Icons.send_rounded), title: Text('共有'))),
            const PopupMenuItem(value: 'export', child: ListTile(leading: Icon(Icons.ios_share_rounded), title: Text('書き出す'))),
          ],
        ),
        const SizedBox(width: 4),
      ],
    );
  }
}

class _WarningBanner extends StatelessWidget {
  const _WarningBanner({required this.session, required this.onOpen});
  final PracticeSession session;
  /// A bar named by a warning was chosen.
  final ValueChanged<int> onOpen;
  @override
  Widget build(BuildContext context) {
    final c = OtotoriColors.of(context);
    final w = session.warnings;
    return Material(color: c.attentionWash, child: InkWell(
      onTap: () => showOtotoriSheet<void>(context, title: '要確認（${w.length}件）', expand: w.length > 6, builder: (context) => ListView(
        shrinkWrap: true, padding: const EdgeInsets.fromLTRB(20, 0, 20, 24), children: [
          Text('自動認識で確信が持てなかった箇所です。原譜と聴き比べて、違っていたら小節を選んで直してください。',
            style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: 12),
          for (final line in w) () {
            final bar = _barOf(session, line);
            final row = Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Padding(padding: const EdgeInsets.only(top: 3), child: Icon(Icons.error_outline_rounded, size: 18, color: c.attention)),
              const SizedBox(width: 8),
              Expanded(child: Text(line)),
              if (bar != null) Icon(Icons.chevron_right_rounded, color: c.tertiaryLabel),
            ]));
            return bar == null ? row : InkWell(borderRadius: BorderRadius.circular(8), onTap: () {
              Navigator.of(context).pop();
              onOpen(bar);
            }, child: row);
          }(),
        ])),
      child: Padding(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8), child: Row(children: [
        Icon(Icons.error_outline_rounded, size: 18, color: c.attention),
        const SizedBox(width: 8),
        Expanded(child: Text('要確認の箇所が${w.length}件あります', style: Theme.of(context).textTheme.labelLarge!.copyWith(color: c.attention))),
        Icon(Icons.chevron_right_rounded, color: c.attention),
      ])),
    ));
  }
}

/// Bar index of the first bar a warning names ("12小節", "3・5小節目").
int? _barOf(PracticeSession session, String line) {
  final match = RegExp(r'(\d+)(?:[・、,]\d+)*小節').firstMatch(line);
  if (match == null) return null;
  final number = int.parse(match.group(1)!);
  final bars = session.measures;
  final i = bars.indexWhere((m) => m['number'] == number);
  if (i >= 0) return i;
  return number >= 1 && number <= bars.length ? number - 1 : null;
}

/// Opens the bar editor at bar index [measure].
void openBarEditor(BuildContext context, PracticeSession session, int measure) {
  if (session.score == null) return;
  Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => BarEditorPage(session: session, measure: measure)));
}

class _NoSource extends StatelessWidget {
  const _NoSource({required this.session});
  final PracticeSession session;
  @override
  Widget build(BuildContext context) {
    final c = OtotoriColors.of(context);
    return Column(children: [
      Material(color: c.surface, child: ListTile(
        leading: const Icon(Icons.picture_as_pdf_outlined),
        title: const Text('原譜PDFが関連付けられていません'),
        subtitle: const Text('関連付けると譜面を見ながら練習できます。いまは小節番号で移動できます。'),
        trailing: TextButton(onPressed: session.attachSource, child: const Text('関連付ける')),
      )),
      Expanded(child: MeasureGrid(session: session)),
    ]);
  }
}

Future<void> renameDialog(BuildContext context, String current, Future<void> Function(String) apply) async {
  final controller = TextEditingController(text: current);
  final name = await showDialog<String>(context: context, builder: (context) => AlertDialog(
    title: const Text('名前を変更'),
    content: TextField(controller: controller, autofocus: true, textInputAction: TextInputAction.done,
      decoration: const InputDecoration(hintText: '曲名'),
      onSubmitted: (v) => Navigator.pop(context, v)),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('キャンセル')),
      TextButton(onPressed: () => Navigator.pop(context, controller.text), child: const Text('変更')),
    ],
  ));
  controller.dispose();
  if (name != null && name.trim().isNotEmpty && name.trim() != current) await apply(name.trim());
}
