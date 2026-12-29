import 'dart:convert';

import 'package:choir_mobile/app/bar_model.dart';
import 'package:choir_mobile/app/library.dart';
import 'package:choir_mobile/musicxml_export.dart';
import 'package:choir_mobile/musicxml_import.dart';
import 'package:choir_mobile/playback_timeline.dart';
import 'package:choir_mobile/score.dart';
import 'package:choir_mobile/staff_math.dart';
import 'package:flutter_test/flutter_test.dart';

typedef Json = Map<String, dynamic>;

Json ev(String onset, String duration, List<int> pitches, {int voice = 0, bool tieStart = false,
  bool tieStop = false, bool grace = false, List<String>? starts, List<String>? stops}) => {
  'onset': onset, 'duration': duration, 'pitches': pitches, 'voice': voice, 'tie_start': tieStart,
  'tie_stop': tieStop, 'grace': grace, 'slur_starts': starts ?? <String>[], 'slur_stops': stops ?? <String>[],
};

Json bar(int number, List<Json> events, {List<int> time = const [4, 4], int key = -1, String clef = 'G',
  bool repeatStart = false, int repeatEnd = 0, List<int> endings = const []}) => {
  'number': number, 'events': events, 'time_sig': time, 'key_fifths': key, 'clef': clef, 'warnings': <String>[],
  'repeat_start': repeatStart, 'repeat_end': repeatEnd, 'ending_numbers': endings,
};

Json staff(String id, String name, String role, List<Json> measures, {String clef = 'G', int program = 52,
  int shift = 0, String voiceType = ''}) => {
  'id': id, 'name': name, 'role': role, 'clef': clef, 'midi_program': program, 'octave_shift': shift,
  'voice_type': voiceType, 'measures': measures,
};

/// Choir plus grand piano: repeats with endings, key, meter and clef changes,
/// chords, two voices, ties, slurs, grace notes and a triplet.
Json fullScore() {
  Json first(List<Json> events, {String clef = 'G'}) => bar(1, events, clef: clef, repeatStart: true);
  Json second(List<Json> events, {String clef = 'G'}) => bar(2, events, clef: clef, repeatEnd: 2, endings: [1]);
  Json third(List<Json> events, {String clef = 'G'}) => bar(3, events, clef: clef, time: [3, 4], key: 2, endings: [2]);
  return {
    'title': 'アヴェ & <Maria>', 'tempo_bpm': 72.0, 'warnings': <String>[], 'meta': <String, dynamic>{},
    'staves': [
      staff('S1', 'ソプラノ', 'voice', voiceType: 'soprano', [
        first([
          ev('0/1', '0/1', [70], grace: true, starts: ['g']),
          ev('0/1', '1/1', [72], stops: ['g']),
          ev('0/1', '4/1', [65], voice: 1),
          ev('1/1', '1/1', [70], starts: ['p']),
          ev('2/1', '2/1', [69], tieStart: true),
        ]),
        second([
          ev('0/1', '1/1', [69], tieStop: true, stops: ['p']),
          ev('1/1', '1/1', []),
          ev('2/1', '2/1', [65, 69]),
        ]),
        third([
          ev('0/1', '1/3', [73], starts: ['t']),
          ev('1/3', '1/3', [74]),
          ev('2/3', '1/3', [76], stops: ['t']),
          ev('1/1', '2/1', [78]),
        ]),
      ]),
      staff('S2', 'テノール', 'voice', clef: 'G8vb', shift: -1, voiceType: 'tenor', [
        first([ev('0/1', '4/1', [58])], clef: 'G8vb'),
        second([ev('0/1', '3/2', [60], starts: ['q']), ev('3/2', '1/2', [58], stops: ['q']), ev('2/1', '2/1', [57])], clef: 'G8vb'),
        third([ev('0/1', '3/1', [54])], clef: 'F'),
      ]),
      staff('S3', 'ピアノ', 'piano_rh', program: 0, [
        first([ev('0/1', '4/1', [65, 70, 74])]),
        second([ev('0/1', '2/1', [72]), ev('0/1', '4/1', [65], voice: 1), ev('2/1', '2/1', [70])]),
        third([ev('0/1', '3/1', [66, 69, 74])]),
      ]),
      staff('S4', 'ピアノ', 'piano_lh', clef: 'F', program: 0, [
        first([ev('0/1', '4/1', [46, 58])], clef: 'F'),
        second([ev('0/1', '4/1', [41, 53])], clef: 'F'),
        third([ev('0/1', '3/1', [62])], clef: 'G'),
      ]),
    ],
  };
}

/// What has to survive a round trip, with slurs as start->stop positions.
Object essence(Json score) {
  final staves = (score['staves'] as List).cast<Map>();
  final slurs = <String, List<String?>>{};
  final out = [
    for (var s = 0; s < staves.length; s++)
      [
        for (final key in ['name', 'role', 'clef', 'voice_type', 'octave_shift', 'midi_program']) staves[s][key],
        for (var m = 0; m < (staves[s]['measures'] as List).length; m++)
          () {
            final measure = staves[s]['measures'][m] as Map;
            final events = [
              for (final e in measure['events'] as List)
                () {
                  final position = '$s:$m:${ScoreDocument.beat(e['onset']).toStringAsFixed(4)}:${e['voice']}:${e['grace']}';
                  for (final id in e['slur_starts'] as List) { slurs.putIfAbsent('$id', () => [null, null])[0] = position; }
                  for (final id in e['slur_stops'] as List) { slurs.putIfAbsent('$id', () => [null, null])[1] = position; }
                  return '$position ${ScoreDocument.beat(e['duration']).toStringAsFixed(4)} ${e['pitches']} ${e['tie_start']} ${e['tie_stop']}';
                }(),
            ]..sort();
            return [for (final key in ['time_sig', 'key_fifths', 'clef', 'repeat_start', 'repeat_end', 'ending_numbers']) measure[key], events];
          }(),
      ],
  ];
  return [score['title'], score['tempo_bpm'], out, slurs.values.map((v) => v.join('->')).toList()..sort()];
}

/// [fullScore] with a source PDF, staff lines, note places and practice settings.
ScoreDocument placedDocument([void Function(Json)? change]) {
  final score = fullScore();
  change?.call(score);
  score['meta'] = <String, dynamic>{
    'source_hash': 'a' * 64, 'source_pages': 2, 'pages': [1, 2],
    'layout': {'pages': [for (var p = 1; p <= 2; p++) {'page': p, 'width': 1920, 'height': 2700,
      'systems': [{'index': 0, 'x0': 100, 'x1': 1800, 'y0': 100, 'y1': 900}]}]},
    'mobile_playback': {'tempo': 60, 'volumes': {'S2': 0.5}},
  };
  final staves = (score['staves'] as List).cast<Map>();
  for (var s = 0; s < staves.length; s++) {
    for (var m = 0; m < (staves[s]['measures'] as List).length; m++) {
      final measure = staves[s]['measures'][m] as Map;
      final top = 100.0 + 150 * s, x0 = 100.0 + 500 * (m % 2);
      final lines = [for (var i = 0; i < 5; i++) top + 10 * i];
      measure['page'] = m < 2 ? 1 : 2;
      measure['system'] = 0;
      measure['bounds'] = {'x0': x0, 'lines0': lines, 'x1': x0 + 500, 'lines1': lines};
      final clef = '${measure['clef']}';
      final offset = clef == 'G8vb' ? 12 : 0;
      for (final e in measure['events'] as List) {
        final x = x0 + 60 + ScoreDocument.beat(e['onset']) * 100;
        final pitches = (e['pitches'] as List).cast<int>();
        e['place'] = <String, dynamic>{'x': x, if (pitches.isNotEmpty) 'heads': [
          for (final p in pitches) {
            'pitch': p + offset, 'x': x, 'confidence': 0.9, 'snapped': true,
            'y': StaffLines.of(measure['bounds'])!.yOf(stepOf(p + offset, measure['key_fifths'] as int), x, clefBottom(clef.substring(0, 1))),
          },
        ]};
      }
    }
  }
  return ScoreDocument.fromProject(jsonEncode(score));
}

Json copy(Object? value) => jsonDecode(jsonEncode(value)) as Json;

String xmlFor(ScoreDocument document, void Function(Json) edit) {
  final data = copy(document.data);
  edit(data);
  return MusicXmlExporter().export(data);
}

const museScore = '﻿<?xml version="1.0" encoding="UTF-8"?>\n'
    '<!DOCTYPE score-partwise PUBLIC "-//Recordare//DTD MusicXML 4.0 Partwise//EN" "http://www.musicxml.org/dtds/partwise.dtd">\n'
    '''
<!-- exported by hand in the style of MuseScore -->
<score-partwise version='4.0'>
  <movement-title>Quirks &amp; &#x6B4C;&#12358;</movement-title>
  <part-list>
    <score-part id="P1"><part-name>Clarinet</part-name></score-part>
    <score-part id="P2"><part-name><![CDATA[Piano]]></part-name>
      <midi-instrument id="P2-I1"><midi-program>1</midi-program></midi-instrument></score-part>
  </part-list>
  <part id="P1">
    <measure number="0" implicit="yes">
      <attributes><divisions>480</divisions><key><fifths>-1</fifths></key>
        <time><beats>4</beats><beat-type>4</beat-type></time><clef><sign>G</sign><line>2</line></clef>
        <transpose><diatonic>-1</diatonic><chromatic>-2</chromatic></transpose></attributes>
      <direction placement="above"><direction-type><metronome parentheses="no">
        <beat-unit>quarter</beat-unit><beat-unit-dot/><per-minute>60</per-minute></metronome></direction-type></direction>
      <note default-x="10"><pitch><step>D</step><octave>5</octave></pitch><duration>480</duration><voice>1</voice>
        <type>quarter</type><notations><tied type="start"/></notations></note>
    </measure>
    <measure number="1">
      <note><pitch><step>D</step><octave>5</octave></pitch><duration>480</duration><voice>1</voice>
        <notations><tied type="stop"/></notations></note>
      <forward><duration>480</duration></forward>
      <note><pitch><step>E</step><octave>5</octave></pitch><duration>960</duration><voice>1</voice></note>
      <barline location="right"><bar-style>light-heavy</bar-style><repeat direction="backward"/></barline>
    </measure>
  </part>
  <part id="P2">
    <measure number="0" implicit="yes">
      <attributes><divisions>2</divisions><key><fifths>-1</fifths></key>
        <time><beats>4</beats><beat-type>4</beat-type></time><staves>2</staves>
        <clef number="1"><sign>G</sign><line>2</line></clef><clef number="2"><sign>F</sign><line>4</line></clef></attributes>
      <note><rest/><duration>2</duration><voice>1</voice><staff>1</staff></note>
      <backup><duration>2</duration></backup>
      <note><pitch><step>F</step><octave>3</octave></pitch><duration>2</duration><voice>5</voice><staff>2</staff></note>
    </measure>
    <measure number="1">
      <note><rest measure="yes"/><duration>8</duration><voice>1</voice><staff>1</staff></note>
      <backup><duration>8</duration></backup>
      <note><pitch><step>F</step><octave>3</octave></pitch><duration>8</duration><voice>5</voice><staff>2</staff></note>
      <note><chord/><pitch><step>B</step><alter>-1</alter><octave>3</octave></pitch><duration>8</duration><voice>5</voice><staff>2</staff></note>
    </measure>
  </part>
</score-partwise>
''';

void main() {
  final importer = MusicXmlImporter();

  test('export spells pitches in the key of each bar', () {
    String pitchXml(int pitch, int key) {
      final xml = MusicXmlExporter().export({'title': '', 'staves': [
        staff('S1', 'A', 'voice', [bar(1, [ev('0/1', '4/1', [pitch])], key: key)]),
      ]});
      return RegExp(r'<pitch>.*?</pitch>').firstMatch(xml)![0]!;
    }
    expect(pitchXml(70, -1), '<pitch><step>B</step><alter>-1</alter><octave>4</octave></pitch>');
    expect(pitchXml(63, -3), '<pitch><step>E</step><alter>-1</alter><octave>4</octave></pitch>');
    expect(pitchXml(61, -4), '<pitch><step>D</step><alter>-1</alter><octave>4</octave></pitch>');
    expect(pitchXml(61, 2), '<pitch><step>C</step><alter>1</alter><octave>4</octave></pitch>');
    expect(pitchXml(59, -6), '<pitch><step>C</step><alter>-1</alter><octave>4</octave></pitch>');
    expect(pitchXml(60, 7), '<pitch><step>B</step><alter>1</alter><octave>3</octave></pitch>');
    expect(pitchXml(65, 2), '<pitch><step>F</step><octave>4</octave></pitch>');
  });

  test('a choir and piano score survives export and import', () {
    final original = fullScore();
    final xml = MusicXmlExporter().export(original);
    final imported = importer.import(xml);
    expect(essence(imported), essence(original));
    expect(MusicXmlExporter().export(imported), xml);
    expect(imported['meta']['imported_musicxml'], true);
    final graces = imported['staves'][0]['measures'][0]['events'][0] as Map;
    expect([graces['grace'], graces['grace_index'], graces['duration']], [true, 0, '0/1']);
    final document = ScoreDocument.fromProject(jsonEncode(imported));
    expect(PlaybackTimelineBuilder().build(document.data).notes, isNotEmpty);
  });

  test('reads MuseScore-style XML', () {
    final score = importer.import(museScore);
    expect(score['title'], 'Quirks & 歌う');
    expect(score['tempo_bpm'], 90);
    final staves = (score['staves'] as List).cast<Map>();
    expect([for (final s in staves) s['role']], ['voice', 'piano_rh', 'piano_lh']);
    expect([for (final s in staves) s['clef']], ['G', 'G', 'F']);
    List<String> events(int s, int m) => [for (final e in staves[s]['measures'][m]['events'] as List)
      '${e['onset']} ${e['duration']} ${e['pitches']} v${e['voice']} ${e['tie_start']}/${e['tie_stop']}'];
    // Written D5 on a B-flat instrument sounds C5.
    expect(events(0, 0), ['0/1 1/1 [72] v0 true/false']);
    expect(events(0, 1), ['0/1 1/1 [72] v0 false/true', '2/1 2/1 [74] v0 false/false']);
    expect(events(1, 1), ['0/1 4/1 [] v0 false/false']);
    expect(events(2, 0), ['0/1 1/1 [53] v0 false/false']);
    expect(events(2, 1), ['0/1 4/1 [53, 58] v0 false/false']);
    expect([for (final s in staves) s['measures'][1]['repeat_end']], [2, 0, 0]);
    expect(staves[0]['measures'][0]['time_sig'], [1, 4]); // the implicit pickup bar
  });

  test('pads short parts, widens overfull bars and takes the file name as title', () {
    String part(String id, String body) => '<part id="$id">$body</part>';
    String measure(int quarters) => '<measure><attributes><divisions>1</divisions></attributes>'
        '<note><pitch><step>C</step><octave>4</octave></pitch><duration>$quarters</duration></note></measure>';
    final score = importer.import('<score-partwise>${part('P1', measure(5) + measure(4))}'
        '${part('P2', measure(4))}</score-partwise>', fallbackTitle: 'ファイル名');
    expect(score['title'], 'ファイル名');
    expect(score['tempo_bpm'], 80);
    final staves = score['staves'] as List;
    expect(staves[1]['measures'], hasLength(2));
    expect(staves[1]['measures'][1]['events'].single['pitches'], isEmpty);
    expect(staves[0]['measures'][0]['time_sig'], [5, 4]);
    expect(staves[1]['measures'][0]['time_sig'], [5, 4]);
    expect(staves[0]['measures'][1]['time_sig'], [4, 4]);
  });

  test('a default piano instrument name does not turn named staves into a piano', () {
    String part(String id, String name) => '<score-part id="$id"><part-name>$name</part-name>'
        '<score-instrument id="$id-I"><instrument-name>Acoustic Grand Piano</instrument-name></score-instrument></score-part>';
    String notes(String id, String clef) => '<part id="$id"><measure><attributes><clef><sign>$clef</sign></clef></attributes>'
        '</measure></part>';
    final score = importer.import('<score-partwise><part-list>${part('P1', 'Violin')}${part('P2', 'Violoncello')}</part-list>'
        '${notes('P1', 'G')}${notes('P2', 'F')}</score-partwise>');
    expect([for (final s in score['staves']) '${s['role']}:${s['name']}'], ['voice:Violin', 'voice:Violoncello']);
  });

  test('rejects what is not a readable score with a Japanese message', () {
    for (final text in ['', 'not xml', '<score-partwise><part></score-partwise>', '<score-timewise/>', '<html></html>',
      '<score-partwise/>', '<score-partwise><part><measure><note><pitch><step>H</step><octave>4</octave></pitch>'
        '<duration>1</duration></note></measure></part></score-partwise>']) {
      expect(() => importer.import(text), throwsA(isA<FormatException>()), reason: text);
    }
  });

  group('re-import into the current song', () {
    test('an unedited export keeps every place and setting', () {
      final existing = placedDocument();
      final merged = importer.mergeIntoExisting(existing, MusicXmlExporter().export(existing.data));
      expect(merged.identity.documentId, existing.identity.documentId);
      expect(merged.revision, existing.revision + 1);
      expect(merged.canUndo, false);
      for (final key in ['source_hash', 'source_pages', 'pages', 'layout', 'mobile_playback']) {
        expect(merged.data['meta'][key], existing.data['meta'][key], reason: key);
      }
      expect(merged.data['warnings'], isEmpty);
      for (var s = 0; s < 4; s++) {
        expect(merged.staves[s]['id'], existing.staves[s]['id']);
        for (var m = 0; m < 3; m++) {
          for (final key in ['page', 'system', 'bounds']) {
            expect(merged.measure(s, m)[key], existing.measure(s, m)[key]);
          }
          String placed(Map e) => jsonEncode([e['onset'], e['voice'], e['grace'], e['pitches'], e['place']]);
          expect(merged.events(s, m).map((e) => placed(e as Map)).toSet(),
              existing.events(s, m).map((e) => placed(e as Map)).toSet());
        }
      }
      // The saved text loads again with the same identity.
      expect(ScoreDocument.fromProject(merged.encodeProject()).identity.documentId, existing.identity.documentId);
    });

    test('changed pitches and rhythms are drawn on the original staff lines', () {
      final existing = placedDocument();
      final merged = importer.mergeIntoExisting(existing, xmlFor(existing, (data) {
        final soprano = data['staves'][0]['measures'];
        // Bar 2: the chord loses A and gains C; the rest becomes two eighths.
        soprano[1]['events'][2]['pitches'] = [65, 72];
        soprano[1]['events'].removeAt(1);
        soprano[1]['events'].insertAll(1, [ev('1/1', '1/2', [67]), ev('3/2', '1/2', [69])]);
      }));
      final events = merged.events(0, 1).cast<Map>().toList();
      Map at(String onset) => events.singleWhere((e) => e['onset'] == onset);
      final before = existing.event(0, 1, 2)['place'] as Map;

      final chord = at('2/1')['place'] as Map;
      expect(chord['x'], before['x']);
      final heads = ScoreDocument.headsInPitchOrder(at('2/1'))!;
      expect(heads[0], before['heads'][0]);
      expect([heads[1]['pitch'], heads[1]['manual']], [72, true]);
      expect(heads[1]['y'], StaffLines.of(merged.measure(0, 1)['bounds'])!.yOf(stepOf(72, -1), before['x'] as double, 30));

      // The new eighth sits between the notes around it.
      final added = at('3/2')['place'] as Map;
      expect(added['manual'], true);
      expect(added['x'], greaterThan(at('1/1')['place']['x'] as num));
      expect(added['x'], lessThan(before['x'] as num));
      final view = BarView.of(merged, merged.data['meta']['layout'] as Map, 1);
      for (var e = 0; e < events.length; e++) {
        expect(view.heads(0, e), hasLength((events[e]['pitches'] as List).length));
      }
    });

    test('a tenor keeps written-pitch heads an octave above the sounding pitch', () {
      final existing = placedDocument();
      final merged = importer.mergeIntoExisting(existing, xmlFor(existing, (data) {
        data['staves'][1]['measures'][0]['events'][0]['pitches'] = [60];
      }));
      expect(merged.event(1, 0, 0)['place']['heads'].single['pitch'], 72);
      expect(merged.writtenOffset(1, 0), 12);
    });

    test('a changed bar count keeps the PDF and maps pages by position', () {
      final existing = placedDocument((score) => score['meta'] = <String, dynamic>{});
      existing.data['meta']['repeat_override'] = [{'start': 1, 'end': 2, 'times': 2}];
      final merged = importer.mergeIntoExisting(existing, xmlFor(existing, (data) {
        (data['meta'] as Map).remove('repeat_override');
        for (final s in data['staves'] as List) {
          (s['measures'] as List).add(bar(4, [ev('0/1', '4/1', [])]));
        }
      }));
      expect(merged.measures(0), hasLength(4));
      expect(merged.identity.documentId, existing.identity.documentId);
      expect(merged.data['meta']['source_hash'], 'a' * 64);
      expect(merged.data['meta']['layout'], existing.data['meta']['layout']);
      expect(merged.data['meta']['mobile_playback'], existing.data['meta']['mobile_playback']);
      expect(merged.data['meta'].containsKey('repeat_override'), false);
      expect([for (final m in merged.measures(0)) m['page']], [1, 1, 1, 2]);
      expect(merged.measure(0, 3).containsKey('bounds'), false);
      expect(merged.data['warnings'].single, contains('3から4'));
    });

    test('repeats switched off in the app are not lost', () {
      final existing = placedDocument();
      existing.data['meta']['repeats_enabled'] = false;
      final merged = importer.mergeIntoExisting(existing, MusicXmlExporter().export(existing.data));
      expect(merged.data['meta']['repeats_enabled'], false);
      expect(merged.measure(0, 0)['repeat_start'], true);
      expect(merged.measure(0, 1)['repeat_end'], 2);
      expect(merged.measure(0, 2)['ending_numbers'], [2]);
    });

    test('repeats edited in MuseScore replace a manual play order', () {
      final existing = placedDocument();
      existing.data['meta']['repeat_override'] = [{'start': 1, 'end': 2, 'times': 2}];
      final merged = importer.mergeIntoExisting(existing, xmlFor(existing, (data) {
        (data['meta'] as Map).remove('repeat_override');
        for (final s in data['staves'] as List) { s['measures'][1]['repeat_end'] = 3; }
      }));
      expect(merged.data['meta'].containsKey('repeat_override'), false);
      expect(merged.measure(0, 1)['repeat_end'], 3);
    });

    test('a tempo changed in MuseScore replaces the practice tempo only', () {
      final existing = placedDocument();
      final merged = importer.mergeIntoExisting(existing, xmlFor(existing, (data) => data['tempo_bpm'] = 100.0));
      expect(merged.data['tempo_bpm'], 100);
      expect(merged.data['meta']['mobile_playback'], {'volumes': {'S2': 0.5}});
    });

    test('reordered and new parts keep the ids the mixer is keyed by', () {
      final existing = placedDocument();
      final merged = importer.mergeIntoExisting(existing, xmlFor(existing, (data) {
        final staves = data['staves'] as List;
        final tenor = staves.removeAt(1);
        staves.insert(0, tenor);
        staves.insert(2, staff('X', 'アルト', 'voice', [for (var m = 1; m <= 3; m++) bar(m, [ev('0/1', '3/1', [62])])]));
      }));
      expect([for (final s in merged.staves) '${s['id']}:${s['name']}'],
          ['S2:テノール', 'S1:ソプラノ', 'S5:アルト', 'S3:ピアノ', 'S4:ピアノ']);
      expect(merged.measure(2, 0)['page'], 1);
      expect(merged.measure(2, 0).containsKey('bounds'), false);
      expect(merged.measure(0, 0)['bounds'], existing.measure(1, 0)['bounds']);
    });
  });

  group('library', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    tearDown(() => messenger.setMockMethodCallHandler(Library.channel, null));

    test('adds a picked file, titled after it when the XML has none', () async {
      String? saved;
      messenger.setMockMethodCallHandler(Library.channel, (call) async {
        if (call.method == 'pickMusicXml') {
          return {'text': '<score-partwise><part><measure/></part></score-partwise>', 'name': '大地讃頌.mxl'};
        }
        if (call.method == 'saveProject') {
          saved = call.arguments['text'] as String;
          return 'new-id';
        }
        return <Object?>[];
      });
      expect(await Library().importMusicXml(), 'new-id');
      expect(ScoreDocument.fromProject(saved!).data['title'], '大地讃頌');
    });

    test('explains a platform without the picker', () async {
      await expectLater(Library().pickMusicXml(), throwsA(isA<FormatException>()));
    });
  });
}
