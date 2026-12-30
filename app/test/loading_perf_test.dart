import 'dart:async';
import 'dart:convert';
import 'package:choir_mobile/app/bar_model.dart';
import 'package:choir_mobile/app/practice_session.dart';
import 'package:choir_mobile/app/score_sheet.dart';
import 'package:choir_mobile/app/theme.dart';
import 'package:choir_mobile/chord_timeline.dart';
import 'package:choir_mobile/image_size.dart';
import 'package:choir_mobile/just_intonation.dart';
import 'package:choir_mobile/main.dart';
import 'package:choir_mobile/playback_timeline.dart';
import 'package:choir_mobile/score.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const lines = [100.0, 110.0, 120.0, 130.0, 140.0];
const scoreChannel = MethodChannel('jp.choiromr.mobile/score');
const pdfChannel = MethodChannel('jp.choiromr.mobile/pdf');

Map<String, dynamic> note(String onset, int pitch, double x, double y, {bool snapped = true}) => {
  'onset': onset, 'duration': '1', 'pitches': [pitch], 'voice': 0,
  'place': {'x': x, 'heads': [{'pitch': pitch, 'x': x, 'y': y, 'confidence': 1.0, 'snapped': snapped}]}};

Map<String, dynamic> bar(int m, int? page, List<Map<String, dynamic>> events, {bool placed = true}) => {
  'number': m + 1, if (page != null) 'page': page, 'system': 0, 'time_sig': [4, 4], 'key_fifths': 1, 'clef': 'G',
  if (placed) 'bounds': {'x0': 200.0, 'lines0': lines, 'x1': 600.0, 'lines1': lines, 'snapped0': true, 'snapped1': true},
  'events': events};

/// Six bars over three pages; bar 2 names its page only in the alto, bar 5 has
/// no position.
Map<String, dynamic> pagedScore() {
  const pages = [1, 1, 2, 2, 3, 3];
  return {
    'title': 'ページ', 'tempo_bpm': 90,
    'meta': {'source_hash': 'f' * 64, 'source_pages': 3, 'layout': {'pages': [
      for (var p = 1; p <= 3; p++) {'page': p, 'width': 1920, 'height': 2715, 'systems': [
        {'index': 0, 'x0': 200, 'x1': 600, 'y0': 80, 'y1': 250}]},
    ]}},
    'staves': [
      for (final (id, pitch) in [('S', 76), ('A', 72), ('T', 67)])
        {'id': id, 'name': id, 'role': 'voice', 'measures': [
          for (var m = 0; m < 6; m++) bar(m, id == 'S' && m == 2 ? null : pages[m], placed: m != 5, [
            note('0', pitch, 250, 135),
            // Out of key and far above the staff: an accidental and ledger lines.
            note('1', pitch + 6, 330, 60, snapped: false),
            {'onset': '2', 'duration': '2', 'pitches': [], 'voice': 0, 'place': {'x': 450.0}},
          ]),
        ]},
    ],
  };
}

List<Object> describe(NoteMark m) => [m.center, m.size, m.ledgers.toString(), m.accidental, m.suspect, m.measure, m.start, m.end, m.rest];

Uint8List jpeg(int width, int height, {int sof = 0xC0}) => Uint8List.fromList([
  0xFF, 0xD8,
  0xFF, 0xE0, 0x00, 0x06, 1, 2, 3, 4, // APP0
  0xFF, 0xFF, 0xDB, 0x00, 0x03, 0, // fill byte, then DQT
  0xFF, sof, 0x00, 0x0B, 8, height >> 8, height & 0xFF, width >> 8, width & 0xFF, 1, 1, 0x11, 0,
]);

/// A blank 96x136 page.
final png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAGAAAACICAAAAAA95LELAAAASElEQVR42u3NMQ0AAAwDoPo33arYsQQMkB6LQCAQCAQCgUAgEAgEAoFAIBAIBAKBQCAQCAQCgUAgEAgEAoFAIBAIBAKBQPA/GN2yz+9gJFWmAAAAAElFTkSuQmCC');

void main() {
  test('noteMarksForPage gives the marks of noteMarks, page by page', () {
    final score = ScoreDocument.parse(jsonEncode(pagedScore()));
    final layout = score.data['meta']['layout'] as Map;
    final all = noteMarks(score, layout);
    expect(all.keys, unorderedEquals([1, 2, 3]));
    for (var page = 0; page <= 4; page++) {
      expect(noteMarksForPage(score, layout, page).map(describe).toList(), (all[page] ?? const []).map(describe).toList(),
        reason: 'page $page');
    }
    expect(noteMarksForPage(score, layout, 2).map((m) => m.measure).toSet(), {2, 3});
  });

  test('a saved score loads with and without edit history', () {
    final fresh = ScoreDocument.parse(jsonEncode(pagedScore()));
    final saved = fresh.encodeProject();
    expect(jsonDecode(saved)['_choir_mobile_history'], {'version': 3, 'undo': [], 'redo': []});
    final plain = ScoreDocument.fromProject(saved);
    expect(plain.canUndo || plain.canRedo, isFalse);
    expect(plain.encodeProject(), saved);
    plain.transpose(0, 0, 0, 0, 1);
    plain.undo();
    expect(plain.data, fresh.data);

    fresh.transpose(0, 0, 0, 0, 1);
    fresh.transpose(1, 1, 0, 0, -1);
    fresh.undo();
    final edited = fresh.encodeProject();
    final restored = ScoreDocument.fromProject(edited);
    expect(restored.encodeProject(), edited);
    expect(restored.canUndo && restored.canRedo, isTrue);
    restored.undo();
    expect(restored.events(0, 0)[0]['pitches'], [76]);
    restored.redo(); restored.redo();
    expect(restored.events(1, 1)[0]['pitches'], [71]);

    // A history that does not fit the notes is still refused.
    final broken = jsonDecode(edited) as Map;
    broken['_choir_mobile_history']['undo'][0][0]['after'] = 90;
    expect(() => ScoreDocument.fromProject(jsonEncode(broken)), throwsFormatException);
  });

  test('imageAspectRatio reads PNG and JPEG headers', () {
    expect(imageAspectRatio(png), 96 / 136);
    for (final sof in [0xC0, 0xC1, 0xC2]) {
      expect(imageAspectRatio(jpeg(1131, 1600, sof: sof)), 1131 / 1600);
    }
    // A view into a larger buffer.
    expect(imageAspectRatio(Uint8List.sublistView(Uint8List.fromList([9, 9, 9, ...jpeg(300, 200)]), 3)), 1.5);
    final whole = jpeg(1131, 1600);
    for (var n = 0; n < whole.length - 4; n++) {
      expect(imageAspectRatio(Uint8List.sublistView(whole, 0, n)), isNull, reason: 'cut at $n');
    }
    expect(imageAspectRatio(Uint8List.sublistView(png, 0, 20)), isNull);
    expect(imageAspectRatio(jpeg(0, 1600)), isNull);
    expect(imageAspectRatio(Uint8List.fromList(List.filled(64, 7))), isNull);
    expect(imageAspectRatio(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xDA, 0, 2, 0, 0])), isNull);
    expect(imageAspectRatio(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 0, 0, 0, 0])), isNull);
  });

  testWidgets('tuning and chord names are built when asked for, with the same result', (tester) async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(scoreChannel, (call) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(scoreChannel, null));
    final session = PracticeSession();
    addTearDown(session.dispose);
    expect(session.chordLabelAt(0), isNull);
    expect(session.tunedTriadAt(0), isFalse);

    // Soprano E, alto C, tenor G: a C major triad on each bar's first beat.
    await session.open(ScoreDocument.parse(jsonEncode(pagedScore())));
    final reference = PlaybackTimelineBuilder().build(session.score!.data);
    final tuning = JustIntonationPlan.build(reference.notes);
    final chords = ChordTimeline.build(reference.notes);
    expect(tuning.tunedNotes, greaterThan(0));
    final beats = [0.0, 0.5, 1.0, 2.5, 4.0, 9.0, 100.0];
    List<double> cents() => [for (final n in session.plan!.notes) n.cents];

    expect(cents(), everyElement(0));
    for (final beat in beats) {
      expect(session.chordLabelAt(beat), chords.labelAt(beat), reason: 'beat $beat');
      expect(session.tunedTriadAt(beat), tuning.chordAt(beat) != null, reason: 'beat $beat');
    }
    expect(session.chordLabelAt(0), 'C/G');
    expect(cents(), everyElement(0));

    session.setJustIntonation(true);
    expect(cents(), tuning.cents);
    session.setJustIntonation(false);
    expect(cents(), everyElement(0));
    session.setJustIntonation(true);
    expect(cents(), tuning.cents);

    // An edit rebuilds the plan, the tuning and the names.
    session.transpose(0, 0, 0, 0, -2);
    final changed = PlaybackTimelineBuilder().build(session.score!.data);
    expect(cents(), JustIntonationPlan.build(changed.notes).cents);
    expect(session.chordLabelAt(0), ChordTimeline.build(changed.notes).labelAt(0));
    expect(session.chordLabelAt(0), isNot('C/G'));
    expect(session.tunedTriadAt(0), isFalse);
    await tester.pumpAndSettle();
  });

  testWidgets('the page on screen is loaded first, its neighbor after it', (tester) async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final requested = <int>[];
    final replies = <int, Completer<Uint8List>>{};
    messenger.setMockMethodCallHandler(scoreChannel, (call) async => null);
    messenger.setMockMethodCallHandler(pdfChannel, (call) {
      final page = (call.arguments as Map)['page'] as int;
      requested.add(page);
      return (replies[page] = Completer<Uint8List>()).future;
    });
    addTearDown(() { for (final c in [scoreChannel, pdfChannel]) { messenger.setMockMethodCallHandler(c, null); } });
    final session = PracticeSession();
    addTearDown(session.dispose);
    await session.open(ScoreDocument.parse(jsonEncode(pagedScore())));
    await tester.pumpWidget(MaterialApp(theme: ototoriTheme(Brightness.light), home: Scaffold(body: ScoreSheet(session: session))));
    await tester.pump();
    expect(requested, [0]);
    replies[0]!.complete(png);
    await tester.pump();
    await tester.pump();
    expect(requested, [0, 1]);
    expect(find.byType(Image), findsOneWidget);
    replies[1]!.complete(png);
    await tester.pump();
    await tester.pump(); // Page 3 is not near yet: it is not requested.
    expect(requested, [0, 1]);
    expect(find.byType(Image), findsNWidgets(2));
  });

  testWidgets('a tapped song shows that it is loading and loads once', (tester) async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final project = Completer<String>();
    var loads = 0;
    messenger.setMockMethodCallHandler(scoreChannel, (call) async {
      if (call.method == 'listProjects') return [{'id': 'one', 'title': '合唱曲', 'updated': 1}];
      if (call.method == 'loadProject') { loads++; return project.future; }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(scoreChannel, null));
    await tester.pumpWidget(const OtotoriApp());
    await tester.pumpAndSettle();
    await tester.tap(find.text('ライブラリ'));
    await tester.pumpAndSettle();
    final spinner = find.descendant(of: find.byType(Dismissible), matching: find.byType(CircularProgressIndicator));
    expect(spinner, findsNothing);
    await tester.tap(find.text('合唱曲'));
    await tester.pump();
    expect(spinner, findsOneWidget);
    await tester.tap(find.text('合唱曲'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(loads, 1);
    final score = pagedScore();
    (score['meta'] as Map)..remove('source_hash')..remove('layout');
    project.complete(jsonEncode(score));
    await tester.pumpAndSettle();
    expect(spinner, findsNothing);
    expect(tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex, 2);
    expect(tester.takeException(), isNull);
  });
}
