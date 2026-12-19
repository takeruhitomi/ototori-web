// Cases from tonal's packages/chord-detect/test.ts and README (MIT, see
// third_party/tonal), so the port gives the same names in the same order.
import 'package:choir_mobile/chord_detect.dart';
import 'package:flutter_test/flutter_test.dart';

List<String> detect(List<String> notes, {bool assumePerfectFifth = false, bool missingFifth = true,
    List<String> exclude = const []}) =>
  [for (final c in detectChords(notes, assumePerfectFifth: assumePerfectFifth, missingFifth: missingFifth,
    exclude: exclude)) '$c'];

void main() {
  test('README examples', () {
    expect(detect(['D', 'F#', 'A', 'C']), ['D7']);
    expect(detect(['F#', 'A', 'C', 'D']), ['D7/F#']);
    expect(detect(['A', 'C', 'D', 'F#']), ['D7/A']);
    expect(detect(['E', 'G#', 'B', 'C#']), ['E6', 'C#m7/E']);
    expect(detect(['C', 'F', 'Bb', 'Eb']).first, 'F7sus4/C');
  });

  test('assume perfect 5th', () {
    expect(detect(['D', 'F', 'C'], assumePerfectFifth: true), ['Dm7']);
    expect(detect(['D', 'F', 'C']), ['Dm7no5']);
    expect(detect(['D', 'F', 'A', 'C'], assumePerfectFifth: true), ['Dm7', 'F6/D']);
    expect(detect(['D', 'F', 'A', 'C']), ['Dm7', 'F6/D']);
    expect(detect(['D', 'F', 'Ab', 'C'], assumePerfectFifth: true), ['Dm7b5', 'Fm6/D']);
  });

  test('chords without their fifth', () {
    expect(detect(['C', 'E', 'B']), ['Cmaj7no5']);
    expect(detect(['C', 'Eb', 'Bb']), ['Cm7no5']);
    expect(detect(['C', 'Eb', 'Bb', 'D']), ['Cm9no5']);
    expect(detect(['C', 'E', 'B', 'D']), ['Cmaj9no5']);
    expect(detect(['C', 'Eb', 'B']), ['CmMaj7no5']);
    expect(detect(['E', 'C', 'B']), ['Cmaj7no5/E']);
    expect(detect(['C', 'E', 'Bb']), ['C7no5']);
    expect(detect(['C', 'E', 'Bb', 'D']), ['C9no5']);
    expect(detect(['C', 'E', 'G#', 'Bb']), ['C7#5', 'C7b13', 'G#M#5add9/C']);
    expect(detect(['C', 'F', 'Bb', 'Eb'], exclude: ['quartal']), ['F7sus4/C', 'Bbsus24/C', 'Cm7add11no5']);
    expect(detect(['C', 'E']), isEmpty);
    expect(detect(['C', 'E', 'D']), isEmpty);
  });

  test('missingFifth: false only names listed types', () {
    expect(detect(['C', 'E', 'B'], missingFifth: false), isEmpty);
    expect(detect(['C', 'E', 'Bb'], missingFifth: false), ['C7no5']);
    expect(detect(['D', 'F', 'C'], missingFifth: false), isEmpty);
  });

  test('(regression) detect aug', () {
    expect(detect(['C', 'E', 'G#']), ['Caug', 'Eaug/C', 'G#aug/C']);
  });

  test('the lowest note is the bass when every note has an octave', () {
    const notes = ['F3', 'A3', 'C4'];
    const orders = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]];
    for (final order in orders) {
      expect(detect([for (final i in order) notes[i]]), ['FM', 'Am#5/F']);
    }
    expect(detect(['A', 'C', 'F']), ['FM/A', 'Am#5']);
    expect(detect(['A3', 'C4', 'F']), ['FM/A', 'Am#5']);
  });

  test('unusual readings go after inversions', () {
    expect(detect(['E4', 'G4', 'C5']), ['CM/E', 'Em#5']);
    expect(detect(['E', 'G', 'B', 'C']), ['Cmaj7/E', 'Emb6']);
    expect(detect(['C', 'F', 'Bb', 'Eb']), ['F7sus4/C', 'Bbsus24/C', 'Cquartal']);
    expect(detect(['C', 'D', 'G', 'A']), ['D7sus4/C', 'Gsus24/C', 'Aquartal/C']);
    expect(detect(['C', 'Eb', 'Gb', 'A', 'B']), ['B7b9/C', 'Co7M7']);
    expect(detect(['C', 'E', 'Bb', 'D', 'A']).first, 'C13no5');
  });

  test('names that parse back', () {
    expect(detect(['C', 'F', 'G', 'Bb', 'Db']).first, 'C7b9sus4');
    expect(detect(['Eb', 'G', 'B', 'C']), ['CmMaj7/Eb']);
  });

  test('the name that spells the notes goes first', () {
    expect(detect(['Eb', 'G', 'B', 'D']).first, 'Ebmaj7#5');
    expect(detect(['Eb', 'G', 'Cb', 'D']).first, 'EbM7b6');
    expect(detect(['C', 'E', 'Ab', 'Bb']).first, 'C7b13');
    expect(detect(['C', 'E', 'G#', 'Bb']).first, 'C7#5');
  });

  test('exclude chord types', () {
    expect(detect(['C', 'F', 'Bb', 'Eb'], exclude: ['quartal'], missingFifth: false), ['F7sus4/C', 'Bbsus24/C']);
    expect(detect(['C', 'F', 'Bb', 'Eb'], exclude: ['4'], missingFifth: false), ['F7sus4/C', 'Bbsus24/C']);
    expect(detect(['E', 'G', 'C'], exclude: ['minor augmented']), ['CM/E']);
  });

  test('edge cases', () {
    expect(detect([]), isEmpty);
    expect(detect(['H', 'x']), isEmpty);
  });

  test('pitch classes from the timeline get display names', () {
    int mask(List<int> pcs) => pcs.fold(0, (m, p) => m | 1 << p);
    expect(chordForPitchClasses(mask([0, 4, 7]), 0)?.label, 'C');
    expect(chordForPitchClasses(mask([0, 4, 7]), 4)?.label, 'C/E');
    expect(chordForPitchClasses(mask([9, 0, 4]), 9)?.label, 'Am');
    expect(chordForPitchClasses(mask([2, 6, 9, 0]), 6)?.label, 'D7/F♯');
    expect(chordForPitchClasses(mask([3, 7, 10, 1]), 3)?.label, 'E♭7');
    expect(chordForPitchClasses(mask([0, 4, 11]), 0)?.label, 'Cmaj7no5');
    expect(chordForPitchClasses(mask([0, 5, 7]), 0)?.label, 'Csus4');
    expect(chordForPitchClasses(mask([0, 4]), 0), isNull);
    expect(chordForPitchClasses(mask([0, 4, 7]), 2), isNull);
  });
}
