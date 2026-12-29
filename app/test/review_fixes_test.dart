// Regression tests for the P2 pre-release review findings (B1-B5, S1-S7, N2).
import 'dart:convert';

import 'package:choir_mobile/app/player_bar.dart';
import 'package:choir_mobile/app/practice_session.dart';
import 'package:choir_mobile/musicxml_export.dart';
import 'package:choir_mobile/musicxml_import.dart';
import 'package:choir_mobile/omr_symbols.dart';
import 'package:choir_mobile/playback_timeline.dart';
import 'package:choir_mobile/score.dart';
import 'package:choir_mobile/staff_math.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';

typedef Json = Map<String, dynamic>;

BeatFraction f(int n, [int d = 1]) => BeatFraction(n, d);

Json ev(String onset, String duration, List<int> pitches, {int voice = 0, bool tieStart = false, bool tieStop = false}) => {
  'onset': onset, 'duration': duration, 'pitches': pitches, 'voice': voice,
  if (tieStart) 'tie_start': true, if (tieStop) 'tie_stop': true, 'slur_starts': <String>[], 'slur_stops': <String>[],
};

Json bar(int number, List<Json> events, {List<int> time = const [4, 4], int key = 0}) =>
  {'number': number, 'time_sig': time, 'key_fifths': key, 'clef': 'G', 'events': events};

Json part(String id, List<Json> measures, {String role = 'voice'}) =>
  {'id': id, 'name': id, 'role': role, 'clef': 'G', 'octave_shift': 0, 'measures': measures};

ScoreDocument doc(List<Json> staves, {Json? meta}) => ScoreDocument.parse(jsonEncode({
  'title': '修正', 'tempo_bpm': 90, if (meta != null) 'meta': meta, 'staves': staves,
}));

/// One staff of [count] bars, each a whole note.
ScoreDocument long(int count, {Json? meta, List<String> parts = const ['S']}) => doc([
  for (final id in parts) part(id, [for (var m = 1; m <= count; m++) bar(m, [ev('0', '4', [60])])]),
], meta: meta);

List<String> shape(ScoreDocument d, int staff, int m) => [
  for (final e in d.events(staff, m))
    '${e['onset']}+${e['duration']}:${(e['pitches'] as List).join(',')}:v${e['voice']}',
];

String xmlNote(String step, int octave, int duration, {bool chord = false, String? tie, int? alter}) =>
  '<note>${chord ? '<chord/>' : ''}<pitch><step>$step</step>${alter == null ? '' : '<alter>$alter</alter>'}'
  '<octave>$octave</octave></pitch><duration>$duration</duration>'
  '${tie == null ? '' : '<tie type="$tie"/>'}<voice>1</voice></note>';

/// A one-part score in quarter-note divisions.
String xml(List<String> bars) => '<score-partwise><part id="P1">${[
  for (var m = 0; m < bars.length; m++)
    '<measure number="${m + 1}">${m == 0 ? '<attributes><divisions>1</divisions>'
      '<time><beats>4</beats><beat-type>4</beat-type></time></attributes>' : ''}${bars[m]}</measure>',
].join()}</part></score-partwise>';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final importer = MusicXmlImporter();
  const channel = MethodChannel('jp.choiromr.mobile/score');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  Object? Function(MethodCall call)? reply;

  setUp(() {
    calls.clear();
    reply = null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (reply != null) return reply!(call);
      return switch (call.method) {
        'saveProject' => 'id',
        'playbackStatus' => {'positionMs': 0, 'playing': true},
        _ => null,
      };
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('B1: re-import after two chord notes crossed keeps the heads in pitch order', () {
    final lines = [for (var i = 0; i < 5; i++) 100.0 + 10 * i];
    final staff = StaffLines(0, lines, 400, lines);
    Json head(int pitch) => {'pitch': pitch, 'x': 40.0, 'y': staff.yOf(stepOf(pitch, 0), 40, 30), 'confidence': 1.0, 'snapped': true};
    final existing = doc([part('S', [
      bar(1, [ev('0', '4', [64, 67])..['place'] = {'x': 40.0, 'heads': [head(64), head(67)]}])
        ..['bounds'] = {'x0': 0.0, 'lines0': lines, 'x1': 400.0, 'lines1': lines},
    ])]);
    existing.transpose(0, 0, 0, 0, 12); // E4 -> E5, now above G4
    expect(existing.events(0, 0).single['pitches'], [76, 67]);

    final merged = importer.mergeIntoExisting(existing, MusicXmlExporter().export(existing.data));
    final event = merged.event(0, 0, 0);
    expect(event['pitches'], [67, 76]);
    expect(merged.writtenOffset(0, 0), 0);
    final heads = ScoreDocument.headsInPitchOrder(event)!;
    expect([for (final h in heads) h['pitch']], [67, 76]);
    expect(heads[0]['y'], staff.yOf(stepOf(67, 0), 40, 30));
    expect(heads[1]['y'], staff.yOf(stepOf(76, 0), 40, 30));

    final before = merged.encode();
    merged.transpose(0, 0, 0, 1, -1);
    expect(merged.events(0, 0).single['pitches'], [67, 75]);
    expect([for (final h in ScoreDocument.headsInPitchOrder(merged.event(0, 0, 0))!) h['pitch']], [67, 75]);
    expect(merged.writtenOffset(0, 0), 0);
    merged.undo();
    expect(merged.encode(), before);
  });

  group('B2: the loop follows the play order', () {
    test('a shorter replacement switches the loop off and clamps it', () async {
      final session = PracticeSession();
      await session.open(long(10), projectId: 'id');
      session.setLoop(true, from: 7, to: 9);
      expect(await session.replaceFromMusicXml(MusicXmlExporter().export(long(4).data)), true);
      expect([session.loop, session.loopFrom, session.loopTo], [false, 3, 3]);
      final saved = session.score!.data['meta']['mobile_playback'] as Map;
      expect([saved['loop'], saved['loopFrom'], saved['loopTo']], [false, 3, 3]);
      session.dispose();
    });

    test('the importer itself fits the saved loop', () {
      final existing = long(10, meta: {'mobile_playback': {'loop': true, 'loopFrom': 7, 'loopTo': 9}});
      final merged = importer.mergeIntoExisting(existing, MusicXmlExporter().export(long(4).data));
      expect(merged.data['meta']['mobile_playback'], {'loop': false, 'loopFrom': 3, 'loopTo': 3});
    });

    test('opening, splitting and undoing reconcile it', () async {
      final session = PracticeSession();
      await session.open(long(3, meta: {'mobile_playback': {'loop': true, 'loopFrom': 7, 'loopTo': 9}}));
      expect([session.loop, session.loopFrom, session.loopTo], [false, 2, 2]);
      session.edit((d) => d.splitMeasure(0));
      session.setLoop(true, from: 3, to: 3);
      session.undo();
      expect([session.loop, session.loopFrom, session.loopTo], [false, 2, 2]);
      session.redo();
      expect([session.loop, session.loopFrom, session.loopTo], [false, 2, 2]);
      session.dispose();
    });

    testWidgets('the loop editor opens even with stale bar numbers', (tester) async {
      final h = Harness();
      await h.session.open(long(4));
      h.session.loop = true;
      h.session.loopFrom = 7;
      h.session.loopTo = 9;
      late BuildContext context;
      await tester.pumpWidget(h.wrap(Builder(builder: (c) { context = c; return const Scaffold(); })));
      showLoopSheet(context, h.session);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('4小節'), findsNWidgets(2));
    });
  });

  group('B3: chord notes of unequal length or tie', () {
    test('a short upper tone keeps its own length through export and import', () {
      final score = importer.import(xml([xmlNote('C', 4, 4) + xmlNote('E', 4, 1, chord: true)]));
      final first = ScoreDocument.parse(jsonEncode(score));
      expect(shape(first, 0, 0), ['0/1+4/1:60:v0', '0/1+1/1:64:v1']);
      final again = ScoreDocument.parse(jsonEncode(importer.import(MusicXmlExporter().export(first.data))));
      expect(shape(again, 0, 0), shape(first, 0, 0));
    });

    test('tying only the lower tone keeps the tie and the upper tone\'s second attack', () {
      for (final swapped in [false, true]) {
        final low = xmlNote('C', 4, 2, tie: 'stop'), high = xmlNote('E', 4, 2);
        final second = swapped
          ? high + low.replaceFirst('<note>', '<note><chord/>')
          : low + high.replaceFirst('<note>', '<note><chord/>');
        final score = importer.import(xml([xmlNote('C', 4, 2, tie: 'start') + xmlNote('E', 4, 2, chord: true) + second]));
        final notes = PlaybackTimelineBuilder().build(score).notes;
        expect([for (final n in notes) '${n.pitch}@${n.start}+${n.duration}']..sort(),
          ['60@0.0+4.0', '64@0.0+2.0', '64@2.0+2.0'], reason: 'swapped: $swapped');
        expect(() => MusicXmlExporter().export(score), returnsNormally);
      }
    });

    // Each entry is one chord: its length and the ties of C4 and E4.
    void expectChain(List<(int, String?, String?)> chords, List<String> expected) {
      String note(String step, int duration, String? tie, {bool chord = false}) => tie == 'both'
        ? xmlNote(step, 4, duration, chord: chord, tie: 'stop').replaceFirst('<voice>', '<tie type="start"/><voice>')
        : xmlNote(step, 4, duration, chord: chord, tie: tie);
      List<String> sounds(Map<String, dynamic> score) => [
        for (final n in PlaybackTimelineBuilder().build(score).notes) '${n.pitch}@${n.start}+${n.duration}',
      ]..sort();
      for (var order = 0; order < 1 << chords.length; order++) {
        final written = StringBuffer();
        for (final (i, (duration, c, e)) in chords.indexed) {
          final swapped = order & (1 << i) != 0;
          written
            ..write(note(swapped ? 'E' : 'C', duration, swapped ? e : c))
            ..write(note(swapped ? 'C' : 'E', duration, swapped ? c : e, chord: true));
        }
        final score = importer.import(xml(['$written']));
        expect(sounds(score), expected, reason: 'order: $order');
        final again = importer.import(MusicXmlExporter().export(score));
        expect(sounds(again), expected, reason: 'round trip, order: $order');
      }
    }

    test('a tie joining a held tone mid-bar retriggers neither', () {
      expectChain([(1, 'start', null), (1, 'both', 'start'), (2, 'stop', 'stop')],
        ['60@0.0+4.0', '64@0.0+1.0', '64@1.0+3.0']);
    });

    test('a tie leaving a tied chord mid-bar retriggers neither', () {
      expectChain([(1, 'start', 'start'), (1, 'both', 'stop'), (2, 'stop', null)],
        ['60@0.0+4.0', '64@0.0+2.0', '64@2.0+2.0']);
    });

    test('tones tied all the way stay one chord', () {
      final score = importer.import(xml([
        xmlNote('C', 4, 2, tie: 'start') + xmlNote('E', 4, 2, chord: true, tie: 'start') +
        xmlNote('C', 4, 2, tie: 'stop') + xmlNote('E', 4, 2, chord: true, tie: 'stop'),
      ]));
      expect(shape(ScoreDocument.parse(jsonEncode(score)), 0, 0), ['0/1+2/1:60,64:v0', '2/1+2/1:60,64:v0']);
    });
  });

  group('B4: joining bars with an overlong note', () {
    ScoreDocument overlong() => doc([
      part('S', [bar(1, [ev('0', '5', [60])]), bar(2, [ev('0', '4', [62])])]),
      part('A', [bar(1, [ev('0', '4', [55])]), bar(2, [ev('0', '4', [57])])]),
    ]);

    test('the second bar starts after it and the result exports', () {
      final d = overlong();
      final original = d.encode();
      d.mergeMeasureWithNext(0);
      expect(shape(d, 0, 0), ['0+5:60:v0', '5+4:62:v0']);
      expect(shape(d, 1, 0), ['0+4:55:v0', '5+4:57:v0']);
      expect(d.measure(0, 0)['time_sig'], [9, 4]);
      expect(() => MusicXmlExporter().export(d.data), returnsNormally);
      d.undo();
      expect(d.encode(), original);
    });

    test('notes of one voice already overlapping are refused, changing nothing', () {
      final d = doc([part('S', [bar(1, [ev('0', '4', [60]), ev('2', '2', [62])]), bar(2, [ev('0', '4', [62])])])]);
      final original = d.encode();
      expect(() => d.mergeMeasureWithNext(0), throwsA(isA<FormatException>()));
      expect(d.encode(), original);
      expect(d.canUndo, false);
    });
  });

  test('B5: a failed write keeps the open song and its history', () async {
    final session = PracticeSession();
    final notices = <String>[];
    session.notices.listen(notices.add);
    await session.open(long(2), projectId: 'id');
    session.transpose(0, 0, 0, 0, 2);
    final open = session.score!;
    final xmlText = MusicXmlExporter().export(long(4).data);
    reply = (call) => call.method == 'saveProject' ? throw PlatformException(code: 'io', message: '容量がありません。') : null;
    expect(await session.replaceFromMusicXml(xmlText), false);
    await Future<void>.delayed(Duration.zero);
    expect(identical(session.score, open), true);
    expect(session.projectId, 'id');
    expect(open.canUndo, true);
    expect(session.measureCount, 2);
    expect(notices, contains('容量がありません。'));
    session.dispose();
  });

  group('S1: pickup bars', () {
    test('a one-beat pickup with a tie is one note and bar 2 starts at beat 1', () {
      final score = importer.import(xml([
        xmlNote('C', 4, 1, tie: 'start'),
        xmlNote('C', 4, 1, tie: 'stop') + xmlNote('D', 4, 3),
        xmlNote('E', 4, 4),
      ]));
      expect(score['staves'][0]['measures'][0]['time_sig'], [1, 4]);
      expect(score['staves'][0]['measures'][1]['time_sig'], [4, 4]);
      final plan = PlaybackTimelineBuilder().build(score);
      expect(plan.measureStarts, [0, 1, 5]);
      expect([for (final n in plan.notes.where((n) => n.pitch == 60)) '${n.start}+${n.duration}'], ['0.0+2.0']);
    });

    test('an eighth-note pickup marked implicit and a short last bar', () {
      final score = importer.import('<score-partwise><part id="P1">'
        '<measure number="0" implicit="yes"><attributes><divisions>2</divisions></attributes>${xmlNote('G', 4, 1)}</measure>'
        '<measure number="1">${xmlNote('C', 4, 8)}</measure>'
        '<measure number="2">${xmlNote('C', 4, 7)}</measure></part></score-partwise>');
      expect([for (final m in score['staves'][0]['measures']) m['time_sig']], [[1, 8], [4, 4], [7, 8]]);
    });
  });

  test('S2: a failed one-bar preview does not wedge the player', () async {
    final session = PracticeSession();
    await session.open(long(3));
    var fail = true;
    reply = (call) {
      if (call.method == 'play' && fail) { fail = false; throw PlatformException(code: 'audio'); }
      return call.method == 'playbackStatus' ? {'positionMs': 0, 'playing': true} : null;
    };
    await session.playMeasure(1);
    expect(session.previewMeasure, isNull);
    expect(session.prepared, false);
    calls.clear();
    await session.togglePlay();
    expect([session.transport.rangeFrom, session.transport.rangeTo], [0, 12]);
    final sent = calls.lastWhere((c) => c.method == 'play').arguments as Map;
    expect([for (final e in sent['events'] as List) e['pitch']], [60, 60, 60]);
    await session.transport.reset();
    session.dispose();
  });

  group('S3: settings of parts that are gone', () {
    Json settings() => {'mobile_playback': {'solo': ['B'], 'muted': ['B', 'S'], 'focus': 'B', 'focusMode': 'emphasis',
      'volumes': {'S': 0.3, 'B': 1.0}, 'instruments': {'B': 'organ', 'S': 'sine'}}};

    test('re-importing without the soloed part leaves the others sounding', () {
      final existing = long(2, meta: settings(), parts: ['S', 'B']);
      final merged = importer.mergeIntoExisting(existing, MusicXmlExporter().export(long(2).data));
      final saved = merged.data['meta']['mobile_playback'] as Map;
      expect(saved['solo'], isEmpty);
      expect(saved['muted'], ['S']);
      expect(saved['focus'], isNull);
      expect(saved['volumes'], isEmpty);
      expect(saved['instruments'], {'S': 'sine'});
    });

    test('opening filters them too, and keeps the piano', () async {
      final session = PracticeSession();
      await session.open(doc([part('S', [bar(1, [ev('0', '4', [60])])]),
        part('R', [bar(1, [ev('0', '4', [72])])], role: 'piano_rh'),
        part('L', [bar(1, [ev('0', '4', [48])])], role: 'piano_lh'),
      ], meta: {'mobile_playback': {'solo': ['B'], 'muted': ['piano'], 'focus': 'B', 'volumes': {'piano': 0.5}, 'focusMode': 'minus'}}));
      expect(session.solos, isEmpty);
      expect(session.muted, {'piano'});
      expect(session.focusPart, isNull);
      expect(session.volumes, {'piano': 0.5});
      session.dispose();
    });
  });

  group('S4: the play order is part of the edit history', () {
    test('undo takes back a repeat on a bar that a split made', () async {
      final session = PracticeSession();
      await session.open(long(1));
      session.edit((d) => d.splitMeasure(0));
      session.applyRepeats(true, [{'start': 2, 'end': 2, 'times': 2, 'endings': <dynamic>[]}]);
      expect(session.plan!.order, [0, 1, 1]);
      session.undo();
      expect(session.score!.data['meta']['repeat_override'], isNull);
      session.undo();
      expect(session.measureCount, 1);
      expect(session.plan!.order, [0]);
      expect(session.plan!.validRepeats, true);
      session.redo();
      session.redo();
      expect(session.plan!.order, [0, 1, 1]);
      session.dispose();
    });

    test('survives saving and reloading', () {
      final d = long(2);
      final original = d.encode();
      d.setRepeats(false, null);
      d.setRepeats(true, [{'start': 1, 'end': 2, 'times': 2, 'endings': <dynamic>[]}]);
      final reopened = ScoreDocument.fromProject(d.encodeProject());
      reopened.undo();
      expect(reopened.data['meta'], {'repeats_enabled': false});
      reopened.undo();
      expect(reopened.data['meta'], isEmpty);
      reopened.redo();
      reopened.redo();
      expect(reopened.data['meta']['repeat_override'], hasLength(1));
      expect(ScoreDocument.fromProject(jsonEncode(jsonDecode(original))).canUndo, false);
    });
  });

  test('S5: a line of another page that lost its only bar is removed, and comes back', () {
    final meta = {'layout': {'pages': [
      {'page': 1, 'systems': [{'index': 0, 'first_measure': 1, 'last_measure': 1}]},
      {'page': 2, 'systems': [{'index': 0, 'first_measure': 2, 'last_measure': 2}, {'index': 1, 'first_measure': 3, 'last_measure': 3}]},
    ]}};
    final d = doc([part('S', [
      for (var m = 1; m <= 3; m++) bar(m, [ev('0', '4', [60])])..['page'] = m == 1 ? 1 : 2..['system'] = m == 3 ? 1 : 0,
    ])], meta: meta);
    final original = d.encode();
    List<List<String>> ranges(ScoreDocument s) => [for (final p in s.data['meta']['layout']['pages'])
      [for (final y in p['systems']) '${y['first_measure']}-${y['last_measure']}']];
    d.mergeMeasureWithNext(0);
    expect(ranges(d), [['1-1'], ['2-2']]);
    final reopened = ScoreDocument.fromProject(d.encodeProject());
    reopened.undo();
    expect(reopened.encode(), original);
    reopened.redo();
    expect(ranges(reopened), [['1-1'], ['2-2']]);
  });

  test('S6: a lengthened note keeps its tie to what follows the absorbed ones', () {
    final d = doc([part('S', [bar(1, [
      ev('0', '1', [60], tieStart: true), ev('1', '1', [60], tieStart: true, tieStop: true),
      ev('2', '1', [60], tieStart: true, tieStop: true), ev('3', '1', [60], tieStop: true),
    ])])]);
    final original = d.encode();
    d.setDuration(0, 0, 0, f(3));
    expect(shape(d, 0, 0), ['0+3:60:v0', '3+1:60:v0']);
    expect(d.event(0, 0, 0)['tie_start'], true);
    expect(d.event(0, 0, 1)['tie_stop'], true);
    expect([for (final n in PlaybackTimelineBuilder().build(d.data).notes) n.duration], [4]);
    d.undo();
    expect(d.encode(), original);
  });

  group('S7: E♯, F♭, B♯ and C♭ keep their line', () {
    ScoreDocument one(int pitch) => doc([part('S', [bar(1, [ev('0', '4', [pitch])])])]);
    int pitch(ScoreDocument d) => (d.event(0, 0, 0)['pitches'] as List).single as int;
    String exported(ScoreDocument d) =>
      RegExp(r'<pitch>.*?</pitch>').firstMatch(MusicXmlExporter().export(d.data))![0]!;

    test('E4 -> ♯ -> ♮ returns to E4', () {
      final d = one(64);
      final original = d.encode();
      d.setAccidental(0, 0, 0, 0, 1, 0);
      expect(pitch(d), 65);
      expect(stepName(d.noteStep(0, 0, 0, 0, 0), 65), 'E♯4');
      expect(exported(d), '<pitch><step>E</step><alter>1</alter><octave>4</octave></pitch>');
      final again = importer.import(MusicXmlExporter().export(d.data));
      expect(again['staves'][0]['measures'][0]['events'][0]['spelling'], {'65': 2});
      final reopened = ScoreDocument.fromProject(d.encodeProject());
      reopened.undo();
      expect(reopened.encode(), original);
      reopened.redo();
      reopened.setAccidental(0, 0, 0, 0, 0, 0);
      expect(pitch(reopened), 64);
      expect(reopened.event(0, 0, 0).containsKey('spelling'), false);
    });

    test('C4 -> ♭ -> ♮ returns to C4', () {
      final d = one(60);
      d.setAccidental(0, 0, 0, 0, -1, 0);
      expect(pitch(d), 59);
      expect(exported(d), '<pitch><step>C</step><alter>-1</alter><octave>4</octave></pitch>');
      d.setAccidental(0, 0, 0, 0, 0, 0);
      expect(pitch(d), 60);
    });

    test('B♭ in C major exports on the B line', () {
      final d = one(71);
      d.setAccidental(0, 0, 0, 0, -1, 0);
      expect(exported(d), '<pitch><step>B</step><alter>-1</alter><octave>4</octave></pitch>');
    });

    test('a drag to the F line respells E♯ as F', () {
      final d = one(64);
      d.setAccidental(0, 0, 0, 0, 1, 0);
      d.setPitch(0, 0, 0, 0, 65);
      expect(d.noteStep(0, 0, 0, 0, 0), stepOf(65, 0));
      expect(exported(d), '<pitch><step>F</step><octave>4</octave></pitch>');
      d.undo();
      expect(d.noteStep(0, 0, 0, 0, 0), stepOf(64, 0));
    });
  });

  test('N2: history that would give two things one ID is rejected', () {
    final d = long(2)..splitMeasure(0);
    final saved = jsonDecode(d.encodeProject()) as Json;
    final partId = saved['_choir_mobile_document']['parts'][0]['part_id'];
    saved['_choir_mobile_history']['undo'][0][0]['staves'][0]['after'][0]['notes'][0]['pitch_ids'][0] = partId;
    saved['_choir_mobile_document']['parts'][0]['measures'][0]['notes'][0]['pitch_ids'][0] = 'other';
    expect(() => ScoreDocument.fromProject(jsonEncode(saved)), throwsA(isA<FormatException>()));

    // The same in the history of an edit inside one bar.
    final note = long(1)..noteToRest(0, 0, 0)..restToNote(0, 0, 0, 62);
    final bars = jsonDecode(note.encodeProject()) as Json;
    bars['_choir_mobile_history']['undo'][0][0]['before'][0]['pitch_ids'][0] =
      bars['_choir_mobile_document']['parts'][0]['part_id'];
    expect(() => ScoreDocument.fromProject(jsonEncode(bars)), throwsA(isA<FormatException>()));
  });
}
