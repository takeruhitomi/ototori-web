// Node tests for the grand-staff piano fallback (not deployed).
//
//   node --test "web/test/*.test.mjs"
import test from 'node:test';
import assert from 'node:assert/strict';
import * as piano from '../js/omr-grand-piano.js';
import * as engine from '../js/omr-engine.js';
import * as files from '../js/files.js';
import * as storage from '../js/storage.js';

const { Frac } = piano;
const FOUR = new Frac(4);

// Token shorthands: note_4 by the upper (R) or lower (L) hand, with page x.
const at = (row, x) => (x === undefined ? row : [...row, x]);
const note = (rhythm, pitch, position = 'upper', x) => at([rhythm, pitch, '_', position, '_', '_'], x);
const R = (rhythm, x, pitch = 'C5') => note(rhythm, pitch, 'upper', x);
const L = (rhythm, x, pitch = 'C3') => note(rhythm, pitch, 'lower', x);
const rest = (rhythm, position = 'upper', x) => at([rhythm, '_', '_', position, '_', '_'], x);
const mark = (name, x) => at([name, '.', '.', '.', '.', '.'], x);
const chord = () => mark('chord');
const bar = (x) => mark('barline', x);
const clefG = (x) => at(['clef_G2', '_', '_', 'upper', '_', '_'], x);
const clefF = (position = 'lower', x) => at(['clef_F4', '_', '_', position, '_', '_'], x);
const quarters = (n, make = R) => Array.from({ length: n }, () => make('note_4'));
const rhythms = (symbols) => symbols.map((s) => s[0]);
const sums = (symbols) => piano.splitBars(symbols).map((b) => String(b.sum));

test('duration: dots, triplets, grace notes and multi-bar rests', () => {
  const of = (r) => String(piano.duration(r));
  assert.deepEqual(['note_1', 'note_4.', 'note_2..', 'note_12', 'rest_48', 'note_0'].map(of),
    ['4/1', '3/2', '7/2', '1/3', '1/12', '4/1']);
  assert.equal(piano.duration('note_8G'), null);
  assert.equal(piano.duration('rest_4m'), null);
});

test('splitBars: barline set, lower tokens, lone whole rest, multi-bar rest, trailing marks', () => {
  const bars = piano.splitBars([
    R('note_4'), chord(), R('note_2'), L('note_1'), mark('doublebarline'),
    rest('rest_1'), mark('bolddoublebarline'),
    rest('rest_2m'), mark('repeatEnd'),
    R('note_12'), R('note_12'), R('note_12'), bar(), clefG(),
  ]);
  assert.deepEqual(bars.map((b) => String(b.sum)), ['1/1', '4/1', 'null', '1/1']);
  assert.deepEqual(bars.map((b) => b.whole), [false, true, false, false]);
  assert.equal(bars.at(-1).tokens.at(-1)[0], 'clef_G2');
  assert.ok(piano.fits(bars[1], new Frac(3)));
  assert.ok(piano.fits(bars[2], null));
});

/* ----------------------------- which systems ----------------------------- */

const staff = (symbols, top, profile = []) => ({ symbols, profile, lines: [0, 10, 20, 30, 40].map((v) => v + top) });
const fullBars = (...last) => [...quarters(4), bar(), ...(last.length ? last : quarters(4)), bar()];
const braced = (extra = {}) => ({ staves: [0, 1, 2, 3], has_brace: true, piano_pair: [2, 3], ...extra });
const choir = (rh, lh) => [staff(fullBars(), 0), staff(fullBars(), 100), staff(rh, 200), staff(lh, 300)];

test('findBrokenPianoSystems: a short bar or a wrong bar count of a braced pair', () => {
  const [found] = piano.findBrokenPianoSystems([braced()], choir(fullBars(), fullBars(R('note_4'))));
  assert.deepEqual([found.system, found.ri, found.li, found.barCount], [0, 2, 3, 2]);
  assert.deepEqual(found.targetBarLengths.map(String), ['4/1', '4/1']);
  const short = [...quarters(4), bar()];
  assert.equal(piano.findBrokenPianoSystems([braced()], choir(short, fullBars())).length, 1);
});

test('findBrokenPianoSystems: fitting piano, a cappella and curved staves are left alone; tilted and three-staff pairs run', () => {
  const broken = choir(fullBars(), fullBars(R('note_4')));
  assert.deepEqual(piano.findBrokenPianoSystems([braced()], choir(fullBars(), fullBars(rest('rest_1')))), []);
  assert.deepEqual(piano.findBrokenPianoSystems([{ staves: [0, 1, 2, 3], has_brace: false }], broken), []);
  // Three-staff piano (e.g. shion): repair the braced pair, excluding piano_extra from voice voting.
  const threeStaff = piano.findBrokenPianoSystems([braced({ piano_extra: 1 })], broken);
  assert.equal(threeStaff.length, 1);
  assert.deepEqual([threeStaff[0].ri, threeStaff[0].li], [2, 3]);
  // Genuine curvature (arch deviation >= 0.5 sp = 5 px) is skipped.
  const curved = [...broken];
  curved[3] = staff(curved[3].symbols, 300, [[0, 0], [500, 6], [1000, 0]]);
  assert.deepEqual(piano.findBrokenPianoSystems([braced()], curved), []);
  // Ordinary linear tilt (phone scans like tanpopo) is NOT skipped.
  const tilted = [...broken];
  tilted[3] = staff(tilted[3].symbols, 300, [[0, 0], [500, 5], [1000, 10]]);
  assert.equal(piano.findBrokenPianoSystems([braced()], tilted).length, 1);
});

test('barLengths: voices vote by majority, ties and lone rests fall back to the common length', () => {
  const two = (a, b) => [...quarters(a), bar(), ...quarters(b), bar()];
  const { barCount, lengths } = piano.barLengths(
    [two(4, 3), two(4, 2), [...quarters(4), bar(), rest('rest_1'), bar()]], two(4, 4), two(4, 4));
  assert.equal(barCount, 2);
  assert.deepEqual(lengths.map(String), ['4/1', '4/1']);
  // Without voices the hands' agreeing bars give the length.
  assert.deepEqual(piano.barLengths([], two(3, 3), two(3, 3)).lengths.map(String), ['3/1', '3/1']);
});

test('grandCropBounds: six spaces around the pair, clipped at the neighbours and the page', () => {
  const geometry = (top, left = 100, right = 1800) => ({ left, right, lines: [0, 10, 20, 30, 40].map((v) => v + top) });
  const rh = geometry(200.5, 100.4), lh = geometry(300, 120, 1800.2);
  assert.deepEqual(piano.grandCropBounds(1920, 2000, rh, lh), { left: 80, top: 140, right: 1821, bottom: 400 });
  assert.deepEqual(piano.grandCropBounds(1920, 2000, rh, lh, geometry(120), geometry(380)),
    { left: 80, top: 160, right: 1821, bottom: 380 });
  assert.deepEqual(piano.grandCropBounds(1810, 350, geometry(20, 5), geometry(300, 5)),
    { left: 0, top: 0, right: 1810, bottom: 350 });
});

/* ----------------------------- hand splitting ----------------------------- */

test('splitNaive: barlines, key and time go to both hands; lower becomes upper; x is kept', () => {
  const { rh, lh } = piano.splitNaive([
    clefG(10), clefF('lower', 11), mark('keySignature_2', 20), mark('timeSignature/4', 30),
    R('note_1', 100), chord(), L('note_1', 101), ['barline', '.', '.', 'upper', '.', '.', 200],
  ]);
  assert.deepEqual(rh, [clefG(10), mark('keySignature_2', 20), mark('timeSignature/4', 30), R('note_1', 100),
    ['barline', '.', '.', 'upper', '.', '.', 200]]);
  assert.deepEqual(lh, [clefF('upper', 11), mark('keySignature_2', 20), mark('timeSignature/4', 30),
    note('note_1', 'C3', 'upper', 101), ['barline', '.', '.', 'upper', '.', '.', 200]]);
});

test('splitTimed: a hand entering under held notes gets the rest before it', () => {
  // LH holds a half note; RH enters on beat 2 of the joint cursor.
  const joint = [
    R('note_4', 100), chord(), L('note_2', 101), L('note_4', 200), R('note_4', 300), R('note_4', 400), bar(500),
    R('note_1', 600), bar(900),
  ];
  const { rh, lh } = piano.splitTimed(joint);
  assert.deepEqual(sums(rh), ['4/1', '4/1']);
  assert.deepEqual(sums(piano.splitNaive(joint).rh), ['3/1', '4/1']);
  // The inserted rest carries the x of the note it precedes.
  assert.deepEqual(rh[1], rest('rest_4', 'upper', 300));
  assert.ok(lh.every((s) => s[3] !== 'lower'));
  assert.deepEqual(rh.filter((s) => s[0].startsWith('note_')).map((s) => s[6]), [100, 300, 400, 600]);
});

test('splitTimed: pending releases shorten the advance under a longer chord', () => {
  // RH: half, half. LH: four quarters; the cursor follows the pending releases.
  const joint = [
    R('note_2', 1), chord(), L('note_4', 1), L('note_4', 2), R('note_2', 3), chord(), L('note_4', 3), L('note_4', 4), bar(),
  ];
  const { rh, lh } = piano.splitTimed(joint);
  assert.deepEqual(rhythms(rh), ['note_2', 'note_2', 'barline']);
  assert.deepEqual(rhythms(lh), ['note_4', 'note_4', 'note_4', 'note_4', 'barline']);
});

test('splitTimed: triplet rests are inserted exactly', () => {
  const joint = [R('note_12', 1), R('note_12', 2), R('note_12', 3), chord(), L('note_12', 3), bar()];
  const { lh } = piano.splitTimed(joint);
  assert.deepEqual(rhythms(lh), ['rest_6', 'note_12', 'barline']);
  assert.deepEqual(lh[0], rest('rest_6', 'upper', 3));
  assert.deepEqual(sums(lh), ['1/1']);
});

test('splitTimed: a lone whole rest does not move the cursor and keeps the key signature', () => {
  const joint = [mark('keySignature_1'), rest('rest_1', 'lower', 5), ...quarters(4), bar()];
  const { rh, lh } = piano.splitTimed(joint);
  assert.deepEqual(rhythms(rh), ['keySignature_1', 'note_4', 'note_4', 'note_4', 'note_4', 'barline']);
  assert.deepEqual(rhythms(lh), ['keySignature_1', 'rest_1', 'barline']);
});

test('splitGrandStaffAutoT: naive where it fills the bar, timed where it does not', () => {
  const joint = [
    clefG(1), clefF('lower', 2),
    R('note_2', 100), chord(), L('note_1', 101), R('note_2', 300), bar(400),
    L('note_2', 500), R('note_2', 700), bar(900),
  ];
  const { rh, lh } = piano.splitGrandStaffAutoT(joint, [FOUR, FOUR]);
  assert.deepEqual(sums(rh), ['4/1', '4/1']);
  assert.deepEqual(rhythms(rh), ['clef_G2', 'note_2', 'note_2', 'barline', 'rest_2', 'note_2', 'barline']);
  // As homr: a hand that stops early is not padded at the end of the bar.
  assert.deepEqual(rhythms(lh), ['clef_F4', 'note_1', 'barline', 'note_2', 'barline']);
  // An unknown length takes the timed split.
  assert.deepEqual(rhythms(piano.splitGrandStaffAutoT(joint, [FOUR, null]).rh).slice(3),
    ['barline', 'rest_2', 'note_2', 'barline']);
});

/* --------------------------------- merging -------------------------------- */

const merge = (base, grand, lengths = [FOUR, FOUR], eos = true) =>
  piano.mergeGrandPianoHand(base, grand, lengths.length, lengths, eos);

test('mergeGrandPianoHand: swaps only broken bars the grand read fills, keeping clef, key and barline', () => {
  const lead = [clefF('upper', 1), mark('keySignature_3', 2)];
  const base = [...lead, R('note_4', 3), mark('bolddoublebarline', 4), ...quarters(4), bar(9)];
  const grand = [clefG(50), R('note_1', 60), bar(70), R('note_2', 80), R('note_2', 90), mark('repeatEnd', 95)];
  const merged = merge(base, grand);
  assert.deepEqual(merged, {
    symbols: [...lead, R('note_1', 60), mark('bolddoublebarline', 4), ...quarters(4), bar(9)],
    changedBars: [0], replacedStaff: false,
  });
});

test('mergeGrandPianoHand: a later bar keeps its own barline and the cautionary marks after it', () => {
  const base = [...quarters(4), bar(), R('note_4'), mark('doublebarline', 7), clefG(8)];
  const merged = merge(base, [R('note_1'), bar(), R('note_1', 5), bar(6)]);
  assert.deepEqual(merged.symbols, [...quarters(4), bar(), R('note_1', 5), mark('doublebarline', 7), clefG(8)]);
  // No barline in the original: none is added.
  assert.deepEqual(merge([...quarters(4), bar(), R('note_4')], [R('note_1'), bar(), R('note_1'), bar()]).symbols,
    [...quarters(4), bar(), R('note_1')]);
});

test('mergeGrandPianoHand: fitting bars and bars the grand read cannot fill stay as they are', () => {
  const base = [...quarters(4), bar(), R('note_4'), bar()];
  for (const grand of [[R('note_1'), bar(), R('note_2'), bar()], [R('note_1'), bar()]]) {
    const merged = merge(base, grand);
    assert.equal(merged.symbols, base);
    assert.deepEqual(merged.changedBars, []);
  }
});

test('mergeGrandPianoHand: the whole staff for a wrong bar count when grand has >= fitting bars and > 0', () => {
  const grand = [R('note_1'), bar(), R('note_1'), bar()];
  assert.deepEqual(merge([...quarters(4), bar()], grand), { symbols: grand, changedBars: [0, 1], replacedStaff: true });
  // Equal fit count with corrected bar count (e.g. ashita p6: 5->3 bars, 2 fits each) is accepted.
  const oneFits = [R('note_1'), bar(), R('note_4'), bar()];
  const base = [...quarters(4), bar()];
  assert.deepEqual(merge(base, oneFits), { symbols: oneFits, changedBars: [0, 1], replacedStaff: true });
  // Fewer fitting bars or zero fitting bars in grand: rejected.
  const zeroFits = [R('note_4'), bar(), R('note_4'), bar()];
  assert.equal(merge(base, zeroFits).symbols, base);
  const twoBase = [...quarters(4), bar(), ...quarters(4), bar(), R('note_4'), bar()];
  assert.equal(merge(twoBase, oneFits).symbols, twoBase);
  // Too few bars in the grand read: nothing to gain.
  const long = [...quarters(4), bar(), R('note_4'), bar(), R('note_4'), bar()];
  assert.equal(merge(long, [R('note_1'), bar()]).symbols, long);
});

test('mergeGrandPianoHand: rejects a read that hit the token limit or exceeds 608 tokens', () => {
  const base = [...quarters(4), bar(), R('note_4'), bar()];
  const grand = [R('note_1'), bar(), R('note_1'), bar()];
  assert.equal(merge(base, grand, [FOUR, FOUR], false).symbols, base);
  const huge = [...Array.from({ length: 610 }, () => clefG()), ...grand];
  assert.equal(merge([...quarters(4), bar()], huge).replacedStaff, false);
  const full = [...Array.from({ length: 605 }, () => clefG()), R('note_4'), bar(), ...quarters(4), bar()];
  assert.equal(merge(full, grand).symbols, full);
});

/* --------------------------------- storage -------------------------------- */

function recognizedPage() {
  const { lh } = piano.splitTimed([R('note_12', 1.5), R('note_12', 2), R('note_12', 3), chord(), L('note_12', 3), bar(4)]);
  return {
    width: 1920, height: 400, warnings: [],
    staves: [{ lines: [100, 110, 120, 130, 140], left: 10, right: 1900, profile: [], crop: [0, 60, 1920, 200],
      reachedEos: true, symbols: lh }],
    ...engine.layoutToData({ systems: [], dropped: [], lineInk: [0.9] }, engine.GRAND_PIANO_VERSION),
  };
}

test('layout.grand_piano_version is stored and survives the backup encoding', () => {
  assert.equal(engine.GRAND_PIANO_VERSION, 1);
  const page = recognizedPage();
  assert.equal(page.layout.grand_piano_version, 1);
  storage.validateRecognition(page);
  const decoded = files.decodeRecognition(files.encodeRecognition(page));
  assert.equal(decoded.layout.grand_piano_version, 1);
  assert.equal(decoded.layout.version, engine.LAYOUT_VERSION);
  assert.deepEqual(decoded.staves[0].symbols, page.staves[0].symbols);
  assert.equal(storage.NAMESPACE, 'symbols-v2-barline-context4-396-308');
});

test('a new layout keeps the piano version a page was read with and adds none', () => {
  const rgba = new Uint8ClampedArray(1920 * 400 * 4).fill(255);
  const relayout = (data) => engine.relayoutPageData({ rgba, srcWidth: 1920, srcHeight: 400, data }).layout;
  assert.equal(relayout(recognizedPage()).grand_piano_version, 1);
  const old = recognizedPage();
  delete old.layout.grand_piano_version;
  assert.ok(!('grand_piano_version' in relayout(old)));
});
