/// Chord names from the notes that sound, best first.
///
/// A pure Dart port of `@tonaljs/chord-detect` and the chord dictionary of
/// `@tonaljs/chord-type` (tonal, MIT License, Copyright (c) 2015 danigb),
/// from https://github.com/tonaljs/tonal at commit 6509ff2. See
/// `third_party/tonal/NOTICE.md`. Only what detection needs is ported: note
/// and interval spelling, the dictionary, and the ranking rules.
library;

/// One reading of the notes, such as `D7/F#` (root D, type 7, bass F#).
class ChordName {
  const ChordName(this.root, this.symbol, this.bass, this.weight);
  /// Root as spelled in the input, e.g. `F#`.
  final String root;
  /// Chord type symbol with any `no5` suffix: `M`, `m7`, `7sus4`, `maj7no5`.
  final String symbol;
  /// Bass when it is not the root (a slash chord), else null.
  final String? bass;
  final double weight;

  /// The name tonal returns, e.g. `CM/E`.
  @override
  String toString() => '$root$symbol${bass == null ? '' : '/$bass'}';

  /// For display: `C/E` rather than `CM/E`, with ♯ and ♭.
  String get label {
    String note(String n) => n.substring(0, 1) + n.substring(1).replaceAll('#', '♯').replaceAll('b', '♭');
    return '${note(root)}${symbol == 'M' ? '' : symbol}${bass == null ? '' : '/${note(bass!)}'}';
  }
}

/// Port of `Chord.detect`. The first note is the bass, or the lowest one when
/// every note has an octave. Returns `[]` when nothing matches.
List<ChordName> detectChords(List<String> source,
    {bool assumePerfectFifth = false, bool missingFifth = true, List<String> exclude = const []}) {
  final valid = [for (final s in source) _Note.parse(s)].whereType<_Note>().toList();
  if (valid.isEmpty) return const [];
  final withOctaves = valid.every((n) => n.oct != null);
  var lowest = 0;
  if (withOctaves) {
    for (var i = 1; i < valid.length; i++) { if (valid[i].height < valid[lowest].height) lowest = i; }
  }
  final notes = [valid[lowest], for (var i = 0; i < valid.length; i++) if (i != lowest) valid[i]];
  final found = _findMatches(notes, 1, assumePerfectFifth, missingFifth, exclude);
  return _stableSorted(found.where((c) => c.weight != 0).toList(), (a, b) => b.weight.compareTo(a.weight));
}

/// The best name for a set of pitch classes over [bassPc], or null.
/// Pitch classes are spelled with sharps for C♯/F♯ and flats otherwise, since
/// the playback timeline has no written spelling.
ChordName? chordForPitchClasses(int mask, int bassPc, {bool assumePerfectFifth = false}) {
  if (mask & (1 << bassPc) == 0) return null;
  final key = (mask << 5) | (bassPc << 1) | (assumePerfectFifth ? 1 : 0);
  return _cache.putIfAbsent(key, () {
    final names = [pcNames[bassPc], for (var pc = 0; pc < 12; pc++) if (pc != bassPc && mask & (1 << pc) != 0) pcNames[pc]];
    final found = detectChords(names, assumePerfectFifth: assumePerfectFifth);
    return found.isEmpty ? null : found.first;
  });
}

const pcNames = ['C', 'C#', 'D', 'Eb', 'E', 'F', 'F#', 'G', 'Ab', 'A', 'Bb', 'B'];
final _cache = <int, ChordName?>{};

// ---------------------------------------------------------------- spelling

const _letters = 'CDEFGAB';
const _natural = [0, 2, 4, 5, 7, 9, 11];

class _Note {
  const _Note(this.letter, this.alt, this.oct);
  final int letter, alt;
  final int? oct;
  static final _re = RegExp(r'^([A-Ga-g])(#+|b+)?(-?\d+)?$');
  static _Note? parse(String s) {
    final m = _re.firstMatch(s.replaceAll('♯', '#').replaceAll('♭', 'b'));
    if (m == null) return null;
    final acc = m.group(2) ?? '';
    return _Note(_letters.indexOf(m.group(1)!.toUpperCase()), acc.startsWith('#') ? acc.length : -acc.length,
      m.group(3) == null ? null : int.parse(m.group(3)!));
  }
  int get chroma => (_natural[letter] + alt) % 12;
  int get height => _natural[letter] + alt + ((oct ?? -100) + 1) * 12;
  String get pc => _letters[letter] + (alt > 0 ? '#' * alt : 'b' * -alt);

  /// `transpose(note, interval)` for pitch classes.
  String transpose(_Interval ivl) {
    final to = (letter + ivl.number - 1) % 7;
    var alter = (_natural[letter] + alt + ivl.semitones - _natural[to]) % 12;
    if (alter > 6) alter -= 12;
    return _Note(to, alter, null).pc;
  }
}

class _Interval {
  const _Interval(this.number, this.quality);
  final int number;
  final String quality;
  static final _re = RegExp(r'^(\d+)([PMmAd]+)$');
  factory _Interval.parse(String s) {
    final m = _re.firstMatch(s)!;
    return _Interval(int.parse(m.group(1)!), m.group(2)!);
  }
  int get simple => (number - 1) % 7 + 1;
  bool get perfectable => simple == 1 || simple == 4 || simple == 5;
  int get semitones {
    final alter = switch (quality) {
      'P' || 'M' => 0,
      'm' => -1,
      _ when quality.startsWith('A') => quality.length,
      _ => perfectable ? -quality.length : -quality.length - 1,
    };
    return _natural[simple - 1] + 12 * ((number - 1) ~/ 7) + alter;
  }
  /// `${simple}${q}`, so 13m reads as 6m.
  String get simpleName => '$simple$quality';
}

// -------------------------------------------------------------- dictionary

class _ChordType {
  _ChordType(String ivls, this.name, String symbols)
      : intervals = [for (final s in ivls.split(' ')) _Interval.parse(s)],
        aliases = symbols.split(' ') {
    var c = 0;
    for (final i in intervals) { c |= 1 << (11 - i.semitones % 12); }
    chroma = c;
  }
  final List<_Interval> intervals;
  final String name;
  final List<String> aliases;
  /// tonal's chroma as a number: bit 11 is the root, bit 0 the major seventh.
  late final int chroma;

  bool get thirdFifthSeventh => chroma & 384 != 0 && chroma & 16 != 0 && chroma & 3 != 0;

  /// sharp11's "reasonable" test, as adapted by tonal.
  late final bool unusual = () {
    final ivls = {for (final i in intervals) i.simpleName};
    bool has(String i) => ivls.contains(i);
    final third = has('3M') || has('3m');
    final seventh = has('7M') || has('7m');
    final alteredFifth = (has('5d') && (has('3m') || seventh)) || (has('5A') && !has('3m'));
    final dominant = has('3M') && has('7m');
    return (!has('5P') && !alteredFifth && !dominant) ||
        ((has('5P') || has('5d')) && has('3m') && has('6m')) ||
        (third && !seventh && has('6M') && has('4P')) ||
        (has('5d') && has('6M') && has('7M'));
  }();
}

/// The tonal dictionary in its order, sorted by set number as tonal does.
final List<_ChordType> _all = () {
  final list = [for (final c in _chords) _ChordType(c[0], c[1], c[2])];
  return _stableSorted(list, (a, b) => a.chroma.compareTo(b.chroma));
}();

// ------------------------------------------------------------- detection

const _noFifth = 0.4;

List<ChordName> _findMatches(List<_Note> notes, double weight, bool assumePerfectFifth, bool missingFifth,
    List<String> exclude) {
  final tonic = notes.first.pc;
  final tonicChroma = notes.first.chroma;
  final names = <int, String>{};
  for (final n in notes) { names.putIfAbsent(n.chroma, () => n.pc); }
  final given = {for (final n in notes) n.pc};
  var set = 0;
  for (final n in notes) { set |= 1 << n.chroma; }
  bool excluded(_ChordType t) => exclude.any((e) => e == t.name || t.aliases.contains(e));

  final found = <ChordName>[];
  void add(List<_ChordType> types, int index, double readingWeight, [String suffix = '']) {
    if (types.isEmpty) return;
    final base = _Note.parse(names[index]!)!;
    int spelled(_ChordType t) => t.intervals.where((i) => given.contains(base.transpose(i))).length;
    final sorted = _stableSorted(types, (a, b) => spelled(b).compareTo(spelled(a)));
    final rarity = sorted.every((t) => t.unusual) ? 0.1 : 1.0;
    for (final t in sorted) {
      final inversion = index != tonicChroma;
      found.add(ChordName(names[index]!, t.aliases.first + suffix, inversion ? tonic : null,
        (inversion ? 0.5 : 1) * rarity * readingWeight));
    }
  }

  for (var index = 0; index < 12; index++) {
    // The set rotated so pitch class [index] is the root (bit 11).
    var mode = 0;
    for (var pc = 0; pc < 12; pc++) { if (set & (1 << pc) != 0) mode |= 1 << (11 - (pc - index + 12) % 12); }
    final withFifth = mode & 40 != 0 ? mode : mode | 16;
    final types = _all.where((t) {
      if (excluded(t)) return false;
      if (assumePerfectFifth && t.thirdFifthSeventh) return t.chroma == withFifth;
      return t.chroma == mode;
    }).toList();
    add(types, index, weight);
    // A chord with a third and a seventh is often played without its fifth.
    if (missingFifth && !assumePerfectFifth && types.isEmpty) {
      final fifth = mode | 16;
      add(_all.where((t) => !excluded(t) && t.thirdFifthSeventh && t.chroma == fifth).toList(), index,
        _noFifth * weight, 'no5');
    }
  }
  return found;
}

/// Dart's sort is not stable; tonal relies on JavaScript's stable sort.
List<T> _stableSorted<T>(List<T> items, int Function(T, T) compare) {
  final indexed = [for (var i = 0; i < items.length; i++) (i, items[i])];
  indexed.sort((a, b) { final c = compare(a.$2, b.$2); return c != 0 ? c : a.$1.compareTo(b.$1); });
  return [for (final e in indexed) e.$2];
}

// From @tonaljs/chord-type data.ts: [intervals, full name, symbols].
const _chords = [
  // Major
  ['1P 3M 5P', 'major', 'M ^  maj'],
  ['1P 3M 5P 7M', 'major seventh', 'maj7 Δ ma7 M7 Maj7 ^7'],
  ['1P 3M 5P 7M 9M', 'major ninth', 'maj9 Δ9 ^9'],
  ['1P 3M 5P 7M 9M 11P', 'major eleventh', 'maj11 Maj11 M11 Δ11 ^11'],
  ['1P 3M 5P 7M 9M 13M', 'major thirteenth', 'maj13 Maj13 ^13'],
  ['1P 3M 5P 6M', 'sixth', '6 add6 add13 M6'],
  ['1P 3M 5P 6M 9M', 'sixth added ninth', '6add9 6/9 69 M69'],
  ['1P 3M 6m 7M', 'major seventh flat sixth', 'M7b6 ^7b6'],
  ['1P 3M 5P 7M 11A', 'major seventh sharp eleventh', 'maj#4 Δ#4 Δ#11 M7#11 ^7#11 maj7#11'],
  ['1P 3M 5P 7M 9A', 'major seventh sharp ninth', 'maj7#9 M7#9 Δ#9 ^7#9'],
  // Minor
  ['1P 3m 5P', 'minor', 'm min -'],
  ['1P 3m 5P 7m', 'minor seventh', 'm7 min7 mi7 -7'],
  ['1P 3m 5P 7M', 'minor/major seventh', 'mMaj7 m/ma7 m/maj7 mM7 m/M7 -Δ7 mΔ -^7 -maj7'],
  ['1P 3m 5P 6M', 'minor sixth', 'm6 -6'],
  ['1P 3m 5P 7m 9M', 'minor ninth', 'm9 -9'],
  ['1P 3m 5P 7M 9M', 'minor/major ninth', 'mM9 mMaj9 -^9'],
  ['1P 3m 5P 7m 9M 11P', 'minor eleventh', 'm11 -11'],
  ['1P 3m 5P 7m 9M 13M', 'minor thirteenth', 'm13 -13'],
  ['1P 3m 5P 7M 9M 11P', 'minor/major eleventh', 'mMaj11 mM11 -^11'],
  ['1P 3m 5P 7M 9M 13M', 'minor/major thirteenth', 'mMaj13 mM13 -^13'],
  ['1P 3m 5P 6m', 'minor flat sixth', 'mb6 -b6'],
  ['1P 3m 5P 6m 7m', 'minor seventh flat sixth', 'm7b6 -7b6'],
  ['1P 3m 5P 6m 7m 9M', 'minor ninth flat sixth', 'm9b6 -9b6'],
  // Diminished
  ['1P 3m 5d', 'diminished', 'dim ° o'],
  ['1P 3m 5d 7d', 'diminished seventh', 'dim7 °7 o7'],
  ['1P 3m 5d 7m', 'half-diminished', 'm7b5 ø -7b5 h7 h'],
  // Dominant
  ['1P 3M 5P 7m', 'dominant seventh', '7 dom'],
  ['1P 3M 5P 7m 9M', 'dominant ninth', '9'],
  ['1P 3M 5P 7m 9M 13M', 'dominant thirteenth', '13'],
  ['1P 3M 5P 7m 11A', 'lydian dominant seventh', '7#11 7#4'],
  ['1P 3M 5P 7m 9m', 'dominant flat ninth', '7b9'],
  ['1P 3M 5P 7m 9A', 'dominant sharp ninth', '7#9'],
  ['1P 3M 7m 9m', 'altered', 'alt7'],
  // Suspended
  ['1P 4P 5P', 'suspended fourth', 'sus4 sus'],
  ['1P 2M 5P', 'suspended second', 'sus2'],
  ['1P 4P 5P 7m', 'suspended fourth seventh', '7sus4 7sus'],
  ['1P 5P 7m 9M 11P', 'eleventh', '11'],
  ['1P 4P 5P 7m 9m', 'suspended fourth flat ninth', '7b9sus4 b9sus phryg 7b9sus 7susb9'],
  // Other
  ['1P 5P', 'fifth', '5'],
  ['1P 3M 5A', 'augmented', 'aug + +5 ^#5'],
  ['1P 3m 5A', 'minor augmented', 'm#5 -#5 m+'],
  ['1P 3M 5A 7M', 'augmented seventh', 'maj7#5 maj7+5 +maj7 ^7#5'],
  ['1P 3M 5P 7M 9M 11A', 'major sharp eleventh (lydian)', 'maj9#11 Δ9#11 ^9#11'],
  // Types without a long name
  ['1P 2M 4P 5P', '', 'sus24 sus4add9'],
  ['1P 3M 5A 7M 9M', '', 'maj9#5 Maj9#5'],
  ['1P 3M 5A 7m', 'seventh augmented fifth', '7#5 +7 7+ 7aug aug7'],
  ['1P 3M 5A 7m 9A', '', '7#5#9 7#9#5 7alt'],
  ['1P 3M 5A 7m 9M', '', '9#5 9+'],
  ['1P 3M 5A 7m 9M 11A', '', '9#5#11'],
  ['1P 3M 5A 7m 9m', '', '7#5b9 7b9#5'],
  ['1P 3M 5A 7m 9m 11A', '', '7#5b9#11'],
  ['1P 3M 5A 9A', '', '+add#9'],
  ['1P 3M 5A 9M', '', 'M#5add9 +add9'],
  ['1P 3M 5P 6M 11A', '', 'M6#11 6#11'],
  ['1P 3M 5P 6M 7M 9M', '', 'M7add13'],
  ['1P 3M 5P 6M 9M 11A', '', '69#11'],
  ['1P 3m 5P 6M 9M', '', 'm69 -69'],
  ['1P 3M 5P 6m 7m', '', '7b6'],
  ['1P 3M 5P 7M 9A 11A', '', 'maj7#9#11'],
  ['1P 3M 5P 7M 9M 11A 13M', '', 'M13#11 maj13#11 M13+4 M13#4 ^13#11'],
  ['1P 3M 5P 7M 9m', '', 'M7b9'],
  ['1P 3M 5P 7m 11A 13m', '', '7#11b13'],
  ['1P 3M 5P 7m 13M', '', '7add6 67 7add13'],
  ['1P 3M 5P 7m 9A 11A', '', '7#9#11'],
  ['1P 3M 5P 7m 9A 11A 13M', '', '13#9#11'],
  ['1P 3M 5P 7m 9A 11A 13m', '', '7#9#11b13'],
  ['1P 3M 5P 7m 9A 13M', '', '13#9'],
  ['1P 3M 5P 7m 9A 13m', '', '7#9b13'],
  ['1P 3M 5P 7m 9M 11A', '', '9#11 9+4 9#4'],
  ['1P 3M 5P 7m 9M 11A 13M', '', '13#11 13+4 13#4'],
  ['1P 3M 5P 7m 9M 11A 13m', '', '9#11b13'],
  ['1P 3M 5P 7m 9m 11A', '', '7b9#11'],
  ['1P 3M 5P 7m 9m 11A 13M', '', '13b9#11'],
  ['1P 3M 5P 7m 9m 11A 13m', '', '7b9b13#11 7b9#11b13'],
  ['1P 3M 5P 7m 9m 13M', '', '13b9'],
  ['1P 3M 5P 7m 9m 13m', '', '7b9b13'],
  ['1P 3M 5P 7m 9m 9A', '', '7b9#9'],
  ['1P 3M 5P 9M', '', 'Madd9 2 add9 add2'],
  ['1P 3M 4P 5P', '', 'Madd4 add4'],
  ['1P 3M 4P 5P 7m', '', '7susadd3 7sus4add3'],
  ['1P 3M 5P 9m', '', 'Maddb9'],
  ['1P 3M 5d', '', 'Mb5'],
  ['1P 3M 5d 6M 7m 9M', '', '13b5'],
  ['1P 3M 5d 7M', '', 'M7b5 maj7b5 ^7b5'],
  ['1P 3M 5d 7M 9M', '', 'M9b5'],
  ['1P 3M 5d 7m', '', '7b5'],
  ['1P 3M 5d 7m 9M', '', '9b5'],
  ['1P 3M 7m', '', '7no5'],
  ['1P 3M 7m 13m', '', '7b13'],
  ['1P 3M 7m 9M', '', '9no5'],
  ['1P 3M 7m 9M 13M', '', '13no5'],
  ['1P 3M 7m 9M 13m', '', '9b13'],
  ['1P 3m 4P 5P', '', 'madd4 -add4'],
  ['1P 3m 5P 6m 7M', '', 'mMaj7b6'],
  ['1P 3m 5P 6m 7M 9M', '', 'mMaj9b6'],
  ['1P 3m 5P 7m 11P', '', 'm7add11 m7add4'],
  ['1P 3m 5P 9M', '', 'madd9 madd2 -add9 -add2'],
  ['1P 3m 5d 6M 7M', '', 'o7M7'],
  ['1P 3m 5d 7M', '', 'oM7 o^7'],
  ['1P 3m 6m 7M', '', 'mb6M7'],
  ['1P 3m 6m 7m', '', 'm7#5'],
  ['1P 3m 6m 7m 9M', '', 'm9#5'],
  ['1P 3m 5A 7m 9M 11P', '', 'm11A'],
  ['1P 3m 6m 9m', '', 'mb6b9'],
  ['1P 3m 5d 7m 9M', '', 'm9b5 h9 ø9'],
  ['1P 4P 5A 7M', '', 'M7#5sus4'],
  ['1P 4P 5A 7M 9M', '', 'M9#5sus4'],
  ['1P 4P 5A 7m', '', '7#5sus4'],
  ['1P 4P 5P 7M', '', 'M7sus4'],
  ['1P 4P 5P 7M 9M', '', 'M9sus4'],
  ['1P 4P 5P 7m 9M', '', '9sus4 9sus'],
  ['1P 4P 5P 7m 9M 13M', '', '13sus4 13sus'],
  ['1P 4P 5P 7m 9m 13m', '', '7sus4b9b13 7b9b13sus4 7susb9b13'],
  ['1P 4P 7m 10m', '', 'quartal 4'],
  ['1P 5P 7m 9m 11P', '', '11b9'],
];
