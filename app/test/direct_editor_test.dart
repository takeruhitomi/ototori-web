import 'dart:convert';
import 'package:choir_mobile/app/bar_editor.dart';
import 'package:choir_mobile/app/direct_editor_dock.dart';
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

  Finder pad(String label) => find.widgetWithText(OutlinedButton, label);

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
    // Zoomed to the bar: the page is drawn much wider than the screen.
    expect(tester.getRect(overlay()).width, greaterThan(412 * 1.2));

    await tapAt(tester, 260, 140);
    expect(find.text('E4'), findsOneWidget);
    expect(find.text('Soprano・1拍目・4分音符'), findsOneWidget);
    expect(played().last, [64]);

    await press(tester, pad('8分'));
    expect(shape(h).take(2), ['0+1/2:64', '1/2+1/2:']);
    await press(tester, pad('4分'));
    expect(shape(h), ['0+1:64', '1+1:65', '2+2:']);
    await press(tester, pad('♭'));
    expect(h.session.score!.events(0, 0)[0]['pitches'], [63]);
    expect(find.text('E♭4'), findsOneWidget); // still on the E line
    await press(tester, pad('♮'));
    expect(h.session.score!.events(0, 0)[0]['pitches'], [64]);
    await press(tester, pad('♯'));
    expect(h.session.score!.events(0, 0)[0]['pitches'], [65]);
    await press(tester, find.byTooltip('元に戻す'));
    expect(h.session.score!.events(0, 0)[0]['pitches'], [64]);
    await press(tester, pad('タイ'));
    expect(h.session.score!.events(0, 0)[0]['tie_start'], isNull); // F follows E

    // A tap on the third beat of the G line adds a note there.
    await press(tester, find.text('＋追加'));
    await tapAt(tester, 450, 130);
    expect(shape(h), ['0+1:64', '1+1:65', '2+1:67', '3+1:']);
    expect(find.text('G4'), findsOneWidget);
    await press(tester, find.text('＋追加'));

    await press(tester, find.byTooltip('元に戻す'));
    expect(shape(h), ['0+1:64', '1+1:65', '2+2:']);
    await press(tester, find.byTooltip('やり直す'));
    expect(shape(h), ['0+1:64', '1+1:65', '2+1:67', '3+1:']);

    await press(tester, find.text('完了'));
    expect(find.byType(DirectEditorDock), findsNothing);
    expect(find.byType(PlayerBar), findsOneWidget);
    expect(overlay(), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('dragging a head changes its pitch and the right handle its length', (tester) async {
    final h = await open(tester);
    await edit(tester);
    await tapAt(tester, 350, 135);
    expect(find.text('F4'), findsOneWidget);

    // Two staff steps up (five page pixels each): F4 -> A4.
    final start = tester.getCenter(find.byKey(const ValueKey('pitch-handle')));
    await tester.timedDragFrom(start, at(tester, 350, 125) - at(tester, 350, 135), const Duration(milliseconds: 300));
    await settle(tester);
    expect(h.session.score!.events(0, 0)[1]['pitches'], [69]);
    expect(find.text('A4'), findsOneWidget);
    expect(played().last, [69]);

    // To the barline: the note takes the rest of the bar.
    final handle = tester.getCenter(find.byKey(const ValueKey('duration-handle')));
    await tester.timedDragFrom(handle, at(tester, 600, 135) - at(tester, 450, 135), const Duration(milliseconds: 300));
    await settle(tester);
    expect(shape(h), ['0+1:64', '1+3:69']);
    expect(find.text('Soprano・2拍目・付点2分音符'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a note dragged far off its staff can be chosen again', (tester) async {
    final h = await open(tester);
    await edit(tester);
    await tapAt(tester, 260, 245);
    expect(find.text('D4'), findsOneWidget);

    // Eleven steps down: well below the area around the staves.
    final start = tester.getCenter(find.byKey(const ValueKey('pitch-handle')));
    await tester.timedDragFrom(start, at(tester, 260, 300) - at(tester, 260, 245), const Duration(milliseconds: 300));
    await settle(tester);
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
    await tapAt(tester, 450, 120);
    expect(find.text('休符'), findsOneWidget);
    final start = tester.getCenter(find.byKey(const ValueKey('pitch-handle')));
    await tester.timedDragFrom(start, at(tester, 450, 100) - at(tester, 450, 120), const Duration(milliseconds: 300));
    await settle(tester);
    expect(h.session.score!.events(0, 0)[2]['pitches'], [77]);

    await tapAt(tester, 640, 120);
    expect(find.text('2小節'), findsOneWidget);
    await tapAt(tester, 700, 115);
    expect(find.text('C5'), findsOneWidget);
    await press(tester, find.byTooltip('前の小節'));
    expect(find.text('1小節'), findsOneWidget);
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
}
