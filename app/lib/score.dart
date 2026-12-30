import 'dart:convert';
import 'dart:math' as math;
import 'omr_symbols.dart';
import 'project_identity.dart';
import 'staff_math.dart';

/// Edits the existing score.json representation without changing its timing,
/// metadata, or fields unknown to this version of the app.
///
/// Note edits keep the bar's length: pitches change, rests become notes and
/// back, events are split, merged or resized. Only [splitMeasure] and
/// [mergeMeasureWithNext] change bars, and they keep the piece's length.
/// History refers to parts, bars and notes by their saved IDs, so it stays
/// valid while events move inside a bar.
class ScoreDocument {
  ScoreDocument._(this.data, this.identity);
  final Map<String, dynamic> data;
  final ProjectIdentity identity;
  int get revision => identity.revision;
  final List<List<_Edit>> _undo = [];
  final List<List<_Edit>> _redo = [];

  factory ScoreDocument.parse(String text) => ScoreDocument.fromProject(text);

  static void _checkEvent(Object? event) {
    if (event is! Map || event['pitches'] is! List || (event['pitches'] as List).any((p) => p is! int || p < 0 || p > 127)) {
      throw const FormatException('音符の形式が不正です。');
    }
    final spelling = event['spelling'];
    if (spelling != null && (spelling is! Map || spelling.values.any((v) => v is! int || v < 0 || v > 6))) {
      throw const FormatException('音符の表記が不正です。');
    }
    final onset = beat(event['onset']);
    final duration = beat(event['duration']);
    if (!onset.isFinite || !duration.isFinite || onset < 0 || duration < 0) throw const FormatException('音符の拍位置または長さが不正です。');
  }

  static Map<String, dynamic> _readScore(String text) {
    final value = jsonDecode(text.startsWith('﻿') ? text.substring(1) : text);
    if (value is! Map<String, dynamic> || value['staves'] is! List || (value['staves'] as List).isEmpty) {
      throw const FormatException('声部を含む score.json を選択してください。');
    }
    for (final staff in value['staves'] as List) {
      if (staff is! Map || staff['measures'] is! List) throw const FormatException('声部の形式が不正です。');
      for (final measure in staff['measures'] as List) {
        if (measure is! Map || measure['events'] is! List) throw const FormatException('小節の形式が不正です。');
        (measure['events'] as List).forEach(_checkEvent);
      }
    }
    return value;
  }

  static double beat(dynamic v) {
    if (v is num) return v.toDouble();
    if (v is String) {
      final parts = v.split('/');
      if (parts.length == 1) return double.parse(parts[0]);
      if (parts.length == 2) return double.parse(parts[0]) / double.parse(parts[1]);
    }
    throw const FormatException('拍位置の形式が不正です。');
  }

  List<dynamic> get staves => data['staves'] as List;
  List<dynamic> measures(int staff) => staves[staff]['measures'] as List;
  List<dynamic> events(int staff, int measure) => measures(staff)[measure]['events'] as List;
  bool get canUndo => _undo.isNotEmpty;
  bool get canRedo => _redo.isNotEmpty;
  String encode() => const JsonEncoder.withIndent('  ').convert(data);

  String encodeProject() {
    // Version 3 (pitch changes) and 4 (bar contents) stay readable by earlier
    // app versions; 5 is needed for split or merged bars, repeats, clefs and keys.
    bool has(bool Function(_Edit e) test) => [..._undo, ..._redo].any((batch) => batch.any(test));
    final version = has((e) => e is _MeasureStructureEdit || e is _RepeatSettingsEdit || e is _NotationEdit) ? 5 : has((e) => e is _BarReplace) ? 4 : 3;
    List<dynamic> json(List<List<_Edit>> history) => [for (final batch in history) [for (final e in batch) e.toJson()]];
    return jsonEncode({...data,
      '_choir_mobile_document': identity.toJson(),
      '_choir_mobile_history': {'version': version, 'undo': json(_undo), 'redo': json(_redo)},
    });
  }

  factory ScoreDocument.fromProject(String text) {
    final data = _readScore(text);
    final metadata = data.remove('_choir_mobile_document');
    final history = data.remove('_choir_mobile_history');
    final score = ScoreDocument._(data, ProjectIdentity(data, metadata));
    if (history == null) return score;
    try {
      final version = history is Map ? history['version'] : null;
      if (version is! int || version < 1 || version > 5) throw const FormatException('編集履歴の形式が不正です。');
      if (version >= 3 && metadata == null) throw const FormatException('編集履歴のID情報がありません。');
      int midi(Object? v) {
        if (v is! int || v < 0 || v > 127) throw const FormatException('編集履歴の音高が不正です。');
        return v;
      }
      _Edit identified(dynamic entry) {
        final value = entry as Map;
        if (value['kind'] == 'bar') return _BarReplace.fromJson(value);
        if (value['kind'] == 'measures' && version >= 5) return _MeasureStructureEdit.fromJson(value);
        if (value['kind'] == 'repeats' && version >= 5) return _RepeatSettingsEdit.fromJson(value);
        if (value['kind'] == 'notation' && version >= 5) return _NotationEdit.fromJson(value);
        if (value['kind'] != null) throw const FormatException('編集履歴の形式が不正です。');
        int? letter(Object? v) {
          if (v != null && (v is! int || v < 0 || v > 6)) throw const FormatException('編集履歴の音名が不正です。');
          return v as int?;
        }
        return _PitchChange(value['part_id'] as String, value['measure_id'] as String, value['note_id'] as String,
          value['pitch_id'] as String, midi(value['before']), midi(value['after']),
          spelledBefore: letter(value['spelled_before']), spelledAfter: letter(value['spelled_after']));
      }
      // Versions 1 and 2 stored positions; they only held pitch changes, so
      // positions in the current score resolve to the same notes.
      _Edit single(dynamic entry) {
        final values = (entry as List).cast<int>();
        if (values.length != 6 || values.take(4).any((i) => i < 0)) throw const FormatException('編集履歴の位置または音高が不正です。');
        final id = score.identity;
        return _PitchChange(id.partId(values[0]), id.measureId(values[0], values[1]), id.noteId(values[0], values[1], values[2]),
          id.pitchId(values[0], values[1], values[2], values[3]), midi(values[4]), midi(values[5]));
      }
      List<List<_Edit>> read(dynamic entries) => (entries as List).map((entry) {
        if (version >= 3) {
          final edits = (entry as List).map(identified).toList();
          if (edits.isEmpty) throw const FormatException('編集履歴が空です。');
          return edits;
        }
        if (version == 2 && entry is List && entry.isNotEmpty && entry.first is List) return entry.map(single).toList();
        return [single(entry)];
      }).toList();
      final undo = read(history['undo']), redo = read(history['redo']);
      // Nothing to validate: the deep copy would cost as much as the parse.
      if (undo.isEmpty && redo.isEmpty) return score;
      // Replay both directions on a copy before exposing history to the editor.
      final copyData = jsonDecode(jsonEncode(data)) as Map<String, dynamic>;
      final copy = ScoreDocument._(copyData, ProjectIdentity(copyData, score.identity.toJson()));
      for (final batch in undo.reversed) {
        for (final e in batch.reversed) { e.revert(copy); }
      }
      for (final batch in [...undo, ...redo.reversed]) {
        for (final e in batch) { e.apply(copy); }
      }
      score._undo.addAll(undo); score._redo.addAll(redo);
      return score;
    } on TypeError { throw const FormatException('編集履歴の形式が不正です。');
    } on RangeError { throw const FormatException('編集履歴の位置が不正です。'); }
  }

  // ------------------------------------------------------------- reading

  Map<String, dynamic> measure(int staff, int m) => measures(staff)[m] as Map<String, dynamic>;
  Map<String, dynamic> event(int staff, int m, int e) => events(staff, m)[e] as Map<String, dynamic>;
  static BeatFraction _fraction(Object? v) => BeatFraction.parse(v);
  static String _text(BeatFraction f) => f.denominator == 1 ? '${f.numerator}' : '$f';
  static int _voice(Map e) => (e['voice'] as num?)?.toInt() ?? 0;

  /// Bar length in quarter beats from the time signature.
  BeatFraction barLength(int staff, int m) {
    final time = measure(staff, m)['time_sig'];
    if (time is List && time.length == 2 && time[0] is int && time[1] is int && time[0] > 0 && time[1] > 0) {
      return BeatFraction((time[0] as int) * 4, time[1] as int);
    }
    return BeatFraction.of(4);
  }

  /// The event following [e] in its voice inside the same bar (no gap).
  int? nextInVoice(int staff, int m, int e) {
    final current = event(staff, m, e);
    if (current['grace'] == true) return null;
    final end = _fraction(current['onset']) + _fraction(current['duration']);
    final list = events(staff, m);
    for (var i = 0; i < list.length; i++) {
      final other = list[i] as Map;
      if (i == e || other['grace'] == true || _voice(other) != _voice(current)) continue;
      if (_fraction(other['onset']) == end) return i;
    }
    return null;
  }

  /// The clef in effect in bar [m]: its own, the staff's or the part's usual one.
  String clefOf(int staff, int m) {
    final part = staves[staff] as Map;
    final own = '${measure(staff, m)['clef'] ?? ''}', common = '${part['clef'] ?? ''}';
    return own.isNotEmpty ? own : common.isNotEmpty ? common
      : RegExp('bass|バス|lh', caseSensitive: false).hasMatch('${part['voice_type']} ${part['name']} ${part['role']}') ? 'F' : 'G';
  }

  int fifthsOf(int staff, int m) => (measure(staff, m)['key_fifths'] as num?)?.toInt() ?? 0;

  /// Step of the bottom staff line in bar [m], from its clef.
  int bottomStep(int staff, int m) => clefBottom(clefOf(staff, m).substring(0, 1));

  /// The staff step a note is drawn on: the key's spelling, or the printed
  /// line for a black key that could be written on either neighbor.
  int noteStep(int staff, int m, int e, int pitch, int fifths) {
    final note = event(staff, m, e);
    final sounding = (note['pitches'] as List)[pitch] as int;
    final written = sounding + writtenOffset(staff, m, e);
    final spelled = spelledStep(note, sounding, written);
    if (spelled != null) return spelled;
    final head = headsInPitchOrder(note)?[pitch];
    final lines = StaffLines.of(measure(staff, m)['bounds']);
    if (head == null || lines == null) return stepOf(written, fifths);
    final x = (head['x'] as num?)?.toDouble() ?? _xOf(note) ?? lines.x0;
    return drawnStep(written, fifths, lines.stepAt((head['y'] as num).toDouble(), x, bottomStep(staff, m)));
  }

  /// Written minus sounding pitch for a staff's note heads: from a recognized
  /// head when one exists, otherwise from the octave shift of the bar (set
  /// where a new clef differs from the staff's) or of the staff.
  int writtenOffset(int staff, int m, [int? near]) {
    int? from(Map e) {
      final pitches = e['pitches'] as List;
      final heads = headsInPitchOrder(e);
      if (heads == null || pitches.isEmpty) return null;
      return (heads.first['pitch'] as int) - (pitches.first as int);
    }
    if (near != null) { final own = from(event(staff, m, near)); if (own != null) return own; }
    for (final e in events(staff, m)) { final o = from(e as Map); if (o != null) return o; }
    final shift = measure(staff, m)['octave_shift'] ?? (staves[staff] as Map)['octave_shift'];
    return shift is int ? -12 * shift : 0;
  }

  /// The event's note heads ordered like its `pitches` (by height on the
  /// page: the lowest head first), or null without one head per pitch.
  static List<Map<String, dynamic>>? headsInPitchOrder(Map event) {
    final place = event['place'];
    if (place is! Map || place['heads'] is! List) return null;
    final heads = (place['heads'] as List).whereType<Map<String, dynamic>>().where((h) => h['y'] is num && h['pitch'] is int).toList();
    if (heads.length != (event['pitches'] as List).length || heads.length != (place['heads'] as List).length) return null;
    return heads..sort((a, b) => (b['y'] as num).compareTo(a['y'] as num));
  }

  // ------------------------------------------------------------- editing

  /// [letter] (0 = C … 6 = B) spells the new pitch; without it the key does.
  void transpose(int staff, int measure, int event, int pitch, int delta, {int? letter}) {
    final note = events(staff, measure)[event] as Map;
    final pitches = note['pitches'] as List;
    final before = pitches[pitch] as int;
    final after = before + delta;
    if (after < 0 || after > 127) throw const FormatException('MIDI音高の範囲外です。');
    final targets = <({int measure, int event, int pitch})>[];
    if (note['tie_start'] == true || note['tie_stop'] == true) {
      final nodes = _tieNodes(staff, before);
      final selected = nodes.where((n) => n.measure == measure && n.event == event && n.pitch == pitch).toList();
      if (selected.length != 1) throw const FormatException('タイ接続を確認できません。');
      final pending = [selected.single], visited = <_TieNote>{};
      while (pending.isNotEmpty) {
        final current = pending.removeLast();
        if (!visited.add(current)) continue;
        for (final forward in [true, false]) {
          if (current.note[forward ? 'tie_start' : 'tie_stop'] != true) continue;
          final next = _tieMatch(nodes, current, forward);
          if (!identical(_tieMatch(nodes, next, !forward), current)) throw const FormatException('タイが複数の声部へ分岐しています。原譜を確認してください。');
          pending.add(next);
        }
      }
      for (final n in visited) { targets.add((measure: n.measure, event: n.event, pitch: n.pitch)); }
    } else { targets.add((measure: measure, event: event, pitch: pitch)); }
    int? spelling(int bar, int e) {
      if (letter == null) return null;
      final fifths = (this.measure(staff, bar)['key_fifths'] as num?)?.toInt() ?? 0;
      final written = after + writtenOffset(staff, bar, e);
      final s = spell(written, fifths);
      // A black key foreign to the key keeps its letter, or the printed line would pick one.
      final plain = s.alter == keyAlteration(s.letter, fifths) || s.alter == 0;
      return s.letter == letter && plain && spell(written, 0).letter == letter ? null : letter;
    }
    final edits = [for (final t in targets) _PitchChange(identity.partId(staff), identity.measureId(staff, t.measure),
      identity.noteId(staff, t.measure, t.event), identity.pitchId(staff, t.measure, t.event, t.pitch), before, after,
      spelledBefore: (this.event(staff, t.measure, t.event)['spelling'] as Map?)?['$before'] as int?,
      spelledAfter: spelling(t.measure, t.event))];
    if (before == after && edits.every((e) => e.spelledBefore == e.spelledAfter)) return;
    identity.checkRevision();
    // All validation finishes before changing any note in the transaction.
    for (final e in edits) { e.apply(this); }
    _push(edits);
  }

  /// Sets one pitch (and its tie chain) to [sounding].
  void setPitch(int staff, int measure, int event, int pitch, int sounding, {int? letter}) =>
    transpose(staff, measure, event, pitch, sounding - ((events(staff, measure)[event] as Map)['pitches'] as List)[pitch] as int,
      letter: letter);

  /// Turns a rest into a note. [head] places the new note head on the page
  /// (1920-wide page pixels) so the overlay can draw it.
  void restToNote(int staff, int m, int e, int sounding, {({double x, double y, int written})? head}) {
    final current = event(staff, m, e);
    if ((current['pitches'] as List).isNotEmpty) throw const FormatException('休符ではありません。');
    if (current['grace'] == true) throw const FormatException('小音符は音の高さだけ直せます。');
    _range(sounding);
    final next = _copy(current)..['pitches'] = [sounding]..remove('inferred_rest');
    final oldPlace = current['place'];
    final x = head?.x ?? (oldPlace is Map && oldPlace['x'] is num ? (oldPlace['x'] as num).toDouble() : null);
    if (head != null) {
      next['place'] = {'x': head.x, 'heads': [{'pitch': head.written, 'x': head.x, 'y': head.y, 'confidence': 0.0, 'snapped': false, 'manual': true}]};
    } else if (x != null) {
      next['place'] = {'x': x};
    } else { next.remove('place'); }
    _commit({(staff, m): _replacing(staff, m, {e: [_Snap(identity.noteId(staff, m, e), [identity.newId()], next)]})});
  }

  /// Turns a note into a rest of the same length. Ties to it are removed.
  void noteToRest(int staff, int m, int e) {
    final current = event(staff, m, e);
    if ((current['pitches'] as List).isEmpty) throw const FormatException('すでに休符です。');
    if (current['grace'] == true) throw const FormatException('小音符は休符にできません。');
    final next = _copy(current)..['pitches'] = []..remove('tie_start')..remove('tie_stop')..remove('spelling');
    final place = current['place'];
    if (place is Map && place['x'] is num) { next['place'] = {'x': place['x']}; } else { next.remove('place'); }
    final changes = <(int, int), Map<int, List<_Snap>>>{(staff, m): {e: [_Snap(identity.noteId(staff, m, e), [], next)]}};
    for (final forward in [true, false]) {
      if (current[forward ? 'tie_start' : 'tie_stop'] != true) continue;
      final partner = _tiePartner(staff, m, e, forward);
      if (partner == null) continue;
      final edited = _copy(event(staff, partner.$1, partner.$2))..remove(forward ? 'tie_stop' : 'tie_start');
      changes.putIfAbsent((staff, partner.$1), () => {})[partner.$2] = [_keep(staff, partner.$1, partner.$2, edited)];
    }
    _commit({for (final c in changes.entries) c.key: _replacing(staff, c.key.$2, c.value)});
  }

  /// Splits an event in two, the first lasting [first] (default: half).
  /// Both halves keep the pitches; the second is a new note.
  void split(int staff, int m, int e, {BeatFraction? first}) {
    final current = event(staff, m, e);
    if (current['grace'] == true) throw const FormatException('小音符は分けられません。');
    final onset = _fraction(current['onset']), duration = _fraction(current['duration']);
    final a = first ?? duration * BeatFraction(1, 2);
    if (a <= BeatFraction.zero || a >= duration) throw const FormatException('この長さには分けられません。');
    if ((duration - a).denominator > 64 || a.denominator > 64) throw const FormatException('これより短くは分けられません。');
    // The first half keeps how the event begins, the second how it ends.
    final head = _copy(current)..['duration'] = _text(a)..remove('tie_start');
    if (head['slur_stops'] != null) head['slur_stops'] = <String>[];
    final tail = _copy(current)..['onset'] = _text(onset + a)..['duration'] = _text(duration - a)..remove('tie_stop');
    if (tail['slur_starts'] != null) tail['slur_starts'] = <String>[];
    // The second half's position on the page lies between this event and the next.
    final x = _estimateX(staff, m, e, a / duration);
    final place = current['place'];
    if (x == null || place is! Map) {
      tail.remove('place');
    } else {
      tail['place'] = {'x': x, if (place['heads'] is List) 'heads': [
        for (final h in (place['heads'] as List).whereType<Map>()) {...h, 'x': x, 'confidence': 0.0, 'snapped': false, 'manual': true},
      ]};
    }
    final pitchIds = [for (final _ in current['pitches'] as List) identity.newId()];
    _commit({(staff, m): _replacing(staff, m, {e: [
      _keep(staff, m, e, head), _Snap(identity.newId(), pitchIds, tail),
    ]})});
  }

  /// Merges an event with the next one in its voice; the first one's pitches
  /// last for both.
  void mergeWithNext(int staff, int m, int e) {
    final n = nextInVoice(staff, m, e);
    if (n == null) throw const FormatException('同じ声部で続く音符がこの小節にありません。');
    final a = event(staff, m, e), b = event(staff, m, n);
    final merged = _copy(a)..['duration'] = _text(_fraction(a['duration']) + _fraction(b['duration']))..remove('tie_start');
    if (b['tie_start'] == true && (a['pitches'] as List).isNotEmpty) merged['tie_start'] = true;
    final stops = [...?(a['slur_stops'] as List?), ...?(b['slur_stops'] as List?)];
    if (stops.isNotEmpty) merged['slur_stops'] = stops;
    final changes = <(int, int), Map<int, List<_Snap>>>{(staff, m): {e: [_keep(staff, m, e, merged)], n: []}};
    // A tie that ended on the removed event now ends nowhere.
    if (a['tie_start'] == true && b['tie_stop'] != true) {
      final partner = _tiePartner(staff, m, e, true);
      if (partner != null && partner != (m, n)) {
        changes.putIfAbsent((staff, partner.$1), () => {})[partner.$2] =
          [_keep(staff, partner.$1, partner.$2, _copy(event(staff, partner.$1, partner.$2))..remove('tie_stop'))];
      }
    }
    if (b['tie_start'] == true && merged['tie_start'] != true) {
      final partner = _tiePartner(staff, m, n, true);
      if (partner != null) {
        changes.putIfAbsent((staff, partner.$1), () => {})[partner.$2] =
          [_keep(staff, partner.$1, partner.$2, _copy(event(staff, partner.$1, partner.$2))..remove('tie_stop'))];
      }
    }
    _commit({for (final c in changes.entries) c.key: _replacing(staff, c.key.$2, c.value)});
  }

  /// Adds a chord tone. [head] places it on the page like [restToNote].
  void addChordTone(int staff, int m, int e, int sounding, {({double x, double y, int written})? head}) {
    final current = event(staff, m, e);
    final pitches = current['pitches'] as List;
    if (pitches.isEmpty) return restToNote(staff, m, e, sounding, head: head);
    _range(sounding);
    if (pitches.contains(sounding)) throw const FormatException('その音はすでにあります。');
    final next = _copy(current);
    final ids = identity.pitchIds(staff, m, e);
    final heads = headsInPitchOrder(current);
    final place = next['place'];
    var index = pitches.length;
    if (heads != null && head != null && place is Map) {
      // Pitches stay index-aligned with heads ordered by height.
      index = heads.where((h) => (h['y'] as num) > head.y).length;
      (place['heads'] as List).add({'pitch': head.written, 'x': head.x, 'y': head.y, 'confidence': 0.0, 'snapped': false, 'manual': true});
    } else if (place is Map) {
      place.remove('heads');
    }
    (next['pitches'] as List).insert(index, sounding);
    ids.insert(index, identity.newId());
    _commit({(staff, m): _replacing(staff, m, {e: [_Snap(identity.noteId(staff, m, e), ids, next)]})});
  }

  /// Removes one chord tone (the last one becomes a rest).
  void removeChordTone(int staff, int m, int e, int pitch) {
    final current = event(staff, m, e);
    final pitches = current['pitches'] as List;
    if (pitches.length <= 1) return noteToRest(staff, m, e);
    final next = _copy(current);
    final heads = headsInPitchOrder(next);
    final place = next['place'];
    if (heads != null && place is Map) { (place['heads'] as List).remove(heads[pitch]); } else if (place is Map) { place.remove('heads'); }
    final gone = (next['pitches'] as List).removeAt(pitch) as int;
    _respell(next, gone, gone, null);
    final ids = identity.pitchIds(staff, m, e)..removeAt(pitch);
    _commit({(staff, m): _replacing(staff, m, {e: [_Snap(identity.noteId(staff, m, e), ids, next)]})});
  }

  // --------------------------------------------- length, ties and new notes

  /// Changes how long an event lasts. A shorter one leaves a rest behind; a
  /// longer one takes the time of the events that follow in its voice.
  void setDuration(int staff, int m, int e, BeatFraction newDuration) {
    final current = event(staff, m, e);
    if (current['grace'] == true) throw const FormatException('小音符の長さは変えられません。');
    if (newDuration <= BeatFraction.zero) throw const FormatException('音符の長さが不正です。');
    if (newDuration.denominator > 64) throw const FormatException('これより細かい長さにはできません。');
    final onset = _fraction(current['onset']), old = _fraction(current['duration']);
    if (newDuration == old) return;
    final oldEnd = onset + old, newEnd = onset + newDuration;
    if (newEnd > barLength(staff, m)) throw const FormatException('小節の終わりを超える長さにはできません。');
    final voice = _voice(current);
    final ties = _ties(staff, m);
    final bar = _snaps(staff, m);
    final own = bar[e];
    own.event['duration'] = _text(newDuration);

    if (newDuration < old) {
      final gap = old - newDuration;
      if (gap.denominator > 64) throw const FormatException('これより細かくは分けられません。');
      final x = _estimateX(staff, m, e, newDuration / old);
      final follow = bar.where((s) => !identical(s, own) && s.event['grace'] != true && _voice(s.event) == voice &&
        _fraction(s.event['onset']) == oldEnd).firstOrNull;
      if (follow != null && (follow.event['pitches'] as List).isEmpty) {
        follow.event['onset'] = _text(newEnd);
        follow.event['duration'] = _text(_fraction(follow.event['duration']) + gap);
        follow.event.remove('inferred_rest');
        if (x != null) follow.event['place'] = {'x': x};
      } else {
        bar.insert(e + 1, _Snap(identity.newId(), [], _rest(newEnd, gap, voice, x)));
      }
    } else {
      final lines = StaffLines.of(measure(staff, m)['bounds']);
      final absorbed = <_Snap>[];
      for (final s in [...bar]) {
        if (identical(s, own) || _voice(s.event) != voice) continue;
        final start = _fraction(s.event['onset']);
        if (start < oldEnd || start >= newEnd) continue;
        // An ornament now inside the longer note moves to what follows it.
        if (s.event['grace'] == true) { s.event['onset'] = _text(newEnd); continue; }
        final end = start + _fraction(s.event['duration']);
        if (end <= newEnd) {
          bar.remove(s);
          absorbed.add(s);
          continue;
        }
        final x = _xWithin(staff, m, s.event, (newEnd - start) / (end - start));
        s.event['onset'] = _text(newEnd);
        s.event['duration'] = _text(end - newEnd);
        s.event.remove('inferred_rest');
        final moved = x == null ? null : _movedPlace(s.event['place'], x, lines, lines);
        if (moved != null) s.event['place'] = moved;
      }
      // A phrase that began or ended on an absorbed note now does so here.
      final starts = <Object?>{...?(own.event['slur_starts'] as List?), for (final s in absorbed) ...?(s.event['slur_starts'] as List?)};
      final stops = <Object?>{...?(own.event['slur_stops'] as List?), for (final s in absorbed) ...?(s.event['slur_stops'] as List?)};
      final whole = starts.intersection(stops);
      if (starts.isNotEmpty) own.event['slur_starts'] = starts.difference(whole).toList();
      if (stops.isNotEmpty) own.event['slur_stops'] = stops.difference(whole).toList();
      // A held note tied through absorbed ones stays tied to what comes after
      // the last of them.
      final taken = {for (final s in absorbed) s.note};
      for (final first in [...ties.where((t) => t.from == own.note && taken.contains(t.to))]) {
        var at = first.to;
        final seen = <String>{};
        while (taken.contains(at) && seen.add(at)) {
          final next = ties.where((t) => t.from == at && t.pitch == first.pitch).firstOrNull;
          if (next == null) break;
          at = next.to;
        }
        if (!taken.contains(at)) ties.add((from: own.note, to: at, pitch: first.pitch));
      }
    }
    _commit(_repairTies(staff, m, bar, ties, mustStart: {own.note}));
  }

  /// Sets the accidental of a note without moving it to another line: [alter]
  /// 1 is ♯, 0 is ♮, -1 is ♭ and null follows the key signature.
  void setAccidental(int staff, int m, int e, int pitch, int? alter, int fifths) {
    final offset = writtenOffset(staff, m, e);
    final step = noteStep(staff, m, e, pitch, fifths);
    final natural = pitchAtStep(step, 0);
    setPitch(staff, m, e, pitch, natural + (alter ?? keyAlteration(step % 7, fifths)) - offset, letter: step % 7);
  }

  /// The event a tie from [e] would reach: the next one of its voice, also
  /// over the barline, sharing a pitch. Null when there is none.
  ({int measure, int event})? tieTarget(int staff, int m, int e) {
    final current = event(staff, m, e);
    if (current['grace'] == true) return null;
    final end = _fraction(current['onset']) + _fraction(current['duration']);
    final pitches = (current['pitches'] as List).toSet();
    int? find(int bar, BeatFraction onset) {
      final list = events(staff, bar);
      for (var i = 0; i < list.length; i++) {
        final other = list[i] as Map;
        if ((bar == m && i == e) || other['grace'] == true || _voice(other) != _voice(current)) continue;
        if (_fraction(other['onset']) == onset && (other['pitches'] as List).any(pitches.contains)) return i;
      }
      return null;
    }
    final here = find(m, end);
    if (here != null) return (measure: m, event: here);
    if (end != barLength(staff, m) || m + 1 >= measures(staff).length) return null;
    final there = find(m + 1, BeatFraction.zero);
    return there == null ? null : (measure: m + 1, event: there);
  }

  /// Ties a note to the next one of the same pitch, or removes that tie.
  void toggleTie(int staff, int m, int e) {
    final current = event(staff, m, e);
    if ((current['pitches'] as List).isEmpty) throw const FormatException('休符はタイでつなげません。');
    if (current['grace'] == true) throw const FormatException('小音符はタイでつなげません。');
    final target = tieTarget(staff, m, e);
    if (target == null) throw const FormatException('同じ高さで続く音符がありません。');
    final partner = event(staff, target.measure, target.event);
    final from = _copy(current), to = _copy(partner);
    if (current['tie_start'] == true && partner['tie_stop'] == true) {
      from.remove('tie_start'); to.remove('tie_stop');
    } else {
      from['tie_start'] = true; to['tie_stop'] = true;
    }
    final changes = <int, Map<int, List<_Snap>>>{m: {e: [_keep(staff, m, e, from)]}};
    changes.putIfAbsent(target.measure, () => {})[target.event] = [_keep(staff, target.measure, target.event, to)];
    _commit({for (final c in changes.entries) (staff, c.key): _replacing(staff, c.key, c.value)});
  }

  /// Adds a note at [beat] of a bar: a rest there becomes the note (lasting
  /// [duration] if it is longer), a note starting there gets a chord tone, and
  /// a note sounding through it is cut in two. Returns the event's index.
  int insertNoteAt(int staff, int m, BeatFraction beat, int sounding,
      {({double x, double y, int written})? head, BeatFraction? duration}) {
    _range(sounding);
    final length = barLength(staff, m);
    if (beat < BeatFraction.zero || beat >= length) throw const FormatException('小節の外には音符を足せません。');
    if (beat.denominator > 64) throw const FormatException('この位置には音符を足せません。');
    final list = events(staff, m);
    int? at;
    for (var i = 0; i < list.length; i++) {
      final ev = list[i] as Map;
      if (ev['grace'] == true) continue;
      final start = _fraction(ev['onset']);
      if (start <= beat && beat < start + _fraction(ev['duration']) && (at == null || _voice(ev) < _voice(list[at] as Map))) at = i;
    }
    Map<String, dynamic> placed(Map<String, dynamic> target, double? x) {
      target['pitches'] = [sounding];
      target.remove('inferred_rest');
      target.remove('spelling');
      if (head != null) {
        target['place'] = {'x': head.x, 'heads': [{'pitch': head.written, 'x': head.x, 'y': head.y, 'confidence': 0.0, 'snapped': false, 'manual': true}]};
      } else if (x != null) {
        target['place'] = {'x': x};
      } else {
        target.remove('place');
      }
      return target;
    }

    final bar = _snaps(staff, m);
    if (at == null) {
      // A gap in an underfull bar: the note lasts until the next one.
      var end = length;
      var index = bar.length;
      for (var i = 0; i < bar.length; i++) {
        final start = _fraction(bar[i].event['onset']);
        if (start <= beat) continue;
        index = math.min(index, i);
        if (bar[i].event['grace'] != true && _voice(bar[i].event) == 0) end = BeatFraction.min(end, start);
      }
      var lasting = end - beat;
      if (duration != null && duration > BeatFraction.zero) lasting = BeatFraction.min(duration, lasting);
      final id = identity.newId();
      bar.insert(index, _Snap(id, [identity.newId()], placed(_rest(beat, lasting, 0, null), null)));
      _commit({(staff, m): bar});
      return identity.whereIs(id)!.event;
    }

    final source = event(staff, m, at);
    final onset = _fraction(source['onset']), end = onset + _fraction(source['duration']);
    final isRest = (source['pitches'] as List).isEmpty;
    if (!isRest && onset == beat) {
      addChordTone(staff, m, at, sounding, head: head);
      return at;
    }
    final before = beat - onset;
    if (before.denominator > 64) throw const FormatException('この位置には音符を足せません。');
    var lasting = end - beat;
    final x = before == BeatFraction.zero ? _xOf(source) : _estimateX(staff, m, at, before / (end - onset));
    final ties = _ties(staff, m);
    final original = bar[at];
    final target = _copy(source)..['onset'] = _text(beat);
    var id = original.note;
    final pieces = <_Snap>[];
    if (before > BeatFraction.zero) {
      final first = _copy(source)..['duration'] = _text(before);
      if (!isRest) {
        first.remove('tie_start');
        if (first['slur_stops'] != null) first['slur_stops'] = <String>[];
      }
      pieces.add(_Snap(original.note, original.pitchIds, first));
      target.remove('tie_stop');
      if (target['slur_starts'] != null) target['slur_starts'] = <String>[];
      id = identity.newId();
      // Ties leaving the old note now leave the part that reaches its end.
      for (var i = 0; i < ties.length; i++) {
        if (ties[i].from == original.note) ties[i] = (from: id, to: ties[i].to, pitch: ties[i].pitch);
      }
    }
    final tail = isRest && duration != null && duration > BeatFraction.zero && duration < lasting ? lasting - duration : null;
    if (tail != null) lasting = duration!;
    target['duration'] = _text(lasting);
    pieces.add(_Snap(id, [identity.newId()], placed(target, x)));
    if (tail != null) {
      final rest = _copy(source)..['onset'] = _text(beat + lasting)..['duration'] = _text(tail);
      final after = _estimateX(staff, m, at, (before + lasting) / (end - onset));
      if (after == null) { rest.remove('place'); } else { rest['place'] = {'x': after}; }
      pieces.add(_Snap(identity.newId(), [], rest));
    }
    bar.replaceRange(at, at + 1, pieces);
    _commit(_repairTies(staff, m, bar, ties));
    return identity.whereIs(id)!.event;
  }

  // ------------------------------------------------------- splitting bars

  int get _barCount => staves.fold(0, (n, s) => math.max(n, (s['measures'] as List).length));

  /// Cuts bar [m] of every staff in two at [atBeat] (default: the middle).
  /// Notes sounding across the cut become two tied notes.
  void splitMeasure(int m, {BeatFraction? atBeat}) {
    if (m < 0 || m >= _barCount) throw const FormatException('小節がありません。');
    final reference = staves.indexWhere((s) => (s['measures'] as List).length > m);
    final full = barLength(reference, m);
    final at = atBeat ?? full * BeatFraction(1, 2);
    if (at <= BeatFraction.zero || at >= full || at.denominator > 64) throw const FormatException('この位置では小節を分けられません。');
    final cut = _cutFraction(m, at, full);
    final changes = <_StaffBars>[];
    for (var s = 0; s < staves.length; s++) {
      if (m >= measures(s).length) continue;
      final bar = measure(s, m);
      final own = barLength(s, m);
      final leftLength = at, rightLength = own > at ? own - at : full - at;
      final bounds = bar['bounds'];
      final lines = StaffLines.of(bounds);
      Map<String, dynamic>? leftBounds, rightBounds;
      double? middle, rightX0, rightX1;
      if (bounds is Map) {
        final x0 = (bounds['x0'] as num?)?.toDouble() ?? lines?.x0, x1 = (bounds['x1'] as num?)?.toDouble() ?? lines?.x1;
        if (x0 != null && x1 != null) {
          middle = x0 + (x1 - x0) * cut;
          rightX0 = middle; rightX1 = x1;
          final cutLines = lines == null ? null : [for (var i = 0; i < 5; i++) lines.line(i, middle)];
          leftBounds = {..._copy(bounds), 'x0': x0, 'x1': middle, 'snapped1': false, 'confidence1': 0.0,
            if (cutLines != null) 'lines0': [for (var i = 0; i < 5; i++) lines!.line(i, x0)], if (cutLines != null) 'lines1': cutLines};
          rightBounds = {..._copy(bounds), 'x0': middle, 'x1': x1, 'snapped0': false, 'confidence0': 0.0,
            if (cutLines != null) 'lines0': cutLines, if (cutLines != null) 'lines1': [for (var i = 0; i < 5; i++) lines!.line(i, x1)]};
        }
      }

      final left = <_Snap>[], right = <_Snap>[];
      for (var e = 0; e < events(s, m).length; e++) {
        final source = event(s, m, e);
        final onset = _fraction(source['onset']), end = onset + _fraction(source['duration']);
        if (onset >= at) {
          right.add(_keep(s, m, e, _copy(source)..['onset'] = _text(onset - at)));
          continue;
        }
        if (source['grace'] == true || end <= at) {
          left.add(_keep(s, m, e, _copy(source)));
          continue;
        }
        final sounds = (source['pitches'] as List).isNotEmpty;
        final head = _copy(source)..['duration'] = _text(at - onset);
        final tail = _copy(source)..['onset'] = '0'..['duration'] = _text(end - at);
        head.remove('tie_start'); tail.remove('tie_stop');
        if (sounds) { head['tie_start'] = true; tail['tie_stop'] = true; }
        if (head['slur_stops'] != null) head['slur_stops'] = <String>[];
        if (tail['slur_starts'] != null) tail['slur_starts'] = <String>[];
        double? x;
        if (middle != null) {
          final half = lines?.half(middle) ?? 0;
          x = middle + math.min((rightX1! - rightX0!) * 0.15, half > 0 ? half * 4 : double.infinity);
        }
        final moved = x == null ? null : _movedPlace(source['place'], x, lines, lines);
        if (moved == null) { tail.remove('place'); } else { tail['place'] = moved; }
        left.add(_keep(s, m, e, head));
        right.add(_Snap(identity.newId(), [for (final _ in source['pitches'] as List) identity.newId()], tail));
      }
      for (final (half, length, box) in [(left, leftLength, leftBounds), (right, rightLength, rightBounds)]) {
        if (half.any((v) => v.event['grace'] != true)) continue;
        half.add(_Snap(identity.newId(), [], _rest(BeatFraction.zero, length, 0,
          box == null ? null : ((box['x0'] as num) + (box['x1'] as num)) / 2)));
      }

      final den = bar['time_sig'] is List ? (bar['time_sig'] as List).last as int? : null;
      final number = bar['number'];
      final first = _barSnap(identity.measureId(s, m), bar, left, _timeSigFor(leftLength, den), leftBounds);
      first.measure['repeat_end'] = 0;
      if (!bar.containsKey('repeat_end')) first.measure.remove('repeat_end');
      final second = _barSnap(identity.newId(), bar, right, _timeSigFor(rightLength, den), rightBounds);
      if (bar.containsKey('repeat_start')) second.measure['repeat_start'] = false;
      if (bar.containsKey('warnings')) second.measure['warnings'] = <String>[];
      if (bar.containsKey('navigation')) second.measure['navigation'] = <dynamic>[];
      if (number is int) second.measure['number'] = number + 1;
      changes.add(_StaffBars(identity.partId(s), [_snapOfBar(s, m)], [first, second]));
    }
    // Bars are counted from 1 in the layout and in a manual play order.
    final k = m + 1;
    _restructure(m, changes, (first) => first > k ? first + 1 : first, (last) => last >= k ? last + 1 : last);
  }

  /// How long bar [m] is across every staff: its meter, or longer where its
  /// notes run past it.
  BeatFraction _barExtent(int m) {
    var length = BeatFraction.zero;
    for (var s = 0; s < staves.length; s++) {
      if (m >= measures(s).length) continue;
      length = BeatFraction.max(length, barLength(s, m));
      for (final e in events(s, m)) {
        if (e['grace'] != true) length = BeatFraction.max(length, _fraction(e['onset']) + _fraction(e['duration']));
      }
    }
    return length;
  }

  /// Joins bar [m] and the next one on every staff, for a barline that is not
  /// really there.
  void mergeMeasureWithNext(int m) {
    if (m < 0 || m + 1 >= _barCount) throw const FormatException('次の小節がありません。');
    final offset = _barExtent(m), total = offset + _barExtent(m + 1);
    final changes = <_StaffBars>[];
    for (var s = 0; s < staves.length; s++) {
      if (m >= measures(s).length) continue;
      final a = measure(s, m);
      final b = m + 1 < measures(s).length ? measure(s, m + 1) : null;
      final sameSystem = b != null && a['page'] == b['page'] && a['system'] == b['system'];
      final from = StaffLines.of(b?['bounds']), to = StaffLines.of(a['bounds']);
      Map<String, dynamic>? bounds;
      if (a['bounds'] is Map) {
        bounds = _copy(a['bounds'] as Map);
        final other = b?['bounds'];
        if (sameSystem && other is Map) {
          for (final key in ['x1', 'lines1', 'snapped1', 'confidence1']) {
            if (other[key] != null) bounds[key] = jsonDecode(jsonEncode(other[key]));
          }
        }
      }
      final joined = [for (var e = 0; e < events(s, m).length; e++) _keep(s, m, e, _copy(event(s, m, e)))];
      if (b == null) {
        joined.add(_Snap(identity.newId(), [], _rest(offset, total - offset, 0, null)));
      } else {
        for (var e = 0; e < events(s, m + 1).length; e++) {
          final moved = _copy(event(s, m + 1, e));
          final onset = _fraction(moved['onset']) + offset;
          moved['onset'] = _text(onset);
          // A note from another line of the page moves into the first bar's place.
          if (!sameSystem && moved['place'] != null) {
            final x = to == null ? null : to.x0 + (to.x1 - to.x0) * onset.numerator / onset.denominator * total.denominator / total.numerator;
            final place = x == null ? null : _movedPlace(moved['place'], x, from, to);
            if (place == null) { moved.remove('place'); } else { moved['place'] = place; }
          }
          joined.add(_keep(s, m + 1, e, moved));
        }
      }
      _checkVoices([for (final v in joined) v.event]);
      final times = [a['time_sig'], b?['time_sig']];
      final shared = times.every((t) => t is List && t.length == 2) && (times[0] as List)[1] == (times[1] as List)[1]
        ? (times[0] as List)[1] as int : null;
      final merged = _barSnap(identity.measureId(s, m), a, joined, _timeSigFor(total, shared), bounds);
      if (b != null) {
        if (a['repeat_start'] == true || b['repeat_start'] == true) merged.measure['repeat_start'] = true;
        final end = math.max((a['repeat_end'] as num?)?.toInt() ?? 0, (b['repeat_end'] as num?)?.toInt() ?? 0);
        if (end > 0) merged.measure['repeat_end'] = end;
        for (final key in ['ending_numbers', 'navigation', 'warnings']) {
          final values = <dynamic>{...?(a[key] as List?), ...?(b[key] as List?)}.toList();
          if (values.isNotEmpty) merged.measure[key] = values;
        }
      }
      changes.add(_StaffBars(identity.partId(s), [_snapOfBar(s, m), if (b != null) _snapOfBar(s, m + 1)], [merged]));
    }
    final k = m + 1;
    // A page line that began with the removed bar keeps its first number.
    _restructure(m, changes, (first) => first > k + 1 ? first - 1 : first, (last) => last >= k + 1 ? last - 1 : last,
      ordered: (bar) => bar > k ? bar - 1 : bar);
  }

  /// Notes of one voice must not sound over each other; MusicXML cannot hold that.
  static void _checkVoices(List<Map> events) {
    final sorted = [for (final e in events) if (e['grace'] != true) e]
      ..sort((a, b) => _fraction(a['onset']).compareTo(_fraction(b['onset'])));
    final busy = <int, BeatFraction>{};
    for (final e in sorted) {
      final start = _fraction(e['onset']), end = busy[_voice(e)];
      if (end != null && start < end) throw const FormatException('同じ声部の音符が重なっているため、小節をつなげません。');
      busy[_voice(e)] = start + _fraction(e['duration']);
    }
  }

  /// Where on the printed bar the cut falls, 0..1: by the beat, moved between
  /// the notes on both sides when that would run through one.
  double _cutFraction(int m, BeatFraction at, BeatFraction full) {
    var cut = at.numerator * full.denominator / (at.denominator * full.numerator);
    double? before, after;
    for (var s = 0; s < staves.length; s++) {
      if (m >= measures(s).length) continue;
      final lines = StaffLines.of(measure(s, m)['bounds']);
      if (lines == null) continue;
      for (final e in events(s, m)) {
        final x = _xOf(e as Map);
        if (x == null || e['grace'] == true) continue;
        final f = (x - lines.x0) / (lines.x1 - lines.x0);
        if (_fraction(e['onset']) < at) {
          before = before == null ? f : math.max(before, f);
        } else {
          after = after == null ? f : math.min(after, f);
        }
      }
    }
    if (before != null && after != null && before < after && (cut <= before || cut >= after)) cut = (before + after) / 2;
    return cut;
  }

  _BarSnap _snapOfBar(int s, int m) => _BarSnap(identity.measureId(s, m), _copy(measure(s, m)),
    [for (var e = 0; e < events(s, m).length; e++) identity.noteId(s, m, e)],
    [for (var e = 0; e < events(s, m).length; e++) identity.pitchIds(s, m, e)]);

  _BarSnap _barSnap(String id, Map source, List<_Snap> events, List<int> timeSig, Map<String, dynamic>? bounds) {
    final bar = _copy(source)..['events'] = [for (final v in events) v.event]..['time_sig'] = timeSig;
    if (bounds != null) bar['bounds'] = bounds;
    return _BarSnap(id, bar, [for (final v in events) v.note], [for (final v in events) v.pitchIds]);
  }

  /// `[beats, unit]` of a bar lasting [length] quarter beats.
  static List<int> _timeSigFor(BeatFraction length, [int? preferred]) {
    for (final unit in [if (preferred != null) preferred, 4, 8, 2, 16, 32, 64]) {
      if (unit > 0 && length.numerator * unit % (length.denominator * 4) == 0) {
        final beats = length.numerator * unit ~/ (length.denominator * 4);
        if (beats > 0) return [beats, unit];
      }
    }
    throw const FormatException('この位置では小節を分けられません。');
  }

  /// [first] and [last] move the ends of the page layout's bar ranges; a
  /// manual play order moves with [ordered], or like the layout without it.
  void _restructure(int m, List<_StaffBars> changes, int Function(int) first, int Function(int) last,
      {int Function(int)? ordered}) {
    identity.checkRevision();
    for (final change in changes) {
      for (final bar in change.after) {
        (bar.measure['events'] as List).forEach(_checkEvent);
      }
    }
    final layout = <List<int>>[];
    // Lines of the page left without any bar.
    final emptied = <List<Object>>[];
    final meta = data['meta'];
    final pages = meta is Map && meta['layout'] is Map ? (meta['layout'] as Map)['pages'] : null;
    if (pages is List) {
      for (var p = 0; p < pages.length; p++) {
        final systems = pages[p] is Map ? pages[p]['systems'] : null;
        if (systems is! List) continue;
        for (var i = 0; i < systems.length; i++) {
          final system = systems[i];
          if (system is! Map || system['first_measure'] is! int || system['last_measure'] is! int) continue;
          final a = system['first_measure'] as int, b = system['last_measure'] as int;
          if (a <= b && last(b) < first(a)) {
            emptied.add([p, i, _copy(system)]);
          } else if (first(a) != a || last(b) != b) {
            layout.add([p, i, a, b, first(a), last(b)]);
          }
        }
      }
    }
    List<dynamic>? orderBefore, orderAfter;
    final order = meta is Map ? meta['repeat_override'] : null;
    if (order is List) {
      final start = ordered ?? first, end = ordered ?? last;
      Map<String, dynamic> shift(Map region) => {...region,
        if (region['start'] is int) 'start': start(region['start'] as int),
        if (region['end'] is int) 'end': end(region['end'] as int),
        if (region['endings'] is List) 'endings': [for (final e in region['endings'] as List) e is Map ? shift(e) : e],
      };
      orderBefore = jsonDecode(jsonEncode(order)) as List;
      orderAfter = [for (final r in orderBefore) r is Map ? shift(r) : r];
    }
    final edit = _MeasureStructureEdit(m, changes, layout, emptied, orderBefore, orderAfter);
    edit.apply(this);
    _push([edit]);
  }

  /// Sets whether repeats are played and, with [regions], a manual play order.
  void setRepeats(bool enabled, List<Map<String, dynamic>>? regions) {
    final before = _RepeatSettingsEdit.capture(this);
    final after = <String, dynamic>{'repeats_enabled': enabled,
      if (regions != null) 'repeat_override': jsonDecode(jsonEncode(regions))};
    if (_same(before, after)) return;
    identity.checkRevision();
    final edit = _RepeatSettingsEdit(before, after);
    edit.apply(this);
    _push([edit]);
  }

  // ------------------------------------------------- clefs and key signatures

  static const clefs = ['G', 'G8vb', 'G8va', 'F', 'C'];

  /// Reads bars [fromMeasure] to [toMeasure] of a staff in another clef: every
  /// note stays on its line or space and keeps its accidental, and its pitch
  /// follows. Heads stay where they are on the page.
  void setClefRange(int staff, int fromMeasure, int toMeasure, String newClef) {
    if (!clefs.contains(newClef)) throw const FormatException('音部記号が不正です。');
    if (staff < 0 || staff >= staves.length) throw const FormatException('パートがありません。');
    _checkBars(fromMeasure, toMeasure, measures(staff).length);
    _renotate([staff], fromMeasure, toMeasure, clef: newClef);
  }

  /// Reads bars [fromMeasure] to [toMeasure] of every staff (or only [staff])
  /// in another key: notes without an accidental follow it on their line, notes
  /// with one keep their pitch.
  void setKeySignatureRange(int fromMeasure, int toMeasure, int newFifths, {int? staff}) {
    if (newFifths < -7 || newFifths > 7) throw const FormatException('調号が不正です。');
    if (staff != null && (staff < 0 || staff >= staves.length)) throw const FormatException('パートがありません。');
    _checkBars(fromMeasure, toMeasure, staff == null ? _barCount : measures(staff).length);
    _renotate([if (staff != null) staff else for (var s = 0; s < staves.length; s++) s], fromMeasure, toMeasure, fifths: newFifths);
  }

  static void _checkBars(int from, int to, int count) {
    if (from < 0 || from > to || to >= count) throw const FormatException('小節の範囲が不正です。');
  }

  void _renotate(List<int> targets, int from, int to, {String? clef, int? fifths}) {
    // Everything is worked out before anything changes: notes without heads
    // take their octave from their neighbours.
    final edit = _NotationEdit([for (final s in targets) _renotated(s, from, to, clef, fifths)]
      .where((s) => !s.isEmpty).toList());
    if (edit.staves.isEmpty) return;
    identity.checkRevision();
    edit.apply(this);
    _push([edit]);
  }

  _StaffNotation _renotated(int staff, int from, int to, String? clef, int? fifths) {
    final part = staves[staff] as Map;
    final last = math.min(to, measures(staff).length - 1);
    final shift = clef == null ? 0 : clef.contains('8vb') ? -1 : clef.contains('8va') ? 1 : 0;
    final partBefore = _Fields.of(part, _StaffNotation.partKeys), partAfter = {...partBefore};
    if (clef != null && from == 0 && last == measures(staff).length - 1) {
      partAfter['clef'] = clef;
      if (shift != 0 || part.containsKey('octave_shift')) partAfter['octave_shift'] = shift;
    }
    final bars = <_Fields>[];
    // Note ID -> its fields as they will be.
    final notes = <String, Map<String, dynamic>>{};
    for (var m = from; m <= last; m++) {
      final bar = measure(staff, m);
      final before = _Fields.of(bar, _StaffNotation.barKeys), after = {...before};
      if (clef != null) {
        after['clef'] = clef;
        if (shift == (partAfter['octave_shift'] ?? 0)) { after.remove('octave_shift'); } else { after['octave_shift'] = shift; }
      }
      if (fifths != null) after['key_fifths'] = fifths;
      bars.add(_Fields(identity.measureId(staff, m), before, after));

      final oldFifths = fifthsOf(staff, m), newFifths = fifths ?? oldFifths;
      final oldBottom = bottomStep(staff, m), newBottom = clef == null ? oldBottom : clefBottom(clef.substring(0, 1));
      final lines = StaffLines.of(bar['bounds']);
      for (var e = 0; e < events(staff, m).length; e++) {
        final note = event(staff, m, e);
        final pitches = note['pitches'] as List;
        if (pitches.isEmpty) continue;
        final offset = writtenOffset(staff, m, e), newOffset = clef == null ? offset : -12 * shift;
        final heads = headsInPitchOrder(note);
        final next = _StaffNotation.noteFields(note);
        final sounding = <int>[], spelling = <String, dynamic>{};
        for (var p = 0; p < pitches.length; p++) {
          final step = noteStep(staff, m, e, p, oldFifths), newStep = newBottom + step - oldBottom;
          final alter = (pitches[p] as int) + offset - pitchAtStep(step, 0);
          final written = alter == keyAlteration(step % 7, oldFifths) ? pitchAtStep(newStep, newFifths) : pitchAtStep(newStep, 0) + alter;
          final value = (written - newOffset).clamp(0, 127);
          sounding.add(value);
          var chosen = spell(written, newFifths).letter != newStep % 7;
          if (heads != null) {
            final head = heads[p];
            final at = ((note['place'] as Map)['heads'] as List).indexWhere((h) => identical(h, head));
            (next['heads'] as List)[at] = written;
            // A head an earlier edit left on another line must not decide the letter.
            if (lines != null) {
              final x = (head['x'] as num?)?.toDouble() ?? _xOf(note) ?? lines.x0;
              final printed = lines.stepAt((head['y'] as num).toDouble(), x, newBottom);
              chosen = chosen || drawnStep(written, newFifths, printed) != newStep;
            }
          }
          if (chosen) spelling['$value'] = newStep % 7;
        }
        next['pitches'] = sounding;
        if (spelling.isEmpty) { next.remove('spelling'); } else { next['spelling'] = spelling; }
        notes[identity.noteId(staff, m, e)] = next;
      }
    }

    // Ties that no longer join equal pitches are removed on both sides.
    final kept = {'tie_start': <String>{}, 'tie_stop': <String>{}}, lost = {'tie_start': <String>{}, 'tie_stop': <String>{}};
    for (final (a, b) in _tiePairs(staff, from, last)) {
      final start = identity.noteId(staff, a.measure, a.event), stop = identity.noteId(staff, b.measure, b.event);
      int pitch(String id, _TieNote n) => ((notes[id] ?? n.note)['pitches'] as List)[n.pitch] as int;
      final into = pitch(start, a) == pitch(stop, b) ? kept : lost;
      into['tie_start']!.add(start);
      into['tie_stop']!.add(stop);
    }
    Map<String, dynamic> fieldsNow(String id) {
      final at = identity.whereIs(id)!;
      return _StaffNotation.noteFields(event(staff, at.measure, at.event));
    }
    for (final flag in lost.keys) {
      for (final id in lost[flag]!.difference(kept[flag]!)) { (notes[id] ??= fieldsNow(id)).remove(flag); }
    }
    return _StaffNotation(_Fields(identity.partId(staff), partBefore, partAfter), bars.where((b) => b.changed).toList(),
      [for (final n in notes.entries) _Fields(n.key, fieldsNow(n.key), n.value)].where((n) => n.changed).toList());
  }

  void undo() {
    if (_undo.isEmpty) return;
    identity.checkRevision();
    final batch = _undo.last;
    for (final e in batch.reversed) { e.revert(this); }
    _undo.removeLast(); _redo.add(batch); identity.advanceRevision();
  }

  void redo() {
    if (_redo.isEmpty) return;
    identity.checkRevision();
    final batch = _redo.last;
    for (final e in batch) { e.apply(this); }
    _redo.removeLast(); _undo.add(batch); identity.advanceRevision();
  }

  // ------------------------------------------------------------ internals

  /// Moves a chosen spelling from pitch [from] to [to] ([letter] null: the key's).
  static void _respell(Map event, int from, int to, int? letter) {
    final pitches = event['pitches'] as List;
    final old = event['spelling'];
    final spelling = <String, dynamic>{if (old is Map) ...old.cast<String, dynamic>()};
    if (!pitches.contains(from)) spelling.remove('$from');
    if (letter != null) {
      spelling['$to'] = letter;
    } else if (pitches.where((p) => p == to).length == 1) {
      spelling.remove('$to');
    }
    if (spelling.isEmpty) { event.remove('spelling'); } else { event['spelling'] = spelling; }
  }

  void _push(List<_Edit> edits) { _undo.add(edits); _redo.clear(); identity.advanceRevision(); }
  static void _range(int pitch) { if (pitch < 0 || pitch > 127) throw const FormatException('MIDI音高の範囲外です。'); }
  static Map<String, dynamic> _copy(Map event) => (jsonDecode(jsonEncode(event)) as Map).cast<String, dynamic>();
  _Snap _keep(int staff, int m, int e, Map<String, dynamic> event) =>
    _Snap(identity.noteId(staff, m, e), identity.pitchIds(staff, m, e), event);

  /// Copies of a bar's events with their IDs, to edit and commit.
  List<_Snap> _snaps(int staff, int m) => [
    for (var i = 0; i < events(staff, m).length; i++) _keep(staff, m, i, _copy(event(staff, m, i))),
  ];

  static Map<String, dynamic> _rest(BeatFraction onset, BeatFraction duration, int voice, double? x) => {
    'onset': _text(onset), 'duration': _text(duration), 'pitches': [], 'voice': voice,
    'slur_starts': <String>[], 'slur_stops': <String>[], if (x != null) 'place': {'x': x},
  };

  static double? _xOf(Map? ev) => ev?['place'] is Map && ev!['place']['x'] is num ? (ev['place']['x'] as num).toDouble() : null;

  /// Page x at [fraction] of an event, toward the next one in its voice.
  double? _xWithin(int staff, int m, Map ev, BeatFraction fraction) {
    final index = events(staff, m).indexWhere((other) =>
      other['grace'] != true && _voice(other as Map) == _voice(ev) && _fraction(other['onset']) == _fraction(ev['onset']));
    return index < 0 ? _xOf(ev) : _estimateX(staff, m, index, fraction);
  }

  /// [place] moved to [x], its heads kept at their height on the staff. They
  /// count as placed by hand. Null without a place.
  static Map<String, dynamic>? _movedPlace(Object? place, double x, StaffLines? from, StaffLines? to) {
    if (place is! Map) return null;
    final was = (place['x'] as num?)?.toDouble() ?? x;
    return {...place.cast<String, dynamic>(), 'x': x, if (place['heads'] is List) 'heads': [
      for (final h in (place['heads'] as List).whereType<Map>()) () {
        final oldX = (h['x'] as num?)?.toDouble() ?? was;
        final newX = x + oldX - was;
        var y = (h['y'] as num?)?.toDouble();
        if (y != null && from != null && to != null) {
          y = to.line(2, newX) + (y - from.line(2, oldX)) * to.half(newX) / from.half(oldX);
        }
        return <String, dynamic>{...h.cast<String, dynamic>(), 'x': newX, if (y != null) 'y': y, 'confidence': 0.0, 'snapped': false, 'manual': true};
      }(),
    ]};
  }

  /// Ties that start or end in bar [m], one entry per tied pitch.
  List<({String from, String to, int pitch})> _ties(int staff, int m) => [
    for (final (a, b) in _tiePairs(staff, m, m)) (from: identity.noteId(staff, a.measure, a.event),
      to: identity.noteId(staff, b.measure, b.event), pitch: (a.note['pitches'] as List)[a.pitch] as int),
  ];

  /// The tied pitches that start or end in bars [first] to [last].
  List<(_TieNote, _TieNote)> _tiePairs(int staff, int first, int last) {
    final nodes = _tieNodes(staff, null);
    final ties = <(_TieNote, _TieNote)>[];
    bool inside(_TieNote n) => n.measure >= first && n.measure <= last;
    int pitchOf(_TieNote n) => (n.note['pitches'] as List)[n.pitch] as int;
    for (final a in nodes) {
      if (a.note['tie_start'] != true) continue;
      var next = [for (final b in nodes) if (!identical(a, b) && b.note['tie_stop'] == true && b.start == a.end && pitchOf(b) == pitchOf(a)) b];
      final sameVoice = next.where((b) => _voice(b.note) == _voice(a.note)).toList();
      if (sameVoice.isNotEmpty) next = sameVoice;
      for (final b in next) {
        if (inside(a) || inside(b)) ties.add((a, b));
      }
    }
    return ties;
  }

  /// Bar [m] becomes [bar]; ties from [ties] that no longer connect are
  /// removed on both sides. [mustStart] also lose a tie that led nowhere.
  Map<(int, int), List<_Snap>> _repairTies(int staff, int m, List<_Snap> bar,
      List<({String from, String to, int pitch})> ties, {Set<String> mustStart = const {}}) {
    var base = BeatFraction.zero;
    for (var i = 0; i < m; i++) { base = base + barLength(staff, i); }
    final inBar = {for (final s in bar) s.note: s};
    final removed = {for (var e = 0; e < events(staff, m).length; e++) identity.noteId(staff, m, e)}..removeAll(inBar.keys);

    ({BeatFraction start, BeatFraction end, List pitches})? where(String id) {
      var map = inBar[id]?.event;
      var start = base;
      if (map == null) {
        if (removed.contains(id)) return null;
        final at = identity.whereIs(id);
        if (at == null || at.staff != staff) return null;
        map = event(staff, at.measure, at.event);
        start = BeatFraction.zero;
        for (var i = 0; i < at.measure; i++) { start = start + barLength(staff, i); }
      }
      start = start + _fraction(map['onset']);
      return (start: start, end: start + _fraction(map['duration']), pitches: map['pitches'] as List);
    }

    final keptFrom = <String>{}, keptTo = <String>{}, lostFrom = <String>{...mustStart}, lostTo = <String>{};
    for (final t in ties) {
      final a = where(t.from), b = where(t.to);
      if (a != null && b != null && a.end == b.start && a.pitches.contains(t.pitch) && b.pitches.contains(t.pitch)) {
        keptFrom.add(t.from); keptTo.add(t.to);
      } else {
        lostFrom.add(t.from); lostTo.add(t.to);
      }
    }
    final changes = <int, Map<int, List<_Snap>>>{};
    void drop(Set<String> ids, String flag) {
      for (final id in ids) {
        final own = inBar[id];
        if (own != null) { own.event.remove(flag); continue; }
        if (removed.contains(id)) continue;
        final at = identity.whereIs(id);
        if (at == null || at.staff != staff || at.measure == m) continue;
        final bars = changes.putIfAbsent(at.measure, () => {});
        final snap = bars[at.event]?.single ?? _keep(staff, at.measure, at.event, _copy(event(staff, at.measure, at.event)));
        snap.event.remove(flag);
        bars[at.event] = [snap];
      }
    }
    drop(lostFrom.difference(keptFrom), 'tie_start');
    drop(lostTo.difference(keptTo), 'tie_stop');
    return {
      (staff, m): bar,
      for (final c in changes.entries) (staff, c.key): _replacing(staff, c.key, c.value),
    };
  }

  /// The bar's events after replacing some of them (index -> replacements).
  List<_Snap> _replacing(int staff, int m, Map<int, List<_Snap>> replace) => [
    for (var i = 0; i < events(staff, m).length; i++)
      ...replace[i] ?? [_keep(staff, m, i, _copy(event(staff, m, i)))],
  ];

  void _commit(Map<(int, int), List<_Snap>> bars) {
    identity.checkRevision();
    final edits = <_Edit>[];
    for (final entry in bars.entries) {
      final (staff, m) = entry.key;
      for (final s in entry.value) { _checkEvent(s.event); }
      final before = [for (var i = 0; i < events(staff, m).length; i++) _keep(staff, m, i, _copy(event(staff, m, i)))];
      edits.add(_BarReplace(identity.partId(staff), identity.measureId(staff, m), before, entry.value));
    }
    for (final e in edits) { e.apply(this); }
    _push(edits);
  }

  /// Interpolated page x at [fraction] of event [e], toward the next event in
  /// its voice (or the end of the bar).
  double? _estimateX(int staff, int m, int e, BeatFraction fraction) {
    double? x(Map? ev) => ev?['place'] is Map && ev!['place']['x'] is num ? (ev['place']['x'] as num).toDouble() : null;
    final start = x(event(staff, m, e));
    if (start == null) return null;
    final n = nextInVoice(staff, m, e);
    final bounds = measure(staff, m)['bounds'];
    final end = n != null ? x(event(staff, m, n)) : bounds is Map && bounds['x1'] is num ? (bounds['x1'] as num).toDouble() - 12 : null;
    if (end == null || end <= start) return start + 24;
    return start + (end - start) * fraction.numerator / fraction.denominator;
  }

  List<_TieNote> _tieNodes(int staff, int? pitch) {
    final nodes = <_TieNote>[];
    var base = BeatFraction.zero;
    for (var m = 0; m < measures(staff).length; m++) {
      for (var e = 0; e < events(staff, m).length; e++) {
        final item = events(staff, m)[e] as Map;
        if (item['grace'] == true) continue;
        final start = base + _fraction(item['onset']);
        final end = start + _fraction(item['duration']);
        if (end.compareTo(start) <= 0) continue;
        final pitches = item['pitches'] as List;
        for (var p = 0; p < pitches.length; p++) {
          if (pitch == null || pitches[p] == pitch) nodes.add(_TieNote(m, e, p, item, start, end));
        }
      }
      base = base + barLength(staff, m);
    }
    return nodes;
  }

  static _TieNote _tieMatch(List<_TieNote> nodes, _TieNote current, bool forward) {
    var candidates = nodes.where((n) => !identical(n, current) &&
      n.note[forward ? 'tie_stop' : 'tie_start'] == true &&
      (forward ? n.start == current.end : n.end == current.start)).toList();
    final sameVoice = candidates.where((n) => _voice(n.note) == _voice(current.note)).toList();
    if (sameVoice.isNotEmpty) candidates = sameVoice;
    if (candidates.length != 1) throw const FormatException('タイの接続先が曖昧です。原譜を確認してください。');
    return candidates.single;
  }

  /// The event a tie from (or to) [e] connects to, if it can be found.
  (int, int)? _tiePartner(int staff, int m, int e, bool forward) {
    final nodes = _tieNodes(staff, null);
    final own = nodes.where((n) => n.measure == m && n.event == e).toList();
    for (final node in own) {
      try {
        final pitch = (node.note['pitches'] as List)[node.pitch];
        final partner = _tieMatch(nodes.where((n) => (n.note['pitches'] as List)[n.pitch] == pitch).toList(), node, forward);
        return (partner.measure, partner.event);
      } on FormatException { continue; }
    }
    return null;
  }

  /// A deliberately limited single-measure preview. Grace and tied notes are
  /// rejected because their performed timing requires the full playback engine.
  List<Map<String, int>> preview(int staff, int measure) {
    final tempo = (data['tempo_bpm'] as num?)?.toDouble() ?? 80;
    if (!tempo.isFinite || tempo <= 0 || tempo > 400) throw const FormatException('テンポが不正です。');
    final result = <Map<String, int>>[];
    for (final dynamic e in events(staff, measure)) {
      final pitches = e['pitches'] as List;
      if (pitches.isEmpty) continue;
      if (e['grace'] == true || e['tie_start'] == true || e['tie_stop'] == true) {
        throw const FormatException('この小節にはタイまたは小音符があるため、試聴に対応していません。');
      }
      final start = (beat(e['onset']) * 60000 / tempo).round();
      final duration = (beat(e['duration']) * 60000 / tempo).round();
      if (start < 0 || duration <= 0 || start + duration > 120000) throw const FormatException('試聴できない音符の長さです。');
      for (final p in pitches) { result.add({'pitch': p as int, 'start': start, 'duration': duration}); }
    }
    if (result.length > 1024) throw const FormatException('音符が多すぎます。');
    return result;
  }

  /// Plays one staff in written order only when no unsupported navigation,
  /// ties or grace notes would make that order misleading.
  List<Map<String, int>> previewStaff(int staff) {
    for (final s in staves) {
      for (final m in s['measures'] as List) {
        if (m['repeat_start'] == true || (m['repeat_end'] is num && m['repeat_end'] > 0) ||
            (m['ending_numbers'] is List && (m['ending_numbers'] as List).isNotEmpty) ||
            (m['navigation'] is List && (m['navigation'] as List).isNotEmpty)) {
          throw const FormatException('反復・括弧・移動記号を含む曲の通し試聴はまだ対応していません。');
        }
      }
    }
    final meta = data['meta'];
    if (meta is Map && meta['repeat_override'] != null) {
      throw const FormatException('再生順が指定された曲の通し試聴はまだ対応していません。');
    }
    final tempo = (data['tempo_bpm'] as num?)?.toDouble() ?? 80;
    if (!tempo.isFinite || tempo <= 0 || tempo > 400) throw const FormatException('テンポが不正です。');
    final output = <Map<String, int>>[];
    double offsetBeats = 0;
    for (var i = 0; i < measures(staff).length; i++) {
      final m = measures(staff)[i] as Map;
      final signature = m['time_sig'] ?? [4, 4];
      if (signature is! List || signature.length != 2 || signature[0] is! num || signature[1] is! num || signature[0] <= 0 || signature[1] <= 0) {
        throw const FormatException('拍子が不正です。');
      }
      final length = (signature[0] as num) * 4 / (signature[1] as num);
      for (final dynamic event in events(staff, i)) {
        final pitches = event['pitches'] as List;
        if (pitches.isEmpty) continue;
        if (event['grace'] == true || event['tie_start'] == true || event['tie_stop'] == true) {
          throw const FormatException('タイまたは小音符を含む曲の通し試聴はまだ対応していません。');
        }
        final onset = beat(event['onset']);
        final duration = beat(event['duration']);
        if (duration <= 0 || onset + duration > length + 0.0000001) throw const FormatException('小節を超える音符は通し試聴できません。');
        final startMs = ((offsetBeats + onset) * 60000 / tempo).round();
        final endMs = ((offsetBeats + onset + duration) * 60000 / tempo).round();
        if (endMs > 1800000 || endMs <= startMs) throw const FormatException('試聴できない曲の長さです。');
        for (final p in pitches) { output.add({'pitch': p as int, 'start': startMs, 'duration': endMs - startMs}); }
      }
      offsetBeats += length;
      if (offsetBeats * 60000 / tempo > 1800000) throw const FormatException('通し試聴は30分以内です。');
    }
    if (output.length > 50000) throw const FormatException('音符が多すぎます。');
    return output;
  }
}

abstract class _Edit {
  void apply(ScoreDocument d);
  void revert(ScoreDocument d);
  Map<String, dynamic> toJson();
}

/// One pitch of one note, by ID. Also moves the note head drawn on the page.
class _PitchChange implements _Edit {
  _PitchChange(this.part, this.measure, this.note, this.pitch, this.before, this.after,
    {this.spelledBefore, this.spelledAfter});
  final String part, measure, note, pitch;
  final int before, after;
  /// Chosen letters (see `spelledStep`), null where the key spells the pitch.
  final int? spelledBefore, spelledAfter;
  @override void apply(ScoreDocument d) => _set(d, before, after, spelledAfter);
  @override void revert(ScoreDocument d) => _set(d, after, before, spelledBefore);
  void _set(ScoreDocument d, int expected, int value, int? letter) {
    final at = d.identity.locate({'part_id': part, 'measure_id': measure, 'note_id': note, 'pitch_id': pitch});
    final event = d.event(at.staff, at.measure, at.event);
    final pitches = event['pitches'] as List;
    if (pitches[at.pitch] != expected) throw const FormatException('編集履歴が楽譜と一致しません。');
    final heads = ScoreDocument.headsInPitchOrder(event);
    if (heads != null) heads[at.pitch]['pitch'] = (heads[at.pitch]['pitch'] as int) + value - expected;
    pitches[at.pitch] = value;
    ScoreDocument._respell(event, expected, value, letter);
  }
  @override Map<String, dynamic> toJson() =>
    {'part_id': part, 'measure_id': measure, 'note_id': note, 'pitch_id': pitch, 'before': before, 'after': after,
      if (spelledBefore != null) 'spelled_before': spelledBefore, if (spelledAfter != null) 'spelled_after': spelledAfter};
}

/// A bar's events with their IDs.
class _Snap {
  _Snap(this.note, this.pitchIds, this.event);
  final String note;
  final List<String> pitchIds;
  final Map<String, dynamic> event;
  Map<String, dynamic> toJson() => {'note_id': note, 'pitch_ids': pitchIds, 'event': event};
  static _Snap fromJson(Object? value) {
    final v = value as Map;
    final event = (v['event'] as Map).cast<String, dynamic>();
    ScoreDocument._checkEvent(event);
    final ids = (v['pitch_ids'] as List).cast<String>();
    if (ids.length != (event['pitches'] as List).length || v['note_id'] is! String) throw const FormatException('編集履歴のIDが不正です。');
    return _Snap(v['note_id'] as String, ids, event);
  }
}

/// All events of one bar before and after a structural edit.
class _BarReplace implements _Edit {
  _BarReplace(this.part, this.measure, this.before, this.after);
  factory _BarReplace.fromJson(Map v) => _BarReplace(v['part_id'] as String, v['measure_id'] as String,
    [for (final s in v['before'] as List) _Snap.fromJson(s)], [for (final s in v['after'] as List) _Snap.fromJson(s)]);
  final String part, measure;
  final List<_Snap> before, after;
  @override void apply(ScoreDocument d) => _swap(d, before, after);
  @override void revert(ScoreDocument d) => _swap(d, after, before);
  void _swap(ScoreDocument d, List<_Snap> expected, List<_Snap> value) {
    final at = d.identity.locateMeasure(part, measure);
    final current = d.events(at.staff, at.measure);
    if (current.length != expected.length) throw const FormatException('編集履歴が楽譜と一致しません。');
    for (var i = 0; i < current.length; i++) {
      if (d.identity.noteId(at.staff, at.measure, i) != expected[i].note || !_same(current[i], expected[i].event)) {
        throw const FormatException('編集履歴が楽譜と一致しません。');
      }
    }
    d.identity.replaceEvents(at.staff, at.measure, [for (final s in value) ScoreDocument._copy(s.event)],
      [for (final s in value) s.note], [for (final s in value) List.of(s.pitchIds)]);
  }
  @override Map<String, dynamic> toJson() => {'kind': 'bar', 'part_id': part, 'measure_id': measure,
    'before': [for (final s in before) s.toJson()], 'after': [for (final s in after) s.toJson()]};
}

/// A whole bar with its IDs.
class _BarSnap {
  _BarSnap(this.id, this.measure, this.notes, this.pitchIds);
  final String id;
  final Map<String, dynamic> measure;
  final List<String> notes;
  final List<List<String>> pitchIds;
  Map<String, dynamic> toJson() => {'measure_id': id, 'measure': measure,
    'notes': [for (var i = 0; i < notes.length; i++) {'note_id': notes[i], 'pitch_ids': pitchIds[i]}]};
  static _BarSnap fromJson(Object? value) {
    final v = value as Map;
    final measure = (v['measure'] as Map).cast<String, dynamic>();
    final events = measure['events'] as List;
    events.forEach(ScoreDocument._checkEvent);
    final notes = (v['notes'] as List).cast<Map>();
    final pitchIds = [for (final n in notes) (n['pitch_ids'] as List).cast<String>().toList()];
    if (notes.length != events.length || v['measure_id'] is! String ||
        List.generate(events.length, (i) => pitchIds[i].length != (events[i]['pitches'] as List).length).contains(true)) {
      throw const FormatException('編集履歴のIDが不正です。');
    }
    return _BarSnap(v['measure_id'] as String, measure, [for (final n in notes) n['note_id'] as String], pitchIds);
  }
}

/// The bars of one staff before and after bars were split or merged.
class _StaffBars {
  _StaffBars(this.part, this.before, this.after);
  final String part;
  final List<_BarSnap> before, after;
}

/// Splitting or merging bars on every staff, with the page layout and manual
/// play order that count bars.
class _MeasureStructureEdit implements _Edit {
  _MeasureStructureEdit(this.index, this.staves, this.layout, this.emptied, this.orderBefore, this.orderAfter);
  factory _MeasureStructureEdit.fromJson(Map v) => _MeasureStructureEdit(v['index'] as int,
    [for (final s in v['staves'] as List) _StaffBars(s['part_id'] as String,
      [for (final b in s['before'] as List) _BarSnap.fromJson(b)], [for (final b in s['after'] as List) _BarSnap.fromJson(b)])],
    [for (final r in v['layout'] as List) (r as List).cast<int>().toList()],
    [for (final r in v['emptied'] as List? ?? const [])
      <Object>[(r as List)[0] as int, r[1] as int, (r[2] as Map).cast<String, dynamic>()]],
    v['order_before'] as List?, v['order_after'] as List?);
  final int index;
  final List<_StaffBars> staves;
  /// [page, system, first, last before, first, last after]
  final List<List<int>> layout;
  /// [page, system, the removed map], in page order.
  final List<List<Object>> emptied;
  final List<dynamic>? orderBefore, orderAfter;

  @override void apply(ScoreDocument d) => _swap(d, forward: true);
  @override void revert(ScoreDocument d) => _swap(d, forward: false);

  void _swap(ScoreDocument d, {required bool forward}) {
    Never stale() => throw const FormatException('編集履歴が楽譜と一致しません。');
    final targets = <(int, List<_BarSnap>, List<_BarSnap>)>[];
    for (final staff in staves) {
      final expected = forward ? staff.before : staff.after, value = forward ? staff.after : staff.before;
      final s = [for (var i = 0; i < d.staves.length; i++) i].where((i) => d.identity.partId(i) == staff.part).firstOrNull;
      if (s == null || index < 0 || expected.isEmpty || value.isEmpty || index + expected.length > d.measures(s).length) stale();
      for (var k = 0; k < expected.length; k++) {
        if (d.identity.measureId(s, index + k) != expected[k].id || !_same(d.measure(s, index + k), expected[k].measure)) stale();
        for (var e = 0; e < expected[k].notes.length; e++) {
          if (d.identity.noteId(s, index + k, e) != expected[k].notes[e]) stale();
        }
      }
      targets.add((s, expected, value));
    }
    List systemsOf(int page) => ((((d.data['meta'] as Map)['layout'] as Map)['pages'] as List)[page] as Map)['systems'] as List;
    final systems = <(Map, int, int)>[];
    for (final r in layout) {
      if (r.length != 6) stale();
      // Positions are those before the edit; removed lines shift the later ones.
      final shift = forward ? 0 : emptied.where((g) => g[0] == r[0] && (g[1] as int) < r[1]).length;
      final system = systemsOf(r[0])[r[1] - shift] as Map;
      final was = forward ? 2 : 4, now = forward ? 4 : 2;
      if (system['first_measure'] != r[was] || system['last_measure'] != r[was + 1]) stale();
      systems.add((system, r[now], r[now + 1]));
    }
    if (forward) {
      for (final g in emptied) {
        if (!_same(systemsOf(g[0] as int)[g[1] as int], g[2])) stale();
      }
    }
    for (final (s, expected, value) in targets) {
      d.identity.replaceMeasures(s, index, expected.length, [for (final bar in value) (
        measure: ScoreDocument._copy(bar.measure), measureId: bar.id, noteIds: List.of(bar.notes),
        pitchIds: [for (final ids in bar.pitchIds) List.of(ids)])]);
      // Later bars keep counting on from the new ones.
      final delta = value.length - expected.length;
      final measures = d.measures(s);
      for (var i = index + value.length; i < measures.length; i++) {
        final number = measures[i]['number'];
        if (number is int) measures[i]['number'] = number + delta;
      }
    }
    for (final (system, first, last) in systems) {
      system['first_measure'] = first;
      system['last_measure'] = last;
    }
    if (forward) {
      for (final g in emptied.reversed) { systemsOf(g[0] as int).removeAt(g[1] as int); }
    } else {
      for (final g in emptied) { systemsOf(g[0] as int).insert(g[1] as int, ScoreDocument._copy(g[2] as Map)); }
    }
    final order = forward ? orderAfter : orderBefore;
    if (order != null) (d.data['meta'] as Map)['repeat_override'] = jsonDecode(jsonEncode(order));
  }

  @override Map<String, dynamic> toJson() => {'kind': 'measures', 'index': index,
    'staves': [for (final s in staves) {'part_id': s.part,
      'before': [for (final b in s.before) b.toJson()], 'after': [for (final b in s.after) b.toJson()]}],
    'layout': layout, if (emptied.isNotEmpty) 'emptied': emptied,
    if (orderBefore != null) 'order_before': orderBefore, if (orderAfter != null) 'order_after': orderAfter};
}

/// The repeat switch and manual play order, before and after a change.
class _RepeatSettingsEdit implements _Edit {
  _RepeatSettingsEdit(this.before, this.after);
  factory _RepeatSettingsEdit.fromJson(Map v) =>
    _RepeatSettingsEdit((v['before'] as Map).cast<String, dynamic>(), (v['after'] as Map).cast<String, dynamic>());
  static const _keys = ['repeats_enabled', 'repeat_override'];
  /// Holds only the keys that are set.
  final Map<String, dynamic> before, after;

  static Map<String, dynamic> capture(ScoreDocument d) {
    final meta = d.data['meta'];
    return {for (final key in _keys) if (meta is Map && meta[key] != null) key: jsonDecode(jsonEncode(meta[key]))};
  }

  @override void apply(ScoreDocument d) => _swap(d, before, after);
  @override void revert(ScoreDocument d) => _swap(d, after, before);
  void _swap(ScoreDocument d, Map<String, dynamic> expected, Map<String, dynamic> value) {
    if (!_same(capture(d), expected)) throw const FormatException('編集履歴が楽譜と一致しません。');
    final meta = d.data.putIfAbsent('meta', () => <String, dynamic>{}) as Map;
    for (final key in _keys) {
      if (value[key] == null) { meta.remove(key); } else { meta[key] = jsonDecode(jsonEncode(value[key])); }
    }
  }
  @override Map<String, dynamic> toJson() => {'kind': 'repeats', 'before': before, 'after': after};
}

/// The fields a change sets on one part, bar or note, before and after.
class _Fields {
  _Fields(this.id, this.before, this.after);
  factory _Fields.fromJson(Object? value) {
    final v = value as Map;
    return _Fields(v['id'] as String, (v['before'] as Map).cast<String, dynamic>(), (v['after'] as Map).cast<String, dynamic>());
  }
  final String id;
  /// Hold only the fields that are set.
  final Map<String, dynamic> before, after;
  bool get changed => !_same(before, after);
  Map<String, dynamic> toJson() => {'id': id, 'before': before, 'after': after};

  static Map<String, dynamic> of(Map target, List<String> keys) =>
    {for (final key in keys) if (target.containsKey(key)) key: jsonDecode(jsonEncode(target[key]))};
  static void write(Map target, List<String> keys, Map<String, dynamic> value) {
    for (final key in keys) {
      if (value.containsKey(key)) { target[key] = jsonDecode(jsonEncode(value[key])); } else { target.remove(key); }
    }
  }
}

/// What a new clef or key changes in one staff.
class _StaffNotation {
  _StaffNotation(this.part, this.bars, this.notes);
  factory _StaffNotation.fromJson(Object? value) {
    final v = value as Map;
    final part = _Fields.fromJson(v['part']);
    final bars = [for (final b in v['bars'] as List) _Fields.fromJson(b)];
    final notes = [for (final n in v['notes'] as List) _Fields.fromJson(n)];
    for (final f in [part, ...bars]) {
      for (final side in [f.before, f.after]) {
        if (side.entries.any((e) => e.value != null && (e.key == 'clef' ? e.value is! String : e.value is! int))) {
          throw const FormatException('編集履歴の音部記号または調号が不正です。');
        }
      }
    }
    for (final n in notes) {
      for (final side in [n.before, n.after]) {
        ScoreDocument._checkEvent({'onset': 0, 'duration': 0, 'pitches': side['pitches'], 'spelling': side['spelling']});
        if ((side['heads'] as List?)?.any((p) => p is! int) ?? false) throw const FormatException('編集履歴の音高が不正です。');
      }
      if ((n.before['pitches'] as List).length != (n.after['pitches'] as List).length ||
          (n.before['heads'] as List?)?.length != (n.after['heads'] as List?)?.length) {
        throw const FormatException('編集履歴の音高が不正です。');
      }
    }
    return _StaffNotation(part, bars, notes);
  }
  static const partKeys = ['clef', 'octave_shift'], barKeys = ['clef', 'key_fifths', 'octave_shift'];
  static const _noteKeys = ['pitches', 'spelling', 'tie_start', 'tie_stop'];
  final _Fields part;
  final List<_Fields> bars, notes;
  bool get isEmpty => !part.changed && bars.isEmpty && notes.isEmpty;
  Map<String, dynamic> toJson() => {'part': part.toJson(), 'bars': [for (final b in bars) b.toJson()],
    'notes': [for (final n in notes) n.toJson()]};

  /// The fields of a note, with the written pitches of its heads as `heads`.
  static Map<String, dynamic> noteFields(Map note) => {..._Fields.of(note, _noteKeys),
    if (ScoreDocument.headsInPitchOrder(note) != null) 'heads': [for (final h in note['place']['heads'] as List) h['pitch']]};
  static void writeNote(Map note, Map<String, dynamic> value) {
    _Fields.write(note, _noteKeys, value);
    final heads = value['heads'] as List? ?? const [];
    for (var i = 0; i < heads.length; i++) { note['place']['heads'][i]['pitch'] = heads[i]; }
  }
}

/// New clefs or key signatures with the pitches they give the notes. Holds
/// only the changed fields, because it can span the whole piece.
class _NotationEdit implements _Edit {
  _NotationEdit(this.staves);
  factory _NotationEdit.fromJson(Map v) => _NotationEdit([for (final s in v['staves'] as List) _StaffNotation.fromJson(s)]);
  final List<_StaffNotation> staves;

  @override void apply(ScoreDocument d) => _swap(d, forward: true);
  @override void revert(ScoreDocument d) => _swap(d, forward: false);

  void _swap(ScoreDocument d, {required bool forward}) {
    Never stale() => throw const FormatException('編集履歴が楽譜と一致しません。');
    void check(Map current, _Fields f) { if (!_same(current, forward ? f.before : f.after)) stale(); }
    Map<String, dynamic> value(_Fields f) => forward ? f.after : f.before;
    // Every field is checked before the first one is written.
    final writes = <void Function()>[];
    for (final staff in staves) {
      final s = Iterable<int>.generate(d.staves.length).where((i) => d.identity.partId(i) == staff.part.id).firstOrNull;
      if (s == null) stale();
      final part = d.staves[s] as Map;
      check(_Fields.of(part, _StaffNotation.partKeys), staff.part);
      writes.add(() => _Fields.write(part, _StaffNotation.partKeys, value(staff.part)));
      for (final b in staff.bars) {
        final bar = d.measure(s, d.identity.locateMeasure(staff.part.id, b.id).measure);
        check(_Fields.of(bar, _StaffNotation.barKeys), b);
        writes.add(() => _Fields.write(bar, _StaffNotation.barKeys, value(b)));
      }
      for (final n in staff.notes) {
        final at = d.identity.whereIs(n.id);
        if (at == null || at.staff != s) stale();
        final note = d.event(s, at.measure, at.event);
        check(_StaffNotation.noteFields(note), n);
        writes.add(() => _StaffNotation.writeNote(note, value(n)));
      }
    }
    for (final write in writes) { write(); }
  }

  @override Map<String, dynamic> toJson() => {'kind': 'notation', 'staves': [for (final s in staves) s.toJson()]};
}

bool _same(Object? a, Object? b) {
  if (a is Map && b is Map) {
    return a.length == b.length && a.keys.every((k) => b.containsKey(k) && _same(a[k], b[k]));
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) { if (!_same(a[i], b[i])) return false; }
    return true;
  }
  return a == b;
}

class _TieNote {
  _TieNote(this.measure, this.event, this.pitch, this.note, this.start, this.end);
  final int measure, event, pitch;
  final Map note;
  final BeatFraction start, end;
}

String pitchName(int midi) => '${const ['C', 'C♯', 'D', 'D♯', 'E', 'F', 'F♯', 'G', 'G♯', 'A', 'A♯', 'B'][midi % 12]}${midi ~/ 12 - 1}';
