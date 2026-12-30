import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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

/// The chosen note or rest, as the tools show it.
class _Chosen {
  _Chosen(ScoreDocument score, int m, Selection sel)
      : this._(score, m, sel, score.event(sel.staff, m, sel.event));
  _Chosen._(ScoreDocument score, int m, Selection sel, Map event)
      : pitches = (event['pitches'] as List).cast<int>(),
        grace = event['grace'] == true,
        tied = event['tie_start'] == true,
        onset = BeatFraction.parse(event['onset']),
        duration = BeatFraction.parse(event['duration']),
        fifths = (score.measure(sel.staff, m)['key_fifths'] as num?)?.toInt() ?? 0,
        offset = score.writtenOffset(sel.staff, m, sel.event) {
    names = [for (var p = 0; p < pitches.length; p++)
      stepName(score.noteStep(sel.staff, m, sel.event, p, fifths), pitches[p] + offset)];
  }
  final List<int> pitches;
  final bool grace, tied;
  final BeatFraction onset, duration;
  final int fifths, offset;
  late final List<String> names;
  bool get rest => pitches.isEmpty;
  String get detail => '${beatName(onset.numerator / onset.denominator)}・'
      '${grace ? '小音符' : durationName(duration.numerator / duration.denominator, rest: rest)}';
}

/// The slim bar under the score while editing: what is chosen, and playing
/// the bar by itself.
class DirectEditorDock extends StatelessWidget {
  const DirectEditorDock({super.key, required this.session, required this.measure, required this.selection,
    required this.soloBar, required this.onToggleSolo, required this.onPlayBar});
  final PracticeSession session;
  final int measure;
  final Selection? selection;
  final bool soloBar;
  final VoidCallback onToggleSolo, onPlayBar;

  static const height = 52.0;

  @override
  Widget build(BuildContext context) {
    final c = OtotoriColors.of(context);
    final text = Theme.of(context).textTheme;
    final score = session.score!;
    final sel = selection;
    final chosen = sel == null ? null : _Chosen(score, measure, sel);
    final playing = session.previewMeasure != null;
    return Material(color: c.surface, child: DecoratedBox(
      decoration: BoxDecoration(border: Border(top: BorderSide(color: c.separator, width: 0.5))),
      child: MediaQuery.withClampedTextScaling(maxScaleFactor: 1.15, child: SizedBox(height: height,
        child: Padding(padding: const EdgeInsets.symmetric(horizontal: 10), child: Row(children: [
          if (sel != null && chosen != null) ...[
            PartBadge(id: isPianoStaff(score, sel.staff) ? 'piano' : '${score.staves[sel.staff]['id']}',
              name: '${score.staves[sel.staff]['name'] ?? ''}', size: 28),
            const SizedBox(width: 8),
            Expanded(child: Text(chosen.rest ? chosen.detail : '${chosen.names.join('・')}・${chosen.detail}',
              maxLines: 1, overflow: TextOverflow.ellipsis, style: text.titleSmall)),
          ] else Expanded(child: Text('ドラッグで音高・長押しで追加',
            maxLines: 1, overflow: TextOverflow.ellipsis, style: text.bodySmall)),
          const SizedBox(width: 6),
          ActionChip(label: Text(soloBar ? 'ソロ' : '全体'), tooltip: '小節の再生で聴くパート',
            visualDensity: VisualDensity.compact, materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            labelStyle: text.labelMedium!.copyWith(color: soloBar ? c.onTint : c.label),
            backgroundColor: soloBar ? c.tint : null, onPressed: onToggleSolo),
          const SizedBox(width: 4),
          // Tap: play the bar. Long press or the chip: the chosen part only.
          Tooltip(message: playing ? '止める' : '小節を再生', triggerMode: TooltipTriggerMode.manual,
            child: InkResponse(key: const ValueKey('play-bar'), radius: 24, onTap: onPlayBar, onLongPress: onToggleSolo,
              child: SizedBox(width: 44, height: 44,
                child: Icon(playing ? Icons.stop_rounded : Icons.play_arrow_rounded, size: 30, color: c.tint)))),
        ])),
      )),
    ));
  }
}

/// The few tools of the chosen note or rest, floated beside it on the score.
class DirectNotePopover extends StatelessWidget {
  const DirectNotePopover({super.key, required this.session, required this.measure, required this.selection,
    required this.onSelectPitch, required this.onEdit});
  final PracticeSession session;
  final int measure;
  final Selection selection;
  final ValueChanged<int> onSelectPitch;
  final DockEdit onEdit;

  static const noteWidth = 284.0, restWidth = 260.0;

  static const _bases = [('全音符', 4, 1), ('2分音符', 2, 1), ('4分音符', 1, 1), ('8分音符', 1, 2), ('16分音符', 1, 4)];

  @override
  Widget build(BuildContext context) {
    final c = OtotoriColors.of(context);
    final text = Theme.of(context).textTheme;
    final score = session.score!;
    final sel = selection;
    final m = measure;
    final chosen = _Chosen(score, m, sel);
    final rest = chosen.rest, grace = chosen.grace;
    final duration = chosen.duration, onset = chosen.onset;
    final length = score.barLength(sel.staff, m);
    bool fits(BeatFraction d) => onset + d <= length && d.denominator <= 64;
    final base = _bases.map((b) => BeatFraction(b.$2, b.$3))
      .where((b) => duration == b || duration == b * BeatFraction(3, 2)).firstOrNull;
    final dotted = base != null && duration != base;
    final undotted = dotted ? base : duration * BeatFraction(3, 2);

    void setDuration(BeatFraction d) => onEdit((doc) => doc.setDuration(sel.staff, m, sel.event, d));

    Widget button({required String tooltip, required Widget Function(Color color) child, VoidCallback? onTap,
        bool on = false, double width = 44}) {
      final color = onTap == null ? c.tertiaryLabel.withValues(alpha: 0.45) : on ? c.onTint : c.label;
      return Tooltip(message: tooltip, child: Semantics(button: true, selected: on, enabled: onTap != null,
        child: InkWell(borderRadius: BorderRadius.circular(10),
          onTap: onTap == null ? null : () { HapticFeedback.selectionClick(); onTap(); },
          child: Ink(width: width, height: 40,
            decoration: BoxDecoration(color: on ? c.tint : null, borderRadius: BorderRadius.circular(10)),
            child: Center(child: child(color))))));
    }

    List<Widget> lengths(double width) => [
      for (final (name, n, d) in _bases) () {
        final b = BeatFraction(n, d);
        final target = dotted && fits(b * BeatFraction(3, 2)) ? b * BeatFraction(3, 2) : b;
        return button(tooltip: name, width: width, on: base == b,
          onTap: !grace && fits(b) ? () => setDuration(target) : null,
          child: (color) => CustomPaint(size: const Size(22, 28), painter: _NoteValuePainter(n / d, color)));
      }(),
      button(tooltip: '付点', width: width, on: dotted,
        onTap: !grace && base != null && fits(undotted) ? () => setDuration(undotted) : null,
        child: (color) => Container(width: 7, height: 7, decoration: BoxDecoration(color: color, shape: BoxShape.circle))),
    ];

    /// The note head for [sounding] beside the chosen event, when it has a place.
    ({double x, double y, int written})? headFor(int sounding) {
      final view = BarView.of(score, session.layout, m);
      final st = view.staffOf(sel.staff);
      final x = view.heads(sel.staff, sel.event).firstOrNull?.x ?? view.xOf(sel.staff, sel.event);
      final lines = st.lines;
      if (x == null || lines == null) return null;
      final w = st.written(sounding);
      return (x: x, y: lines.yOf(stepOf(w, st.fifths), x, st.bottomStep), written: w);
    }
    void toNote() {
      final p = BarView.of(score, session.layout, m).defaultPitch(sel.staff, sel.event);
      final head = headFor(p);
      onEdit((doc) => doc.restToNote(sel.staff, m, sel.event, p, head: head), sounding: p, preview: true);
    }

    Widget noteRow() {
      final pitches = chosen.pitches;
      final piano = isPianoStaff(score, sel.staff);
      final midi = pitches[sel.pitch];
      // The key's own spelling when it has the note; else sharp going up, flat going down.
      void semitone(int delta) {
        final written = midi + delta + chosen.offset;
        final keyed = spell(written, chosen.fifths);
        final letter = keyed.alter == keyAlteration(keyed.letter, chosen.fifths) ? null : spell(written, delta).letter;
        onEdit((doc) => doc.transpose(sel.staff, m, sel.event, sel.pitch, delta, letter: letter), preview: true);
      }
      return Row(children: [
        Expanded(child: pitches.length > 1
          ? SingleChildScrollView(scrollDirection: Axis.horizontal, child: Row(children: [
              for (var p = 0; p < pitches.length; p++) Padding(padding: const EdgeInsets.only(right: 2),
                child: button(tooltip: '${chosen.names[p]}を選ぶ', width: 38, on: p == sel.pitch,
                  onTap: () { onSelectPitch(p); session.audition(pitches[p], piano: piano); },
                  child: (color) => FittedBox(fit: BoxFit.scaleDown,
                    child: Text(chosen.names[p], style: text.labelLarge!.copyWith(color: color))))),
            ]))
          : Align(alignment: Alignment.centerLeft, child: button(tooltip: 'この音を聴く', width: 60,
              onTap: () => session.audition(pitches[sel.pitch], piano: piano),
              child: (color) => FittedBox(fit: BoxFit.scaleDown,
                child: Text(chosen.names[sel.pitch], style: text.titleMedium!.copyWith(color: color)))))),
        DecoratedBox(
          decoration: BoxDecoration(border: Border.all(color: c.separator), borderRadius: BorderRadius.circular(11)),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            for (final (label, tooltip, delta) in const [('♭', '半音下げる', -1), ('♯', '半音上げる', 1)])
              button(tooltip: tooltip, width: 44, onTap: midi + delta >= 0 && midi + delta <= 127 ? () => semitone(delta) : null,
                child: (color) => Text(label, style: TextStyle(fontSize: 19, height: 1, fontWeight: FontWeight.w700, color: color))),
          ])),
        const SizedBox(width: 4),
        button(tooltip: 'タイ', width: 38, on: chosen.tied,
          onTap: grace ? null : () => onEdit((doc) => doc.toggleTie(sel.staff, m, sel.event)),
          child: (color) => CustomPaint(size: const Size(26, 20), painter: _TiePainter(color))),
        button(tooltip: pitches.length > 1 ? 'この音を消す' : '休符にする', width: 38,
          onTap: pitches.length > 1 ? () => onEdit((doc) => doc.removeChordTone(sel.staff, m, sel.event, sel.pitch))
            : grace ? null : () => onEdit((doc) => doc.noteToRest(sel.staff, m, sel.event)),
          child: (color) => Icon(Icons.delete_outline_rounded, size: 22, color: color)),
      ]);
    }

    return MediaQuery.withClampedTextScaling(maxScaleFactor: 1.15, child: Material(
      key: const ValueKey('note-popover'),
      color: c.surfaceRaised, elevation: 6, shadowColor: Colors.black54,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14), side: BorderSide(color: c.separator)),
      child: SizedBox(width: rest ? restWidth : noteWidth, child: Padding(padding: const EdgeInsets.all(3),
        child: rest
          ? Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
              ...lengths(36),
              button(tooltip: '音符にする', width: 36, onTap: grace ? null : toNote,
                child: (color) => Icon(Icons.music_note_rounded, size: 22, color: color)),
            ])
          : Column(mainAxisSize: MainAxisSize.min, children: [
              noteRow(),
              const SizedBox(height: 2),
              Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: lengths(44)),
            ]),
      )),
    ));
  }
}

/// A note of [beats] quarter beats, drawn so that no font has to carry it.
class _NoteValuePainter extends CustomPainter {
  _NoteValuePainter(this.beats, this.color);
  final double beats;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final flags = beats <= 0.25 ? 2 : beats <= 0.5 ? 1 : 0;
    final whole = beats >= 4;
    final head = Offset(size.width / 2 - (flags > 0 ? 3 : 0), whole ? size.height / 2 : size.height - 6);
    final line = Paint()..color = color..style = PaintingStyle.stroke..strokeWidth = 1.6..strokeCap = StrokeCap.round;
    canvas.save();
    canvas.translate(head.dx, head.dy);
    if (!whole) canvas.rotate(-0.4);
    canvas.drawOval(Rect.fromCenter(center: Offset.zero, width: whole ? 13 : 10, height: whole ? 9 : 7.5),
      beats >= 2 ? (Paint()..color = color..style = PaintingStyle.stroke..strokeWidth = whole ? 2.4 : 1.8) : (Paint()..color = color));
    canvas.restore();
    if (whole) return;
    final stem = head.dx + 4.4;
    canvas.drawLine(Offset(stem, head.dy - 1.5), Offset(stem, 3), line);
    for (var f = 0; f < flags; f++) {
      final y = 3 + f * 5.5;
      canvas.drawPath(Path()..moveTo(stem, y)..quadraticBezierTo(stem + 6, y + 4, stem + 4.5, y + 10), line);
    }
  }

  @override
  bool shouldRepaint(_NoteValuePainter old) => old.beats != beats || old.color != color;
}

/// Two heads joined by a tie.
class _TiePainter extends CustomPainter {
  _TiePainter(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final fill = Paint()..color = color;
    for (final x in [5.0, size.width - 5]) {
      canvas.drawOval(Rect.fromCenter(center: Offset(x, size.height - 5), width: 8, height: 6), fill);
    }
    canvas.drawPath(Path()..moveTo(4, size.height - 11)..quadraticBezierTo(size.width / 2, -1, size.width - 4, size.height - 11),
      Paint()..color = color..style = PaintingStyle.stroke..strokeWidth = 2..strokeCap = StrokeCap.round);
  }

  @override
  bool shouldRepaint(_TiePainter old) => old.color != color;
}
