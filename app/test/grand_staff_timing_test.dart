import 'package:choir_mobile/browser_assembly.dart';
import 'package:choir_mobile/grand_staff_timing.dart';
import 'package:choir_mobile/omr_bridge.dart';
import 'package:choir_mobile/omr_staff_assembler.dart';
import 'package:choir_mobile/omr_symbols.dart';
import 'package:flutter_test/flutter_test.dart';

OmrSymbol n(String rhythm, String pitch, double x) =>
    OmrSymbol(rhythm: rhythm, pitch: pitch, lift: '_', position: 'upper', articulation: '_', slur: '_', x: x);
OmrSymbol r(String rhythm, double x) => n(rhythm, '_', x);
const bar = OmrSymbol(rhythm: 'barline', pitch: '.', lift: '.', position: '.', articulation: '.', slur: '.');
const chord = OmrSymbol(rhythm: 'chord', pitch: '.', lift: '.', position: '.', articulation: '.', slur: '.');
final four = BeatFraction.of(4);

String show(List<OmrSymbol> s) => s.map((t) => t.rhythm == 'chord' ? '+' : t.rhythm).join(' ');

/// A token printed (snapped) at [x]; the attention x is [attention] if given.
OmrSymbol at(String rhythm, String pitch, double x, {double? attention, bool snapped = true, String slur = '_'}) =>
    OmrSymbol(rhythm: rhythm, pitch: pitch, lift: '_', position: 'upper', articulation: '_', slur: slur,
        x: attention ?? x, place: SymbolPlace(x: x, confidence: 1, snapped: snapped));
OmrSymbol barAt(double x, [String rhythm = 'barline']) => OmrSymbol(rhythm: rhythm, pitch: '.', lift: '.',
    position: '.', articulation: '.', slur: '.', place: SymbolPlace(x: x, confidence: 1, snapped: true));

/// Printed position of [beat]: 100 px per beat, staff space 18 px.
double px(num beat) => 100 + 100.0 * beat;
const space = 18.0;

/// A staff filling a bar with quarters.
List<OmrSymbol> quarters(String pitch, [int beats = 4]) =>
    [for (var i = 0; i < beats; i++) at('note_4', pitch, px(i)), barAt(px(beats))];
List<OmrSymbol> silent() => [at('rest_1', '_', px(1.5)), barAt(px(4))];

/// The first note was lost: what is left belongs on beats 1 to 3.
List<OmrSymbol> lostFirst() => [for (var i = 1; i < 4; i++) at('note_4', 'E5', px(i)), barAt(px(4))];
const retimed = 'rest_4 note_4 note_4 note_4 barline';

String restNames(int n, int d) => restsFilling(BeatFraction(n, d))?.map((s) => s.rhythm).join(' ') ?? 'null';

void main() {
  test('a cross-staff arpeggio is read across the hands', () {
    // Eight eighths: the first four in the left hand, the rest in the right.
    final lh = [for (var i = 0; i < 4; i++) n('note_8', 'A2', 250.0 + 40 * i), bar];
    final rh = [r('rest_1', 300), for (var i = 0; i < 4; i++) n('note_8', 'C4', 420.0 + 40 * i), bar];
    final t = alignGrandStaff(rh, lh, [four], 18)!;
    expect(t.changedBars, [0]);
    expect(show(t.right), 'rest_2 note_8 note_8 note_8 note_8 barline'); // whole rest was a misreading
    expect(show(t.left), 'note_8 note_8 note_8 note_8 barline');
  });

  test('a lost note shifts only the following notes of that hand', () {
    // RH quarters on every beat but the second one was not read.
    final rh = [n('note_4', 'C5', 100), n('note_4', 'E5', 300), n('note_4', 'G5', 400), bar];
    final lh = [for (var i = 0; i < 4; i++) n('note_4', 'C3', 100.0 + 100 * i), bar];
    final t = alignGrandStaff(rh, lh, [four], 18)!;
    expect(show(t.right), 'note_4 rest_4 note_4 note_4 barline');
    expect(t.left, lh);
  });

  test('bars that already fit and bars without x are left alone', () {
    final rh = [n('note_2', 'C5', 100), n('note_2', 'E5', 300), bar,
      const OmrSymbol(rhythm: 'note_4', pitch: 'C5', lift: '_', position: 'upper', articulation: '_', slur: '_'), bar];
    final lh = [n('note_1', 'C3', 100), bar, n('note_4', 'C3', 500), bar];
    expect(alignGrandStaff(rh, lh, [four, four], 18), isNull);
  });

  test('a joint reading that overruns the bar is rejected', () {
    final rh = [n('note_2', 'C5', 100), n('note_2', 'E5', 300), n('note_4', 'G5', 400), bar];
    final lh = [n('note_1', 'C3', 100), bar];
    expect(alignGrandStaff(rh, lh, [four], 18), isNull);
  });

  test('chords and graces keep their tokens', () {
    final rh = [n('note_8G', 'D5', 150), n('note_4', 'C5', 200), chord, n('note_4', 'E5', 200), n('note_2', 'G5', 300), bar];
    final lh = [n('note_4', 'C3', 100), n('note_4', 'E3', 200), n('note_4', 'G3', 300), n('note_4', 'C4', 400), bar];
    final t = alignGrandStaff(rh, lh, [four], 18)!;
    expect(show(t.right), 'rest_4 note_8G note_4 + note_4 note_2 barline');
  });

  test('a second voice under a long note is placed by x against the other hand', () {
    // RH: dotted half at beat 0, quarters on beats 1 and 2 under it, chord on 3.
    // Read serially that is 6 beats; the left hand (two halves) fills the bar.
    final rh = [n('note_2.', 'G5', 262), n('note_4', 'C5', 335), n('note_4', 'D5', 411), n('note_4', 'E5', 480), bar];
    final lh = [n('note_2', 'C3', 270), n('note_2', 'G2', 403), bar];
    final t = alignGrandStaff(rh, lh, [four], 18)!;
    expect(show(t.right), 'note_2. + rest_4 note_4 note_4 note_4 barline');
    expect(t.right[2].articulation, spacerArticulation);
    expect(t.left, lh);
  });

  test('bar sums skip multi-bar rests', () {
    final s = [r('rest_4m', 100), bar, n('note_2', 'C5', 100), n('note_4', 'C5', 200), bar];
    expect(barSums(s), [null, BeatFraction.of(3)]);
  });

  group('snapped noteheads', () {
    // Attention x has drifted by about a beat on the second and third note.
    List<OmrSymbol> right({required bool snapped}) => [at('note_4', 'C5', px(0), snapped: snapped),
      at('note_4', 'E5', px(2), attention: px(0.9), snapped: snapped),
      at('note_4', 'G5', px(3), attention: px(1.9), snapped: snapped), barAt(px(4))];

    test('are preferred over the attention x', () {
      final t = alignGrandStaff(right(snapped: true), quarters('C3'), [four], 18)!;
      expect(show(t.right), 'note_4 rest_4 note_4 note_4 barline');
    });

    test('an unconfirmed place is not used', () {
      // The drifted attention x reads as three beats in a row: no rest is found.
      final t = alignGrandStaff(right(snapped: false), quarters('C3'), [four], 18)!;
      expect(show(t.right), 'note_4 note_4 note_4 barline');
    });
  });

  test('every barline of the assembler ends a bar', () {
    final staff = [n('note_1', 'C5', 100), barAt(200, 'doublebarline'), n('note_2', 'C5', 300),
      barAt(400, 'bolddoublebarline'), n('note_4', 'C5', 500), barAt(600, 'repeatEnd'), n('note_8', 'C5', 700), bar];
    expect(barSums(staff), [four, BeatFraction.of(2), BeatFraction.of(1), BeatFraction(1, 2)]);
  });

  group('rests filling a gap', () {
    test('are exact for binary and triplet values', () {
      expect(restNames(1, 3), 'rest_12');
      expect(restNames(2, 3), 'rest_6');
      expect(restNames(1, 6), 'rest_24');
      expect(restNames(1, 12), 'rest_48');
      expect(restNames(4, 3), 'rest_4 rest_12');
      expect(restNames(5, 6), 'rest_6 rest_24');
      expect(restNames(5, 3), 'rest_4 rest_6');
      expect(restNames(3, 4), 'rest_8 rest_16');
      expect(restNames(5, 1), 'rest_1 rest_4');
      expect(restNames(0, 1), '');
      expect(restNames(1, 5), 'null');
      expect(restNames(-1, 1), 'null');
    });

    test('add up to every multiple of 1/12 within eight beats', () {
      for (var i = 1; i <= 96; i++) {
        final gap = BeatFraction(i, 12);
        final rests = restsFilling(gap)!;
        expect(rests.fold(BeatFraction.zero, (a, s) => a + s.duration), gap);
      }
    });

    test('a lost triplet note leaves a triplet rest', () {
      final left = [for (var i = 0; i < 3; i++) at('note_12', 'C3', px(i / 3)),
        for (var i = 1; i < 4; i++) at('note_4', 'C3', px(i)), barAt(px(4))];
      final right = [for (var i = 1; i < 3; i++) at('note_12', 'C5', px(i / 3)),
        for (var i = 1; i < 4; i++) at('note_4', 'C5', px(i)), barAt(px(4))];
      final t = alignGrandStaff(right, left, [four], 18)!;
      expect(show(t.right), 'rest_12 note_12 note_12 note_4 note_4 note_4 barline');
    });
  });

  group('anchored re-timing', () {
    test('a broken hand is placed where the choir prints its beats', () {
      final choir = quarters('G4'), left = silent();
      final out = alignToAnchors([choir, lostFirst(), left], [1, 2], space);
      expect(show(out.staves[1]), retimed);
      expect(out.barsByStaff, {1: [0]});
      expect(out.changedBars, [0]);
      expect(identical(out.staves[0], choir), isTrue);
      expect(identical(out.staves[2], left), isTrue);
    });

    test('a spacer rest advances the anchor cursor as it does the assembler', () {
      // Half note with the next quarter starting one beat later.
      final choir = [at('note_2', 'G4', px(0)), chord,
        const OmrSymbol(rhythm: 'rest_4', pitch: '_', lift: '_', position: 'upper',
            articulation: spacerArticulation, slur: '_'),
        at('note_4', 'A4', px(1)), at('note_2', 'B4', px(2)), barAt(px(4))];
      expect(barSums(choir), [four]);
      final out = alignToAnchors([choir, lostFirst(), silent()], [1, 2], space);
      expect(show(out.staves[1]), retimed);
    });

    test('a single broken voice does not override two agreeing hands', () {
      final right = quarters('C5'), left = quarters('C3');
      final out = alignToAnchors([quarters('G4', 3), right, left], [1, 2], space);
      expect(out.changedBars, isEmpty);
      expect(identical(out.staves[1], right), isTrue);
      expect(identical(out.staves[2], left), isTrue);
    });

    test('a tacet voice does not let the usual meter override the hands', () {
      // A 2-beat bar in a 4-beat piece, the voice resting in it.
      final hand = [at('note_1', 'C3', px(0)), barAt(px(4)), at('note_2', 'C3', px(0)), barAt(px(2))];
      final voice = [...quarters('G4'), at('rest_1', '_', px(1)), barAt(px(2))];
      final out = alignToAnchors([voice, hand, [...hand]], [1, 2], space);
      expect(out.changedBars, isEmpty);
    });

    test('two voices agreeing against both hands still move them', () {
      final out = alignToAnchors([quarters('G4'), quarters('E4'), lostFirst(), lostFirst()], [2, 3], space);
      expect(show(out.staves[2]), retimed);
      expect(show(out.staves[3]), retimed);
    });

    test('voices that disagree in most bars do not move the piano', () {
      List<OmrSymbol> bars(List<int> beats) => [for (final n in beats) ...quarters('G4', n)];
      final hand = [...lostFirst(), ...lostFirst(), ...quarters('C3')], rests = [...silent(), ...silent(), ...silent()];
      // Two bars of three agree on four beats.
      final good = alignToAnchors([bars([4, 4, 4]), bars([4, 4, 3]), bars([4, 5, 5]), hand, rests], [3, 4], space);
      expect(good.barsByStaff, {3: [0, 1]});
      // One of three does.
      final bad = alignToAnchors([bars([4, 4, 4]), bars([4, 5, 3]), bars([4, 3, 5]), hand, rests], [3, 4], space);
      expect(bad.changedBars, isEmpty);
      expect(identical(bad.staves[3], hand), isTrue);
    });

    test('under unreliable voices a hand is placed against the other one only', () {
      final voices = [for (final n in [3, 5, 2]) [...quarters('G4', n), ...quarters('G4', n)]];
      final right = [...lostFirst(), ...quarters('C5')], left = [...quarters('C3'), ...quarters('C3')];
      final out = alignToAnchors([...voices, right, left], [3, 4], space);
      expect(out.barsByStaff, {3: [0]});
      expect(show(out.staves[3]), '$retimed note_4 note_4 note_4 note_4 barline');
    });

    test('a dense 6/4 bar with triplets is solved', () {
      // Voices full of odd subdivisions: their union would be hundreds of grid steps.
      List<OmrSymbol> voice(String tuplet, int count) => [
        for (var i = 0; i < count; i++) at(tuplet, 'G4', px(i / count)),
        for (var i = 1; i < 6; i++) at('note_4', 'G4', px(i)), barAt(px(6))];
      final voices = [voice('note_36', 9), voice('note_28', 7), voice('note_20', 5), voice('note_44', 11)];
      final right = [for (var i = 0; i < 3; i++) at('note_12', 'C5', px(1 + i / 3)),
        for (var i = 2; i < 6; i++) at('note_4', 'C5', px(i)), barAt(px(6))];
      final out = alignToAnchors([...voices, right, voice('note_12', 3)], [4, 5], space);
      expect(show(out.staves[4]), 'rest_4 note_12 note_12 note_12 note_4 note_4 note_4 note_4 barline');
    });

    test('a triplet gap needs more than two anchors', () {
      final right = [at('note_12', 'C5', px(4 / 3)), at('note_12', 'D5', px(5 / 3)),
        at('note_4', 'E5', px(2)), at('note_4', 'F5', px(3)), barAt(px(4))];
      expect(show(alignToAnchors([quarters('G4'), right, silent()], [1, 2], space).staves[1]),
          'rest_4 rest_12 note_12 note_12 note_4 note_4 barline');
      final halves = [at('note_2', 'G4', px(0)), at('note_2', 'A4', px(2)), barAt(px(4))];
      expect(alignToAnchors([halves, right, silent()], [1, 2], space).changedBars, isEmpty);
    });

    test('a piano-only system is left alone', () {
      final rests = [for (var i = 0; i < 4; i++) silent()];
      // Both hands read three beats: that is the bar.
      final short = quarters('C5', 3), low = quarters('C3', 3);
      expect(alignToAnchors([...rests, short, low], [4, 5], space).changedBars, isEmpty);
      // They disagree and nothing says which is right.
      final broken = lostFirst(), full = quarters('C3');
      final out = alignToAnchors([...rests, broken, full], [4, 5], space);
      expect(out.changedBars, isEmpty);
      expect(identical(out.staves[4], broken), isTrue);
      expect(alignToAnchors([broken, full], [0, 1], space).changedBars, isEmpty);
    });

    test('a bar the rhythm repair explains as well is kept', () {
      // Triplet eighths read as plain eighths, a little unevenly printed.
      final right = [at('note_8', 'C5', px(0)), at('note_8', 'D5', px(0.38)), at('note_8', 'E5', px(0.7)),
        for (var i = 1; i < 4; i++) at('note_4', 'C5', px(i)), barAt(px(4))];
      final out = alignToAnchors([quarters('G4'), right, silent()], [1, 2], space);
      expect(out.changedBars, isEmpty);
      expect(identical(out.staves[1], right), isTrue);
    });

    test('a clef of a second group does not split the chord', () {
      final right = [at('note_2', 'G5', px(1)), at('clef_F4', '.', px(1)), at('note_4', 'C4', px(1)),
        at('note_4', 'D4', px(2)), at('note_4', 'E4', px(3)), barAt(px(4))];
      final out = alignToAnchors([quarters('G4'), right, silent()], [1, 2], space);
      expect(show(out.staves[1]), 'rest_4 clef_F4 note_2 + note_4 note_4 note_4 barline');
      final events = staffFromSymbols(out.staves[1]).measures.single.events;
      expect(events.where((e) => !e.isRest && e.onset == BeatFraction.of(1)).length, 2);
    });

    test('a staff with an unreadable token neither anchors nor breaks the pass', () {
      final bad = [at('note_x', 'C4', px(0)), barAt(px(4))];
      final out = alignToAnchors([quarters('G4'), bad, lostFirst(), silent()], [2, 3], space);
      expect(show(out.staves[2]), retimed);
      expect(identical(out.staves[1], bad), isTrue);
    });
  });

  group('the assembler recovers misreadings', () {
    test('mid-bar key and time signatures', () {
      final staff = staffFromSymbols([at('note_4', 'C5', 100), at('keySignature_2', '.', 150),
        at('keySignature_3', '.', 160), at('timeSignature/4', '.', 170), at('note_4', 'D5', 200), bar]);
      expect(staff.measures.single.events.length, 2);
      expect(staff.measures.single.keyFifths, 0);
      expect(staff.warnings.where((w) => w.contains('調号')), hasLength(1));
      expect(staff.warnings.where((w) => w.contains('拍子')), hasLength(1));
    });

    test('conflicting slurs in a chord keep the first', () {
      List<OmrSymbol> pair(double x, String a, String b) =>
          [at('note_4', 'C5', x, slur: a), chord, at('note_4', 'E5', x, slur: b)];
      final map = OmrStaffAssembler().assemble(
          [...pair(100, 'slurStart', 'slurStop'), ...pair(200, 'slurStop', 'slurStart'), bar], detectTies: false);
      final events = ((map['measures'] as List).single as Map)['events'] as List;
      expect((events.first as Map)['slur_starts'], hasLength(1));
      expect((events.first as Map)['slur_stops'], isEmpty);
      expect((events.last as Map)['slur_stops'], hasLength(1));
      expect(map['warnings'], isEmpty);
    });
  });

  group('system assembly', () {
    RecognizedPageSymbols page(List<List<OmrSymbol>> staves) => RecognizedPageSymbols(
      staves: [for (var i = 0; i < staves.length; i++) RecognizedStaffSymbols(symbols: staves[i], reachedEos: true,
          crop: [0, 200 * i, 900, 200 * i + 120], lines: [for (var l = 0; l < 5; l++) 200.0 * i + 20 + space * l])],
      warnings: const [], width: 1000, height: 1400,
      systems: [SystemLayout([for (var i = 0; i < staves.length; i++) i], hasBrace: true,
          pianoPair: (staves.length - 2, staves.length - 1))]);

    test('a re-timed bar is reported once', () {
      final result = assembleLikeBrowser([page([quarters('G4'), quarters('E4'), quarters('C4'), quarters('A3'),
        lostFirst(), quarters('C3')])]);
      expect(result.score.warnings.where((w) => w.contains('ピアノ1小節目')), hasLength(1));
    });

    test('an unreadable staff does not stop the assembly', () {
      final result = assembleLikeBrowser([page([quarters('G4'), [at('note_x', 'C4', px(0)), barAt(px(4))],
        quarters('C4'), lostFirst(), quarters('C3')])]);
      expect(result.score.measureCount(), 1);
      expect(result.score.warnings.where((w) => w.contains('休符で補います')), hasLength(1));
    });
  });
}
