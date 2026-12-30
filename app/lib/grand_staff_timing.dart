/// Grand-staff timing from the positions of the recognised tokens.
///
/// Each piano staff is decoded on its own, so a bar whose notes are shared
/// between the hands (a cross-staff arpeggio, a melody handed over to the
/// other hand) or whose reading lost a note comes back too short, and the
/// rest that fills it is placed at the bar end. The PC version reads such
/// bars with homr's grand-staff cursor; this does the same with the x the
/// decoder attended to: attacks of both hands at about the same x sound
/// together, and the cursor advances to the next pending release
/// (homr_timing.py). Only bars that the independent reading cannot fit are
/// touched, and only when the joint reading fills the bar exactly.
library;

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'omr_symbols.dart';
import 'score_postprocess.dart' show repairVoiceDurations;

class _Group {
  _Group(this.tokens, this.x, this.advance, this.wholeRest);
  final List<OmrSymbol> tokens; // original tokens (graces before it, chord markers)
  final double x;
  final BeatFraction advance;
  final bool wholeRest;
  BeatFraction onset = BeatFraction.zero;
}

class _Bar {
  final raw = <OmrSymbol>[]; // every token of the bar, closing barline included
  final lead = <OmrSymbol>[]; // clef / key / time before the first note
  final groups = <_Group>[];
  final close = <OmrSymbol>[]; // closing barline
  bool alignable = true; // false: mid-bar clef, multi-bar rest, missing x ...
  BeatFraction get sum => groups.fold(BeatFraction.zero, (a, g) => a + g.advance);
}

const _chordMarker = OmrSymbol(rhythm: 'chord', pitch: '.', lift: '.', position: '.', articulation: '.', slur: '.');

// The same bar ends as OmrStaffAssembler and omr-placement.js.
bool _isBarline(OmrSymbol s) => s.rhythm == 'barline' || s.rhythm == 'doublebarline' ||
    s.rhythm == 'bolddoublebarline' || s.rhythm.startsWith('repeat');
final _multiRest = RegExp(r'_\d+m$');

List<OmrSymbol> _withMarkers(List<OmrSymbol> group) => [
  for (var i = 0; i < group.length; i++) ...[
    if (i > 0) _chordMarker,
    group[i],
  ],
];

/// Where the notes of one chord are printed (and whether the image confirmed
/// it): the snapped noteheads, else the decoder's attention x, which can be off
/// by far more than a note's width.
(double?, bool) _chordX(Iterable<OmrSymbol> notes) {
  final printed = [for (final s in notes) if (s.place != null && s.place!.snapped) s.place!.x];
  final xs = printed.isNotEmpty ? printed : [for (final s in notes) if (s.x != null) s.x!];
  return (xs.isEmpty ? null : xs.reduce((a, b) => a + b) / xs.length, printed.isNotEmpty);
}

/// Tokens of one staff split at barlines.
List<_Bar> _bars(List<OmrSymbol> symbols) {
  final bars = <_Bar>[];
  var bar = _Bar();
  var graces = <OmrSymbol>[];
  for (final group in groupOmrChords(symbols)) {
    final tokens = _withMarkers(group);
    bar.raw.addAll(tokens);
    if (_isBarline(group.first)) {
      if (graces.isNotEmpty) bar.alignable = false;
      bar.close.addAll(tokens);
      bars.add(bar);
      bar = _Bar();
      graces = [];
      continue;
    }
    final timed = group.where((s) => s.isTimed).toList();
    if (timed.isEmpty) {
      if (bar.groups.isNotEmpty || graces.isNotEmpty) bar.alignable = false;
      bar.lead.addAll(tokens);
      continue;
    }
    if (group.length != timed.length || timed.any((s) => _multiRest.hasMatch(s.rhythm))) {
      bar.alignable = false;
      continue;
    }
    if (timed.every((s) => s.isGrace)) { graces.addAll(tokens); continue; }
    final (x, _) = _chordX(timed.where((s) => !s.isGrace));
    final advance = chordAdvance(group);
    if (x == null || advance <= BeatFraction.zero) { bar.alignable = false; continue; }
    final wholeRest = timed.length == 1 && timed.first.rhythm == 'rest_1';
    bar.groups.add(_Group([...graces, ...tokens], x, advance, wholeRest));
    graces = [];
  }
  if (graces.isNotEmpty) bar.alignable = false;
  if (bar.raw.isNotEmpty) bars.add(bar);
  return bars;
}

/// homr's grand-staff cursor over both hands' groups merged by x.
/// Returns false when a hand overruns [length] or no hand fills the bar.
bool _jointTiming(List<List<_Group>> hands, BeatFraction length, double tolerance) {
  // Attention x is noisy; keep each hand in reading order.
  final xs = <List<double>>[];
  for (final hand in hands) {
    var last = double.negativeInfinity;
    xs.add([for (final g in hand) last = g.x > last ? g.x : last]);
  }
  final next = List.filled(hands.length, 0);
  final ends = List.filled(hands.length, BeatFraction.zero);
  BeatFraction? previous;
  while (true) {
    var first = -1;
    for (var h = 0; h < hands.length; h++) {
      if (next[h] < hands[h].length && (first < 0 || xs[h][next[h]] < xs[first][next[first]])) first = h;
    }
    if (first < 0) break;
    final x0 = xs[first][next[first]];
    final column = [for (var h = 0; h < hands.length; h++)
      if (next[h] < hands[h].length && xs[h][next[h]] - x0 <= tolerance) h];
    var t = BeatFraction.zero;
    if (previous != null) {
      // Advance to the next release after the previous attack.
      BeatFraction? release;
      for (final e in ends) {
        if (e > previous && (release == null || e < release)) release = e;
      }
      t = release ?? previous;
    }
    for (final h in column) { t = BeatFraction.max(t, ends[h]); }
    for (final h in column) {
      final g = hands[h][next[h]++];
      g.onset = t;
      ends[h] = t + g.advance;
      if (ends[h] > length) return false;
    }
    previous = t;
  }
  return ends.any((e) => e == length);
}

/// The model's plain rest values in 1/24 beats, longest first.
const _restValues = [(96, 'rest_1'), (48, 'rest_2'), (24, 'rest_4'), (16, 'rest_6'), (12, 'rest_8'),
  (8, 'rest_12'), (6, 'rest_16'), (4, 'rest_24'), (3, 'rest_32'), (2, 'rest_48')];

/// The fewest rests filling [gap] exactly, longest first, or null. A binary
/// gap is filled with binary values only; others may mix in triplet values.
List<OmrSymbol>? _rests(BeatFraction gap) {
  if (gap < BeatFraction.zero || 24 % gap.denominator != 0) return null;
  final units = gap.numerator * (24 ~/ gap.denominator);
  final values = [for (final v in _restValues) if (units % 3 != 0 || v.$1 % 3 == 0) v];
  final count = List.filled(units + 1, units + 1), choice = List.filled(units + 1, 0);
  count[0] = 0;
  for (var u = 1; u <= units; u++) {
    for (var i = 0; i < values.length; i++) {
      final v = values[i].$1;
      if (v <= u && count[u - v] + 1 < count[u]) {
        count[u] = count[u - v] + 1;
        choice[u] = i;
      }
    }
  }
  if (count[units] > units) return null;
  final picked = <int>[];
  for (var u = units; u > 0; u -= values[choice[u]].$1) { picked.add(choice[u]); }
  picked.sort();
  return [for (final i in picked) _restToken(values[i].$2)];
}

@visibleForTesting
List<OmrSymbol>? restsFilling(BeatFraction gap) => _rests(gap);

/// The bar re-timed: rests fill the gaps before groups that start later.
List<OmrSymbol>? _emitTimed(_Bar bar, List<_Group> groups) {
  final out = <OmrSymbol>[...bar.lead];
  var cursor = BeatFraction.zero;
  for (final g in groups) {
    if (g.onset > cursor) {
      final rests = _rests(g.onset - cursor);
      if (rests == null) return null;
      out.addAll(rests);
    }
    out.addAll(g.tokens);
    cursor = g.onset + g.advance;
  }
  out.addAll(bar.close);
  return out;
}

List<double> _monotoneX(List<_Group> groups) {
  var last = double.negativeInfinity;
  return [for (final g in groups) last = g.x > last ? g.x : last];
}

/// Onsets of [broken]'s groups read off the x positions of [anchor], a hand
/// that fills the bar on its own: an attack at about an anchor's x shares
/// its onset, others are interpolated between the anchors and rounded to
/// the bar's finest note value. Onsets may overlap (a second voice under a
/// long note). False when the result does not stay inside the bar.
bool _interpolatedTiming(List<_Group> anchor, List<_Group> broken, BeatFraction length, double tolerance) {
  if (anchor.length < 2) return false;
  final ax = _monotoneX(anchor);
  final at = <BeatFraction>[];
  var t = BeatFraction.zero;
  for (final g in anchor) { at.add(t); g.onset = t; t = t + g.advance; }
  final span = ax.last - ax.first;
  final beats = (at.last - at.first);
  if (span <= 0 || beats <= BeatFraction.zero) return false;
  final pxPerBeat = span / (beats.numerator / beats.denominator);
  var step = [...anchor, ...broken].map((g) => g.advance).reduce(BeatFraction.min);
  if (step > BeatFraction(1, 2)) step = BeatFraction(1, 2);
  double value(BeatFraction f) => f.numerator / f.denominator;
  BeatFraction snap(double beat) {
    final n = (beat / value(step)).round();
    return step * BeatFraction.of(n < 0 ? 0 : n);
  }
  final bx = _monotoneX(broken);
  BeatFraction? previous;
  double? previousX;
  for (var i = 0; i < broken.length; i++) {
    final x = bx[i];
    BeatFraction onset;
    var nearest = 0;
    for (var j = 1; j < ax.length; j++) {
      if ((ax[j] - x).abs() < (ax[nearest] - x).abs()) nearest = j;
    }
    if ((ax[nearest] - x).abs() <= tolerance) {
      onset = at[nearest];
    } else {
      double beat;
      if (x <= ax.first) {
        beat = value(at.first) - (ax.first - x) / pxPerBeat;
      } else if (x >= ax.last) {
        beat = value(at.last) + (x - ax.last) / pxPerBeat;
      } else {
        var j = 0;
        while (ax[j + 1] < x) { j++; }
        final f = (x - ax[j]) / (ax[j + 1] - ax[j]);
        beat = value(at[j]) + f * (value(at[j + 1]) - value(at[j]));
      }
      onset = snap(beat);
    }
    if (previous != null) {
      // Reading order: never earlier than the previous attack, and a later
      // attack at a clearly different x does not share its onset.
      if (onset < previous) onset = previous;
      if (onset == previous && x - previousX! > tolerance) onset = previous + step;
    }
    if (onset + broken[i].advance > length) return false;
    broken[i].onset = onset;
    previous = onset;
    previousX = x;
  }
  return true;
}

OmrSymbol _restToken(String rhythm, {bool spacer = false}) => OmrSymbol(rhythm: rhythm, pitch: '_', lift: '_',
  position: 'upper', articulation: spacer ? spacerArticulation : '_', slur: '_');

/// Single (possibly dotted) rest token of exactly [d] beats, or null.
String? _restRhythm(BeatFraction d) {
  for (final base in [1, 2, 4, 8, 16, 32, 6, 12, 24]) {
    for (final dots in ['', '.', '..']) {
      final rhythm = 'rest_$base$dots';
      if (_restToken(rhythm).duration == d) return rhythm;
    }
  }
  return null;
}

/// The bar with groups that may overlap: groups starting together become one
/// chord, and a spacer rest makes a chord advance only to the next onset.
List<OmrSymbol>? _emitColumns(_Bar bar, List<_Group> groups, BeatFraction length) {
  final out = <OmrSymbol>[...bar.lead];
  final onsets = groups.map((g) => g.onset).toSet().toList()..sort();
  var cursor = BeatFraction.zero;
  for (var c = 0; c < onsets.length; c++) {
    final t = onsets[c];
    if (t > cursor) {
      final rests = _rests(t - cursor);
      if (rests == null) return null;
      out.addAll(rests);
    }
    final column = groups.where((g) => g.onset == t).toList();
    final next = c + 1 < onsets.length ? onsets[c + 1] : null;
    final shortest = column.map((g) => g.advance).reduce(BeatFraction.min);
    // A mid-bar clef cannot sit inside a chord: print it before the column.
    for (final g in column.skip(1)) { out.addAll(g.tokens.takeWhile((s) => !s.isTimed)); }
    for (var i = 0; i < column.length; i++) {
      final tokens = i == 0 ? column[i].tokens : column[i].tokens.skipWhile((s) => !s.isTimed).toList();
      // Graces of a later group would split the chord.
      if (i > 0) {
        if (tokens.first.isGrace) return null;
        out.add(_chordMarker);
      }
      out.addAll(tokens);
    }
    var advance = shortest;
    if (next != null && shortest > next - t) {
      final spacer = _restRhythm(next - t);
      if (spacer == null) return null;
      out..add(_chordMarker)..add(_restToken(spacer, spacer: true));
      advance = next - t;
    }
    cursor = t + advance;
  }
  if (cursor > length) return null;
  out.addAll(bar.close);
  return out;
}

/// Diagnostics hook (evaluation only): receives why a bar was left alone.
void Function(String reason)? grandStaffDebug;

class GrandStaffTiming {
  GrandStaffTiming(this.right, this.left, this.changedBars);
  final List<OmrSymbol> right, left;
  final List<int> changedBars;
}

/// Re-times the bars of a grand staff ([right], [left] upper-position token
/// lists) whose hands do not fill [barLengths] (null = unknown, left alone).
/// [tolerance] is the x distance (pixels) within which attacks of the two
/// hands count as simultaneous. Returns null when nothing changed.
GrandStaffTiming? alignGrandStaff(List<OmrSymbol> right, List<OmrSymbol> left,
    List<BeatFraction?> barLengths, double tolerance) {
  final List<_Bar> rb, lb;
  try {
    rb = _bars(right); lb = _bars(left);
  } on FormatException {
    return null;
  }
  if (rb.length != lb.length) return null;
  final changed = <int>[];
  final outR = <OmrSymbol>[], outL = <OmrSymbol>[];
  for (var k = 0; k < rb.length; k++) {
    final r = rb[k], l = lb[k];
    final length = k < barLengths.length ? barLengths[k] : null;
    List<OmrSymbol>? newR, newL;
    final broken = length != null && (r.sum != length || l.sum != length);
    if (broken && !(r.alignable && l.alignable && r.groups.isNotEmpty && l.groups.isNotEmpty)) {
      grandStaffDebug?.call('not alignable');
    }
    var why = 'joint overrun/unfilled';
    if (broken && r.alignable && l.alignable && r.groups.isNotEmpty && l.groups.isNotEmpty) {
      // A bar that cannot be re-timed is kept as read.
      try {
        // A whole-bar rest next to notes of the same hand is a misreading.
        for (final dropRests in [false, true]) {
          List<_Group> keep(_Bar b) => dropRests && b.groups.length > 1 ? b.groups.where((g) => !g.wholeRest).toList() : b.groups;
          final hands = [keep(r), keep(l)];
          if (dropRests && hands[0].length == r.groups.length && hands[1].length == l.groups.length) continue;
          if (!_jointTiming(hands, length, tolerance)) continue;
          // A hand that already filled the bar on its own keeps its timing.
          bool keepsOwnTiming(_Bar b, List<_Group> g) {
            if (b.sum != length) return true;
            if (g.length != b.groups.length) return false;
            var t = BeatFraction.zero;
            for (final x in g) {
              if (x.onset != t) return false;
              t = t + x.advance;
            }
            return true;
          }
          if (!keepsOwnTiming(r, hands[0]) || !keepsOwnTiming(l, hands[1])) { why = 'moves a fitting hand'; continue; }
          newR = _emitTimed(r, hands[0]);
          newL = _emitTimed(l, hands[1]);
          if (newR != null && newL != null) break;
          newR = newL = null;
        }
        // One hand fits and the other overruns it (a second voice read
        // serially): place the overrunning hand's attacks by x against it.
        final rightFits = r.sum == length;
        final anchor = rightFits ? r : l, other = rightFits ? l : r;
        if (newR == null && (r.sum == length) != (l.sum == length) && other.sum > length) {
          if (_interpolatedTiming(anchor.groups, other.groups, length, tolerance)) {
            final emitted = _emitColumns(other, other.groups, length);
            if (emitted != null) {
              newR = rightFits ? [...r.raw] : emitted;
              newL = rightFits ? emitted : [...l.raw];
            } else {
              why = 'interpolation not representable';
            }
          } else {
            why = 'interpolation overruns';
          }
        }
      } on FormatException {
        newR = newL = null;
      } on ArgumentError {
        newR = newL = null;
      }
    }
    if (broken && (newR == null || newL == null) && r.alignable && l.alignable && r.groups.isNotEmpty && l.groups.isNotEmpty) {
      String g(_Bar b) => b.groups.map((x) => '${x.tokens.where((t) => t.isTimed).map((t) => t.rhythm.replaceAll('note_', '').replaceAll('rest_', 'r')).join('+')}@${x.x.round()}').join(' ');
      grandStaffDebug?.call('$why R=${r.sum} L=${l.sum} len=$length\n   R: ${g(r)}\n   L: ${g(l)}');
    }
    if (newR != null && newL != null) {
      grandStaffDebug?.call('changed');
      outR.addAll(newR); outL.addAll(newL);
      changed.add(k);
    } else {
      outR.addAll(r.raw); outL.addAll(l.raw);
    }
  }
  return changed.isEmpty ? null : GrandStaffTiming(outR, outL, changed);
}

/// Cursor advance summed per bar (null for bars with multi-bar rests).
List<BeatFraction?> barSums(List<OmrSymbol> symbols) {
  final out = <BeatFraction?>[];
  var sum = BeatFraction.zero;
  var multi = false;
  var open = false;
  for (final group in groupOmrChords(symbols)) {
    if (_isBarline(group.first)) {
      out.add(multi ? null : sum);
      sum = BeatFraction.zero; multi = false; open = false;
      continue;
    }
    open = true;
    if (group.any((s) => s.isTimed && _multiRest.hasMatch(s.rhythm))) { multi = true; continue; }
    if (group.any((s) => s.isTimed)) sum = sum + chordAdvance(group);
  }
  if (open) out.add(multi ? null : sum);
  return out;
}

// ---------------------------------------------------------- anchored timing
//
// A piano bar that still does not fill its length is placed against where the
// other staves of the system print their beats: every staff that fills the bar
// on its own contributes (notehead x, onset) pairs, and the broken hand's
// onsets are the ones that best explain where its notes are printed.

/// Solver costs. Distances are in staff spaces.
const _wPrinted = 1.6, _wAttention = 0.15, _distanceCap = 4.0;
const _cRest = 0.3, _cGap = 0.8, _cChord = 1.0, _cOverlap = 1.5, _cBack = 2.5, _cClip = 0.7;
const _repairMargin = 0.3, _minAnchors = 2;
/// Candidate onsets of one bar; only pathological input has more.
const _maxGrid = 384;

class _AGroup {
  _AGroup(this.tokens, this.x, this.snapped, this.advance, this.length, this.restBefore);
  final List<OmrSymbol> tokens;
  final double? x;
  final bool snapped;
  /// [advance]: cursor advance of the chord as read, rests and spacers
  /// included (chordAdvance, as OmrStaffAssembler). [length]: that of its
  /// notes alone, which are what is written back.
  final BeatFraction advance, length, restBefore;
  BeatFraction onset = BeatFraction.zero;
}

class _ABar {
  final raw = <OmrSymbol>[];
  final lead = <OmrSymbol>[];
  final groups = <_AGroup>[];
  /// Every timed step in reading order: group index (-1 for a rest), advance, chord.
  final steps = <(int, BeatFraction, bool)>[];
  final close = <OmrSymbol>[];
  BeatFraction sum = BeatFraction.zero, trailingRest = BeatFraction.zero;
  double? endX;
  bool alignable = true, loneRest = false, multi = false;
}

List<_ABar> _anchorBars(List<OmrSymbol> symbols) {
  final bars = <_ABar>[];
  var bar = _ABar();
  var prefix = <OmrSymbol>[]; // graces and mid-bar clefs before the next note
  var rest = BeatFraction.zero;
  var timedGroups = 0, wholeRests = 0;
  void finish() {
    bar.trailingRest = rest;
    bar.loneRest = timedGroups == 1 && wholeRests == 1;
    if (prefix.isNotEmpty) {
      // A clef after the last note belongs before the barline.
      if (prefix.any((s) => s.isTimed)) bar.alignable = false;
      bar.close.insertAll(0, prefix);
    }
    bars.add(bar);
    bar = _ABar();
    prefix = [];
    rest = BeatFraction.zero;
    timedGroups = 0;
    wholeRests = 0;
  }
  for (final group in groupOmrChords(symbols)) {
    final tokens = _withMarkers(group);
    bar.raw.addAll(tokens);
    if (_isBarline(group.first)) {
      final place = group.first.place;
      bar.endX = place != null && place.snapped ? place.x : null;
      bar.close.addAll(tokens);
      finish();
      continue;
    }
    final timed = group.where((s) => s.isTimed).toList();
    if (timed.isEmpty) {
      (timedGroups == 0 && prefix.isEmpty ? bar.lead : prefix).addAll(tokens);
      continue;
    }
    if (timed.any((s) => _multiRest.hasMatch(s.rhythm))) {
      bar.multi = true;
      bar.alignable = false;
      continue;
    }
    if (timed.every((s) => s.isGrace)) {
      prefix.addAll(tokens);
      continue;
    }
    timedGroups++;
    final advance = chordAdvance(group);
    bar.sum = bar.sum + advance;
    final notes = [for (final s in timed) if (!s.isGrace && !s.rhythm.startsWith('rest_')) s];
    if (notes.isEmpty) {
      if (timed.any((s) => s.rhythm == 'rest_1')) wholeRests++;
      rest = rest + advance;
      bar.steps.add((-1, advance, false));
      continue;
    }
    if (advance <= BeatFraction.zero) {
      bar.alignable = false;
      continue;
    }
    final (x, snapped) = _chordX(notes);
    // Rests inside a chord only move the cursor; the notes are re-timed.
    final kept = _withMarkers([for (final s in group) if (s.isGrace || !s.rhythm.startsWith('rest_')) s]);
    bar.groups.add(_AGroup([...prefix, ...kept], x, snapped, advance, chordAdvance(notes), rest));
    bar.steps.add((bar.groups.length - 1, advance, notes.length > 1));
    prefix = [];
    rest = BeatFraction.zero;
  }
  if (bar.raw.isNotEmpty) finish();
  return bars;
}

double _value(BeatFraction f) => f.numerator / f.denominator;

/// Beat -> x of one system bar.
class _BeatMap {
  _BeatMap(this.beats, this.xs, this.anchors);
  final List<double> beats, xs;
  final List<BeatFraction> anchors;
  double at(double beat) {
    var i = 0;
    while (i < beats.length - 2 && beats[i + 1] < beat) { i++; }
    final f = (beat - beats[i]) / (beats[i + 1] - beats[i]);
    return xs[i] + f * (xs[i + 1] - xs[i]);
  }
}

double _middle(List<double> v) {
  final s = [...v]..sort();
  return s.length.isOdd ? s[s.length ~/ 2] : (s[s.length ~/ 2 - 1] + s[s.length ~/ 2]) / 2;
}

_BeatMap? _beatMap(List<_ABar> others, _ABar broken, BeatFraction length, double space) {
  final byOnset = <BeatFraction, List<double>>{};
  for (final bar in others) {
    var t = BeatFraction.zero;
    for (final g in bar.groups) {
      t = t + g.restBefore;
      if (g.snapped && t < length) (byOnset[t] ??= []).add(g.x!);
      t = t + g.advance;
    }
  }
  var points = [for (final o in byOnset.keys.toList()..sort()) (o, _middle(byOnset[o]!))];
  if (points.length < _minAnchors) return null;
  // Longest increasing run of x: a mis-snapped head must not bend the map.
  final run = List.filled(points.length, 1), from = List.filled(points.length, -1);
  var last = 0;
  for (var i = 0; i < points.length; i++) {
    for (var j = 0; j < i; j++) {
      if (points[j].$2 < points[i].$2 - 0.3 * space && run[j] + 1 > run[i]) {
        run[i] = run[j] + 1;
        from[i] = j;
      }
    }
    if (run[i] > run[last]) last = i;
  }
  points = [for (var i = last; i >= 0; i = from[i]) points[i]].reversed.toList();
  if (points.length < _minAnchors) return null;
  var endX = broken.endX;
  for (final bar in others) { endX ??= bar.endX; }
  if (endX == null || endX <= points.last.$2) return null;
  final anchors = [for (final p in points) p.$1];
  final beats = [for (final p in points) _value(p.$1), _value(length)];
  final xs = [for (final p in points) p.$2, endX];
  if (beats.first > 0) {
    final x0 = xs[0] - beats[0] * (xs[1] - xs[0]) / (beats[1] - beats[0]);
    beats.insert(0, 0);
    xs.insert(0, x0);
  }
  return _BeatMap(beats, xs, anchors);
}

/// Dynamic programme over a beat grid: each group's onset is scored by its
/// distance from where it is printed and by how far it departs from the serial
/// reading (rest inserted, shared onset, overlap, restart).
bool _solve(_ABar bar, _BeatMap map, BeatFraction length, double space) {
  // Candidate onsets: where the anchors have a beat, and multiples of the
  // broken bar's own values. Other staves' subdivisions would only swell it.
  final grid = <BeatFraction>{BeatFraction.zero, ...map.anchors};
  final steps = <BeatFraction>{BeatFraction(1, 2),
    for (final g in bar.groups) ...[g.advance, g.length, g.restBefore]};
  for (final step in steps) {
    if (step <= BeatFraction.zero || step > BeatFraction.of(1)) continue;
    for (var t = BeatFraction.zero; t < length && grid.length <= _maxGrid; t = t + step) { grid.add(t); }
  }
  final ts = grid.where((t) => t < length).toList()..sort();
  if (ts.length > _maxGrid) return false;
  double printed(_AGroup g, BeatFraction t) {
    if (g.x == null) return 0;
    final d = (g.x! - map.at(_value(t))).abs() / space;
    return (g.snapped ? _wPrinted : _wAttention) * (d > _distanceCap ? _distanceCap : d);
  }
  final n = bar.groups.length, m = ts.length;
  final cost = List.generate(n, (_) => List.filled(m, double.infinity));
  final from = List.generate(n, (_) => List.filled(m, -1));
  final first = bar.groups.first;
  for (var a = 0; a < m; a++) {
    final move = ts[a] == first.restBefore ? 0.0 : ts[a] == BeatFraction.zero ? _cRest : _cGap;
    cost[0][a] = printed(first, ts[a]) + move + (ts[a] + first.length > length ? _cClip : 0);
  }
  for (var i = 1; i < n; i++) {
    final previous = bar.groups[i - 1], g = bar.groups[i];
    final ends = [for (final t in ts) t + previous.advance];
    final serial = [for (final end in ends) end + g.restBefore];
    for (var a = 0; a < m; a++) {
      final t = ts[a];
      final own = printed(g, t) + (t + g.length > length ? _cClip : 0);
      for (var p = 0; p < m; p++) {
        final end = ends[p];
        final double move;
        if (t == serial[p]) {
          move = 0;
        } else if (t == end) {
          move = _cRest;
        } else if (t > end) {
          move = _cGap;
        } else if (t == ts[p]) {
          move = _cChord;
        } else if (t > ts[p]) {
          move = _cOverlap;
        } else {
          move = _cBack;
        }
        final c = cost[i - 1][p] + move + own;
        if (c < cost[i][a]) {
          cost[i][a] = c;
          from[i][a] = p;
        }
      }
    }
  }
  var best = 0;
  var bestCost = double.infinity;
  for (var a = 0; a < m; a++) {
    final end = ts[a] + bar.groups.last.length + bar.trailingRest;
    final c = cost[n - 1][a] + (end < length ? _cRest : 0);
    if (c < bestCost) {
      bestCost = c;
      best = a;
    }
  }
  for (var i = n - 1, a = best; i >= 0; a = from[i][a], i--) { bar.groups[i].onset = ts[a]; }
  return true;
}

/// Mean distance (staff spaces) between where the groups are printed and where
/// [onsets] would put them.
double _printedError(_ABar bar, _BeatMap map, List<BeatFraction> onsets, double space) {
  var sum = 0.0, weight = 0.0;
  for (var i = 0; i < bar.groups.length; i++) {
    final g = bar.groups[i];
    if (g.x == null) continue;
    final w = g.snapped ? 1.0 : 0.25;
    final d = (g.x! - map.at(_value(onsets[i]))).abs() / space;
    sum += w * (d > _distanceCap ? _distanceCap : d);
    weight += w;
  }
  return weight == 0 ? 0 : sum / weight;
}

/// Onsets the later rhythm repair would give this bar's serial reading.
List<BeatFraction>? _repairedOnsets(_ABar bar, BeatFraction length) {
  final plan = repairVoiceDurations([for (final s in bar.steps) s.$2], length,
      isChord: [for (final s in bar.steps) s.$3]);
  if (plan == null) return null;
  final onsets = List.filled(bar.groups.length, BeatFraction.zero);
  var t = BeatFraction.zero;
  for (var i = 0; i < bar.steps.length; i++) {
    if (bar.steps[i].$1 >= 0) onsets[bar.steps[i].$1] = t;
    t = t + plan.durations[i];
  }
  return onsets;
}

String? _noteRhythm(BeatFraction d) {
  for (final dots in ['', '.', '..']) {
    for (final base in [1, 2, 4, 8, 16, 32, 6, 12, 24]) {
      final r = 'note_$base$dots';
      if (OmrSymbol(rhythm: r, pitch: 'C4', lift: '_', position: 'upper', articulation: '_', slur: '_').duration == d) return r;
    }
  }
  return null;
}

/// The bar with its solved onsets; notes reaching past the barline are shortened.
List<OmrSymbol>? _emitAnchored(_ABar bar, BeatFraction length) {
  final groups = <_Group>[];
  for (final g in bar.groups) {
    final room = length - g.onset;
    final tokens = <OmrSymbol>[];
    for (final s in g.tokens) {
      if (s.isTimed && !s.isGrace && s.duration > room) {
        final rhythm = _noteRhythm(room);
        if (rhythm == null) return null;
        tokens.add(OmrSymbol(rhythm: rhythm, pitch: s.pitch, lift: s.lift, position: s.position,
            articulation: s.articulation, slur: s.slur, x: s.x, place: s.place));
      } else {
        tokens.add(s);
      }
    }
    final advance = chordAdvance([for (final s in tokens) if (s.isTimed && !s.isGrace) s]);
    groups.add(_Group(tokens, g.x ?? 0, advance, false)..onset = g.onset);
  }
  return _emitColumns(_Bar()..lead.addAll(bar.lead)..close.addAll(bar.close), groups, length);
}

class AnchoredStaves {
  AnchoredStaves(this.staves, this.barsByStaff);
  final List<List<OmrSymbol>> staves;
  /// Re-timed bars of each changed staff.
  final Map<int, List<int>> barsByStaff;
  List<int> get changedBars => {for (final bars in barsByStaff.values) ...bars}.toList()..sort();
}

BeatFraction? _agreed(List<BeatFraction> values, int minCount) {
  final counts = <BeatFraction, int>{};
  for (final v in values) {
    if (v > BeatFraction.zero) counts[v] = (counts[v] ?? 0) + 1;
  }
  if (counts.isEmpty) return null;
  final best = counts.entries.reduce((a, b) => b.value > a.value ? b : a);
  if (counts.values.where((c) => c == best.value).length > 1) return null;
  return best.value >= minCount ? best.key : null;
}

bool _plausibleLength(BeatFraction length) =>
    length.denominator <= 2 && _value(length) >= 1 && _value(length) <= 8;

/// Length of system bar [k] of [n]: the choir's agreeing sums, else any two
/// staves' (a lone whole rest says nothing).
BeatFraction? _barLength(List<List<_ABar>> all, List<int> piano, List<int> others, int k, int n) {
  BeatFraction? sum(int i) {
    if (all[i].length != n) return null;
    final bar = all[i][k];
    return bar.loneRest || bar.multi ? null : bar.sum;
  }
  final voices = [for (final i in others) if (sum(i) != null) sum(i)!];
  // In a small ensemble nothing outvotes one misread voice: two hands filling
  // the same plausible bar are trusted unless two voices agree against them.
  if (others.length < 3 && piano.length == 2 && _agreed(voices, 2) == null) {
    final right = sum(piano[0]);
    if (right != null && right == sum(piano[1]) && _plausibleLength(right)) return right;
  }
  return _agreed(voices, others.length >= 3 ? 2 : 1) ??
      _agreed([for (var i = 0; i < all.length; i++) if (sum(i) != null) sum(i)!], 2);
}

/// Whether two of the [voices] agree on the length of at least half of a
/// system's [n] bars. Garbled ones (handwriting, a wrong clef) would move
/// piano bars that were read well.
bool _voicesReliable(List<List<_ABar>> all, List<int> voices, int n) {
  var agreed = 0;
  for (var k = 0; k < n; k++) {
    final sums = [for (final i in voices)
      if (all[i].length == n && !all[i][k].loneRest && !all[i][k].multi) all[i][k].sum];
    if (_agreed(sums, 2) != null) agreed++;
  }
  return agreed * 2 >= n;
}

/// Bar [k] of staff [p] placed against the other staves, or null to keep it.
List<OmrSymbol>? _retimed(List<List<_ABar>> all, int p, int k, BeatFraction length, double space) {
  final bar = all[p][k];
  if (!_plausibleLength(length) || bar.sum == length || bar.loneRest || !bar.alignable || bar.groups.isEmpty) {
    return null;
  }
  final full = [for (var i = 0; i < all.length; i++)
    if (i != p && all[i].length == all[p].length && all[i][k].sum == length && !all[i][k].loneRest && all[i][k].alignable)
      all[i][k]];
  final map = _beatMap(full, bar, length, space);
  if (map == null || !_solve(bar, map, length, space)) return null;
  // Keep the serial reading for the rhythm repair when it explains the print as well.
  final repaired = _repairedOnsets(bar, length);
  if (repaired != null && _printedError(bar, map, repaired, space) <=
      _printedError(bar, map, [for (final g in bar.groups) g.onset], space) + _repairMargin) {
    return null;
  }
  final emitted = _emitAnchored(bar, length);
  // Print spacing is not proportional to time: two anchors give only a
  // straight line, too coarse to say that a triplet value is missing.
  if (emitted != null && map.anchors.length < 3 && emitted.any((s) => s.rhythm.startsWith('rest_') &&
      s.articulation != spacerArticulation && s.duration.denominator % 3 == 0)) {
    return null;
  }
  return emitted;
}

/// Re-times the broken bars of the [piano] staves. [staves]: upper tokens of
/// every staff of one system; [space]: staff space in pixels. Staves that are
/// not changed are returned as the same list.
AnchoredStaves alignToAnchors(List<List<OmrSymbol>> staves, List<int> piano, double space) {
  final out = [...staves];
  final changed = <int, List<int>>{};
  // A staff that cannot be split into bars neither anchors nor moves.
  final read = <List<_ABar>>[];
  for (final s in staves) {
    try {
      read.add(_anchorBars(s));
    } on FormatException {
      read.add(const []);
    } on ArgumentError {
      read.add(const []);
    }
  }
  final voices = [for (var i = 0; i < staves.length; i++) if (!piano.contains(i) && read[i].isNotEmpty) i];
  for (final p in piano) {
    final n = read[p].length;
    // Unreliable voices count as unreadable: only the other hand is an anchor.
    final all = voices.length < 2 || _voicesReliable(read, voices, n) ? read
        : [for (var i = 0; i < read.length; i++) piano.contains(i) ? read[i] : const <_ABar>[]];
    final others = [for (var i = 0; i < staves.length; i++) if (!piano.contains(i) && all[i].length == n) i];
    final lengths = [for (var k = 0; k < n; k++) _barLength(all, piano, others, k, n)];
    final common = _agreed([for (final l in lengths) if (l != null) l], 1);
    final emitted = <OmrSymbol>[];
    final bars = <int>[];
    for (var k = 0; k < n; k++) {
      final length = lengths[k] ?? common;
      List<OmrSymbol>? fixed;
      try {
        if (length != null) fixed = _retimed(all, p, k, length, space);
      } on FormatException {
        fixed = null;
      } on ArgumentError {
        fixed = null;
      }
      if (fixed != null) bars.add(k);
      emitted.addAll(fixed ?? all[p][k].raw);
    }
    if (bars.isNotEmpty) {
      out[p] = emitted;
      changed[p] = bars;
    }
  }
  return AnchoredStaves(out, changed);
}
