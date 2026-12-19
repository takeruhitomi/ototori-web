import 'package:choir_mobile/chord_timeline.dart';
import 'package:choir_mobile/just_intonation.dart';
import 'package:choir_mobile/playback_timeline.dart';
import 'package:flutter_test/flutter_test.dart';

PlaybackNote note(int pitch, double start, double duration, {String role = 'voice', bool grace = false}) =>
  PlaybackNote(staffId: 's', partId: role, role: role, pitch: pitch, start: start, duration: duration,
    velocity: 1, grace: grace, voice: 1, measure: 0, sourceMeasure: 0, legato: false);

void main() {
  test('names sevenths, inversions and no5 over the lowest sung note', () {
    final notes = [
      // beat 0: C E G (C), beat 1: E G C (C/E), beat 2: F# A C D (D7/F#)
      note(48, 0, 1), note(52, 0, 1), note(55, 0, 1),
      note(52, 1, 1), note(55, 1, 1), note(60, 1, 1),
      note(54, 2, 1), note(57, 2, 1), note(60, 2, 1), note(62, 2, 1),
      // beat 3: C E B (Cmaj7no5), beat 4: C E only (no name)
      note(48, 3, 1), note(52, 3, 1), note(59, 3, 1),
      note(48, 4, 1), note(52, 4, 1),
    ];
    final chords = ChordTimeline.build(notes);
    expect([for (final b in [0.5, 1.5, 2.5, 3.5, 4.5, 5.5]) chords.labelAt(b)],
      ['C', 'C/E', 'D7/F♯', 'Cmaj7no5', null, null]);
  });

  test('piano and grace notes are left out unless included', () {
    final notes = [note(60, 0, 2), note(64, 0, 2), note(67, 0, 2),
      note(46, 0, 2, role: 'piano_lh'), note(62, 0, 0.25, grace: true)];
    expect(ChordTimeline.build(notes).labelAt(0.1), 'C');
    expect(ChordTimeline.build(notes, include: (n) => !n.grace).labelAt(0.1), 'C7/B♭');
  });

  test('display names do not change what just intonation tunes', () {
    // A dominant seventh is named, but only complete triads are tuned.
    final notes = [note(55, 0, 2), note(59, 0, 2), note(62, 0, 2), note(65, 0, 2)];
    expect(ChordTimeline.build(notes).labelAt(1), 'G7');
    expect(JustIntonationPlan.build(notes).cents, everyElement(0));
  });
}
