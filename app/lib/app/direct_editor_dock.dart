import 'package:flutter/material.dart';
import '../omr_symbols.dart';
import '../score.dart';
import '../staff_math.dart';
import 'bar_model.dart';
import 'practice_session.dart';
import 'theme.dart';
import 'widgets.dart';

/// Runs one change to the score and keeps the same note chosen. [sounding]
/// chooses that pitch of it afterwards; [preview] plays it.
typedef DockEdit = void Function(void Function(ScoreDocument d) change, {int? sounding, bool preview});

/// The editing tools under the score, in place of the player bar: what is
/// chosen, lengths, then pitch and structure.
class DirectEditorDock extends StatelessWidget {
  const DirectEditorDock({super.key, required this.session, required this.measure, required this.selection,
    required this.addNoteMode, required this.soloBar, required this.onToggleAddNote, required this.onToggleSolo,
    required this.onPlayBar, required this.onSelectPitch, required this.onEdit});
  final PracticeSession session;
  final int measure;
  final Selection? selection;
  final bool addNoteMode, soloBar;
  final VoidCallback onToggleAddNote, onToggleSolo, onPlayBar;
  final ValueChanged<int> onSelectPitch;
  final DockEdit onEdit;

  static const height = 148.0;

  static const _bases = [('全', 4, 1), ('2分', 2, 1), ('4分', 1, 1), ('8分', 1, 2), ('16分', 1, 4)];

  @override
  Widget build(BuildContext context) {
    final c = OtotoriColors.of(context);
    final text = Theme.of(context).textTheme;
    final score = session.score!;
    final sel = selection;
    final m = measure;

    final event = sel == null ? null : score.event(sel.staff, m, sel.event);
    final pitches = event == null ? const <int>[] : (event['pitches'] as List).cast<int>();
    final rest = event != null && pitches.isEmpty;
    final note = event != null && pitches.isNotEmpty;
    final grace = event?['grace'] == true;
    final resizable = event != null && !grace;
    final offset = sel == null ? 0 : score.writtenOffset(sel.staff, m, sel.event);
    final fifths = sel == null ? 0 : (score.measure(sel.staff, m)['key_fifths'] as num?)?.toInt() ?? 0;
    final pitch = note ? pitches[sel!.pitch] : null;
    final written = pitch == null ? null : pitch + offset;
    final drawn = note ? score.noteStep(sel!.staff, m, sel.event, sel.pitch, fifths) : null;
    final alter = drawn == null ? null : written! - pitchAtStep(drawn, 0);
    final keyed = drawn == null ? 0 : keyAlteration(drawn % 7, fifths);
    final piano = sel != null && '${score.staves[sel.staff]['role']}'.startsWith('piano');

    final duration = event == null ? BeatFraction.zero : BeatFraction.parse(event['duration']);
    final onset = event == null ? BeatFraction.zero : BeatFraction.parse(event['onset']);
    final length = sel == null ? BeatFraction.zero : score.barLength(sel.staff, m);
    bool fits(BeatFraction d) => onset + d <= length && d.denominator <= 64;
    final base = _bases.map((b) => BeatFraction(b.$2, b.$3))
      .where((b) => duration == b || duration == b * BeatFraction(3, 2)).firstOrNull;
    final dotted = base != null && duration != base;
    final undotted = dotted ? base : duration * BeatFraction(3, 2);
    final tied = note && event['tie_start'] == true;

    void setDuration(BeatFraction d) => onEdit((doc) => doc.setDuration(sel!.staff, m, sel.event, d));
    void stepBy(int delta) {
      final step = drawn! + delta;
      onEdit((doc) => doc.setPitch(sel!.staff, m, sel.event, sel.pitch, pitchAtStep(step, fifths) - offset), preview: true);
    }
    void shift(int delta) => onEdit((doc) => doc.transpose(sel!.staff, m, sel.event, sel.pitch, delta), preview: true);
    void accidental(int alter) => onEdit((doc) => doc.setAccidental(sel!.staff, m, sel.event, sel.pitch, alter, fifths), preview: true);

    /// The note head for [sounding] beside the chosen event, when it has a place.
    ({double x, double y, int written})? headFor(int sounding) {
      final view = BarView.of(score, session.layout, m);
      final st = view.staffOf(sel!.staff);
      final heads = view.heads(sel.staff, sel.event);
      final x = heads.firstOrNull?.x ?? view.xOf(sel.staff, sel.event);
      final lines = st.lines;
      if (x == null || lines == null) return null;
      final w = st.written(sounding);
      return (x: x, y: lines.yOf(stepOf(w, st.fifths), x, st.bottomStep), written: w);
    }
    void toNote() {
      final p = BarView.of(score, session.layout, m).defaultPitch(sel!.staff, sel.event);
      final head = headFor(p);
      onEdit((doc) => doc.restToNote(sel.staff, m, sel.event, p, head: head), sounding: p, preview: true);
    }
    void addTone() {
      final sounding = pitchAtStep(drawn! + 2, fifths) - offset;
      final head = headFor(sounding);
      onEdit((doc) => doc.addChordTone(sel!.staff, m, sel.event, sounding, head: head), sounding: sounding, preview: true);
    }

    final names = [for (var p = 0; p < pitches.length; p++)
      stepName(score.noteStep(sel!.staff, m, sel.event, p, fifths), pitches[p] + offset)];
    final title = event == null ? null : rest ? '休符' : names.join('・');
    final detail = event == null ? null
      : '${beatName(onset.numerator / onset.denominator)}・${grace ? '小音符' : durationName(duration.numerator / duration.denominator, rest: rest)}';

    Widget pad(String label, VoidCallback? onTap, {bool on = false, IconData? icon, String? tooltip}) => Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Tooltip(message: tooltip ?? label, child: OutlinedButton(
        style: OutlinedButton.styleFrom(minimumSize: const Size(44, 40), padding: const EdgeInsets.symmetric(horizontal: 10),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap, visualDensity: VisualDensity.standard,
          backgroundColor: on ? c.tint : null, foregroundColor: on ? c.onTint : c.tint,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10))),
        onPressed: onTap,
        child: icon == null ? Text(label) : Icon(icon, size: 20),
      )));
    Widget row(List<Widget> children) => SizedBox(height: 44,
      child: SingleChildScrollView(scrollDirection: Axis.horizontal, padding: const EdgeInsets.symmetric(horizontal: 10),
        child: Row(children: children)));

    final playing = session.previewMeasure != null;
    return Material(color: c.surface, child: DecoratedBox(
      decoration: BoxDecoration(border: Border(top: BorderSide(color: c.separator, width: 0.5))),
      child: MediaQuery.withClampedTextScaling(maxScaleFactor: 1.15, child: SizedBox(height: height,
        child: LayoutBuilder(builder: (context, box) => Column(children: [
          const SizedBox(height: 4),
          SizedBox(height: 52, child: Padding(padding: const EdgeInsets.symmetric(horizontal: 10), child: Row(children: [
            if (sel != null) ...[
              PartBadge(id: piano ? 'piano' : '${score.staves[sel.staff]['id']}', name: '${score.staves[sel.staff]['name'] ?? ''}', size: 30),
              const SizedBox(width: 8),
              Expanded(child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                if (pitches.length > 1) SizedBox(height: 28, child: ListView(scrollDirection: Axis.horizontal, children: [
                  for (var p = 0; p < pitches.length; p++) Padding(padding: const EdgeInsets.only(right: 4), child: ChoiceChip(
                    label: Text(names[p]), selected: p == sel.pitch, showCheckmark: false,
                    visualDensity: VisualDensity.compact, materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    labelStyle: text.labelMedium!.copyWith(color: p == sel.pitch ? c.onTint : c.label),
                    onSelected: (_) => onSelectPitch(p))),
                ]))
                else Text(title!, maxLines: 1, overflow: TextOverflow.ellipsis, style: text.titleMedium),
                // On a narrow phone the badge alone names the part.
                Text(box.maxWidth < 380 ? detail! : '${staffName(score, sel.staff)}・$detail',
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: text.labelSmall),
              ])),
              if (note && box.maxWidth >= 380) IconButton(tooltip: '聴く', onPressed: () => session.audition(pitch!, piano: piano),
                icon: const Icon(Icons.volume_up_rounded)),
            ] else Expanded(child: Text(addNoteMode ? '譜表をタップすると、その高さと拍に音符を足します' : '音符をタップ→上下ドラッグで音高、右端ドラッグで長さ変更',
              maxLines: 2, overflow: TextOverflow.ellipsis, style: text.bodySmall)),
            const SizedBox(width: 4),
            FilterChip(label: const Text('＋追加'), selected: addNoteMode, showCheckmark: false,
              visualDensity: VisualDensity.compact, materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              labelStyle: text.labelLarge!.copyWith(color: addNoteMode ? c.onTint : c.label),
              onSelected: (_) => onToggleAddNote()),
            // Tap: play the bar. Long press or the chip: the chosen part only.
            Tooltip(message: playing ? '止める' : '小節を再生', triggerMode: TooltipTriggerMode.manual,
              child: InkResponse(key: const ValueKey('play-bar'), radius: 24, onTap: onPlayBar, onLongPress: onToggleSolo,
                child: SizedBox(width: 40, height: 44, child: Icon(playing ? Icons.stop_rounded : Icons.play_arrow_rounded, size: 30, color: c.tint)))),
            TextButton(style: TextButton.styleFrom(minimumSize: const Size(36, 36), padding: const EdgeInsets.symmetric(horizontal: 4),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap),
              onPressed: onToggleSolo, child: Text(soloBar ? 'ソロ' : '全体')),
          ]))),
          row([
            for (final (label, n, d) in _bases) () {
              final b = BeatFraction(n, d);
              final target = dotted && fits(b * BeatFraction(3, 2)) ? b * BeatFraction(3, 2) : b;
              return pad(label, resizable && fits(b) ? () => setDuration(target) : null, on: base == b);
            }(),
            pad('付点', resizable && base != null && fits(undotted) ? () => setDuration(undotted) : null, on: dotted),
            pad('タイ', note && !grace ? () => onEdit((doc) => doc.toggleTie(sel!.staff, m, sel.event)) : null, on: tied),
          ]),
          row([
            pad('▲', note ? () => stepBy(1) : null, icon: Icons.keyboard_arrow_up_rounded, tooltip: '1つ上へ'),
            pad('▼', note ? () => stepBy(-1) : null, icon: Icons.keyboard_arrow_down_rounded, tooltip: '1つ下へ'),
            pad('♯', note ? () => accidental(1) : null, on: alter == 1),
            pad('♮', note ? () => accidental(0) : null, on: alter == 0 && keyed != 0),
            pad('♭', note ? () => accidental(-1) : null, on: alter == -1),
            pad('8va', note ? () => shift(12) : null, tooltip: '1オクターブ上げる'),
            pad('8vb', note ? () => shift(-12) : null, tooltip: '1オクターブ下げる'),
            if (rest) pad('音符にする', grace ? null : toNote)
            else pad('休符にする', note && !grace ? () => onEdit((doc) => doc.noteToRest(sel!.staff, m, sel.event)) : null),
            pad('和音＋', note && !grace ? addTone : null, tooltip: '3度上の音を足す'),
            pad('分ける', resizable && duration >= BeatFraction(1, 16) ? () => onEdit((doc) => doc.split(sel!.staff, m, sel.event)) : null,
              tooltip: '2つの音に分ける'),
            pad('次とつなぐ', resizable && score.nextInVoice(sel!.staff, m, sel.event) != null
              ? () => onEdit((doc) => doc.mergeWithNext(sel.staff, m, sel.event)) : null, tooltip: '次の音と1つにする'),
            if (pitches.length > 1) pad('この音を消す', () => onEdit((doc) => doc.removeChordTone(sel!.staff, m, sel.event, sel.pitch))),
          ]),
        ])),
      )),
    ));
  }
}
