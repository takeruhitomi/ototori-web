import 'dart:convert';
import 'package:choir_mobile/musicxml_export.dart';
import 'package:choir_mobile/omr_symbols.dart';
import 'package:choir_mobile/playback_timeline.dart';
import 'package:choir_mobile/score.dart';
import 'package:choir_mobile/staff_math.dart';
import 'package:flutter_test/flutter_test.dart';

BeatFraction f(int n, [int d = 1]) => BeatFraction(n, d);

Map<String, dynamic> ev(String onset, String duration, List<int> pitches,
    {double? x, int voice = 0, bool tieStart = false, bool tieStop = false, bool grace = false}) => {
  'onset': onset, 'duration': duration, 'pitches': pitches, 'voice': voice,
  if (tieStart) 'tie_start': true, if (tieStop) 'tie_stop': true, if (grace) 'grace': true,
  'slur_starts': <String>[], 'slur_stops': <String>[],
  if (x != null) 'place': {'x': x, if (pitches.isNotEmpty) 'heads': [
    for (final p in pitches) {'pitch': p, 'x': x, 'y': 130.0, 'confidence': 1.0, 'snapped': true},
  ]},
};

/// Tilted five lines: 10 px lower at x = 800 than at x = 0.
List<double> linesAt(double x, [double top = 100]) => [for (var i = 0; i < 5; i++) top + i * 10 + x / 80];

Map<String, dynamic> bar(int number, List<Map<String, dynamic>> events, {double x0 = 0, double x1 = 400, int key = 0, double top = 100}) => {
  'number': number, 'page': 1, 'system': 0, 'time_sig': [4, 4], 'key_fifths': key, 'clef': 'G',
  'bounds': {'x0': x0, 'lines0': linesAt(x0, top), 'x1': x1, 'lines1': linesAt(x1, top), 'snapped0': true, 'snapped1': true},
  'events': events,
};

ScoreDocument doc(List<List<Map<String, dynamic>>> staves, {Map<String, dynamic>? meta}) => ScoreDocument.parse(jsonEncode({
  'title': 'Edit', if (meta != null) 'meta': meta,
  'staves': [for (var s = 0; s < staves.length; s++) {'id': 'S$s', 'name': 'P$s', 'role': 'voice', 'octave_shift': 0, 'measures': staves[s]}],
}));

List<String> shape(ScoreDocument d, int staff, int m) =>
  [for (final e in d.events(staff, m)) '${e['onset']}+${e['duration']}:${(e['pitches'] as List).join(',')}'];

/// Undo to the start and redo to the end must both be exact, also after reload.
void roundTrip(ScoreDocument d, String original, {int? version}) {
  final edited = d.encode();
  final ids = d.identity.toJson()['parts'];
  final saved = d.encodeProject();
  if (version != null) expect(jsonDecode(saved)['_choir_mobile_history']['version'], version);
  final reopened = ScoreDocument.fromProject(saved);
  expect(reopened.encode(), edited);
  while (reopened.canUndo) { reopened.undo(); }
  expect(reopened.encode(), original);
  while (reopened.canRedo) { reopened.redo(); }
  expect(reopened.encode(), edited);
  expect(reopened.identity.toJson()['parts'], ids);
}

void main() {
  group('setDuration', () {
    ScoreDocument four() => doc([[
      bar(1, [ev('0', '1', [60], x: 40), ev('1', '1', [62], x: 140), ev('2', '1', [], x: 240), ev('3', '1', [64], x: 340)]),
    ]]);

    test('a shorter note leaves a rest, joined with the one that follows', () {
      final d = four();
      final original = d.encode();
      d.setDuration(0, 0, 0, f(1, 2));
      expect(shape(d, 0, 0), ['0+1/2:60', '1/2+1/2:', '1+1:62', '2+1:', '3+1:64']);
      final rest = d.event(0, 0, 1)['place']['x'] as num;
      expect(rest, inExclusiveRange(40, 140));
      d.setDuration(0, 0, 2, f(1, 2));
      expect(shape(d, 0, 0), ['0+1/2:60', '1/2+1/2:', '1+1/2:62', '3/2+3/2:', '3+1:64']);
      roundTrip(d, original, version: 4);
    });

    test('a longer note takes the time of the following ones', () {
      final d = four();
      final original = d.encode();
      d.setDuration(0, 0, 0, f(3, 2));
      expect(shape(d, 0, 0), ['0+3/2:60', '3/2+1/2:62', '2+1:', '3+1:64']);
      // The trimmed note starts later, so it moved right.
      expect(d.event(0, 0, 1)['place']['x'] as num, greaterThan(140));
      d.setDuration(0, 0, 0, f(4));
      expect(shape(d, 0, 0), ['0+4:60']);
      roundTrip(d, original);
    });

    test('a note cannot leave its bar, be an ornament or be too short', () {
      final d = four();
      final original = d.encode();
      expect(() => d.setDuration(0, 0, 3, f(2)), throwsFormatException);
      expect(() => d.setDuration(0, 0, 0, f(0)), throwsFormatException);
      expect(() => d.setDuration(0, 0, 0, f(1, 128)), throwsFormatException);
      final grace = doc([[bar(1, [ev('0', '0', [60], grace: true), ev('0', '4', [62])])]]);
      expect(() => grace.setDuration(0, 0, 0, f(1)), throwsFormatException);
      d.setDuration(0, 0, 0, f(1));
      expect(d.canUndo, false);
      expect(d.encode(), original);
    });

    test('ties that no longer connect are removed on both sides, also over the barline', () {
      final d = doc([[
        bar(1, [ev('0', '2', [60], tieStart: true), ev('2', '2', [60], tieStart: true, tieStop: true)]),
        bar(2, [ev('0', '4', [60], tieStop: true)], x0: 400, x1: 800),
      ]]);
      final original = d.encode();
      d.setDuration(0, 0, 1, f(1));
      expect(d.event(0, 0, 0)['tie_start'], true);
      expect(d.event(0, 0, 1)['tie_stop'], true);
      expect(d.event(0, 0, 1).containsKey('tie_start'), false);
      expect(d.event(0, 1, 0).containsKey('tie_stop'), false);
      d.setDuration(0, 0, 0, f(1));
      expect(d.event(0, 0, 0).containsKey('tie_start'), false);
      expect(d.events(0, 0).every((e) => e['tie_stop'] != true), true);
      roundTrip(d, original);
    });

    test('a held note tied through an absorbed one stays tied to the next bar', () {
      final d = doc([[
        bar(1, [ev('0', '2', [60], tieStart: true), ev('2', '2', [60], tieStart: true, tieStop: true)]),
        bar(2, [ev('0', '4', [60], tieStop: true)], x0: 400, x1: 800),
      ]]);
      d.setDuration(0, 0, 0, f(4));
      expect(shape(d, 0, 0), ['0+4:60']);
      expect(d.event(0, 0, 0)['tie_start'], true);
      expect(d.event(0, 1, 0)['tie_stop'], true);
      d.transpose(0, 0, 0, 0, 2); // the chain is still whole
      expect(d.event(0, 1, 0)['pitches'], [62]);
    });

    test('other voices and ornaments inside the longer note stay valid', () {
      final d = doc([[bar(1, [
        ev('0', '1', [60]), ev('0', '4', [48], voice: 1),
        ev('1', '0', [65], grace: true), ev('1', '3', [62]),
      ])]]);
      d.setDuration(0, 0, 0, f(2));
      expect(shape(d, 0, 0), ['0+2:60', '0+4:48', '2+0:65', '2+2:62']);
      expect(() => MusicXmlExporter().export(d.data), returnsNormally);
    });
  });

  group('setAccidental', () {
    ScoreDocument one(int pitch, int key) => doc([[bar(1, [ev('0', '4', [pitch], x: 40)], key: key)]]);
    int step(ScoreDocument d, int key) => stepOf((d.event(0, 0, 0)['pitches'] as List).single as int, key);

    test('sharp, natural and the key in a sharp key stay on their line', () {
      // D major: F♯ and C♯.
      final d = one(66, 2);
      final line = step(d, 2);
      d.setAccidental(0, 0, 0, 0, 0, 2);
      expect(d.event(0, 0, 0)['pitches'], [65]);
      expect(step(d, 2), line);
      d.setAccidental(0, 0, 0, 0, null, 2);
      expect(d.event(0, 0, 0)['pitches'], [66]);
      final g = one(67, 2);
      g.setAccidental(0, 0, 0, 0, 1, 2);
      expect(g.event(0, 0, 0)['pitches'], [68]);
      expect(step(g, 2), stepOf(67, 2));
      expect(ScoreDocument.headsInPitchOrder(g.event(0, 0, 0))!.single['pitch'], 68);
    });

    test('flat, natural and the key in a flat key stay on their line', () {
      // E♭ major: B♭, E♭, A♭.
      final d = one(70, -3);
      final line = step(d, -3);
      d.setAccidental(0, 0, 0, 0, 0, -3);
      expect(d.event(0, 0, 0)['pitches'], [71]);
      expect(step(d, -3), line);
      d.setAccidental(0, 0, 0, 0, null, -3);
      expect(d.event(0, 0, 0)['pitches'], [70]);
      final g = one(67, -3);
      g.setAccidental(0, 0, 0, 0, -1, -3);
      expect(g.event(0, 0, 0)['pitches'], [66]);
      expect(step(g, -3), stepOf(67, -3));
    });

    test('a foreign black key stays on the printed line, so ♮ goes back', () {
      // C major, a B printed on the middle line (x = 40).
      final d = doc([[bar(1, [ev('0', '4', [71], x: 40)])]]);
      d.data['staves'][0]['measures'][0]['events'][0]['place']['heads'][0]['y'] = 120.5;
      d.setAccidental(0, 0, 0, 0, -1, 0);
      expect(d.event(0, 0, 0)['pitches'], [70]);
      expect(d.noteStep(0, 0, 0, 0, 0), stepOf(71, 0)); // B♭, not A♯
      d.setAccidental(0, 0, 0, 0, 0, 0);
      expect(d.event(0, 0, 0)['pitches'], [71]);
      d.setAccidental(0, 0, 0, 0, 1, 0);
      d.undo();
      expect(d.noteStep(0, 0, 0, 0, 0), stepOf(71, 0));
    });

    test('a key\'s own note is spelled by the key, wherever the head was', () {
      // F major: A printed, then moved up to B♭, is drawn on B.
      expect(drawnStep(70, -1, stepOf(69, 0)), stepOf(71, 0));
      expect(drawnStep(66, 1, stepOf(67, 0)), stepOf(65, 0));
      // White keys never move to a neighbor's line.
      expect(drawnStep(65, 0, stepOf(64, 0)), stepOf(65, 0));
      expect(stepName(stepOf(71, 0), 70), 'B♭4');
    });

    test('works on written pitch for a part sounding an octave lower', () {
      final d = doc([[bar(1, [ev('0', '4', [54])], key: 1)]]);
      d.data['staves'][0]['octave_shift'] = -1;
      d.setAccidental(0, 0, 0, 0, 0, 1);
      expect(d.event(0, 0, 0)['pitches'], [53]);
    });
  });

  group('toggleTie', () {
    ScoreDocument two() => doc([[
      bar(1, [ev('0', '2', [60]), ev('2', '2', [60, 64])]),
      bar(2, [ev('0', '2', [64]), ev('2', '2', [67])], x0: 400, x1: 800),
    ]]);

    test('ties and unties inside the bar and over the barline', () {
      final d = two();
      final original = d.encode();
      d.toggleTie(0, 0, 0);
      expect(d.event(0, 0, 0)['tie_start'], true);
      expect(d.event(0, 0, 1)['tie_stop'], true);
      d.toggleTie(0, 0, 1);
      expect(d.event(0, 0, 1)['tie_start'], true);
      expect(d.event(0, 1, 0)['tie_stop'], true);
      d.undo();
      expect(d.event(0, 1, 0).containsKey('tie_stop'), false);
      expect(d.event(0, 0, 1).containsKey('tie_start'), false);
      d.redo();
      d.toggleTie(0, 0, 1);
      expect(d.event(0, 0, 1).containsKey('tie_start'), false);
      expect(d.event(0, 1, 0).containsKey('tie_stop'), false);
      roundTrip(d, original);
    });

    test('needs the same pitch right after', () {
      final d = two();
      expect(() => d.toggleTie(0, 1, 0), throwsFormatException);
      expect(() => d.toggleTie(0, 1, 1), throwsFormatException);
      expect(d.canUndo, false);
    });
  });

  group('insertNoteAt', () {
    ScoreDocument rest() => doc([[bar(1, [ev('0', '4', [], x: 200)])]]);

    test('at the start of a rest, keeping the rest of it', () {
      final d = rest();
      final original = d.encode();
      final at = d.insertNoteAt(0, 0, f(0), 67, head: (x: 40, y: 130, written: 67), duration: f(1));
      expect(at, 0);
      expect(shape(d, 0, 0), ['0+1:67', '1+3:']);
      expect(ScoreDocument.headsInPitchOrder(d.event(0, 0, 0))!.single['manual'], true);
      d.undo();
      expect(d.encode(), original);
      expect(d.canUndo, false);
      d.redo();
      roundTrip(d, original);
    });

    test('in the middle of a rest is one undo step', () {
      final d = rest();
      final original = d.encode();
      final at = d.insertNoteAt(0, 0, f(2), 65, duration: f(1));
      expect(at, 1);
      expect(shape(d, 0, 0), ['0+2:', '2+1:65', '3+1:']);
      d.undo();
      expect(d.encode(), original);
      d.redo();
      roundTrip(d, original);
    });

    test('on a note adds a chord tone; inside one cuts it', () {
      final d = doc([[
        bar(1, [ev('0', '4', [60], x: 40, tieStart: true)]),
        bar(2, [ev('0', '4', [60], tieStop: true)], x0: 400, x1: 800),
      ]]);
      final original = d.encode();
      d.insertNoteAt(0, 0, f(0), 64);
      expect(d.event(0, 0, 0)['pitches'], [60, 64]);
      final at = d.insertNoteAt(0, 0, f(2), 72);
      expect(shape(d, 0, 0), ['0+2:60,64', '2+2:72']);
      expect(at, 1);
      // The note that reached the barline is gone, so is the tie from it.
      expect(d.events(0, 0).any((e) => e['tie_start'] == true), false);
      expect(d.event(0, 1, 0).containsKey('tie_stop'), false);
      roundTrip(d, original);
    });

    test('cut with the same pitch keeps the tie onward', () {
      final d = doc([[
        bar(1, [ev('0', '4', [60], tieStart: true)]),
        bar(2, [ev('0', '4', [60], tieStop: true)], x0: 400, x1: 800),
      ]]);
      d.insertNoteAt(0, 0, f(3), 60);
      expect(d.event(0, 0, 1)['tie_start'], true);
      expect(d.event(0, 1, 0)['tie_stop'], true);
    });

    test('fills a gap of an underfull bar and refuses places outside it', () {
      final d = doc([[bar(1, [ev('0', '1', [60]), ev('3', '1', [62])])]]);
      d.insertNoteAt(0, 0, f(2), 64);
      expect(shape(d, 0, 0), ['0+1:60', '2+1:64', '3+1:62']);
      expect(() => d.insertNoteAt(0, 0, f(4), 64), throwsFormatException);
      expect(() => d.insertNoteAt(0, 0, f(0), 60), throwsFormatException);
    });
  });

  group('split and merge', () {
    Map<String, dynamic> meta() => {
      'repeat_override': [{'start': 2, 'end': 3, 'times': 2, 'endings': <dynamic>[]}],
      'layout': {'pages': [{'page': 1, 'width': 1920, 'height': 2715, 'systems': [
        {'index': 0, 'x0': 0, 'x1': 800, 'y0': 80, 'y1': 400, 'first_measure': 1, 'last_measure': 2},
        {'index': 1, 'x0': 0, 'x1': 800, 'y0': 480, 'y1': 700, 'first_measure': 3, 'last_measure': 3},
      ]}]},
    };

    ScoreDocument two() => doc([
      [
        bar(1, [ev('0', '1', [60], x: 40), ev('1', '2', [62], x: 110), ev('3', '1', [64], x: 320)]),
        bar(2, [ev('0', '4', [65], x: 440)], x0: 400, x1: 800),
        bar(3, [ev('0', '4', [])], top: 500)..['system'] = 1,
      ],
      [
        bar(1, [ev('0', '2', [48], x: 40), ev('2', '2', [50], x: 220)], top: 200),
        bar(2, [ev('0', '4', [52], x: 440)], x0: 400, x1: 800, top: 200),
        bar(3, [ev('0', '4', [])], top: 600)..['system'] = 1,
      ],
    ], meta: meta());

    List<List<int>> ranges(ScoreDocument d) => [for (final s in d.data['meta']['layout']['pages'][0]['systems'])
      [s['first_measure'] as int, s['last_measure'] as int]];

    test('splits every staff, tying what sounds across the new barline', () {
      final d = two();
      final original = d.encode();
      final total = PlaybackTimelineBuilder().build(d.data).totalBeats;
      d.splitMeasure(0);
      expect(d.measures(0), hasLength(4));
      expect(d.measures(1), hasLength(4));
      expect(shape(d, 0, 0), ['0+1:60', '1+1:62']);
      expect(shape(d, 0, 1), ['0+1:62', '1+1:64']);
      expect(d.event(0, 0, 1)['tie_start'], true);
      expect(d.event(0, 1, 0)['tie_stop'], true);
      expect(shape(d, 1, 0), ['0+2:48']);
      expect(shape(d, 1, 1), ['0+2:50']);
      expect([for (final m in d.measures(0)) m['number']], [1, 2, 3, 4]);
      expect([for (final m in d.measures(0)) m['time_sig']], [[2, 4], [2, 4], [4, 4], [4, 4]]);
      expect(ranges(d), [[1, 3], [4, 4]]);
      expect(d.data['meta']['repeat_override'].single, {'start': 3, 'end': 4, 'times': 2, 'endings': []});

      // Both halves keep the tilted lines of the original bar.
      final whole = StaffLines(0, linesAt(0), 400, linesAt(400));
      final left = StaffLines.of(d.measure(0, 0)['bounds'])!, right = StaffLines.of(d.measure(0, 1)['bounds'])!;
      expect([left.x0, left.x1, right.x0, right.x1], [0, 200, 200, 400]);
      for (var i = 0; i < 5; i++) {
        expect(left.line(i, 200), closeTo(whole.line(i, 200), 1e-9));
        expect(right.line(i, 200), closeTo(whole.line(i, 200), 1e-9));
        expect(right.line(i, 400), closeTo(whole.line(i, 400), 1e-9));
      }
      expect(d.measure(0, 0)['bounds']['snapped1'], false);
      expect(d.event(0, 1, 0)['place']['x'] as num, greaterThan(200));
      // A tie over the new barline still follows a pitch change.
      d.transpose(0, 1, 0, 0, 1);
      expect(d.event(0, 0, 1)['pitches'], [63]);
      expect(PlaybackTimelineBuilder().build(d.data).totalBeats, total);
      expect(() => MusicXmlExporter().export(d.data), returnsNormally);
      roundTrip(d, original, version: 5);
    });

    test('a half without notes gets a rest', () {
      final d = two();
      d.splitMeasure(1, atBeat: f(1));
      expect(shape(d, 0, 1), ['0+1:65']);
      expect(shape(d, 0, 2), ['0+3:65']);
      final empty = two();
      empty.splitMeasure(2);
      expect(shape(empty, 0, 2), ['0+2:']);
      expect(shape(empty, 0, 3), ['0+2:']);
      final late = doc([[bar(1, [ev('2', '2', [60], x: 220)])]]);
      late.splitMeasure(0);
      expect(shape(late, 0, 0), ['0+2:']);
      expect(shape(late, 0, 1), ['0+2:60']);
    });

    test('merges every staff and the page ranges', () {
      final d = two();
      final original = d.encode();
      d.mergeMeasureWithNext(0);
      expect(d.measures(0), hasLength(2));
      expect(shape(d, 0, 0), ['0+1:60', '1+2:62', '3+1:64', '4+4:65']);
      expect(shape(d, 1, 0), ['0+2:48', '2+2:50', '4+4:52']);
      expect(d.measure(0, 0)['time_sig'], [8, 4]);
      expect([for (final m in d.measures(1)) m['number']], [1, 2]);
      expect(d.measure(0, 0)['bounds']['x1'], 800);
      expect(d.measure(0, 0)['bounds']['lines1'], linesAt(800));
      expect(ranges(d), [[1, 1], [2, 2]]);
      expect(d.data['meta']['repeat_override'].single, {'start': 1, 'end': 2, 'times': 2, 'endings': []});
      roundTrip(d, original, version: 5);
    });

    test('merging across two lines of the page keeps the first one\'s bounds', () {
      final d = two();
      final original = d.encode();
      d.mergeMeasureWithNext(1);
      expect(d.measure(0, 1)['bounds'], two().measure(0, 1)['bounds']);
      expect(d.measure(0, 1)['system'], 0);
      expect(ranges(d), [[1, 2]]); // the second line has no bar left
      roundTrip(d, original, version: 5);
    });

    test('split then merge and note edits undo through each other', () {
      final d = two();
      final original = d.encode();
      d.transpose(0, 0, 0, 0, 2);
      d.splitMeasure(0, atBeat: f(1));
      d.setDuration(0, 1, 0, f(1));
      d.mergeMeasureWithNext(0);
      expect(shape(d, 0, 0).first, '0+1:62');
      expect(d.measure(0, 0)['time_sig'], [4, 4]);
      d.transpose(0, 0, 0, 0, -1);
      roundTrip(d, original, version: 5);
      while (d.canUndo) { d.undo(); }
      expect(d.encode(), original);
      expect(jsonDecode(d.encodeProject())['_choir_mobile_history']['version'], 5);
      while (d.canRedo) { d.redo(); }
      expect(shape(d, 0, 0).first, '0+1:61');
    });

    test('refuses cuts outside the bar and a merge after the last bar', () {
      final d = two();
      expect(() => d.splitMeasure(3), throwsFormatException);
      expect(() => d.splitMeasure(0, atBeat: f(0)), throwsFormatException);
      expect(() => d.splitMeasure(0, atBeat: f(4)), throwsFormatException);
      expect(() => d.splitMeasure(0, atBeat: f(1, 3)), throwsFormatException);
      expect(() => d.mergeMeasureWithNext(2), throwsFormatException);
      expect(d.canUndo, false);
    });

    test('tampered structural history is rejected', () {
      final d = two()..splitMeasure(0);
      final saved = jsonDecode(d.encodeProject());
      saved['_choir_mobile_history']['undo'][0][0]['staves'][0]['after'][1]['measure']['events'][0]['pitches'] = [70];
      expect(() => ScoreDocument.fromProject(jsonEncode(saved)), throwsFormatException);
      final layout = jsonDecode(d.encodeProject());
      layout['_choir_mobile_history']['undo'][0][0]['layout'][0][4] = 9;
      expect(() => ScoreDocument.fromProject(jsonEncode(layout)), throwsFormatException);
    });
  });
}
