/// MusicXML (score-partwise) -> score.json, and re-import of a score edited in
/// MuseScore into the song it was exported from.
library;

import 'dart:convert';
import 'dart:math' as math;
import 'musicxml_export.dart';
import 'omr_symbols.dart';
import 'playback_settings.dart';
import 'project_identity.dart';
import 'score.dart';
import 'staff_math.dart';

const _maxLength = 30000000;
const _maxMeasures = 5000;
const _maxEvents = 200000;

class MusicXmlImporter {
  Map<String, dynamic> import(String xmlText, {String? fallbackTitle}) => _read(xmlText, fallbackTitle).data;

  /// Replaces [existing]'s notes with [xmlText]'s. The song keeps its identity,
  /// PDF, practice settings and, while the bar count is unchanged, the places
  /// of its bars and notes on the page. Edit history starts over.
  ScoreDocument mergeIntoExisting(ScoreDocument existing, String xmlText) {
    final kept = '${existing.data['title'] ?? ''}'.trim();
    final parsed = _read(xmlText, kept.isEmpty ? null : kept);
    final data = _clone(existing.data);
    final old = [for (final s in data['staves'] as List) s as Map<String, dynamic>];
    final next = [for (final s in parsed.data['staves'] as List) s as Map<String, dynamic>];
    final match = _matchStaves(old, next);
    final oldCount = _barCount(old), newCount = _barCount(next);
    final sameBars = oldCount == newCount;
    final longest = old.reduce((a, b) => (a['measures'] as List).length >= (b['measures'] as List).length ? a : b);
    // What an unedited export reads back as: tells the singer's MuseScore
    // changes apart from what the export itself rewrote.
    Map<String, dynamic>? baseline;
    try {
      baseline = _read(MusicXmlExporter().export(existing.data), null).data;
    } on FormatException {
      baseline = null;
    }
    final meta = data['meta'] is Map ? Map<String, dynamic>.from(data['meta'] as Map) : <String, dynamic>{};
    final repeatsUntouched = sameBars && baseline != null &&
        _repeatMarks(next) == _repeatMarks([for (final s in baseline['staves'] as List) s as Map<String, dynamic>]);
    if (!repeatsUntouched) {
      // A manual play order refers to bar numbers and would hide edited signs.
      meta.remove('repeat_override');
      if (sameBars) meta.remove('repeats_enabled');
    }

    final ids = {for (final s in old) '${s['id']}'};
    var serial = 0;
    final staves = <Map<String, dynamic>>[];
    for (var k = 0; k < next.length; k++) {
      final j = match[k];
      final before = j == null ? null : old[j];
      final staff = <String, dynamic>{...?before, ...next[k]};
      if (before == null) {
        var id = 'S${++serial}';
        while (ids.contains(id)) { id = 'S${++serial}'; }
        staff['id'] = id;
        ids.add(id);
      } else {
        _keepStaffSettings(staff, before, next[k]);
      }
      final bars = staff['measures'] as List;
      for (var m = 0; m < bars.length; m++) {
        final bar = bars[m] as Map<String, dynamic>;
        final own = before == null ? const [] : before['measures'] as List;
        final reference = longest['measures'] as List;
        final source = sameBars ? m : m * oldCount ~/ newCount;
        final from = source < own.length ? own[source] as Map : source < reference.length ? reference[source] as Map : null;
        if (from == null) continue;
        for (final key in ['page', 'system']) {
          if (from[key] != null) bar[key] = from[key];
        }
        if (!sameBars || m >= own.length) continue;
        if (from['number'] != null) bar['number'] = from['number'];
        if (from['navigation'] != null) bar['navigation'] = from['navigation'];
        if (repeatsUntouched) {
          bar['repeat_start'] = from['repeat_start'] == true;
          bar['repeat_end'] = from['repeat_end'] ?? 0;
          bar['ending_numbers'] = from['ending_numbers'] ?? <int>[];
        }
        if (from['bounds'] != null) bar['bounds'] = from['bounds'];
        _placeEvents(existing, j!, m, staff, bar);
      }
      staves.add(staff);
    }

    final tempo = parsed.hasTempo ? parsed.data['tempo_bpm'] : data['tempo_bpm'] ?? parsed.data['tempo_bpm'];
    // A tempo changed in MuseScore must win over the saved practice tempo.
    final playback = meta['mobile_playback'];
    if (parsed.hasTempo && baseline != null && playback is Map && tempo != baseline['tempo_bpm']) {
      meta['mobile_playback'] = Map<String, dynamic>.from(playback)..remove('tempo');
    }
    meta['imported_musicxml'] = true;
    data['title'] = kept.isEmpty ? parsed.data['title'] : data['title'];
    data['tempo_bpm'] = tempo;
    data['staves'] = staves;
    data['meta'] = meta;
    final saved = meta['mobile_playback'];
    if (saved is Map) meta['mobile_playback'] = fitPlayback(saved, data);
    data['warnings'] = <String>[
      if (!sameBars) 'MusicXMLの読み込みで小節数が$oldCountから$newCountに変わりました。原譜との対応は推定です。',
      if (sameBars && old.length != next.length) 'MusicXMLの読み込みで段の数が${old.length}から${next.length}に変わりました。原譜と照合してください。',
    ];
    final identity = ScoreDocument.fromProject(jsonEncode(data)).identity.toJson();
    identity['document_id'] = existing.identity.documentId;
    identity['revision'] = math.min(existing.revision + 1, ProjectIdentity.maxRevision);
    return ScoreDocument.fromProject(jsonEncode({...data, '_choir_mobile_document': identity}));
  }
}

Map<String, dynamic> _clone(Map value) => jsonDecode(jsonEncode(value)) as Map<String, dynamic>;

int _barCount(List<Map> staves) => staves.fold(0, (n, s) => math.max(n, (s['measures'] as List).length));

String _repeatMarks(List<Map> staves) => [
  for (var m = 0; m < _barCount(staves); m++)
    () {
      var start = false;
      var end = 0;
      final endings = <Object?>{};
      for (final s in staves) {
        final bars = s['measures'] as List;
        if (m >= bars.length) continue;
        start = start || bars[m]['repeat_start'] == true;
        end = math.max(end, bars[m]['repeat_end'] as int? ?? 0);
        endings.addAll(bars[m]['ending_numbers'] as List? ?? const []);
      }
      return '$start/$end/${endings.join(',')}';
    }(),
].join(';');

bool _isPiano(Map staff) => staff['role'] == 'piano_rh' || staff['role'] == 'piano_lh';

/// For each new staff, the existing staff it continues: by role and name, then
/// by role, then by position.
List<int?> _matchStaves(List<Map> old, List<Map> next) {
  final match = List<int?>.filled(next.length, null);
  final used = <int>{};
  void pass(bool Function(int k, int j) same) {
    for (var k = 0; k < next.length; k++) {
      for (var j = 0; j < old.length && match[k] == null; j++) {
        if (!used.contains(j) && same(k, j)) { match[k] = j; used.add(j); }
      }
    }
  }
  pass((k, j) => old[j]['role'] == next[k]['role'] && old[j]['name'] == next[k]['name']);
  pass((k, j) => old[j]['role'] == next[k]['role']);
  pass((k, j) => k == j && !_isPiano(old[j]) && !_isPiano(next[k]));
  return match;
}

/// The mixer is keyed by staff id, so a continuing staff keeps it.
void _keepStaffSettings(Map<String, dynamic> staff, Map before, Map after) {
  if (before['id'] != null) staff['id'] = before['id'];
  if (before['role'] != null) staff['role'] = before['role'];
  final name = before['name'];
  final renamed = !_isPiano(before) && !RegExp(r'^声部 \d+$').hasMatch('${after['name']}') && name != after['name'];
  if (name != null && !renamed) staff['name'] = name;
  if (before['midi_program'] != null) staff['midi_program'] = before['midi_program'];
  final type = before['voice_type'];
  if (type != null && type != '' && (!renamed || after['voice_type'] == '')) staff['voice_type'] = type;
}

/// Gives the notes of [bar] places on the page from the same bar before the
/// edit; notes without a counterpart are placed by their beat.
void _placeEvents(ScoreDocument existing, int j, int m, Map staff, Map<String, dynamic> bar) {
  final before = existing.measure(j, m);
  final olds = [for (final e in before['events'] as List) e as Map];
  final events = [for (final e in bar['events'] as List) e as Map<String, dynamic>];
  List<int> pitches(Map e) => [for (final p in e['pitches'] as List) p as int]..sort();
  double onset(Map e) => ScoreDocument.beat(e['onset']);

  final pairs = <(int, int, int)>[];
  for (var n = 0; n < events.length; n++) {
    for (var o = 0; o < olds.length; o++) {
      final a = events[n], b = olds[o];
      if ((onset(a) - onset(b)).abs() > 1e-6 || (a['grace'] == true) != (b['grace'] == true)) continue;
      final pa = pitches(a), pb = pitches(b);
      final same = pa.length == pb.length && List.generate(pa.length, (i) => pa[i] == pb[i]).every((v) => v);
      final score = (same ? 4 : 0) + ((a['voice'] ?? 0) == (b['voice'] ?? 0) ? 2 : 0) + (pa.isEmpty == pb.isEmpty ? 1 : 0);
      pairs.add((score, n, o));
    }
  }
  pairs.sort((a, b) => a.$1 != b.$1 ? b.$1 - a.$1 : a.$2 != b.$2 ? a.$2 - b.$2 : a.$3 - b.$3);
  final found = <int, Map>{};
  final used = <int>{};
  for (final (_, n, o) in pairs) {
    if (found.containsKey(n) || !used.add(o)) continue;
    found[n] = olds[o];
  }
  // Chord notes of unequal length arrive as separate events: they share the
  // places of the chord they were.
  for (final (_, n, o) in pairs) {
    if (!found.containsKey(n) && pitches(events[n]).isNotEmpty && pitches(events[n]).every(pitches(olds[o]).contains)) {
      found[n] = olds[o];
    }
  }

  double? xOf(Map? e) {
    final place = e?['place'];
    return place is Map && place['x'] is num ? (place['x'] as num).toDouble() : null;
  }

  final lines = StaffLines.of(before['bounds']);
  String clefOf(Object? own, Object? fallback) => '${own ?? ''}'.isNotEmpty ? '$own' : '${fallback ?? ''}';
  final clef = clefOf(bar['clef'], staff['clef']);
  final bottom = clefBottom(clef.isEmpty ? 'G' : clef.substring(0, 1));
  final fifths = (bar['key_fifths'] as num?)?.toInt() ?? 0;
  final sameClef = clef == clefOf(before['clef'], (existing.staves[j] as Map)['clef']);
  final offset = sameClef ? existing.writtenOffset(j, m) : clef.contains('8vb') ? 12 : clef.contains('8va') ? -12 : 0;

  int stepFor(Map event, int pitch, int written) => spelledStep(event, pitch, written) ?? stepOf(written, fifths);
  Map<String, dynamic> head(Map event, int pitch, double x) => {
    'pitch': pitch + offset, 'x': x, 'y': lines!.yOf(stepFor(event, pitch, pitch + offset), x, bottom),
    'confidence': 0.0, 'snapped': false, 'manual': true,
  };

  /// The heads of [event] in the order of its sorted [notes], reusing those of
  /// [source]. Pitch edits leave a head's height behind (and two notes can have
  /// crossed), so a head whose note moved is put back on its step.
  List<Map<String, dynamic>> headsFor(Map event, Map source, List<int> notes, double x) {
    final drawn = ScoreDocument.headsInPitchOrder(source);
    final sounding = [for (final p in source['pitches'] as List) p as int];
    final taken = <int>{};
    final heads = <Map<String, dynamic>>[];
    for (final p in notes) {
      var i = 0;
      while (i < sounding.length && (sounding[i] != p || taken.contains(i))) { i++; }
      if (drawn == null || i == sounding.length) {
        heads.add(head(event, p, x));
        continue;
      }
      taken.add(i);
      final kept = _clone(drawn[i]);
      if (lines != null && sameClef) {
        final at = (kept['x'] as num?)?.toDouble() ?? x, y = (kept['y'] as num).toDouble();
        final written = kept['pitch'] as int;
        final was = lines.stepAt(y, at, bottom);
        final now = spelledStep(event, p, written) ?? drawnStep(written, fifths, was);
        if (now != was) {
          kept..['y'] = lines.yOf(now, at, bottom)..['confidence'] = 0.0..['snapped'] = false..['manual'] = true;
        }
      }
      heads.add(kept);
    }
    // Heads are matched to pitches by height: lowest pitch, lowest head.
    for (var i = 1; i < heads.length; i++) {
      final below = (heads[i - 1]['y'] as num).toDouble();
      if ((heads[i]['y'] as num) >= below) heads[i]['y'] = below - 0.01;
    }
    return heads;
  }

  /// True when the copied heads still read as [notes] shifted by one offset.
  bool aligned(Map source, List<int> notes) {
    final drawn = ScoreDocument.headsInPitchOrder(source);
    final sounding = [for (final p in source['pitches'] as List) p as int];
    if (drawn == null) return true;
    final shifts = {for (var i = 0; i < drawn.length; i++) (drawn[i]['pitch'] as int) - sounding[i]};
    return shifts.length <= 1 && List.generate(notes.length, (i) => sounding[i] == notes[i]).every((v) => v);
  }

  // Beat -> x, from the notes that kept their place and the two barlines.
  final time = bar['time_sig'] as List;
  final length = (time[0] as int) * 4 / (time[1] as int);
  final anchors = <double, double>{};
  if (lines != null) {
    for (final entry in found.entries) {
      final x = xOf(entry.value);
      if (x != null && events[entry.key]['grace'] != true) anchors[onset(events[entry.key])] = x;
    }
    anchors.putIfAbsent(0, () => lines.x0 + math.min((lines.x1 - lines.x0) * 0.1, lines.half(lines.x0) * 4));
    anchors[length] = lines.x1;
  }
  final beats = anchors.keys.toList()..sort();
  double estimate(double at) {
    for (var i = 1; i < beats.length; i++) {
      if (at > beats[i] && i + 1 < beats.length) continue;
      final a = beats[i - 1], b = beats[i];
      final t = ((at - a) / (b - a)).clamp(0.0, 1.0);
      return anchors[a]! + (anchors[b]! - anchors[a]!) * t;
    }
    return anchors[beats.first]!;
  }

  for (var n = 0; n < events.length; n++) {
    final event = events[n];
    final source = found[n];
    final notes = pitches(event);
    if (source != null) {
      for (final key in ['velocity', 'source']) {
        if (source[key] != null) event[key] = source[key];
      }
      if (notes.isEmpty && source['inferred_rest'] == true) event['inferred_rest'] = true;
    }
    final known = xOf(source);
    if (source != null && known != null) {
      final was = pitches(source);
      final unchanged = notes.length == was.length && List.generate(notes.length, (i) => notes[i] == was[i]).every((v) => v);
      if (unchanged && aligned(source, notes)) {
        event['place'] = _clone(source['place'] as Map);
      } else if (unchanged) {
        event['place'] = <String, dynamic>{..._clone(source['place'] as Map), 'heads': headsFor(event, source, notes, known)};
      } else if (notes.isEmpty || lines == null) {
        event['place'] = <String, dynamic>{'x': known};
      } else {
        event['place'] = <String, dynamic>{'x': known, 'heads': headsFor(event, source, notes, known)};
      }
    } else if (lines != null) {
      var x = estimate(onset(event));
      if (event['grace'] == true) {
        final left = (event['grace_count'] as int) - (event['grace_index'] as int);
        x = math.max(lines.x0, x - lines.half(x) * 3 * left);
      }
      event['place'] = <String, dynamic>{'x': x, 'manual': true,
        if (notes.isNotEmpty) 'heads': [for (final p in notes) head(event, p, x)]};
    }
  }
}

// ---------------------------------------------------------------- reading

class _Parsed {
  _Parsed(this.data, this.hasTempo);
  final Map<String, dynamic> data;
  final bool hasTempo;
}

class _Event {
  _Event(this.onset, this.duration, this.voice, this.grace, this.order);
  final BeatFraction onset, duration;
  final String voice;
  final bool grace;
  final int order;
  final pitches = <int>{};
  /// Letters written apart from the key's spelling: pitch -> 0 (C) … 6 (B).
  final spelling = <String, int>{};
  /// Above 0: a chord note whose length or tie differs from the chord's.
  int aux = 0;
  bool tieStart = false, tieStop = false;
  final slurStarts = <String>[], slurStops = <String>[];
  int layer = 0;
  int graceIndex = 0, graceCount = 1;

  BeatFraction get end => grace ? onset : onset + duration;

  Map<String, dynamic> toJson() => {
    'onset': '$onset', 'duration': grace ? '0/1' : '$duration', 'pitches': pitches.toList()..sort(), 'voice': layer,
    'tie_start': tieStart, 'tie_stop': tieStop, 'grace': grace, 'slur_starts': slurStarts, 'slur_stops': slurStops,
    if (spelling.isNotEmpty) 'spelling': spelling,
    if (grace) 'grace_index': graceIndex, if (grace) 'grace_count': graceCount,
  };
}

class _Bar {
  _Bar(this.time, this.key, this.clef);
  (int, int) time;
  int key;
  String clef;
  final events = <_Event>[];
  bool implicit = false;
  /// The furthest beat written, rests skipped with `<forward>` included.
  BeatFraction reached = BeatFraction.zero;
  bool repeatStart = false;
  int repeatEnd = 0;
  List<int> endings = const [];

  BeatFraction get nominal => BeatFraction(time.$1 * 4, time.$2);
  BeatFraction get actual => events.fold(BeatFraction.zero, (length, e) => BeatFraction.max(length, e.end));
}

class _SlurMark {
  _SlurMark(this.number, this.measure, this.event, this.staff, this.start);
  final String number;
  final int measure, staff;
  final _Event event;
  final bool start;
}

_Parsed _read(String xmlText, String? fallbackTitle) {
  final root = _parseXml(xmlText);
  if (root.name == 'score-timewise') throw const FormatException('score-timewise 形式の MusicXML には対応していません。');
  if (root.name != 'score-partwise') throw const FormatException('MusicXML の楽譜ではありません。');
  final parts = root.all('part').toList();
  final count = parts.fold(0, (int n, p) => math.max(n, p.all('measure').length));
  if (count == 0) throw const FormatException('MusicXML に小節がありません。');
  if (count > _maxMeasures) throw const FormatException('MusicXML の小節数が多すぎます。');
  final declared = <String, _Node>{
    for (final p in root.child('part-list')?.all('score-part') ?? const <_Node>[]) p.attributes['id'] ?? '': p,
  };

  final staves = <Map<String, dynamic>>[];
  final bars = <List<_Bar>>[];
  var rightTaken = false, leftTaken = false;
  var events = 0, slurSerial = 0;
  for (var p = 0; p < parts.length; p++) {
    final info = declared[parts[p].attributes['id'] ?? ''];
    final read = _readPart(parts[p], () => ++slurSerial);
    events += read.fold(0, (n, staff) => n + staff.fold(0, (m, bar) => m + bar.events.length));
    if (events > _maxEvents || staves.length + read.length > 32) throw const FormatException('MusicXML の音符または段が多すぎます。');

    final given = info?.value('part-name') ?? '';
    final name = given.isEmpty ? '声部 ${p + 1}' : given;
    final midi = info?.child('midi-instrument');
    final number = int.tryParse(midi?.value('midi-program') ?? '');
    final program = number != null && number >= 1 && number <= 128 ? number - 1 : null;
    final vocal = _voiceType(given).isNotEmpty || RegExp('choir|chorus|voice|vocal|合唱|混声|女声|男声', caseSensitive: false).hasMatch(given);
    bool piano(String text) => RegExp(r'piano|ピアノ|klavier|keyboard|\bpno\b|\bpf\b', caseSensitive: false).hasMatch(text);
    // Some programs call every instrument a grand piano, so a named single
    // staff is judged by its own name.
    final instrument = piano(info?.child('score-instrument')?.value('instrument-name') ?? '');
    final keyboard = !vocal && (piano('$given ${info?.value('part-abbreviation') ?? ''}') ||
        (given.isEmpty && instrument) ||
        (read.length == 2 && (instrument || (read[0].first.clef.startsWith('G') && read[1].first.clef.startsWith('F')))));
    // The app plays one piano: a second keyboard part stays an ordinary staff.
    final roles = List<String>.filled(read.length, 'voice');
    if (keyboard && read.length == 2 && !rightTaken && !leftTaken) {
      roles..[0] = 'piano_rh'..[1] = 'piano_lh';
      rightTaken = leftTaken = true;
    } else if (keyboard && read.length == 1) {
      if (read[0].first.clef.startsWith('F') && !leftTaken) {
        roles[0] = 'piano_lh'; leftTaken = true;
      } else if (!rightTaken) {
        roles[0] = 'piano_rh'; rightTaken = true;
      }
    }
    for (var s = 0; s < read.length; s++) {
      final role = roles[s];
      final clef = read[s].first.clef;
      staves.add({
        'id': 'S${staves.length + 1}',
        'name': role == 'voice' ? name : 'ピアノ',
        'role': role,
        'clef': clef,
        'midi_program': role == 'voice' ? program ?? 52 : 0,
        'octave_shift': clef.contains('8vb') ? -1 : clef.contains('8va') ? 1 : 0,
        'voice_type': role == 'voice' ? _voiceType(name) : '',
      });
      bars.add(read[s]);
    }
  }
  if (staves.isEmpty) throw const FormatException('MusicXML に声部がありません。');
  _finishBars(bars, count);
  for (var s = 0; s < staves.length; s++) {
    staves[s]['measures'] = [
      for (var m = 0; m < count; m++)
        {
          'number': m + 1,
          'events': [for (final e in bars[s][m].events) e.toJson()],
          'time_sig': [bars[s][m].time.$1, bars[s][m].time.$2],
          'key_fifths': bars[s][m].key,
          'clef': bars[s][m].clef,
          'warnings': <String>[],
          'repeat_start': bars[s][m].repeatStart,
          'repeat_end': bars[s][m].repeatEnd,
          'ending_numbers': bars[s][m].endings,
        },
    ];
  }

  final title = root.child('work')?.value('work-title') ?? root.value('movement-title') ?? fallbackTitle ?? '無題の楽譜';
  final tempo = _tempo(parts);
  return _Parsed({
    'title': title,
    'tempo_bpm': tempo ?? 80.0,
    'warnings': <String>[],
    'meta': <String, dynamic>{'imported_musicxml': true},
    'staves': staves,
  }, tempo != null);
}

/// Pads short parts and empty bars with rests, fits the meter to bars that
/// hold more than it says and to pickup bars, and settles voices and grace order.
void _finishBars(List<List<_Bar>> staves, int count) {
  for (var m = 0; m < count; m++) {
    for (final staff in staves) {
      if (staff.length > m) continue;
      final reference = staves.firstWhere((s) => s.length > m)[m];
      final last = staff.isEmpty ? reference : staff.last;
      staff.add(_Bar(reference.time, last.key, last.clef)
        ..repeatStart = reference.repeatStart
        ..repeatEnd = reference.repeatEnd
        ..endings = reference.endings);
    }
    var longest = BeatFraction.zero, reached = BeatFraction.zero;
    var implicit = false;
    for (final staff in staves) {
      longest = BeatFraction.max(longest, staff[m].actual);
      reached = BeatFraction.max(reached, staff[m].reached);
      implicit = implicit || staff[m].implicit;
    }
    final content = BeatFraction.max(longest, reached);
    for (final staff in staves) {
      final bar = staff[m];
      // A pickup, or the bar that completes it, is only as long as its notes.
      final short = (implicit || m == 0 || m == count - 1) && content > BeatFraction.zero && content < bar.nominal;
      final length = short ? content : longest;
      if (bar.events.isEmpty) {
        bar.events.add(_Event(BeatFraction.zero, length > BeatFraction.zero ? length : bar.nominal, '1', false, 0));
      }
      if (short || longest > bar.nominal) {
        final whole = length * BeatFraction(1, 4);
        final beat = bar.time.$2;
        final denominator = beat * whole.denominator ~/ beat.gcd(whole.denominator);
        if (denominator <= 128) bar.time = (whole.numerator * denominator ~/ whole.denominator, denominator);
      }
      _settle(bar);
    }
  }
}

void _settle(_Bar bar) {
  int compare(_Event a, _Event b) {
    var c = a.onset.compareTo(b.onset);
    if (c != 0) return c;
    c = a.layer - b.layer;
    if (c != 0) return c;
    if (a.grace != b.grace) return a.grace ? -1 : 1;
    return a.order - b.order;
  }
  bar.events.sort(compare);
  // Cross-staff notation can leave two notes of one voice overlapping.
  final busy = <int, BeatFraction>{};
  for (final e in bar.events) {
    if (e.grace) continue;
    if (busy[e.layer] != null && e.onset < busy[e.layer]!) {
      var free = 0;
      while (busy[free] != null && e.onset < busy[free]!) { free++; }
      e.layer = free;
    }
    busy[e.layer] = e.end;
  }
  bar.events.sort(compare);
  final graces = <String, List<_Event>>{};
  for (final e in bar.events) {
    if (e.grace) graces.putIfAbsent('${e.onset}:${e.layer}', () => []).add(e);
  }
  for (final group in graces.values) {
    for (var i = 0; i < group.length; i++) { group[i]..graceIndex = i..graceCount = group.length; }
  }
}

/// One `<part>` as a list of bars per staff.
List<List<_Bar>> _readPart(_Node part, int Function() nextSlur) {
  final measures = part.all('measure').toList();
  var count = 1;
  for (final measure in measures) {
    for (final node in measure.children) {
      final staves = int.tryParse(node.value(node.name == 'attributes' ? 'staves' : 'staff') ?? '');
      if (staves != null) count = math.max(count, staves);
    }
  }
  if (count > 4) throw const FormatException('MusicXML の1パートの段数が多すぎます。');

  var divisions = BeatFraction.of(1);
  var time = (4, 4);
  final keys = List<int>.filled(count, 0);
  final clefs = List<String>.filled(count, 'G');
  final transposes = List<int>.filled(count, 0);
  final staves = List.generate(count, (_) => <_Bar>[]);
  final slurs = <_SlurMark>[];
  (List<int>, int)? ending;
  var repeatNext = false;
  var order = 0;

  Iterable<int> targets(_Node node) {
    final number = int.tryParse(node.attributes['number'] ?? '');
    if (number == null) return List.generate(count, (i) => i);
    return number >= 1 && number <= count ? [number - 1] : const [];
  }

  for (var m = 0; m < measures.length; m++) {
    for (var s = 0; s < count; s++) {
      staves[s].add(_Bar(time, keys[s], clefs[s])..repeatStart = repeatNext
        ..implicit = measures[m].attributes['implicit'] == 'yes');
    }
    repeatNext = false;
    var cursor = BeatFraction.zero;
    _Event? previous;
    var previousStaff = 0;

    BeatFraction? durationOf(_Node node) {
      final text = node.value('duration');
      return text == null ? null : _decimal(text) / divisions;
    }

    for (final node in measures[m].children) {
      switch (node.name) {
        case 'attributes':
          final atStart = cursor == BeatFraction.zero;
          for (final item in node.children) {
            switch (item.name) {
              case 'divisions':
                divisions = _decimal(item.text);
                if (divisions <= BeatFraction.zero) throw const FormatException('MusicXML の divisions が不正です。');
              case 'key':
                final fifths = int.tryParse(item.value('fifths') ?? '')?.clamp(-7, 7);
                if (fifths == null) continue;
                for (final s in targets(item)) {
                  keys[s] = fifths;
                  if (atStart) staves[s][m].key = fifths;
                }
              case 'time':
                final beats = item.value('beats')?.split('+').map((v) => int.tryParse(v.trim()));
                final type = int.tryParse(item.value('beat-type') ?? '');
                if (beats == null || type == null || beats.any((v) => v == null)) continue;
                final total = beats.fold(0, (n, v) => n + v!);
                if (total < 1 || total > 999 || type < 1 || type > 128) throw const FormatException('MusicXML の拍子が不正です。');
                time = (total, type);
                if (atStart) {
                  for (var s = 0; s < count; s++) { staves[s][m].time = time; }
                }
              case 'clef':
                final s = (int.tryParse(item.attributes['number'] ?? '') ?? 1) - 1;
                if (s < 0 || s >= count) continue;
                final sign = item.value('sign');
                final octave = int.tryParse(item.value('clef-octave-change') ?? '') ?? 0;
                clefs[s] = sign == 'F' ? 'F' : sign == 'C' ? 'C' : octave < 0 ? 'G8vb' : octave > 0 ? 'G8va' : 'G';
                if (atStart) staves[s][m].clef = clefs[s];
              case 'transpose':
                final shift = (int.tryParse(item.value('chromatic') ?? '') ?? 0) +
                    12 * (int.tryParse(item.value('octave-change') ?? '') ?? 0);
                for (final s in targets(item)) { transposes[s] = shift; }
            }
          }
        case 'backup':
          cursor = BeatFraction.max(BeatFraction.zero, cursor - (durationOf(node) ?? BeatFraction.zero));
        case 'forward':
          cursor = cursor + (durationOf(node) ?? BeatFraction.zero);
          for (final staff in staves) { staff[m].reached = BeatFraction.max(staff[m].reached, cursor); }
        case 'note':
          final s = ((int.tryParse(node.value('staff') ?? '') ?? 1) - 1).clamp(0, count - 1);
          final bar = staves[s][m];
          final voice = node.value('voice') ?? '1';
          final grace = node.child('grace') != null;
          final chord = node.child('chord') != null;
          final rest = node.child('rest');
          final wholeBar = rest?.attributes['measure'] == 'yes';
          final written = durationOf(node);
          // A chord note without a length lasts as long as its chord.
          final length = written ?? (wholeBar ? bar.nominal : chord && previous != null ? previous.duration : BeatFraction.zero);
          final onset = chord && previous != null ? previous.onset : cursor;
          // Cue notes and unpitched notes take time but do not sound.
          final pitch = rest != null || node.child('cue') != null ? null : _pitch(node.child('pitch'), transposes[s]);
          final notations = node.all('notations').expand((n) => n.children).toList();
          var tieStart = false, tieStop = false;
          for (final tie in [...node.all('tie'), ...notations.where((n) => n.name == 'tied')]) {
            final type = tie.attributes['type'];
            if (type == 'start' || type == 'continue') tieStart = true;
            if (type == 'stop' || type == 'continue') tieStop = true;
          }
          final lasting = grace ? BeatFraction.zero : wholeBar ? BeatFraction.min(length, bar.nominal) : length;
          _Event? event;
          var aux = 0;
          if (chord && previous != null) {
            if (pitch == null) continue;
            bool together(_Event e) => e.voice == voice && e.grace == grace && e.onset == onset && e.pitches.isNotEmpty;
            // One event has one length and one set of ties.
            bool fits(_Event e) => together(e) && (grace ||
                (e.duration == lasting && e.tieStart == tieStart && e.tieStop == tieStop));
            event = previousStaff == s && fits(previous) ? previous : bar.events.reversed.where(fits).firstOrNull;
            if (event == null && !grace && bar.events.any(together)) {
              bool busy(int layer) => bar.events.any((e) => e.voice == voice && e.aux == layer && !e.grace &&
                  e.onset < onset + lasting && onset < e.end);
              aux = 1;
              while (busy(aux)) { aux++; }
            }
          }
          if (event == null) {
            if (!grace && length <= BeatFraction.zero) continue;
            event = _Event(onset, lasting, voice, grace, order++)..aux = aux;
            bar.events.add(event);
          }
          if (pitch != null) {
            event.pitches.add(pitch);
            // Keep the written letter where the key would spell it otherwise.
            final letter = 'CDEFGAB'.indexOf(node.child('pitch')!.value('step')!);
            if (transposes[s] % 12 == 0 && letter != spell(pitch, bar.key).letter) event.spelling['$pitch'] = letter;
          }
          if (tieStart) event.tieStart = true;
          if (tieStop) event.tieStop = true;
          for (final slur in notations.where((n) => n.name == 'slur')) {
            final type = slur.attributes['type'];
            if (type == 'start' || type == 'stop') {
              slurs.add(_SlurMark(slur.attributes['number'] ?? '1', m, event, s, type == 'start'));
            }
          }
          if (!chord) {
            previous = event;
            previousStaff = s;
            if (!grace) cursor = cursor + length;
            bar.reached = BeatFraction.max(bar.reached, cursor);
          }
        case 'barline':
          final left = node.attributes['location'] == 'left';
          final repeat = node.child('repeat');
          if (repeat?.attributes['direction'] == 'forward') {
            if (node.attributes['location'] == 'right') {
              repeatNext = true;
            } else {
              for (final staff in staves) { staff[m].repeatStart = true; }
            }
          } else if (repeat?.attributes['direction'] == 'backward') {
            // repeat_end counts the plays; a plain repeat sign plays twice.
            final times = (int.tryParse(repeat!.attributes['times'] ?? '') ?? 2).clamp(2, 8);
            final at = left && m > 0 ? m - 1 : m;
            for (final staff in staves) { staff[at].repeatEnd = times; }
          }
          final bracket = node.child('ending');
          if (bracket != null) {
            final numbers = _endingNumbers(bracket.attributes['number'] ?? '');
            if (bracket.attributes['type'] == 'start') {
              if (numbers.isNotEmpty) {
                ending = (numbers, m);
                for (final staff in staves) { staff[m].endings = numbers; }
              }
            } else {
              final open = ending ?? (numbers, m);
              for (final staff in staves) {
                for (var i = open.$2; i <= m; i++) { staff[i].endings = open.$1; }
              }
              ending = null;
            }
          }
      }
    }
  }

  // Pair slurs in musical order: numbers are reused and voices are written one
  // after another, so document order does not pair them.
  int rank(_Event e) => e.grace ? e.order : _maxEvents * 2;
  final indexed = slurs.indexed.toList()
    ..sort((a, b) {
      final x = a.$2, y = b.$2;
      var c = x.measure - y.measure;
      if (c != 0) return c;
      c = x.event.onset.compareTo(y.event.onset);
      if (c != 0) return c;
      c = rank(x.event) - rank(y.event);
      if (c != 0) return c;
      if (x.start != y.start) return x.start ? 1 : -1;
      return a.$1 - b.$1;
    });
  final open = <String, _SlurMark>{};
  for (final (_, mark) in indexed) {
    if (mark.start) {
      open[mark.number] = mark;
    } else {
      final start = open.remove(mark.number);
      if (start == null) continue;
      final id = 'S${start.staff + 1}-slur-${nextSlur()}';
      start.event.slurStarts.add(id);
      mark.event.slurStops.add(id);
    }
  }

  // Voice numbers become 0, 1, ... per staff, the same in every bar. The
  // voices added for unequal chord notes follow the written ones.
  for (final staff in staves) {
    _keepTiedVoices(staff);
    final names = {for (final bar in staff) for (final e in bar.events) (e.voice, e.aux)}.toList()
      ..sort((a, b) {
        if ((a.$2 == 0) != (b.$2 == 0)) return a.$2 == 0 ? -1 : 1;
        final x = int.tryParse(a.$1), y = int.tryParse(b.$1);
        final c = x != null && y != null ? x - y : a.$1.compareTo(b.$1);
        return c != 0 ? c : a.$2 - b.$2;
      });
    for (final bar in staff) {
      for (final e in bar.events) { e.layer = names.indexOf((e.voice, e.aux)); }
    }
  }
  if (measures.isEmpty) {
    for (final staff in staves) { staff.add(_Bar(time, 0, 'G')); }
  }
  return staves;
}

/// Tones that pass through the same events, so they can share a voice.
class _Lane {
  _Lane(this.path);
  final List<(int, _Event)> path;
  final pitches = <int>[];
  late final int preferred = path.first.$2.aux;
  int aux = 0;
}

/// A tie is only followed within one voice (playback can cross voices at a
/// barline, not inside a bar), so each tone keeps one voice along its whole tie
/// chain. A chord is split where the chains of its notes part ways, however the
/// chords list their notes.
void _keepTiedVoices(List<_Bar> bars) {
  final chains = <(int, List<(int, _Event)>)>[];
  final rests = <_Lane>[];
  final open = <(String, int), List<List<(int, _Event)>>>{};
  for (var m = 0; m < bars.length; m++) {
    final events = [for (final e in bars[m].events) if (!e.grace) e]
      ..sort((a, b) {
        final c = a.onset.compareTo(b.onset);
        return c != 0 ? c : a.order - b.order;
      });
    for (final e in events) {
      if (e.pitches.isEmpty) rests.add(_Lane([(m, e)]));
      for (final p in e.pitches.toList()..sort()) {
        final waiting = open.putIfAbsent((e.voice, p), () => []);
        var at = -1;
        if (e.tieStop) {
          at = waiting.indexWhere((path) => path.last.$1 == m && path.last.$2.end == e.onset);
          if (at < 0 && e.onset == BeatFraction.zero) at = waiting.indexWhere((path) => path.last.$1 == m - 1);
        }
        final path = at < 0 ? <(int, _Event)>[] : waiting.removeAt(at);
        if (at < 0) chains.add((p, path));
        path.add((m, e));
        if (e.tieStart) waiting.add(path);
      }
    }
  }

  final shared = <String, _Lane>{};
  for (final (pitch, path) in chains) {
    shared.putIfAbsent([for (final (_, e) in path) e.order].join(','), () => _Lane(path)).pitches.add(pitch);
  }
  final lanes = [...shared.values, ...rests]
    ..sort((a, b) {
      final (m, x) = a.path.first;
      final (n, y) = b.path.first;
      if (m != n) return m - n;
      var c = x.onset.compareTo(y.onset);
      if (c != 0) return c;
      c = a.preferred - b.preferred;
      if (c != 0) return c;
      // The longer chain stays in the chord's own voice.
      c = b.path.length - a.path.length;
      return c != 0 ? c : x.order - y.order;
    });

  final taken = <(int, String, int), List<_Event>>{};
  for (final lane in lanes) {
    bool free(int aux) => lane.path.every((step) {
      final (m, e) = step;
      return !(taken[(m, e.voice, aux)]?.any((o) => e.onset < o.end && o.onset < e.end) ?? false);
    });
    var aux = lane.preferred;
    if (!free(aux)) {
      aux = 0;
      while (!free(aux)) { aux++; }
    }
    lane.aux = aux;
    for (final (m, e) in lane.path) { taken.putIfAbsent((m, e.voice, aux), () => []).add(e); }
  }

  final parts = <_Event, (int, List<_Lane>)>{};
  for (final lane in lanes) {
    for (final (m, e) in lane.path) { parts.putIfAbsent(e, () => (m, [])).$2.add(lane); }
  }
  for (final MapEntry(key: e, value: (m, own)) in parts.entries) {
    e.aux = own.first.aux;
    for (final lane in own.skip(1)) {
      final part = _Event(e.onset, e.duration, e.voice, false, e.order)
        ..aux = lane.aux
        ..tieStart = e.tieStart
        ..tieStop = e.tieStop;
      for (final p in lane.pitches) {
        e.pitches.remove(p);
        part.pitches.add(p);
        final letter = e.spelling.remove('$p');
        if (letter != null) part.spelling['$p'] = letter;
      }
      bars[m].events.add(part);
    }
  }
}

List<int> _endingNumbers(String text) {
  final numbers = <int>{};
  for (final match in RegExp(r'(\d+)(?:\s*-\s*(\d+))?').allMatches(text)) {
    final first = int.parse(match[1]!), last = int.parse(match[2] ?? match[1]!);
    for (var n = math.max(first, 1); n <= math.min(last, 8); n++) { numbers.add(n); }
  }
  return numbers.toList()..sort();
}

/// Sounding MIDI number; null for a note without a pitch.
int? _pitch(_Node? node, int transpose) {
  if (node == null) return null;
  const steps = {'C': 0, 'D': 2, 'E': 4, 'F': 5, 'G': 7, 'A': 9, 'B': 11};
  final step = steps[node.value('step')];
  final octave = int.tryParse(node.value('octave') ?? '');
  final alter = double.tryParse(node.value('alter') ?? '0');
  if (step == null || octave == null || alter == null || !alter.isFinite) {
    throw const FormatException('MusicXML の音高を読み取れません。');
  }
  final midi = (octave + 1) * 12 + step + alter.round() + transpose;
  if (midi < 0 || midi > 127) throw const FormatException('MusicXML の音高が範囲外です。');
  return midi;
}

BeatFraction _decimal(String text) {
  final whole = int.tryParse(text);
  if (whole != null && whole.abs() <= 100000000) return BeatFraction.of(whole);
  final value = double.tryParse(text);
  if (value == null || !value.isFinite || value.abs() > 100000000) throw const FormatException('MusicXML の音価が不正です。');
  return BeatFraction((value * 1024).round(), 1024);
}

/// The first tempo of the piece in quarter beats per minute, or null.
double? _tempo(List<_Node> parts) {
  final measures = [for (final p in parts) p.all('measure').toList()];
  final count = measures.fold(0, (int n, m) => math.max(n, m.length));
  double? valid(double? bpm) => bpm != null && bpm.isFinite && bpm > 0 && bpm <= 400 ? bpm : null;
  double? sound(_Node node) => valid(double.tryParse(node.attributes['tempo'] ?? ''));
  double? metronome(_Node direction) {
    for (final type in direction.all('direction-type')) {
      final mark = type.child('metronome');
      if (mark == null) continue;
      const units = {'whole': 4.0, 'half': 2.0, 'quarter': 1.0, 'eighth': 0.5, '16th': 0.25};
      final unit = units[mark.value('beat-unit')];
      final number = RegExp(r'\d+(\.\d+)?').firstMatch(mark.value('per-minute') ?? '')?[0];
      if (unit == null || number == null) continue;
      final dots = mark.all('beat-unit-dot').length.clamp(0, 3);
      return valid(double.parse(number) * unit * (2 - 1 / (1 << dots)));
    }
    return null;
  }

  for (var m = 0; m < count; m++) {
    for (final part in measures) {
      if (m >= part.length) continue;
      for (final node in part[m].children) {
        double? bpm;
        if (node.name == 'sound') bpm = sound(node);
        if (node.name == 'direction') {
          final own = node.child('sound');
          bpm = (own == null ? null : sound(own)) ?? metronome(node);
        }
        if (bpm != null) return bpm;
      }
    }
  }
  return null;
}

String _voiceType(String name) {
  final text = name.trim().toLowerCase();
  const prefixes = {'ソプラノ': 'soprano', 'アルト': 'alto', 'テノール': 'tenor', 'テナー': 'tenor',
    'バリトン': 'baritone', 'バス': 'bass', 'mezzo': 'alto', 'sop': 'soprano', 'alt': 'alto', 'ten': 'tenor',
    'bar': 'baritone', 'bas': 'bass', 'cantus': 'soprano', 'contralto': 'alto'};
  for (final entry in prefixes.entries) {
    if (text.startsWith(entry.key)) return entry.value;
  }
  final letter = RegExp(r'^([satb])\.?\s*[12]?$').firstMatch(text)?[1];
  return const {'s': 'soprano', 'a': 'alto', 't': 'tenor', 'b': 'bass'}[letter] ?? '';
}

// -------------------------------------------------------------------- XML

class _Node {
  _Node(this.name);
  final String name;
  final attributes = <String, String>{};
  final children = <_Node>[];
  final _text = StringBuffer();

  String get text => _text.toString().trim();
  Iterable<_Node> all(String name) => children.where((c) => c.name == name);
  _Node? child(String name) => all(name).firstOrNull;
  String? value(String name) {
    final text = child(name)?.text;
    return text == null || text.isEmpty ? null : text;
  }
}

final _tagName = RegExp(r'''[^\s/<>="'!?]+''');
final _attribute = RegExp(r'''\s+([^\s/<>="']+)\s*=\s*(?:"([^"<]*)"|'([^'<]*)')''');
final _tagEnd = RegExp(r'\s*(/?)>');
final _entity = RegExp(r'&(#x[0-9a-fA-F]+|#[0-9]+|amp|lt|gt|quot|apos);');

Never _broken() => throw const FormatException('MusicXML の形式が壊れています。');

String _decode(String text) => !text.contains('&') ? text : text.replaceAllMapped(_entity, (match) {
  final name = match[1]!;
  if (!name.startsWith('#')) return const {'amp': '&', 'lt': '<', 'gt': '>', 'quot': '"', 'apos': "'"}[name]!;
  final code = name.startsWith('#x') ? int.tryParse(name.substring(2), radix: 16) : int.tryParse(name.substring(1));
  if (code == null || code <= 0 || code > 0x10ffff) _broken();
  return String.fromCharCode(code);
});

/// A small non-validating XML reader: enough for MusicXML files.
_Node _parseXml(String source) {
  if (source.length > _maxLength) throw const FormatException('MusicXML が大きすぎます。');
  final text = source.startsWith('﻿') ? source.substring(1) : source;
  final stack = <_Node>[];
  _Node? root;
  var i = 0;
  int after(String end, int from) {
    final at = text.indexOf(end, from);
    if (at < 0) _broken();
    return at + end.length;
  }

  while (i < text.length) {
    if (text[i] != '<') {
      var end = text.indexOf('<', i);
      if (end < 0) end = text.length;
      final chunk = text.substring(i, end);
      if (stack.isNotEmpty) {
        stack.last._text.write(_decode(chunk));
      } else if (chunk.trim().isNotEmpty) {
        _broken();
      }
      i = end;
    } else if (text.startsWith('<!--', i)) {
      i = after('-->', i + 4);
    } else if (text.startsWith('<![CDATA[', i)) {
      final end = after(']]>', i + 9);
      if (stack.isEmpty) _broken();
      stack.last._text.write(text.substring(i + 9, end - 3));
      i = end;
    } else if (text.startsWith('<?', i)) {
      i = after('?>', i + 2);
    } else if (text.startsWith('<!', i)) {
      // DOCTYPE, possibly with an internal [subset].
      var depth = 0;
      var j = i + 2;
      String? quote;
      for (; j < text.length; j++) {
        final c = text[j];
        if (quote != null) {
          if (c == quote) quote = null;
        } else if (c == '"' || c == "'") {
          quote = c;
        } else if (c == '[') {
          depth++;
        } else if (c == ']') {
          depth--;
        } else if (c == '>' && depth <= 0) {
          break;
        }
      }
      if (j >= text.length) _broken();
      i = j + 1;
    } else if (text.startsWith('</', i)) {
      final end = after('>', i + 2);
      if (stack.isEmpty || stack.last.name != text.substring(i + 2, end - 1).trim()) _broken();
      stack.removeLast();
      i = end;
    } else {
      final name = _tagName.matchAsPrefix(text, i + 1);
      if (name == null) _broken();
      final node = _Node(name[0]!);
      var j = name.end;
      for (var a = _attribute.matchAsPrefix(text, j); a != null; a = _attribute.matchAsPrefix(text, j)) {
        node.attributes[a[1]!] = _decode(a[2] ?? a[3]!);
        j = a.end;
      }
      final close = _tagEnd.matchAsPrefix(text, j);
      if (close == null) _broken();
      if (stack.isNotEmpty) {
        stack.last.children.add(node);
      } else if (root == null) {
        root = node;
      } else {
        _broken();
      }
      if (close[1] != '/') {
        stack.add(node);
        if (stack.length > 64) _broken();
      }
      i = close.end;
    }
  }
  if (root == null || stack.isNotEmpty) _broken();
  return root;
}
