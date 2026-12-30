import 'dart:convert';
import 'package:choir_mobile/app/clef_key_sheet.dart';
import 'package:choir_mobile/app/practice_tab.dart';
import 'package:choir_mobile/score.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'support/harness.dart';

const lines = [100.0, 110.0, 120.0, 130.0, 140.0];

/// A note printed on [steps] (0: bottom line) of a staff.
Map<String, dynamic> on(List<int> steps, List<int> pitches, {String onset = '0', String duration = '4', double x = 50,
    int written = 0, bool start = false, bool stop = false, bool heads = true}) => {
  'onset': onset, 'duration': duration, 'pitches': pitches, 'voice': 0,
  if (start) 'tie_start': true, if (stop) 'tie_stop': true,
  'place': {'x': x, if (heads) 'heads': [for (var i = 0; i < steps.length; i++)
    {'pitch': pitches[i] + written, 'x': x + i, 'y': 140.0 - 5 * steps[i], 'confidence': 0.9, 'snapped': true}]},
};

Map<String, dynamic> bar(int number, List<Map<String, dynamic>> events, {String clef = 'G', int key = 0}) => {
  'number': number, 'page': 1, 'system': 0, 'time_sig': [4, 4], 'key_fifths': key, 'clef': clef,
  'bounds': {'x0': 0.0, 'lines0': lines, 'x1': 400.0, 'lines1': lines}, 'events': events,
};

Map<String, dynamic> staff(String id, String name, List<Map<String, dynamic>> measures, {String clef = 'G', int shift = 0}) =>
  {'id': id, 'name': name, 'role': 'voice', 'clef': clef, 'octave_shift': shift, 'measures': measures};

ScoreDocument doc(List<Map<String, dynamic>> staves) => ScoreDocument.parse(jsonEncode({'title': 'Clefs', 'staves': staves}));

List<int> pitches(ScoreDocument d, int s, int m, [int e = 0]) => (d.event(s, m, e)['pitches'] as List).cast<int>();
List<Map> headsOf(ScoreDocument d, int s, int m, [int e = 0]) => (d.event(s, m, e)['place']['heads'] as List).cast<Map>();
/// The line or space a note is drawn on, from the bottom line.
int step(ScoreDocument d, int s, int m, [int e = 0, int p = 0]) => d.noteStep(s, m, e, p, d.fifthsOf(s, m)) - d.bottomStep(s, m);

/// Everything about the heads but the pitch.
List<Map> placesOf(ScoreDocument d) => [
  for (final s in d.staves) for (final m in s['measures'] as List) for (final e in m['events'] as List)
    for (final h in e['place']['heads'] as List? ?? const []) {...h as Map}..remove('pitch'),
];

/// Undo to the start and redo to the end are exact, also after reopening.
void roundTrip(ScoreDocument d, Object? original) {
  final edited = jsonDecode(d.encode());
  final saved = d.encodeProject();
  expect(jsonDecode(saved)['_choir_mobile_history']['version'], 5);
  for (final doc in [d, ScoreDocument.fromProject(saved)]) {
    expect(jsonDecode(doc.encode()), edited);
    while (doc.canUndo) { doc.undo(); }
    expect(jsonDecode(doc.encode()), original);
    final undone = ScoreDocument.fromProject(doc.encodeProject());
    while (undone.canRedo) { undone.redo(); }
    expect(jsonDecode(undone.encode()), edited);
    while (doc.canRedo) { doc.redo(); }
    expect(jsonDecode(doc.encode()), edited);
  }
}

void main() {
  group('setClefRange', () {
    ScoreDocument bass() => doc([staff('B', 'Bass', [
      // The second note has a sharp.
      bar(1, [on([0], [64], duration: '2'), on([1], [66], onset: '2', duration: '2', x: 200)]),
      bar(2, [on([0, 2], [64, 67], start: true)]),
      bar(3, [on([0, 2], [64, 67], stop: true)]),
    ])]);

    test('G to F keeps every note on its line and recomputes the pitches', () {
      final d = bass();
      final original = jsonDecode(d.encode()), places = placesOf(d);
      d.setClefRange(0, 0, 2, 'F');
      expect(d.revision, 1);
      expect(pitches(d, 0, 0), [43]); // G2 on the bottom line
      expect(pitches(d, 0, 0, 1), [46]); // still a sharp: A♯2
      expect(pitches(d, 0, 1), [43, 47]);
      expect([step(d, 0, 0), step(d, 0, 0, 1), step(d, 0, 1), step(d, 0, 1, 0, 1)], [0, 1, 0, 2]);
      expect(headsOf(d, 0, 1).map((h) => h['pitch']), [43, 47]);
      expect(placesOf(d), places);
      expect(d.staves[0]['clef'], 'F');
      expect(d.staves[0]['octave_shift'], 0);
      expect([for (final m in d.measures(0)) m['clef']], ['F', 'F', 'F']);
      expect(d.event(0, 1, 0)['tie_start'], isTrue);
      expect(d.event(0, 2, 0)['tie_stop'], isTrue);
      roundTrip(d, original);
    });

    test('notes follow the key of the bar under the new clef', () {
      // D major: F♯4, C♯5, C♮5 and D5 in treble clef are A2, E3, E♮3 and F♯3 in bass clef.
      final d = doc([staff('B', 'Bass', [bar(1, [on([1], [66], duration: '1'), on([5], [73], onset: '1', duration: '1'),
        on([5], [72], onset: '2', duration: '1'), on([6], [74], onset: '3', duration: '1')], key: 2)])]);
      d.setClefRange(0, 0, 0, 'F');
      expect([for (var e = 0; e < 4; e++) pitches(d, 0, 0, e).single], [45, 52, 52, 54]);
      expect([for (var e = 0; e < 4; e++) step(d, 0, 0, e)], [1, 5, 5, 6]);
    });

    test('notes far below the staff keep their lines too', () {
      final d = doc([staff('LH', 'Left', [bar(1, [on([-22, -13, -9], [26, 41, 48])])])]);
      d.setClefRange(0, 0, 0, 'F');
      expect(pitches(d, 0, 0), [5, 21, 28]);
      expect([for (var p = 0; p < 3; p++) step(d, 0, 0, 0, p)], [-22, -13, -9]);
    });

    test('some bars keep the staff clef and lose the ties at their ends', () {
      final d = bass();
      final original = jsonDecode(d.encode());
      d.setClefRange(0, 2, 2, 'F');
      expect(pitches(d, 0, 1), [64, 67]);
      expect(pitches(d, 0, 2), [43, 47]);
      expect(d.staves[0]['clef'], 'G');
      expect(d.event(0, 1, 0).containsKey('tie_start'), isFalse);
      expect(d.event(0, 2, 0).containsKey('tie_stop'), isFalse);
      roundTrip(d, original);
      d.undo();
      expect(d.canUndo, isFalse);
      expect(jsonDecode(d.encode()), original);
    });

    test('a tie the wrong clef had broken joins again', () {
      final d = doc([staff('B', 'Bass', [
        bar(1, [on([0, 2], [64, 67], start: true)]),
        bar(2, [on([0, 2], [43, 47], stop: true)], clef: 'F'),
      ])]);
      d.setClefRange(0, 0, 0, 'F');
      expect(d.event(0, 0, 0)['tie_start'], isTrue);
      expect(d.event(0, 1, 0)['tie_stop'], isTrue);
      expect(d.tieTarget(0, 0, 0), (measure: 1, event: 0));
    });

    test('G to G8vb sounds an octave lower and keeps the written notes', () {
      final d = doc([staff('T', 'Tenor', [
        bar(1, [on([5], [72], duration: '2'), on([4], [70], onset: '2', duration: '2')]),
        // No heads were found in this bar.
        bar(2, [on([5], [72], heads: false)]),
      ])]);
      final original = jsonDecode(d.encode()), places = placesOf(d);
      d.setClefRange(0, 0, 1, 'G8vb');
      expect([pitches(d, 0, 0), pitches(d, 0, 0, 1), pitches(d, 0, 1)], [[60], [58], [60]]);
      expect([headsOf(d, 0, 0).single['pitch'], headsOf(d, 0, 0, 1).single['pitch']], [72, 70]);
      expect(placesOf(d), places);
      expect([step(d, 0, 0), step(d, 0, 0, 1), step(d, 0, 1)], [5, 4, 5]);
      expect(d.staves[0]['clef'], 'G8vb');
      expect(d.staves[0]['octave_shift'], -1);
      expect(d.measure(0, 0).containsKey('octave_shift'), isFalse);
      roundTrip(d, original);
      // And back again.
      d.setClefRange(0, 0, 1, 'G');
      expect([pitches(d, 0, 0), pitches(d, 0, 0, 1), pitches(d, 0, 1)], [[72], [70], [72]]);
      expect(d.staves[0]['octave_shift'], 0);
    });

    test('notes without heads stay on their lines in a partly changed staff', () {
      final d = doc([staff('T', 'Tenor', [
        bar(1, [on([5], [72])]),
        bar(2, [on([5], [72], duration: '2'), on([4], [71], onset: '2', duration: '2', heads: false)]),
        bar(3, [on([5], [72], heads: false)]),
      ])]);
      final original = jsonDecode(d.encode());
      d.setClefRange(0, 1, 2, 'G8vb');
      expect([pitches(d, 0, 0), pitches(d, 0, 1), pitches(d, 0, 1, 1), pitches(d, 0, 2)], [[72], [60], [59], [60]]);
      expect([step(d, 0, 0), step(d, 0, 1), step(d, 0, 1, 1), step(d, 0, 2)], [5, 5, 4, 5]);
      expect(d.staves[0]['octave_shift'], 0);
      roundTrip(d, original);
      d.setClefRange(0, 0, 2, 'F');
      expect([for (var m = 0; m < 3; m++) step(d, 0, m)], [5, 5, 5]);
      expect([for (var m = 0; m < 3; m++) pitches(d, 0, m).single], [52, 52, 52]);
      expect(d.measure(0, 2).containsKey('octave_shift'), isFalse);
    });

    test('bad input and a clef that is already there change nothing', () {
      final d = bass();
      final original = d.encode();
      for (final bad in <void Function()>[
        () => d.setClefRange(1, 0, 0, 'F'), () => d.setClefRange(-1, 0, 0, 'F'), () => d.setClefRange(0, 2, 1, 'F'),
        () => d.setClefRange(0, 0, 3, 'F'), () => d.setClefRange(0, -1, 0, 'F'), () => d.setClefRange(0, 0, 0, 'X'),
        () => d.setKeySignatureRange(0, 0, 8), () => d.setKeySignatureRange(0, 3, 1), () => d.setKeySignatureRange(0, 0, 1, staff: 1),
      ]) { expect(bad, throwsFormatException); }
      d.setClefRange(0, 0, 2, 'G');
      expect(d.encode(), original);
      expect(d.canUndo, isFalse);
      expect(d.revision, 0);
    });
  });

  group('setKeySignatureRange', () {
    ScoreDocument choir() => doc([
      staff('S', 'Soprano', [
        // F, C, and B♭ and F♯ with accidentals.
        bar(1, [on([1], [65], duration: '1'), on([5], [72], onset: '1', duration: '1'),
          on([4], [70], onset: '2', duration: '1'), on([1], [66], onset: '3', duration: '1')]),
        bar(2, [on([1], [65], start: true)]),
        bar(3, [on([1], [65], stop: true)]),
      ]),
      staff('T', 'Tenor', [for (var i = 1; i <= 3; i++) bar(i, [on([1], [53], written: 12)], clef: 'G8vb')], clef: 'G8vb', shift: -1),
    ]);

    test('C to D major raises F and C on every staff and keeps accidentals', () {
      final d = choir();
      final original = jsonDecode(d.encode()), places = placesOf(d);
      d.setKeySignatureRange(0, 2, 2);
      expect([for (var e = 0; e < 4; e++) pitches(d, 0, 0, e).single], [66, 73, 70, 66]);
      expect([for (var e = 0; e < 4; e++) step(d, 0, 0, e)], [1, 5, 4, 1]);
      expect(headsOf(d, 0, 0, 1).single['pitch'], 73);
      expect(pitches(d, 1, 0), [54]);
      expect(headsOf(d, 1, 0).single['pitch'], 66);
      expect([for (final s in d.staves) for (final m in s['measures'] as List) m['key_fifths']], everyElement(2));
      expect(d.event(0, 1, 0)['tie_start'], isTrue);
      expect(placesOf(d), places);
      // D major would write B♭ as A♯.
      expect(d.event(0, 0, 2)['spelling'], {'70': 6});
      roundTrip(d, original);
    });

    test('a range or one staff changes only its bars', () {
      final d = choir();
      final original = jsonDecode(d.encode());
      d.setKeySignatureRange(1, 1, 1);
      expect([pitches(d, 0, 1), pitches(d, 0, 2), pitches(d, 1, 1), pitches(d, 1, 2)], [[66], [65], [54], [53]]);
      expect(d.event(0, 1, 0).containsKey('tie_start'), isFalse);
      expect(d.event(0, 2, 0).containsKey('tie_stop'), isFalse);
      d.setKeySignatureRange(0, 2, -1, staff: 1);
      expect([for (final m in d.measures(1)) m['key_fifths']], [-1, -1, -1]);
      expect([for (final m in d.measures(0)) m['key_fifths']], [0, 1, 0]);
      roundTrip(d, original);
    });

    test('a note moved by hand stays on the line it was moved to', () {
      final d = choir();
      // F4 made G♯4; its head keeps the old height.
      d.setPitch(0, 0, 0, 0, 68, letter: 4);
      expect(step(d, 0, 0), 2);
      final before = [for (var e = 0; e < 4; e++) step(d, 0, 0, e)];
      for (final fifths in [2, -3, 7, -7, 0]) {
        d.setKeySignatureRange(0, 2, fifths);
        expect([for (var e = 0; e < 4; e++) step(d, 0, 0, e)], before);
      }
      d.setClefRange(0, 0, 2, 'C');
      expect([for (var e = 0; e < 4; e++) step(d, 0, 0, e)], before);
      expect(jsonDecode(ScoreDocument.fromProject(d.encodeProject()).encode()), jsonDecode(d.encode()));
    });
  });

  test('damaged history is refused', () {
    final d = doc([staff('S', 'S', [bar(1, [on([0], [64])])])]);
    d.setClefRange(0, 0, 0, 'F');
    for (final damage in <void Function(Map)>[
      (s) => s['notes'][0]['after']['pitches'] = [200],
      (s) => s['notes'][0]['after']['pitches'] = [43, 47],
      (s) => s['notes'][0]['after']['pitches'] = [44],
      (s) => s['bars'][0]['after']['clef'] = 3,
      (s) => s['part']['id'] = 'x',
    ]) {
      final saved = jsonDecode(d.encodeProject()) as Map;
      damage(saved['_choir_mobile_history']['undo'][0][0]['staves'][0] as Map);
      expect(() => ScoreDocument.fromProject(jsonEncode(saved)), throwsFormatException);
    }
  });

  test('key names', () {
    expect([keyLabel(2), keyLabel(0), keyLabel(-1)], ['♯2（ニ長調 / ロ短調）', '♮（ハ長調 / イ短調）', '♭1（ヘ長調 / ニ短調）']);
  });

  group('the sheet', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('jp.choiromr.mobile/score');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const pdf = MethodChannel('jp.choiromr.mobile/pdf');
    setUp(() { for (final c in [channel, pdf]) { messenger.setMockMethodCallHandler(c, (call) async => null); } });
    tearDown(() { for (final c in [channel, pdf]) { messenger.setMockMethodCallHandler(c, null); } });

    Future<Harness> open(WidgetTester tester, {Size size = const Size(412, 915)}) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final h = Harness();
      await h.session.open(ScoreDocument.parse(jsonEncode({'title': 'Clefs',
        'meta': {'source_hash': 'a' * 64, 'source_pages': 1, 'layout': {'pages': [{'page': 1, 'width': 1920, 'height': 2715,
          'systems': [{'index': 0, 'x0': 0, 'x1': 800, 'y0': 60, 'y1': 280, 'first_measure': 1, 'last_measure': 3}]}]}},
        'staves': [for (final name in ['Soprano', 'Bass'])
          staff(name[0], name, [for (var i = 1; i <= 3; i++) bar(i, [on([1], [65])], key: i == 3 ? 1 : 0)])],
      })));
      await tester.pumpWidget(h.wrap(const PracticeTab()));
      await tester.pumpAndSettle();
      return h;
    }

    Future<void> tap(WidgetTester tester, Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.pumpAndSettle();
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    Future<void> openSheet(WidgetTester tester) async {
      await tap(tester, find.byTooltip('その他'));
      await tap(tester, find.text('音部記号・調号を直す'));
      expect(find.byType(SegmentedButton<bool>), findsOneWidget);
    }

    Future<void> choose(WidgetTester tester, String label) => tap(tester, find.widgetWithText(ChoiceChip, label));

    Future<void> apply(WidgetTester tester) async {
      await tester.scrollUntilVisible(find.text('適用'), 80, scrollable: find.byType(Scrollable).last);
      await tap(tester, find.text('適用'));
      expect(find.byType(SegmentedButton<bool>), findsNothing);
    }

    bool selected(WidgetTester tester, String label) => tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, label)).selected;

    for (final size in [const Size(320, 568), const Size(412, 915), const Size(1280, 800)]) {
      testWidgets('changes the clef and the key and undoes both at ${size.width.toInt()} px', (tester) async {
        final h = await open(tester, size: size);
        final score = h.session.score!;
        final notices = <String>[];
        h.session.notices.listen(notices.add);
        await openSheet(tester);
        expect(selected(tester, 'Soprano'), isTrue);
        expect(selected(tester, 'ト音記号 (G)'), isTrue);
        expect(selected(tester, '曲全体'), isTrue);
        await choose(tester, 'Bass');
        await choose(tester, 'ヘ音記号 (F)');
        await apply(tester);
        expect(notices.single, 'Bassの音部記号をヘ音記号 (F)に直しました（曲全体）。');
        expect([for (var m = 0; m < 3; m++) pitches(score, 1, m).single], [45, 45, 45]);
        expect(pitches(score, 0, 0), [65]);

        await openSheet(tester);
        await tap(tester, find.text('調号'));
        await tap(tester, find.byKey(const ValueKey('key-signature')));
        await tap(tester, find.text(keyLabel(2)).last);
        await choose(tester, '次の調号変更まで');
        await apply(tester);
        for (final s in [0, 1]) { expect([for (final m in score.measures(s)) m['key_fifths']], [2, 2, 1]); }
        expect([for (var m = 0; m < 3; m++) pitches(score, 0, m).single], [66, 66, 65]);

        for (var i = 0; i < 2; i++) {
          await tap(tester, find.byTooltip('その他'));
          await tap(tester, find.text('元に戻す'));
        }
        expect(score.canUndo, isFalse);
        expect([pitches(score, 0, 0), pitches(score, 1, 0)], [[65], [65]]);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('opens from edit mode at the edited bar', (tester) async {
      final h = await open(tester);
      final score = h.session.score!;
      await tap(tester, find.byTooltip('音を直す'));
      await tap(tester, find.byTooltip('次の小節'));
      await openSheet(tester);
      expect(find.text('範囲（いまは2小節）'), findsOneWidget);
      await choose(tester, 'テノール (G8vb)');
      await choose(tester, 'この小節から最後まで');
      await apply(tester);
      expect([for (final m in score.measures(0)) m['clef']], ['G', 'G8vb', 'G8vb']);
      expect([for (var m = 0; m < 3; m++) pitches(score, 0, m).single], [65, 53, 53]);
      await tap(tester, find.byTooltip('元に戻す'));
      expect([for (final m in score.measures(0)) m['clef']], ['G', 'G', 'G']);
      expect(tester.takeException(), isNull);
    });
  });
}
