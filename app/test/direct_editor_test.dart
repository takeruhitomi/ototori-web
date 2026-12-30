import 'dart:convert';
import 'package:choir_mobile/app/bar_editor.dart';
import 'package:choir_mobile/app/direct_editor_dock.dart';
import 'package:choir_mobile/app/direct_editor_overlay.dart';
import 'package:choir_mobile/app/player_bar.dart';
import 'package:choir_mobile/app/practice_tab.dart';
import 'package:choir_mobile/app/score_sheet.dart';
import 'package:choir_mobile/musicxml_export.dart';
import 'package:choir_mobile/score.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'support/harness.dart';

/// A blank 96x136 page.
final png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAGAAAACICAAAAAA95LELAAAASElEQVR42u3NMQ0AAAwDoPo33arYsQQMkB6LQCAQCAQCgUAgEAgEAoFAIBAIBAKBQCAQCAQCgUAgEAgEAoFAIBAIBAKBQPA/GN2yz+9gJFWmAAAAAElFTkSuQmCC');

const width = 1920.0, height = 2715.0;
const soprano = [100.0, 110.0, 120.0, 130.0, 140.0], alto = [200.0, 210.0, 220.0, 230.0, 240.0];

Map<String, dynamic> head(int pitch, double x, double y) => {'pitch': pitch, 'x': x, 'y': y, 'confidence': 1.0, 'snapped': true};

Map<String, dynamic> note(String onset, String duration, int pitch, double x, double y) =>
  {'onset': onset, 'duration': duration, 'pitches': [pitch], 'voice': 0, 'place': {'x': x, 'heads': [head(pitch, x, y)]}};

Map<String, dynamic> bar(int number, List<double> lines, List<Map<String, dynamic>> events) => {
  'number': number, 'page': 1, 'system': 0, 'time_sig': [4, 4], 'key_fifths': 0, 'clef': 'G',
  'bounds': {'x0': 200.0 + (number - 1) * 400, 'lines0': lines, 'x1': 600.0 + (number - 1) * 400, 'lines1': lines,
    'snapped0': true, 'snapped1': true},
  'events': events,
};

/// [score] with a piano under the voices; its right hand has a head that was
/// not found on the image in each bar.
Map<String, dynamic> withPiano({bool voices = true}) {
  const rh = [330.0, 340.0, 350.0, 360.0, 370.0], lh = [430.0, 440.0, 450.0, 460.0, 470.0];
  Map<String, dynamic> unsure(Map<String, dynamic> note) {
    ((note['place'] as Map)['heads'] as List).first['snapped'] = false;
    return note;
  }
  final data = score();
  ((data['meta'] as Map)['layout']['pages'][0]['systems'][0] as Map)['y1'] = 500;
  data['staves'] = [
    if (voices) ...data['staves'] as List,
    {'id': 'P1', 'name': 'Piano', 'role': 'piano_rh', 'measures': [
      bar(1, rh, [unsure(note('0', '4', 64, 260, 370))]), bar(2, rh, [unsure(note('0', '4', 64, 700, 370))]),
    ]},
    {'id': 'P2', 'name': 'Piano', 'role': 'piano_lh', 'measures': [
      bar(1, lh, [note('0', '4', 43, 260, 470)])..['clef'] = 'F', bar(2, lh, [note('0', '4', 43, 700, 470)])..['clef'] = 'F',
    ]},
  ];
  return data;
}

Map<String, dynamic> score({bool source = true, bool layout = true}) => {
  'title': '直接編集', 'tempo_bpm': 90,
  'meta': {
    if (source) 'source_hash': 'e' * 64,
    if (source) 'source_pages': 1,
    if (source && layout) 'layout': {'pages': [{'page': 1, 'width': 1920, 'height': 2715, 'systems': [
      {'index': 0, 'x0': 200, 'x1': 1000, 'y0': 60, 'y1': 280, 'first_measure': 1, 'last_measure': 2},
    ]}]},
  },
  'staves': [
    {'id': 'S', 'name': 'Soprano', 'role': 'voice', 'measures': [
      layout ? bar(1, soprano, [
        note('0', '1', 64, 260, 140),
        note('1', '1', 65, 350, 135),
        {'onset': '2', 'duration': '2', 'pitches': [], 'voice': 0, 'place': {'x': 450.0}},
      ]) : {'number': 1, 'time_sig': [4, 4], 'events': [{'onset': '0', 'duration': '4', 'pitches': [64]}]},
      layout ? bar(2, soprano, [note('0', '4', 72, 700, 115)])
        : {'number': 2, 'time_sig': [4, 4], 'events': [{'onset': '0', 'duration': '4', 'pitches': [65]}]},
    ]},
    {'id': 'A', 'name': 'Alto', 'role': 'voice', 'measures': [
      layout ? bar(1, alto, [note('0', '4', 62, 260, 245)]) : {'number': 1, 'time_sig': [4, 4], 'events': [{'onset': '0', 'duration': '4', 'pitches': [62]}]},
      layout ? bar(2, alto, [note('0', '4', 62, 700, 245)]) : {'number': 2, 'time_sig': [4, 4], 'events': [{'onset': '0', 'duration': '4', 'pitches': [62]}]},
    ]},
  ],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const scoreChannel = MethodChannel('jp.choiromr.mobile/score');
  const pdf = MethodChannel('jp.choiromr.mobile/pdf');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  Object? picked;

  setUp(() {
    calls.clear();
    picked = null;
    messenger.setMockMethodCallHandler(scoreChannel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'saveProject' => 'id',
        'pickMusicXml' => picked,
        'playbackStatus' => {'positionMs': 0, 'playing': true},
        _ => null,
      };
    });
    messenger.setMockMethodCallHandler(pdf, (call) async => call.method == 'renderSourcePage' ? png : null);
  });
  tearDown(() { messenger.setMockMethodCallHandler(scoreChannel, null); messenger.setMockMethodCallHandler(pdf, null); });

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pumpAndSettle();
  }

  Future<Harness> open(WidgetTester tester, {Size size = const Size(412, 915), Map<String, dynamic>? data, String? id}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final h = Harness();
    await h.session.open(ScoreDocument.parse(jsonEncode(data ?? score())), projectId: id);
    await tester.pumpWidget(h.wrap(const PracticeTab()));
    await settle(tester);
    return h;
  }

  Future<void> edit(WidgetTester tester) async {
    await tester.tap(find.byTooltip('音を直す'));
    await settle(tester);
  }

  Finder overlay() => find.byWidgetPredicate((w) => w is CustomPaint && '${w.painter.runtimeType}' == 'DirectEditPainter');

  /// Screen position of a page point under the zoomed overlay.
  Offset at(WidgetTester tester, double x, double y) {
    final r = tester.getRect(overlay());
    return r.topLeft + Offset(x / width * r.width, y / height * r.height);
  }

  Future<void> tapAt(WidgetTester tester, double x, double y) async {
    await tester.tapAt(at(tester, x, y));
    await settle(tester);
  }

  Future<void> press(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await settle(tester);
  }

  /// A button of the floating mini-bar.
  Finder pad(String label) => find.byTooltip(label);

  Finder popover() => find.byKey(const ValueKey('note-popover'));

  /// The drag area of a note or rest of the edited bar.
  Finder noteArea(int staff, int event, [int pitch = 0]) => find.byKey(ValueKey('note-$staff-$event-$pitch'));

  Future<void> longPressPage(WidgetTester tester, double x, double y) async {
    await tester.longPressAt(at(tester, x, y));
    await settle(tester);
  }

  /// Drags from the middle of [finder] by the distance between two page points,
  /// but at least as far as a drag takes to begin (one small staff step is less).
  Future<void> drag(WidgetTester tester, Finder finder, Offset from, Offset to) async {
    var delta = at(tester, to.dx, to.dy) - at(tester, from.dx, from.dy);
    if (delta.distance < 9) delta = delta * (9 / delta.distance);
    await tester.timedDragFrom(tester.getCenter(finder), delta, const Duration(milliseconds: 300));
    await settle(tester);
  }

  List<String> shape(Harness h, [int m = 0, int staff = 0]) =>
    [for (final e in h.session.score!.events(staff, m)) '${e['onset']}+${e['duration']}:${(e['pitches'] as List).join(',')}'];

  List<List> played() => [for (final c in calls.where((c) => c.method == 'play'))
    [for (final e in (c.arguments as Map)['events'] as List) (e as Map)['pitch']]];

  testWidgets('edits on the page: select, lengths, accidentals, adding, undo and exit', (tester) async {
    final h = await open(tester);
    await edit(tester);
    expect(find.byType(DirectEditorDock), findsOneWidget);
    expect(find.byType(PlayerBar), findsNothing);
    expect(find.byType(BarEditorPage), findsNothing);
    expect(popover(), findsNothing);
    expect(find.text('ドラッグで音高・長押しで追加'), findsOneWidget);
    // Zoomed to the bar: the page is drawn much wider than the screen.
    expect(tester.getRect(overlay()).width, greaterThan(412 * 1.2));

    await tapAt(tester, 260, 140);
    expect(popover(), findsOneWidget);
    expect(find.text('E4'), findsOneWidget);
    expect(find.text('E4・1拍目・4分音符'), findsOneWidget);
    expect(played().last, [64]);
    // The tools float above the chosen note, inside the score.
    expect(tester.getRect(popover()).bottom, lessThan(at(tester, 260, 140).dy - 20));
    expect(tester.getRect(popover()).left, greaterThanOrEqualTo(8));
    expect(tester.getRect(popover()).width, DirectNotePopover.noteWidth);

    await press(tester, pad('8分音符'));
    expect(shape(h).take(2), ['0+1/2:64', '1/2+1/2:']);
    await press(tester, pad('付点'));
    expect(shape(h).first, '0+3/4:64');
    await press(tester, pad('4分音符'));
    expect(shape(h).first, '0+3/2:64'); // the dot stays
    await press(tester, pad('付点'));
    expect(shape(h).first, '0+1:64');
    await press(tester, find.byTooltip('元に戻す'));
    await press(tester, find.byTooltip('元に戻す'));
    await press(tester, find.byTooltip('元に戻す'));
    await press(tester, find.byTooltip('元に戻す'));
    expect(shape(h), ['0+1:64', '1+1:65', '2+2:']);

    await press(tester, pad('半音下げる'));
    expect(h.session.score!.events(0, 0)[0]['pitches'], [63]);
    expect(find.text('E♭4'), findsOneWidget); // still on the E line
    await press(tester, pad('半音上げる'));
    expect(h.session.score!.events(0, 0)[0]['pitches'], [64]);
    await press(tester, pad('半音上げる'));
    expect(h.session.score!.events(0, 0)[0]['pitches'], [65]);
    await press(tester, find.byTooltip('元に戻す'));
    expect(h.session.score!.events(0, 0)[0]['pitches'], [64]);
    await press(tester, pad('タイ'));
    expect(h.session.score!.events(0, 0)[0]['tie_start'], isNull); // F follows E

    // A tap on empty paper of the bar puts the tools away.
    await tapAt(tester, 560, 90);
    expect(popover(), findsNothing);
    expect(find.text('ドラッグで音高・長押しで追加'), findsOneWidget);

    // A long press on the third beat of the G line adds a note there.
    await longPressPage(tester, 450, 130);
    expect(shape(h), ['0+1:64', '1+1:65', '2+1:67', '3+1:']);
    expect(find.text('G4'), findsOneWidget);

    await press(tester, find.byTooltip('元に戻す'));
    expect(shape(h), ['0+1:64', '1+1:65', '2+2:']);
    await press(tester, find.byTooltip('やり直す'));
    expect(shape(h), ['0+1:64', '1+1:65', '2+1:67', '3+1:']);

    await press(tester, find.text('完了'));
    expect(find.byType(DirectEditorDock), findsNothing);
    expect(popover(), findsNothing);
    expect(find.byType(PlayerBar), findsOneWidget);
    expect(overlay(), findsNothing);
    expect(tester.takeException(), isNull);
  });

  /// Presses [tooltip] once per name, checking the name shown and the pitch heard.
  Future<void> step(WidgetTester tester, String tooltip, List<(String, int)> expected) async {
    for (final (name, midi) in expected) {
      calls.clear();
      await press(tester, find.byTooltip(tooltip));
      expect(find.text(name), findsOneWidget);
      expect(played().last, [midi]);
    }
  }

  testWidgets('♯ and ♭ step by semitones, spelled by the direction outside the key', (tester) async {
    final data = score();
    (data['staves'] as List)[0]['measures'][0]['events'][0] = note('0', '1', 60, 260, 150);
    await open(tester, data: data);
    await edit(tester);
    await tapAt(tester, 260, 150);
    await step(tester, '半音上げる', [('C♯4', 61), ('D4', 62), ('D♯4', 63), ('E4', 64), ('F4', 65)]);
    await step(tester, '半音下げる', [('E4', 64), ('E♭4', 63), ('D4', 62), ('D♭4', 61), ('C4', 60)]);
    // Coming back up onto a note whose head was last on the D line.
    await step(tester, '半音下げる', [('B3', 59)]);
    await step(tester, '半音上げる', [('C4', 60), ('C♯4', 61)]);

    await tapAt(tester, 612, 120);
    await tapAt(tester, 700, 115);
    await step(tester, '半音下げる', [('B4', 71), ('B♭4', 70), ('A4', 69), ('A♭4', 68), ('G4', 67), ('G♭4', 66)]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('♯ follows the key signature', (tester) async {
    final data = score();
    final first = (data['staves'] as List)[0]['measures'][0] as Map<String, dynamic>;
    first['key_fifths'] = -1;
    (first['events'] as List)[0] = note('0', '1', 69, 260, 125);
    await open(tester, data: data);
    await edit(tester);
    await tapAt(tester, 260, 125);
    await step(tester, '半音上げる', [('B♭4', 70), ('B4', 71)]);
    await step(tester, '半音下げる', [('B♭4', 70), ('A4', 69)]);
  });

  testWidgets('one drag on any note changes its pitch; the right handle its length', (tester) async {
    final h = await open(tester);
    await edit(tester);
    expect(popover(), findsNothing);

    // Two staff steps up (five page pixels each) without choosing first: F4 -> A4.
    await drag(tester, noteArea(0, 1), const Offset(350, 135), const Offset(350, 125));
    expect(h.session.score!.events(0, 0)[1]['pitches'], [69]);
    expect(find.text('A4'), findsOneWidget);
    expect(played().last, [69]);

    // Another note, again in one motion.
    await drag(tester, noteArea(1, 0), const Offset(260, 245), const Offset(260, 240));
    expect(h.session.score!.events(1, 0)[0]['pitches'], [64]);
    expect(find.text('E4・1拍目・全音符'), findsOneWidget);

    // To the barline: the note takes the rest of the bar.
    await tapAt(tester, 350, 125);
    final handle = tester.getCenter(find.byKey(const ValueKey('duration-handle')));
    await tester.timedDragFrom(handle, at(tester, 600, 135) - at(tester, 450, 135), const Duration(milliseconds: 300));
    await settle(tester);
    expect(shape(h), ['0+1:64', '1+3:69']);
    expect(find.text('A4・2拍目・付点2分音符'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the mini-bar hides during a drag; a second finger cancels the drag', (tester) async {
    final h = await open(tester);
    await edit(tester);
    await tapAt(tester, 260, 140);
    expect(popover(), findsOneWidget);

    var finger = await tester.startGesture(tester.getCenter(noteArea(0, 0)));
    await finger.moveBy(const Offset(0, -10));
    await finger.moveBy(const Offset(0, -10));
    await tester.pump();
    expect(popover(), findsNothing);
    await finger.up();
    await settle(tester);
    expect(popover(), findsOneWidget);
    final moved = shape(h).first;
    expect(moved, isNot('0+1:64'));

    finger = await tester.startGesture(tester.getCenter(noteArea(0, 0)));
    await finger.moveBy(const Offset(0, -10));
    await finger.moveBy(const Offset(0, -10));
    final other = await tester.startGesture(at(tester, 560, 90), pointer: 9);
    await finger.moveBy(const Offset(0, -10));
    await finger.up();
    await other.up();
    await settle(tester);
    expect(shape(h).first, moved);
    expect(popover(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  double zoom(WidgetTester tester) => tester.widget<InteractiveViewer>(find.byType(InteractiveViewer))
    .transformationController!.value.getMaxScaleOnAxis();

  /// Two fingers land [gap] apart at [a] and [b], move by [da] and [db] in small steps
  /// and lift one after the other. [check] runs after every frame.
  Future<void> pinch(WidgetTester tester, Offset a, Offset b, Offset da, Offset db,
      {Duration gap = const Duration(milliseconds: 40), Duration hold = Duration.zero, VoidCallback? check}) async {
    const steps = 12;
    final first = await tester.startGesture(a, pointer: 21);
    await tester.pump(gap);
    final second = await tester.startGesture(b, pointer: 22);
    await tester.pump(const Duration(milliseconds: 16));
    if (hold > Duration.zero) await tester.pump(hold);
    check?.call();
    for (var i = 0; i < steps; i++) {
      await first.moveBy(da / steps.toDouble());
      await second.moveBy(db / steps.toDouble());
      await tester.pump(const Duration(milliseconds: 16));
      check?.call();
    }
    await first.up();
    await tester.pump(const Duration(milliseconds: 80));
    check?.call();
    // The finger left behind drifts before it lifts too.
    await second.moveBy(const Offset(0, 12));
    await tester.pump(const Duration(milliseconds: 40));
    await second.up();
    await tester.pump(const Duration(milliseconds: 50));
    check?.call();
    await tester.pump(const Duration(milliseconds: 200));
    await settle(tester);
    check?.call();
  }

  testWidgets('a pinch from the background onto a note zooms and edits nothing', (tester) async {
    final h = await open(tester);
    await edit(tester);
    final before = [shape(h), shape(h, 0, 1)], scale = zoom(tester);
    calls.clear();
    // Straight up and down: the second finger moves just as a pitch drag would.
    await pinch(tester, at(tester, 350, 190), at(tester, 350, 135), const Offset(0, 60), const Offset(0, -60),
      check: () => expect(popover(), findsNothing));
    expect([shape(h), shape(h, 0, 1)], before);
    expect(h.session.score!.canUndo, false);
    expect(played(), isEmpty);
    expect(zoom(tester), greaterThan(scale * 1.1));

    // Pinching in, with the second finger on a rest.
    final wide = zoom(tester);
    await pinch(tester, at(tester, 450, 165), at(tester, 450, 120), const Offset(0, -30), const Offset(0, 30),
      check: () => expect(popover(), findsNothing));
    expect([shape(h), shape(h, 0, 1)], before);
    expect(zoom(tester), lessThan(wide * 0.95));
    expect(tester.takeException(), isNull);
  });

  testWidgets('a pinch that starts on a note zooms without choosing or moving it', (tester) async {
    final h = await open(tester);
    await edit(tester);
    final before = [shape(h), shape(h, 0, 1)];
    // Apart with the second finger on paper, then together with it on another
    // note, held long enough for a long press first.
    for (final (other, hold, out) in [(const Offset(350, 190), Duration.zero, 50.0), (const Offset(260, 245), const Duration(seconds: 1), -35.0)]) {
      final scale = zoom(tester);
      calls.clear();
      await pinch(tester, tester.getCenter(noteArea(0, 1)), at(tester, other.dx, other.dy),
        Offset(0, -out), Offset(0, out), hold: hold, check: () => expect(popover(), findsNothing));
      expect([shape(h), shape(h, 0, 1)], before);
      expect(h.session.score!.canUndo, false);
      expect(played(), isEmpty);
      expect(zoom(tester), out > 0 ? greaterThan(scale * 1.1) : lessThan(scale * 0.9));
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('a pinch keeps the note chosen before it', (tester) async {
    final h = await open(tester);
    await edit(tester);
    await tapAt(tester, 260, 140);
    expect(find.text('E4・1拍目・4分音符'), findsOneWidget);
    final before = shape(h), scale = zoom(tester);
    await pinch(tester, tester.getCenter(noteArea(0, 1)), tester.getCenter(noteArea(1, 0)), const Offset(0, -40), const Offset(0, 40),
      check: () => expect(find.text('E4・1拍目・4分音符'), findsOneWidget));
    expect(shape(h), before);
    expect(zoom(tester), greaterThan(scale));

    // Even when the first finger had already begun to drag another note.
    final finger = await tester.startGesture(tester.getCenter(noteArea(0, 1)));
    await finger.moveBy(const Offset(0, -10));
    await finger.moveBy(const Offset(0, -20));
    await tester.pump();
    final other = await tester.startGesture(at(tester, 350, 190), pointer: 9);
    await finger.moveBy(const Offset(0, -20));
    await finger.up();
    await other.up();
    await tester.pump(const Duration(milliseconds: 200));
    await settle(tester);
    expect(shape(h), before);
    expect(find.text('E4・1拍目・4分音符'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('two fingers on the duration handle and beside it zoom', (tester) async {
    final h = await open(tester);
    await edit(tester);
    await tapAt(tester, 260, 140);
    final before = shape(h), scale = zoom(tester);
    final handle = tester.getCenter(find.byKey(const ValueKey('duration-handle')));
    await pinch(tester, handle, handle + const Offset(-60, 60), const Offset(50, 0), const Offset(-50, 0));
    expect(shape(h), before);
    expect(zoom(tester), greaterThan(scale));
    expect(tester.takeException(), isNull);
  });

  testWidgets('two fingers held on empty staff add no note, and a single one works again after', (tester) async {
    final h = await open(tester);
    await edit(tester);
    final before = [shape(h), shape(h, 0, 1)], scale = zoom(tester);
    await pinch(tester, at(tester, 520, 130), at(tester, 520, 215), const Offset(0, -40), const Offset(0, 40),
      hold: const Duration(seconds: 1), check: () => expect(popover(), findsNothing));
    expect([shape(h), shape(h, 0, 1)], before);
    expect(zoom(tester), greaterThan(scale));

    // Two fingers put down and lifted in place are no tap either.
    final a = await tester.startGesture(at(tester, 260, 140), pointer: 31);
    final b = await tester.startGesture(at(tester, 350, 135), pointer: 32);
    await a.up();
    await tester.pump(const Duration(milliseconds: 100));
    await b.up();
    await tester.pump(const Duration(milliseconds: 200));
    await settle(tester);
    expect(popover(), findsNothing);

    await tapAt(tester, 350, 135);
    expect(find.text('F4'), findsOneWidget);
    await drag(tester, noteArea(0, 1), const Offset(350, 135), const Offset(350, 130));
    expect(h.session.score!.events(0, 0)[1]['pitches'], [67]);
    await longPressPage(tester, 450, 130);
    expect(shape(h), ['0+1:64', '1+1:67', '2+1:67', '3+1:']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a two-finger hold while reading does not open the editor', (tester) async {
    await open(tester);
    final center = tester.getCenter(find.byType(ScoreSheet));
    final top = tester.getRect(find.byType(ScoreSheet)).topLeft + const Offset(80, 40);
    final scale = zoom(tester);
    await pinch(tester, top, center, const Offset(-20, -10), const Offset(60, 80), hold: const Duration(seconds: 1));
    expect(find.byType(DirectEditorDock), findsNothing);
    expect(zoom(tester), greaterThan(scale));
    expect(tester.takeException(), isNull);
  });

  testWidgets('long press adds a note or chord tone; on a head it only chooses, and a held finger can still drag', (tester) async {
    final h = await open(tester);
    await edit(tester);
    final before = shape(h);
    await longPressPage(tester, 260, 140);
    expect(shape(h), before);
    expect(find.text('E4'), findsOneWidget);

    final finger = await tester.startGesture(at(tester, 350, 135));
    await tester.pump(const Duration(seconds: 1));
    await finger.moveBy(const Offset(0, -6));
    await finger.moveBy(const Offset(0, -6));
    await finger.up();
    await settle(tester);
    expect((h.session.score!.events(0, 0)[1]['pitches'] as List).single, greaterThan(65));
    expect(shape(h).length, before.length);

    // A third above the first note.
    await longPressPage(tester, 260, 130);
    expect(h.session.score!.events(0, 0)[0]['pitches'], [64, 67]);

    // Chord tones are chosen by chips; the bin removes only the chosen one.
    expect(find.byTooltip('E4を選ぶ'), findsOneWidget);
    await press(tester, find.byTooltip('E4を選ぶ'));
    await press(tester, pad('この音を消す'));
    expect(h.session.score!.events(0, 0)[0]['pitches'], [67]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the mini-bar ties, turns a note into a rest and a rest into a note', (tester) async {
    final h = await open(tester);
    await edit(tester);
    await drag(tester, noteArea(0, 1), const Offset(350, 135), const Offset(350, 140));
    await tapAt(tester, 260, 140);
    await press(tester, pad('タイ'));
    expect(h.session.score!.events(0, 0)[0]['tie_start'], true);
    expect(h.session.score!.events(0, 0)[1]['tie_stop'], true);
    await press(tester, pad('タイ'));
    expect(h.session.score!.events(0, 0)[0]['tie_start'], isNull);

    await press(tester, pad('休符にする'));
    expect(shape(h).first, '0+1:');
    expect(popover(), findsOneWidget);
    expect(tester.getRect(popover()).width, DirectNotePopover.restWidth);
    expect(find.text('1拍目・4分休符'), findsOneWidget);
    await press(tester, pad('音符にする'));
    expect((h.session.score!.events(0, 0)[0]['pitches'] as List), hasLength(1));
    expect(find.text('休符にする'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a note dragged far off its staff can be chosen again', (tester) async {
    final h = await open(tester);
    await edit(tester);
    // Eleven steps down: well below the area around the staves.
    await drag(tester, noteArea(1, 0), const Offset(260, 245), const Offset(260, 300));
    expect(h.session.score!.events(1, 0)[0]['pitches'], [43]);

    await tapAt(tester, 260, 140);
    expect(find.text('E4'), findsOneWidget);
    await tapAt(tester, 260, 300);
    expect(find.text('G2'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a rest dragged becomes a note; another bar is chosen by tapping it', (tester) async {
    final h = await open(tester);
    await edit(tester);
    await drag(tester, noteArea(0, 2), const Offset(450, 120), const Offset(450, 100));
    expect(h.session.score!.events(0, 0)[2]['pitches'], [77]);

    await tapAt(tester, 612, 120);
    expect(find.text('2小節'), findsOneWidget);
    expect(popover(), findsNothing);
    await tapAt(tester, 700, 115);
    expect(find.text('C5'), findsOneWidget);
    await press(tester, find.byTooltip('前の小節'));
    expect(find.text('1小節'), findsOneWidget);
  });

  testWidgets('the piano is left alone until it is asked for', (tester) async {
    final h = await open(tester, data: withPiano());
    final notices = <String>[];
    final sub = h.session.notices.listen(notices.add);
    addTearDown(sub.cancel);
    await edit(tester);
    expect(noteArea(0, 0), findsOneWidget);
    expect(noteArea(2, 0), findsNothing);
    expect(find.text('見つからない音 1'), findsNothing);
    await press(tester, find.byTooltip('次の要確認'));
    expect(notices.last, contains('ほかの小節にはありません'));

    await tapAt(tester, 260, 370);
    expect(notices.last, contains('MuseScore'));
    expect(popover(), findsNothing);
    notices.clear();
    await longPressPage(tester, 450, 360);
    expect(notices.single, contains('MuseScore'));
    expect(shape(h, 0, 2), ['0+4:64']);

    await press(tester, find.byTooltip('その他'));
    await press(tester, find.text('ピアノも編集対象にする'));
    expect(noteArea(2, 0), findsOneWidget);
    expect(find.text('見つからない音 1'), findsOneWidget);
    await tapAt(tester, 260, 370);
    expect(popover(), findsOneWidget);
    expect(find.text('Pf'), findsOneWidget);
    await drag(tester, noteArea(2, 0), const Offset(260, 370), const Offset(260, 365));
    expect(shape(h, 0, 2), ['0+4:65']);

    // Leaving the piano again drops its note.
    await press(tester, find.byTooltip('その他'));
    await press(tester, find.text('ピアノも編集対象にする'));
    expect(noteArea(2, 0), findsNothing);
    expect(popover(), findsNothing);
    expect(find.text('ドラッグで音高・長押しで追加'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a score for piano alone is edited as it is', (tester) async {
    final data = withPiano(voices: false);
    final scene = EditScene.of(ScoreDocument.parse(jsonEncode(data)), data['meta']['layout'] as Map, 0)!;
    expect(scene.staves.map((s) => s.staff), [0, 1]);
    final choir = withPiano();
    final document = ScoreDocument.parse(jsonEncode(choir));
    final layout = choir['meta']['layout'] as Map;
    expect(EditScene.of(document, layout, 0)!.staves.map((s) => s.staff), [0, 1]);
    expect(EditScene.of(document, layout, 0, includePiano: true)!.staves.map((s) => s.staff), [0, 1, 2, 3]);

    await open(tester, data: data);
    await edit(tester);
    await press(tester, find.byTooltip('その他'));
    expect(find.text('ピアノも編集対象にする'), findsNothing);
  });

  test('the drag areas of close notes share the gap between them', () {
    final rects = splitHitRects(const [Offset(100, 100), Offset(120, 100), Offset(100, 130)], 40);
    expect(rects[0], const Rect.fromLTRB(80, 80, 110, 115));
    expect(rects[1].left, 110);
    expect(rects[2].top, 115);
    for (var a = 0; a < rects.length; a++) {
      for (var b = a + 1; b < rects.length; b++) {
        final shared = rects[a].intersect(rects[b]);
        expect(shared.width > 0 && shared.height > 0, isFalse);
      }
    }
  });

  testWidgets('one bar plays by itself without touching the loop or solo', (tester) async {
    final h = await open(tester);
    h.session.setLoop(true, from: 1, to: 1);
    await edit(tester);
    await press(tester, find.byTooltip('この小節を再生'));
    expect(h.session.previewMeasure, 0);
    expect(h.session.playing, true);
    expect([h.session.transport.rangeFrom, h.session.transport.rangeTo], [0, 4]);
    expect(played().last.toSet(), {62, 64, 65});
    await press(tester, find.byTooltip('小節の再生を止める'));
    expect(h.session.previewMeasure, isNull);
    expect(h.session.playing, false);
    expect([h.session.loop, h.session.loopFrom, h.session.loopTo], [true, 1, 1]);

    // Only the chosen part.
    expect(tester.getSize(find.byType(DirectEditorDock)).height, 52);
    await tapAt(tester, 260, 245);
    await press(tester, find.text('全体'));
    calls.clear();
    await press(tester, find.byKey(const ValueKey('play-bar')));
    final sent = calls.firstWhere((c) => c.method == 'play').arguments as Map;
    expect((sent['mixer'] as Map)['solo'], ['A']);
    expect(h.session.solos, isEmpty);
    await press(tester, find.byKey(const ValueKey('play-bar')));
    expect(h.session.previewMeasure, isNull);
  });

  testWidgets('bars are split and joined from the menu', (tester) async {
    final h = await open(tester);
    await edit(tester);
    await press(tester, find.byTooltip('その他'));
    await press(tester, find.text('この小節を2つに分ける'));
    await press(tester, find.text('半分で分ける'));
    expect(h.session.measureCount, 3);
    expect(shape(h, 1), ['0+2:']);
    await press(tester, find.byTooltip('その他'));
    await press(tester, find.text('次の小節と1つにつなぐ'));
    await press(tester, find.text('つなぐ'));
    expect(h.session.measureCount, 2);
    expect(shape(h), ['0+1:64', '1+1:65', '2+2:']);
    expect(find.byType(DirectEditorDock), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the bar editor stays reachable from the menu', (tester) async {
    await open(tester);
    await edit(tester);
    await press(tester, find.byTooltip('その他'));
    await tester.tap(find.text('従来の小節エディタで開く'));
    await tester.pump(const Duration(milliseconds: 500));
    await settle(tester);
    expect(find.byType(BarEditorPage), findsOneWidget);
  });

  testWidgets('a long press on a bar and the back button enter and leave edit mode', (tester) async {
    await open(tester);
    final sheet = tester.getRect(find.byType(ScoreSheet));
    // The page starts 12 px down and is inset 8 px at the sides.
    await tester.longPressAt(sheet.topLeft + Offset(8 + 800 / width * 396, 12 + 120 / height * 396 * 136 / 96));
    await settle(tester);
    expect(find.byType(DirectEditorDock), findsOneWidget);
    expect(find.text('2小節'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(find.byType(DirectEditorDock), findsNothing);
  });

  for (final (name, data) in [('PDF', score(source: false)), ('layout', score(layout: false))]) {
    testWidgets('without a $name the bar editor opens instead', (tester) async {
      await open(tester, data: data);
      await edit(tester);
      expect(find.byType(BarEditorPage), findsOneWidget);
    });
  }

  for (final size in [const Size(320, 640), const Size(412, 915), const Size(1280, 800)]) {
    testWidgets('edit mode fits ${size.width.toInt()} px', (tester) async {
      await open(tester, size: size);
      expect(tester.takeException(), isNull);
      expect(find.text('MusicXML'), size.width >= 720 ? findsOneWidget : findsNothing);
      await edit(tester);
      expect(tester.takeException(), isNull);
      await tapAt(tester, 260, 140);
      expect(find.text('E4'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  String edited() {
    final data = score();
    (data['staves'] as List)[0]['measures'][0]['events'][0]['pitches'] = [67];
    return MusicXmlExporter().export(data);
  }

  testWidgets('MuseScore changes come back: the picker opens first, then a confirmation', (tester) async {
    final h = await open(tester, size: const Size(1280, 800), id: 'id');
    final before = h.session.score!;
    picked = {'text': edited(), 'name': 'fixed.musicxml'};
    await press(tester, find.text('MusicXML'));
    calls.clear();
    await press(tester, find.text('MuseScore から戻す'));
    // The file was asked for before any dialog appeared.
    expect(calls.map((c) => c.method), ['pickMusicXml']);
    expect(find.textContaining('「fixed.musicxml」で現在の曲の音符を置き換えますか？'), findsOneWidget);
    await press(tester, find.text('置き換える'));
    final after = h.session.score!;
    expect(after.events(0, 0)[0]['pitches'], [67]);
    expect(after.identity.documentId, before.identity.documentId);
    expect(after.data['meta']['source_hash'], 'e' * 64);
    expect(after.data['meta']['layout'], before.data['meta']['layout']);
    expect(after.measure(0, 0)['bounds'], before.measure(0, 0)['bounds']);
    expect(after.canUndo, false);
    expect(calls.where((c) => c.method == 'saveProject'), isNotEmpty);
    expect(h.session.projectId, 'id');
  });

  testWidgets('re-import works while editing and from the export sheet; cancel keeps the song', (tester) async {
    final h = await open(tester, id: 'id');
    await edit(tester);
    await tapAt(tester, 260, 140);
    picked = {'text': edited(), 'name': 'a.mxl'};
    await press(tester, find.byTooltip('その他'));
    await press(tester, find.text('MuseScore から MusicXML を戻す'));
    await press(tester, find.text('キャンセル'));
    expect(h.session.score!.events(0, 0)[0]['pitches'], [64]);
    await press(tester, find.byTooltip('その他'));
    await press(tester, find.text('MuseScore から MusicXML を戻す'));
    await press(tester, find.text('置き換える'));
    expect(h.session.score!.events(0, 0)[0]['pitches'], [67]);
    expect(find.byType(DirectEditorDock), findsOneWidget);
    await press(tester, find.text('完了'));

    await press(tester, find.byTooltip('その他'));
    await press(tester, find.text('書き出す'));
    calls.clear();
    await press(tester, find.text('MusicXML をこの曲に戻す'));
    expect(calls.map((c) => c.method), ['pickMusicXml']);
    expect(find.textContaining('「a.mxl」'), findsOneWidget);
    await press(tester, find.text('キャンセル'));
    expect(tester.takeException(), isNull);
  });

  double drawnOpacity(WidgetTester tester) =>
    (tester.widget<CustomPaint>(overlay()).painter! as DirectEditPainter).overlayOpacity;

  testWidgets('the opacity button opens a slider that fades what is drawn', (tester) async {
    final h = await open(tester, size: const Size(360, 740));
    await edit(tester);
    expect(tester.takeException(), isNull);
    expect(drawnOpacity(tester), 1);
    final button = find.byKey(const ValueKey('overlay-opacity'));
    final pill = find.byKey(const ValueKey('overlay-opacity-pill'));
    expect(pill, findsNothing);
    await press(tester, button);
    expect(pill, findsOneWidget);
    calls.clear();
    await tester.drag(find.byType(Slider), const Offset(-600, 0));
    await settle(tester);
    expect(h.settings.overlayOpacity, 0);
    expect(tester.widget<ScoreSheet>(find.byType(ScoreSheet)).overlayOpacity, 0);
    expect(drawnOpacity(tester), 0);
    expect(calls.where((c) => c.method == 'saveAppSettings'), hasLength(1));
    await press(tester, find.byTooltip('閉じる'));
    expect(pill, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('holding the opacity button shows the original alone until let go', (tester) async {
    final h = await open(tester);
    h.settings.setOverlayOpacity(0.6);
    await edit(tester);
    await tapAt(tester, 260, 140);
    expect(popover(), findsOneWidget);
    expect(drawnOpacity(tester), 0.6);
    final button = find.byKey(const ValueKey('overlay-opacity'));
    for (final cancel in [false, true]) {
      final gesture = await tester.startGesture(tester.getCenter(button));
      await tester.pump(const Duration(milliseconds: 600));
      await settle(tester);
      expect(drawnOpacity(tester), 0);
      expect(popover(), findsNothing);
      expect(find.text('原譜を表示中'), findsOneWidget);
      cancel ? await gesture.cancel() : await gesture.up();
      await settle(tester);
      expect(drawnOpacity(tester), 0.6);
      expect(popover(), findsOneWidget);
      expect(find.text('原譜を表示中'), findsNothing);
      // Letting go after a hold is not a tap.
      expect(find.byKey(const ValueKey('overlay-opacity-pill')), findsNothing);
    }
    expect(tester.takeException(), isNull);
  });
}
