/// Editing right on the original page: the staff lines, beats and full
/// notation of one bar drawn over the scan, with drag handles for the pitch
/// and length of the chosen note.
library;

import 'dart:math' as math;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../omr_symbols.dart';
import '../score.dart';
import '../staff_math.dart';
import 'bar_model.dart';
import 'theme.dart';
import 'touch_guard.dart';
import 'widgets.dart';

/// Lengths the duration handle snaps to, in quarter beats: 16th to whole.
final _lengths = [BeatFraction(1, 4), BeatFraction(1, 2), BeatFraction(3, 4), BeatFraction(1, 1),
  BeatFraction(3, 2), BeatFraction(2, 1), BeatFraction(3, 1), BeatFraction(4, 1)];

double _value(BeatFraction f) => f.numerator / f.denominator;

/// How far the duration handle hangs below its note, in logical pixels.
const _handleDrop = 22.0;

/// The touch area of each note head and rest, in logical pixels.
const _noteTarget = 42.0;

/// A staff step is only a few pixels: a drag starts well before the usual 18,
/// and before the page under it would pan. Any less and the first finger of a
/// pinch would start one before the second lands.
const _dragSlop = DeviceGestureSettings(touchSlop: 8);

/// Squares of [side] around [centers]; where two overlap, the gap between the
/// centers is split half and half along the axis they are further apart on.
List<Rect> splitHitRects(List<Offset> centers, double side) => [
  for (final a in centers) () {
    var left = a.dx - side / 2, right = a.dx + side / 2, top = a.dy - side / 2, bottom = a.dy + side / 2;
    for (final b in centers) {
      final d = b - a;
      if (d == Offset.zero || d.dx.abs() >= side || d.dy.abs() >= side) continue;
      final middle = a + d / 2;
      if (d.dx.abs() >= d.dy.abs()) {
        if (d.dx > 0) { right = math.min(right, middle.dx); } else { left = math.max(left, middle.dx); }
      } else {
        if (d.dy > 0) { bottom = math.min(bottom, middle.dy); } else { top = math.max(top, middle.dy); }
      }
    }
    return Rect.fromLTRB(left, top, right, bottom);
  }(),
];

/// Where each beat of a bar is printed: straight between known positions.
class BeatAxis {
  BeatAxis(this.beats, this.xs);
  /// Both increase strictly and have the same length (at least two).
  final List<double> beats, xs;

  static double _map(double v, List<double> from, List<double> to) {
    var i = 1;
    while (i < from.length - 1 && v > from[i]) { i++; }
    final span = from[i] - from[i - 1];
    final t = span == 0 ? 0.0 : ((v - from[i - 1]) / span).clamp(0.0, 1.0);
    return to[i - 1] + (to[i] - to[i - 1]) * t;
  }

  double xAt(double beat) => _map(beat, beats, xs);
  double beatAt(double x) => _map(x, xs, beats);
}

class SceneEvent {
  SceneEvent({required this.index, required this.voice, required this.onset, required this.duration,
    required this.grace, required this.pitches, required this.tieStart, required this.tieStop,
    required this.inferred, required this.x, required this.heads});
  final int index, voice;
  final BeatFraction onset, duration;
  final bool grace, tieStart, tieStop, inferred;
  /// Sounding pitches; empty for a rest.
  final List<int> pitches;
  final double x;
  final List<DrawnHead> heads;
  bool get rest => pitches.isEmpty;
}

class SceneStaff {
  SceneStaff(this.bar, this.lines, this.length, this.events);
  final BarStaff bar;
  final StaffLines lines;
  final BeatFraction length;
  final List<SceneEvent> events;
  int get staff => bar.staff;
  double middle(double x) => lines.line(2, x);
}

/// One bar of every placed staff, in page pixels.
class EditScene {
  EditScene._(this.view, this.staves, this.axis, this.length, this.x0, this.x1, this.top, this.bottom);
  final BarView view;
  final List<SceneStaff> staves;
  final BeatAxis axis;
  final double length, x0, x1, top, bottom;

  /// Null when no staff of the bar has a position on the page.
  /// The piano is left out unless [includePiano] (see [BarView.editable]).
  static EditScene? of(ScoreDocument score, Map? layout, int m, {bool includePiano = false}) {
    final view = BarView.of(score, layout, m);
    final placed = view.editable(includePiano);
    if (placed.isEmpty) return null;
    final length = _value(score.barLength(placed.first.staff, m));
    var x0 = double.infinity, x1 = -double.infinity, top = double.infinity, bottom = -double.infinity;
    final points = <double, List<double>>{};
    for (final st in placed) {
      final lines = st.lines!;
      x0 = math.min(x0, lines.x0); x1 = math.max(x1, lines.x1);
      top = math.min(top, math.min(lines.top(lines.x0), lines.top(lines.x1)) - 7 * lines.half(lines.x0));
      bottom = math.max(bottom, math.max(lines.bottom(lines.x0), lines.bottom(lines.x1)) + 7 * lines.half(lines.x0));
      final events = score.events(st.staff, m);
      for (var e = 0; e < events.length; e++) {
        final x = view.xOf(st.staff, e);
        if (x == null || events[e]['grace'] == true) continue;
        points.putIfAbsent(ScoreDocument.beat(events[e]['onset']), () => []).add(x);
      }
    }
    final beats = <double>[], xs = <double>[];
    for (final beat in points.keys.toList()..sort()) {
      final values = points[beat]!..sort();
      final x = values[values.length ~/ 2];
      if (beat < 0 || beat >= length || x >= x1 || (xs.isNotEmpty ? x <= xs.last : x <= x0)) continue;
      beats.add(beat); xs.add(x);
    }
    if (beats.isEmpty || beats.first > 0) {
      var x = x0 + math.min((x1 - x0) * 0.1, placed.first.lines!.half(x0) * 4);
      if (xs.isNotEmpty) x = math.min(x, (x0 + xs.first) / 2);
      beats.insert(0, 0); xs.insert(0, x);
    }
    beats.add(length); xs.add(x1);
    final axis = BeatAxis(beats, xs);

    final staves = <SceneStaff>[];
    for (final st in placed) {
      final lines = st.lines!;
      final list = score.events(st.staff, m);
      final events = <SceneEvent>[];
      for (var e = 0; e < list.length; e++) {
        final event = list[e] as Map;
        final onset = BeatFraction.parse(event['onset']);
        final grace = event['grace'] == true;
        final pitches = (event['pitches'] as List).cast<int>().toList();
        var heads = view.heads(st.staff, e);
        var x = view.xOf(st.staff, e) ?? (heads.isEmpty ? null : heads.first.x);
        if (x == null) {
          x = axis.xAt(_value(onset));
          if (grace) x -= 3 * lines.half(x);
        }
        if (heads.isEmpty && pitches.isNotEmpty) {
          heads = [for (var p = 0; p < pitches.length; p++) () {
            final written = st.written(pitches[p]);
            final step = score.noteStep(st.staff, m, e, p, st.fifths);
            return DrawnHead(pitch: p, x: x!, y: lines.yOf(step, x, st.bottomStep), written: written, step: step,
              suspect: false, edited: true);
          }()];
        }
        events.add(SceneEvent(index: e, voice: (event['voice'] as num?)?.toInt() ?? 0, onset: onset,
          duration: BeatFraction.parse(event['duration']), grace: grace, pitches: pitches, tieStart: event['tie_start'] == true,
          tieStop: event['tie_stop'] == true, inferred: event['inferred_rest'] == true, x: x, heads: heads));
      }
      staves.add(SceneStaff(st, lines, score.barLength(st.staff, m), events));
    }
    return EditScene._(view, staves, axis, length, x0, x1, top, bottom);
  }

  SceneStaff? staffOf(int staff) => staves.where((s) => s.staff == staff).firstOrNull;

  /// [p] is on a piano staff this scene leaves alone.
  bool onHiddenPiano(Offset p) =>
    !staves.any((s) => isPianoStaff(view.score, s.staff)) && view.pianoAreaContains(p);

  /// [p] is right on a printed head; [px] is page pixels per screen pixel.
  bool onHead(Offset p, double px) => staves.any((st) => st.events.any((e) => e.heads.any((h) {
    final half = st.lines.half(h.x);
    return (h.x - p.dx).abs() <= math.max(2.5 * half, 14 * px) && (h.y - p.dy).abs() <= math.max(1.2 * half, 9 * px);
  })));

  SceneEvent? eventOf(Selection? sel) =>
    sel == null ? null : staffOf(sel.staff)?.events.where((e) => e.index == sel.event).firstOrNull;

  /// The chosen note head, or the middle line under a chosen rest.
  Offset? anchorOf(Selection? sel) {
    final event = eventOf(sel);
    if (event == null) return null;
    if (event.rest) return Offset(event.x, staffOf(sel!.staff)!.middle(event.x));
    final head = event.heads.where((h) => h.pitch == sel!.pitch).firstOrNull;
    return head == null ? null : Offset(head.x, head.y);
  }

  bool contains(Offset p) {
    final margin = staves.first.lines.half(x0) * 1.5;
    // A note moved far above or below its staff must stay within reach.
    var from = top, to = bottom;
    for (final st in staves) {
      for (final event in st.events) {
        for (final head in event.heads) {
          final slack = 4 * st.lines.half(head.x);
          from = math.min(from, head.y - slack);
          to = math.max(to, head.y + slack);
        }
      }
    }
    return p.dx >= x0 - margin && p.dx <= x1 + margin && p.dy >= from && p.dy <= to;
  }

  /// The note or rest a tap at [p] means; [reach] is a fingertip in page pixels.
  Selection? noteAt(Offset p, double reach) {
    Selection? best;
    var nearest = double.infinity;
    for (final st in staves) {
      final space = 2 * st.lines.half(p.dx);
      for (final event in st.events) {
        final spots = event.rest ? [(0, event.x, st.middle(event.x))] : [for (final h in event.heads) (h.pitch, h.x, h.y)];
        for (final (pitch, x, y) in spots) {
          final dx = (x - p.dx).abs(), dy = (y - p.dy).abs();
          if (dx > math.max(2.6 * space, reach) || dy > math.max(2.2 * space, reach)) continue;
          final d = dx * dx + dy * dy;
          if (d < nearest) { nearest = d; best = (staff: st.staff, event: event.index, pitch: pitch); }
        }
      }
    }
    return best;
  }

  SceneStaff? staffNear(Offset p) {
    SceneStaff? best;
    var nearest = double.infinity;
    for (final st in staves) {
      final d = (st.middle(p.dx) - p.dy).abs();
      if (d < nearest) { nearest = d; best = st; }
    }
    return best != null && nearest <= 16 * best.lines.half(p.dx) ? best : null;
  }

  /// The beat and staff position a tap at [p] adds a note to: the beat of a
  /// note printed there, else the nearest eighth.
  ({int staff, BeatFraction beat, int step, Offset head})? addTarget(Offset p) {
    final st = staffNear(p);
    if (st == null) return null;
    final space = 2 * st.lines.half(p.dx);
    SceneEvent? near;
    for (final e in st.events) {
      if (e.grace || (e.x - p.dx).abs() > 1.6 * space) continue;
      if (near == null || (e.x - p.dx).abs() < (near.x - p.dx).abs()) near = e;
    }
    var beat = near?.onset;
    if (beat == null) {
      final last = math.max(0, (_value(st.length) * 2).ceil() - 1);
      beat = BeatFraction((axis.beatAt(p.dx) * 2).round().clamp(0, last), 2);
    }
    final same = near ?? st.events.where((e) => !e.grace && e.onset == beat).firstOrNull;
    final x = same?.x ?? axis.xAt(_value(beat));
    final step = st.lines.stepAt(p.dy, x, st.bar.bottomStep).clamp(st.bar.bottomStep - 12, st.bar.bottomStep + 20);
    return (staff: st.staff, beat: beat, step: step, head: Offset(x, st.lines.yOf(step, x, st.bar.bottomStep)));
  }
}

//// The drag areas of the notes and the painter, over one page.
class DirectEditOverlay extends StatefulWidget {
  const DirectEditOverlay({super.key, required this.score, required this.scene, required this.selection,
    required this.transform, required this.touch, required this.dim, this.overlayOpacity = 1.0, this.playhead, this.onSelectNote, this.onDropPitch,
    this.onDropDuration, this.onPreviewPitch, this.onDraggingChanged});
  final ScoreDocument score;
  final EditScene scene;
  final Selection? selection;
  /// The viewer's zoom: handles keep their size on screen.
  final TransformationController transform;
  final TouchGuard touch;
  final bool dim;
  /// Strength of everything drawn over the original; 0 shows it untouched.
  final double overlayOpacity;
  /// 0..1 through the bar while it plays.
  final double? playhead;
  /// A note that was not the chosen one was dragged and let go.
  final void Function(int staff, int event, int pitch)? onSelectNote;
  final void Function(Selection sel, int step)? onDropPitch;
  final void Function(Selection sel, BeatFraction duration)? onDropDuration;
  final void Function(int sounding, bool piano)? onPreviewPitch;
  final ValueChanged<bool>? onDraggingChanged;
  @override
  State<DirectEditOverlay> createState() => _DirectEditOverlayState();
}

class _DirectEditOverlayState extends State<DirectEditOverlay> {
  /// The note or length being dragged.
  Selection? _drag;
  int? _step;
  /// The finger left the step it started on at least once.
  bool _moved = false;
  double _dragX = 0, _dragY = 0, _endX = 0;
  /// Top of the visible score (page pixels) while dragging.
  double _visibleTop = 0;
  /// The system took the pointer away, or a second finger came: the drag must not commit.
  bool _cancelled = false;
  BeatFraction? _duration;
  var _previewed = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    widget.touch.addListener(_touchChanged);
  }

  @override
  void didUpdateWidget(covariant DirectEditOverlay old) {
    super.didUpdateWidget(old);
    if (!identical(old.scene, widget.scene) || old.selection != widget.selection) {
      if (_drag != null) {
        final changed = widget.onDraggingChanged;
        WidgetsBinding.instance.addPostFrameCallback((_) => changed?.call(false));
      }
      _clear();
    }
  }

  @override
  void dispose() {
    widget.touch.removeListener(_touchChanged);
    super.dispose();
  }

  void _clear() { _drag = null; _step = null; _duration = null; }

  /// A second finger means a pinch, not an edit.
  void _touchChanged() => setState(() {
    if (widget.touch.multiTouch) { _cancelled = true; _step = null; _duration = null; }
  });

  void _begin(Selection sel, double ky) {
    _cancelled = false; _moved = false;
    _visibleTop = _topOfView(ky);
    _drag = sel;
    widget.onDraggingChanged?.call(true);
  }

  void _finish() {
    setState(_clear);
    widget.onDraggingChanged?.call(false);
  }

  double _topOfView(double ky) {
    final viewer = context.findAncestorStateOfType<State<InteractiveViewer>>()?.context.findRenderObject();
    final own = context.findRenderObject();
    if (viewer is! RenderBox || own is! RenderBox) return 0;
    return own.globalToLocal(viewer.localToGlobal(Offset.zero)).dy / ky;
  }

  void _preview(SceneStaff st, int sounding) =>
    widget.onPreviewPitch?.call(sounding, isPianoStaff(widget.score, st.staff));

  /// One note head or rest, dragged up or down.
  Widget _target(Selection sel, SceneStaff st, int? sounding, Offset at, Rect rect, double ky) => Positioned.fromRect(
    key: ValueKey('note-${sel.staff}-${sel.event}-${sel.pitch}'), rect: rect,
    child: Semantics(label: '音の高さを上下に動かす', child: RawGestureDetector(
      behavior: HitTestBehavior.opaque,
      gestures: {SingleFingerVerticalDrag: GestureRecognizerFactoryWithHandlers<SingleFingerVerticalDrag>(
        () => SingleFingerVerticalDrag(widget.touch), (r) => r
      ..gestureSettings = _dragSlop
      // The head follows the finger from where it touched down.
      ..dragStartBehavior = DragStartBehavior.down
      ..onStart = (_) {
        if (_drag != null) return;
        setState(() {
          _begin(sel, ky);
          _dragX = at.dx; _dragY = at.dy; _step = st.lines.stepAt(at.dy, at.dx, st.bar.bottomStep);
        });
      }
      ..onUpdate = (d) {
        if (_drag != sel || _cancelled) return;
        _dragY += d.delta.dy / ky;
        var step = st.lines.stepAt(_dragY, _dragX, st.bar.bottomStep).clamp(st.bar.bottomStep - 12, st.bar.bottomStep + 20);
        // Small steps are shorter than the way a drag takes to begin: the next one stays in reach.
        if ((_dragY - at.dy).abs() * ky * widget.transform.value.getMaxScaleOnAxis() < 1.25 * _dragSlop.touchSlop!) {
          final from = st.lines.stepAt(at.dy, at.dx, st.bar.bottomStep);
          step = step.clamp(from - 1, from + 1);
        }
        if (step == _step) return;
        _moved = true;
        HapticFeedback.selectionClick();
        final now = DateTime.now();
        if (now.difference(_previewed) >= const Duration(milliseconds: 110)) {
          _previewed = now;
          _preview(st, st.bar.sounding(pitchAtStep(step, st.bar.fifths)));
        }
        setState(() => _step = step);
      }
      ..onEnd = (_) {
        if (_drag != sel) return;
        final step = _step, moved = _moved, cancelled = _cancelled;
        _finish();
        if (cancelled || step == null) return;
        // Only now: until the finger is up the drag may still turn into a pinch.
        if (widget.selection != sel) widget.onSelectNote?.call(sel.staff, sel.event, sel.pitch);
        if (moved) {
          widget.onDropPitch?.call(sel, step);
        } else if (sounding != null) {
          // A tap with a little jitter: just hear the note.
          _preview(st, sounding);
        }
      }
      ..onCancel = () { if (_drag == sel) _finish(); })},
    )));

  @override
  Widget build(BuildContext context) {
    final c = OtotoriColors.of(context);
    final scene = widget.scene;
    final sel = widget.selection;
    final event = scene.eventOf(sel);
    final anchor = scene.anchorOf(sel);
    final st = sel == null ? null : scene.staffOf(sel.staff);
    final colors = paperPartColors(context, widget.score);
    return LayoutBuilder(builder: (context, box) => AnimatedBuilder(animation: widget.transform, builder: (context, _) {
      final zoom = widget.transform.value.getMaxScaleOnAxis();
      final kx = box.maxWidth / scene.view.pageWidth, ky = box.maxHeight / scene.view.pageHeight;

      final notes = <({Selection sel, SceneStaff staff, int? sounding, Offset at})>[
        for (final staff in scene.staves)
          for (final e in staff.events)
            if (e.rest) ...[
              if (!e.grace) (sel: (staff: staff.staff, event: e.index, pitch: 0), staff: staff, sounding: null,
                at: Offset(e.x, staff.middle(e.x))),
            ] else
              for (final h in e.heads) (sel: (staff: staff.staff, event: e.index, pitch: h.pitch), staff: staff,
                sounding: e.pitches[h.pitch], at: Offset(h.x, h.y)),
      ];
      final rects = splitHitRects([for (final n in notes) Offset(n.at.dx * kx, n.at.dy * ky)], _noteTarget / zoom);
      final handles = <Widget>[
        for (var i = 0; i < notes.length; i++)
          _target(notes[i].sel, notes[i].staff, notes[i].sounding, notes[i].at, rects[i], ky),
      ];

      if (sel != null && st != null && event != null && anchor != null && !event.grace) {
        final size = 44 / zoom;
        final end = _value(event.onset + event.duration);
        final cx = anchor.dx * kx, cy = anchor.dy * ky;
        // Far enough from the head that the two never compete.
        final hx = math.max(scene.axis.xAt(end) * kx, cx + 46 / zoom);
        // Below the line of the note, clear of the head that starts where it ends.
        final hy = cy + _handleDrop / zoom;
        handles.add(Positioned(key: const ValueKey('duration-area'), left: hx - size / 2, top: hy - size / 2,
          width: size, height: size,
          child: Semantics(label: '音の長さを左右に動かす', child: RawGestureDetector(
            key: const ValueKey('duration-handle'),
            // A vertical drag here still reaches the note underneath.
            behavior: HitTestBehavior.translucent,
            gestures: {SingleFingerHorizontalDrag: GestureRecognizerFactoryWithHandlers<SingleFingerHorizontalDrag>(
              () => SingleFingerHorizontalDrag(widget.touch), (r) => r
            ..gestureSettings = _dragSlop
            ..dragStartBehavior = DragStartBehavior.down
            ..onStart = (_) {
              if (_drag != null) return;
              setState(() {
                _begin(sel, ky);
                _endX = scene.axis.xAt(end); _duration = event.duration;
              });
            }
            ..onUpdate = (d) {
              if (_drag != sel || _cancelled) return;
              _endX += d.delta.dx / kx;
              var best = event.duration;
              var nearest = (scene.axis.xAt(end) - _endX).abs();
              for (final length in _lengths) {
                if (event.onset + length > st.length) continue;
                final distance = (scene.axis.xAt(_value(event.onset + length)) - _endX).abs();
                if (distance < nearest) { nearest = distance; best = length; }
              }
              if (best == _duration) return;
              HapticFeedback.selectionClick();
              setState(() => _duration = best);
            }
            ..onEnd = (_) {
              if (_drag != sel) return;
              final duration = _duration, cancelled = _cancelled;
              _finish();
              if (duration != null && duration != event.duration && !cancelled) widget.onDropDuration?.call(sel, duration);
            }
            ..onCancel = () { if (_drag == sel) _finish(); })},
          ))));
      }
      return Stack(fit: StackFit.expand, clipBehavior: Clip.none, children: [
        IgnorePointer(child: CustomPaint(painter: DirectEditPainter(scene: scene,
          selection: _cancelled ? sel : _drag ?? sel, colors: colors,
          tint: _onPaper(c.tint), attention: _onPaper(c.attention), playColor: c.playhead, dim: widget.dim,
          overlayOpacity: widget.overlayOpacity,
          // Page pixels per logical screen pixel.
          px: 1 / (kx * zoom), ghostStep: _step, stretch: _duration, visibleTop: _visibleTop, playhead: widget.playhead))),
        Positioned.fill(child: IgnorePointer(ignoring: widget.touch.multiTouch,
          child: Listener(behavior: HitTestBehavior.translucent, onPointerCancel: (_) => _cancelled = true,
            child: Stack(clipBehavior: Clip.none, children: handles)))),
      ]);
    }));
  }
}

Color _onPaper(Color color) {
  final hsl = HSLColor.fromColor(color);
  return hsl.lightness > 0.48 ? hsl.withLightness(0.42).toColor() : color;
}

class DirectEditPainter extends CustomPainter {
  DirectEditPainter({required this.scene, required this.selection, required this.colors, required this.tint,
    required this.attention, required this.playColor, required this.dim, required this.px,
    this.overlayOpacity = 1.0, this.ghostStep, this.stretch, this.visibleTop = 0, this.playhead});
  final EditScene scene;
  final Selection? selection;
  final List<Color> colors;
  final Color tint, attention, playColor;
  final bool dim;
  final double px;
  final double overlayOpacity;
  /// The staff step under a finger dragging the chosen note.
  final int? ghostStep;
  /// The length under a finger dragging the duration handle.
  final BeatFraction? stretch;
  /// Badges stay below this page y.
  final double visibleTop;
  final double? playhead;

  static const _ink = Color(0xFF485066);

  @override
  void paint(Canvas canvas, Size size) {
    final view = scene.view;
    canvas.save();
    canvas.scale(size.width / view.pageWidth, size.height / view.pageHeight);
    final bar = Rect.fromLTRB(scene.x0 - 2 * px, scene.top, scene.x1 + 2 * px, scene.bottom);
    final op = overlayOpacity.clamp(0.0, 1.0);
    final page = Rect.fromLTWH(0, 0, view.pageWidth, view.pageHeight);
    canvas.drawPath(Path()..fillType = PathFillType.evenOdd..addRect(page)..addRect(bar),
      Paint()..color = const Color(0xFF0B1030).withValues(alpha: 0.22 * op));
    canvas.drawRect(bar, Paint()..color = Colors.white.withValues(alpha: (dim ? 0.42 : 0.10) * op));
    final selected = scene.eventOf(selection);
    final anchor = scene.anchorOf(selection);
    if (op > 0.001) {
      // One layer, so that overlapping heads and lines fade evenly.
      final layered = op < 0.999;
      if (layered) canvas.saveLayer(page.inflate(100 * px), Paint()..color = Color.fromRGBO(255, 255, 255, op));
      for (final st in scene.staves) { _staff(canvas, st); }
      if (selected != null && anchor != null && !selected.grace) _span(canvas, selected, anchor);
      for (final st in scene.staves) {
        _notes(canvas, st);
        _ties(canvas, st);
      }
      if (selected != null && anchor != null && !selected.grace) _handle(canvas, selected, anchor);
      if (layered) canvas.restore();
    }
    // Drag feedback and the playhead stay clear at any strength.
    if (selected != null && anchor != null) {
      if (ghostStep != null) _ghost(canvas, scene.staffOf(selection!.staff)!, anchor.dx, ghostStep!);
      if (stretch != null) _floating(canvas, anchor, 56, durationName(_value(stretch!), rest: selected.rest));
    }
    final at = playhead;
    if (at != null) {
      final x = scene.axis.xAt(at * scene.length);
      canvas.drawLine(Offset(x, scene.top), Offset(x, scene.bottom),
        Paint()..color = playColor..strokeWidth = 2.5 * px..strokeCap = StrokeCap.round);
    }
    canvas.restore();
  }

  void _staff(Canvas canvas, SceneStaff st) {
    final l = st.lines;
    if (selection?.staff == st.staff) {
      canvas.drawPath(Path()..addPolygon([Offset(l.x0, l.top(l.x0)), Offset(l.x1, l.top(l.x1)),
        Offset(l.x1, l.bottom(l.x1)), Offset(l.x0, l.bottom(l.x0))], true), Paint()..color = tint.withValues(alpha: 0.09));
    }
    final line = Paint()..color = _ink.withValues(alpha: 0.75)..strokeWidth = 1.1 * px;
    for (var i = 0; i < 5; i++) { canvas.drawLine(Offset(l.x0, l.line(i, l.x0)), Offset(l.x1, l.line(i, l.x1)), line); }
    final tick = Paint()..color = tint.withValues(alpha: 0.28)..strokeWidth = px;
    for (var beat = 1; beat < scene.length - 1e-6; beat++) {
      final x = scene.axis.xAt(beat.toDouble());
      canvas.drawLine(Offset(x, l.top(x) - 2 * l.half(x)), Offset(x, l.bottom(x) + 2 * l.half(x)), tick);
    }
    final bounds = scene.view.score.measure(st.staff, scene.view.measure)['bounds'] as Map;
    for (final (x, sure) in [(l.x0, bounds['snapped0'] == true), (l.x1, bounds['snapped1'] == true)]) {
      final paint = Paint()..color = sure ? _ink : attention..strokeWidth = 2 * px;
      final top = l.top(x), bottom = l.bottom(x);
      if (sure) {
        canvas.drawLine(Offset(x, top), Offset(x, bottom), paint);
      } else {
        for (var y = top; y < bottom; y += 6 * px) { canvas.drawLine(Offset(x, y), Offset(x, math.min(y + 3 * px, bottom)), paint); }
      }
    }
  }

  void _ledgers(Canvas canvas, SceneStaff st, double x, int step, Color color) {
    final l = st.lines, bottom = st.bar.bottomStep;
    final h = l.half(x);
    final paint = Paint()..color = color.withValues(alpha: 0.85)..strokeWidth = 1.3 * px;
    for (var s = bottom - 2; s >= step; s -= 2) {
      final y = l.yOf(s, x, bottom);
      canvas.drawLine(Offset(x - 2 * h, y), Offset(x + 2 * h, y), paint);
    }
    for (var s = bottom + 10; s <= step; s += 2) {
      final y = l.yOf(s, x, bottom);
      canvas.drawLine(Offset(x - 2 * h, y), Offset(x + 2 * h, y), paint);
    }
  }

  void _head(Canvas canvas, Offset at, double h, NoteGlyph g, Color color) {
    final whole = g.base >= 4;
    canvas.save();
    canvas.translate(at.dx, at.dy);
    if (!whole) canvas.rotate(-0.35);
    final rect = Rect.fromCenter(center: Offset.zero, width: (whole ? 3.1 : 2.6) * h, height: 1.9 * h);
    canvas.drawOval(rect, g.hollow
      ? (Paint()..color = color..style = PaintingStyle.stroke..strokeWidth = 0.42 * h)
      : (Paint()..color = color));
    canvas.restore();
  }

  void _text(Canvas canvas, String text, Offset rightMiddle, double fontSize, Color color) {
    final tp = TextPainter(text: TextSpan(text: text, style: TextStyle(color: color, fontSize: fontSize, height: 1, fontWeight: FontWeight.w700)),
      textDirection: TextDirection.ltr)..layout();
    tp.paint(canvas, rightMiddle - Offset(tp.width, tp.height / 2));
    tp.dispose();
  }

  bool _stemUp(SceneStaff st, SceneEvent event) {
    final voices = {for (final e in st.events) e.voice};
    if (voices.length > 1) return event.voice == voices.reduce(math.min);
    final steps = [for (final h in event.heads) h.step];
    return steps.isEmpty || (steps.reduce(math.min) + steps.reduce(math.max)) / 2 < st.bar.bottomStep + 4;
  }

  void _notes(Canvas canvas, SceneStaff st) {
    final part = colors[st.staff];
    // Accidentals as engraved: where a line or space changes within the bar.
    final inEffect = <int, int>{};
    final ordered = [...st.events]..sort((a, b) { final c = a.onset.compareTo(b.onset); return c != 0 ? c : a.voice - b.voice; });
    for (final event in ordered) {
      final chosen = selection?.staff == st.staff && selection?.event == event.index;
      final g = noteGlyph(event.grace ? 0.5 : _value(event.duration));
      if (event.rest) {
        final h = st.lines.half(event.x);
        if (chosen) _halo(canvas, Offset(event.x, st.middle(event.x)), h);
        _rest(canvas, st, event.x, g, (chosen ? tint : part).withValues(alpha: event.inferred && !chosen ? 0.55 : 1));
        continue;
      }
      final scale = event.grace ? 0.65 : 1.0;
      for (final head in event.heads) {
        final h = st.lines.half(head.x) * scale;
        final step = head.step;
        final picked = chosen && selection!.pitch == head.pitch;
        final color = picked ? tint : head.suspect ? attention : part;
        if (picked) _halo(canvas, Offset(head.x, head.y), h);
        if (head.suspect && !picked) canvas.drawCircle(Offset(head.x, head.y), 2.2 * h, Paint()..color = attention.withValues(alpha: 0.28));
        _ledgers(canvas, st, head.x, step, color);
        _head(canvas, Offset(head.x, head.y), h, g, color);
        final alter = head.written - pitchAtStep(step, 0);
        if (alter != (inEffect[step] ?? keyAlteration(step % 7, st.bar.fifths))) {
          _text(canvas, switch (alter) { 1 => '♯', -1 => '♭', 2 => '𝄪', -2 => '𝄫', _ => '♮' },
            Offset(head.x - 1.7 * h, head.y), 4.2 * h, color);
        }
        inEffect[step] = alter;
        // A dot on a line moves up into the space.
        final dotY = (step - st.bar.bottomStep).isEven ? head.y - h : head.y;
        for (var d = 0; d < g.dots; d++) { canvas.drawCircle(Offset(head.x + (2.2 + 1.1 * d) * h, dotY), 0.36 * h, Paint()..color = color); }
      }
      if (!g.stem || event.heads.isEmpty) continue;
      final up = _stemUp(st, event);
      final x = event.heads.first.x;
      final h = st.lines.half(x) * scale;
      final ys = [for (final head in event.heads) head.y];
      final low = ys.reduce(math.max), high = ys.reduce(math.min);
      final color = chosen ? tint : part;
      final stemX = up ? x + 1.2 * h : x - 1.2 * h;
      final end = up ? high - 6.6 * h : low + 6.6 * h;
      canvas.drawLine(Offset(stemX, up ? low : high), Offset(stemX, end), Paint()..color = color..strokeWidth = 0.28 * h);
      final turn = up ? 1.0 : -1.0;
      for (var f = 0; f < g.flags; f++) {
        final y = end + turn * f * 1.6 * h;
        canvas.drawPath(Path()..moveTo(stemX, y)..quadraticBezierTo(stemX + 2.2 * h, y + turn * 1.6 * h, stemX + 1.7 * h, y + turn * 3.6 * h),
          Paint()..color = color..style = PaintingStyle.stroke..strokeWidth = 0.45 * h);
      }
    }
  }

  void _halo(Canvas canvas, Offset at, double h) {
    canvas.drawCircle(at, 2.9 * h, Paint()..color = tint.withValues(alpha: 0.20));
    canvas.drawCircle(at, 2.9 * h, Paint()..color = tint..style = PaintingStyle.stroke..strokeWidth = 1.5 * px);
  }

  void _rest(Canvas canvas, SceneStaff st, double x, NoteGlyph g, Color color) {
    final l = st.lines;
    final h = l.half(x), mid = l.line(2, x);
    final fill = Paint()..color = color;
    final stroke = Paint()..color = color..style = PaintingStyle.stroke..strokeWidth = 0.45 * h..strokeJoin = StrokeJoin.round;
    if (g.base >= 4) {
      canvas.drawRect(Rect.fromLTWH(x - 1.3 * h, l.line(1, x), 2.6 * h, h), fill);
    } else if (g.base >= 2) {
      canvas.drawRect(Rect.fromLTWH(x - 1.3 * h, mid - h, 2.6 * h, h), fill);
    } else if (g.base >= 1) {
      canvas.drawPath(Path()..moveTo(x - 0.4 * h, mid - 3 * h)..lineTo(x + 0.8 * h, mid - 1.4 * h)..lineTo(x - 0.4 * h, mid)
        ..lineTo(x + 0.8 * h, mid + 1.5 * h)..quadraticBezierTo(x - 1.4 * h, mid + 1.1 * h, x - 0.1 * h, mid + 3 * h), stroke);
    } else {
      final flags = math.max(1, g.flags);
      canvas.drawLine(Offset(x + 0.8 * h, mid - 2 * h), Offset(x - 0.4 * h, mid + (1.2 + (flags - 1)) * h), stroke);
      for (var f = 0; f < flags; f++) {
        final y = mid - 1.3 * h + f * 1.7 * h;
        canvas.drawCircle(Offset(x - 0.6 * h, y), 0.55 * h, fill);
        canvas.drawLine(Offset(x - 0.6 * h, y + 0.4 * h), Offset(x + 0.6 * h - f * 0.25 * h, y - 0.4 * h), stroke);
      }
    }
    for (var d = 0; d < g.dots; d++) { canvas.drawCircle(Offset(x + (2.1 + 1.1 * d) * h, mid - h), 0.36 * h, fill); }
  }

  void _ties(Canvas canvas, SceneStaff st) {
    void arc(Offset a, Offset b, bool below, double h) {
      final turn = below ? 1.0 : -1.0;
      final from = a.translate(1.2 * h, turn * h), to = b.translate(-1.2 * h, turn * h);
      canvas.drawPath(Path()..moveTo(from.dx, from.dy)
        ..quadraticBezierTo((from.dx + to.dx) / 2, (from.dy + to.dy) / 2 + turn * 2.4 * h, to.dx, to.dy),
        Paint()..color = colors[st.staff]..style = PaintingStyle.stroke..strokeWidth = 0.35 * h..strokeCap = StrokeCap.round);
    }
    for (final event in st.events) {
      if (event.grace || event.rest) continue;
      final end = event.onset + event.duration;
      for (final head in event.heads) {
        final h = st.lines.half(head.x);
        final at = Offset(head.x, head.y);
        final below = _stemUp(st, event);
        if (event.tieStart) {
          DrawnHead? other;
          for (final next in st.events) {
            if (next.grace || !next.tieStop || next.onset != end || next.voice != event.voice) continue;
            other = next.heads.where((b) => next.pitches[b.pitch] == event.pitches[head.pitch]).firstOrNull ?? other;
          }
          if (other != null) {
            arc(at, Offset(other.x, other.y), below, h);
          } else if (end == st.length) {
            arc(at, Offset(st.lines.x1 + 2 * h, head.y), below, h);
          }
        }
        if (event.tieStop && event.onset == BeatFraction.zero) arc(Offset(st.lines.x0 - 2 * h, head.y), at, below, h);
      }
    }
  }

  /// How long the chosen event lasts, along the staff.
  void _span(Canvas canvas, SceneEvent event, Offset anchor) {
    final h = scene.staffOf(selection!.staff)!.lines.half(anchor.dx);
    final end = math.max(anchor.dx + 2 * h, scene.axis.xAt(_value(event.onset + (stretch ?? event.duration))));
    canvas.drawLine(anchor, Offset(end, anchor.dy), Paint()..color = tint.withValues(alpha: stretch == null ? 0.24 : 0.45)
      ..strokeWidth = 2.2 * h..strokeCap = StrokeCap.round);
  }

  void _handle(Canvas canvas, SceneEvent event, Offset anchor) {
    final x = math.max(scene.axis.xAt(_value(event.onset + (stretch ?? event.duration))), anchor.dx + 46 * px);
    final at = Offset(x, anchor.dy + _handleDrop * px);
    canvas.drawLine(Offset(x, anchor.dy), at, Paint()..color = tint.withValues(alpha: 0.7)..strokeWidth = 1.5 * px);
    canvas.drawCircle(at, 11 * px, Paint()..color = Colors.white);
    canvas.drawCircle(at, 11 * px, Paint()..color = tint..style = PaintingStyle.stroke..strokeWidth = 2 * px);
    final arrow = Paint()..color = tint..strokeWidth = 1.6 * px..strokeCap = StrokeCap.round;
    canvas.drawLine(at.translate(-6 * px, 0), at.translate(6 * px, 0), arrow);
    for (final side in [-1.0, 1.0]) {
      final tip = at.translate(side * 6 * px, 0);
      canvas.drawLine(tip, tip.translate(-side * 3 * px, -3 * px), arrow);
      canvas.drawLine(tip, tip.translate(-side * 3 * px, 3 * px), arrow);
    }
  }

  void _ghost(Canvas canvas, SceneStaff st, double x, int step) {
    final h = st.lines.half(x);
    final y = st.lines.yOf(step, x, st.bar.bottomStep);
    _ledgers(canvas, st, x, step, tint);
    canvas.drawOval(Rect.fromCenter(center: Offset(x, y), width: 2.9 * h, height: 2.2 * h), Paint()..color = tint.withValues(alpha: 0.75));
    // Well above the finger, which covers the note itself.
    _floating(canvas, Offset(x, y), 64, spelledName(pitchAtStep(step, st.bar.fifths), st.bar.fifths));
  }

  /// A label [above] logical pixels over [at], or beside it near the top edge.
  void _floating(Canvas canvas, Offset at, double above, String label) {
    final top = visibleTop + 18 * px;
    _badge(canvas, at.dy - above * px >= top ? at.translate(0, -above * px) : Offset(at.dx + 76 * px, math.max(at.dy, top)), label);
  }

  void _badge(Canvas canvas, Offset center, String label) {
    final tp = TextPainter(text: TextSpan(text: label, style: TextStyle(color: Colors.white, fontSize: 16 * px, fontWeight: FontWeight.w700)),
      textDirection: TextDirection.ltr)..layout();
    final bubble = Rect.fromCenter(center: center, width: tp.width + 20 * px, height: tp.height + 12 * px);
    canvas.drawRRect(RRect.fromRectAndRadius(bubble, Radius.circular(10 * px)), Paint()..color = tint);
    tp.paint(canvas, bubble.topLeft + Offset(10 * px, 6 * px));
    tp.dispose();
  }

  @override
  bool shouldRepaint(DirectEditPainter old) => true;
}
