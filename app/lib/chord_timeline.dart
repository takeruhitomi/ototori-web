import 'chord_detect.dart';
import 'just_intonation.dart';
import 'playback_timeline.dart';

/// Chord names along the performance, for display only (tuning decisions stay
/// in [JustIntonationPlan]). Each slice between note boundaries is named by
/// tonal's chord detection from its pitch classes over its lowest note.
class ChordTimeline {
  ChordTimeline._(this._starts, this._ends, this._masks, this._bass);
  final List<double> _starts, _ends;
  final List<int> _masks, _bass;

  /// Sung parts only by default, like the tuning; [include] can widen it
  /// (e.g. to the piano) to compare.
  factory ChordTimeline.build(List<PlaybackNote> notes, {bool Function(PlaybackNote)? include}) {
    final take = include ?? JustIntonationPlan.participates;
    final chosen = [for (final n in notes) if (take(n) && n.duration > 0) n];
    int key(double beat) => (beat * 1e6).round();
    final bounds = {for (final n in chosen) ...[key(n.start), key(n.start + n.duration)]}.toList()..sort();
    int lower(int k) {
      var lo = 0, hi = bounds.length;
      while (lo < hi) { final mid = (lo + hi) >> 1; if (bounds[mid] < k) { lo = mid + 1; } else { hi = mid; } }
      return lo;
    }
    final count = bounds.isEmpty ? 0 : bounds.length - 1;
    final masks = List<int>.filled(count, 0);
    final bass = List<int>.filled(count, 1 << 30);
    for (final n in chosen) {
      for (var s = lower(key(n.start)); s < lower(key(n.start + n.duration)); s++) {
        masks[s] |= 1 << (n.pitch % 12);
        if (n.pitch < bass[s]) bass[s] = n.pitch;
      }
    }
    return ChordTimeline._([for (var s = 0; s < count; s++) bounds[s] / 1e6],
      [for (var s = 0; s < count; s++) bounds[s + 1] / 1e6], masks, bass);
  }

  int get length => _starts.length;
  double startOf(int slice) => _starts[slice];
  double endOf(int slice) => _ends[slice];

  /// Best chord name at [beat]; null for silence or notes without a name
  /// (two notes, a unison, clusters).
  ChordName? chordAt(double beat) {
    final s = _sliceAt(beat);
    return s < 0 || _masks[s] == 0 ? null : chordForPitchClasses(_masks[s], _bass[s] % 12);
  }

  String? labelAt(double beat) => chordAt(beat)?.label;

  int _sliceAt(double beat) {
    var lo = 0, hi = _starts.length;
    while (lo < hi) { final mid = (lo + hi) >> 1; if (_starts[mid] <= beat + 1e-9) { lo = mid + 1; } else { hi = mid; } }
    if (lo == 0) return -1;
    return beat < _ends[lo - 1] ? lo - 1 : -1;
  }
}
