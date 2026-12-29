/*
 * Grand-staff fallback for piano bars: a braced piano pair whose bars do not
 * fit the voices is decoded once more as one two-staff image, and only the
 * broken bars are replaced ("m6-auto-t", work/piano-exp/track_b).
 * Symbols: [rhythm, pitch, lift, position, articulation, slur, pageX?].
 * Pure functions: no DOM and no models.
 */

const gcd = (a, b) => { while (b) [a, b] = [b, a % b]; return a; };

/** Exact rational number of quarter notes (small integers). */
export class Frac {
  constructor(n, d = 1) {
    const g = gcd(Math.abs(n), d) || 1;
    this.n = n / g; this.d = d / g;
  }

  add(o) { return new Frac(this.n * o.d + o.n * this.d, this.d * o.d); }
  sub(o) { return new Frac(this.n * o.d - o.n * this.d, this.d * o.d); }
  cmp(o) { return this.n * o.d - o.n * this.d; }
  eq(o) { return this.n === o.n && this.d === o.d; }
  toString() { return `${this.n}/${this.d}`; }
}

const ZERO = new Frac(0);
const minOf = (values) => values.reduce((a, b) => (b.cmp(a) < 0 ? b : a));
const maxOf = (values) => values.reduce((a, b) => (b.cmp(a) > 0 ? b : a));

const isTimed = (t) => t[0].startsWith('note_') || t[0].startsWith('rest_');
const isBarline = (t) => t[0] === 'barline' || t[0] === 'doublebarline' || t[0] === 'bolddoublebarline'
  || t[0].startsWith('repeat');
const isShared = (t) => isBarline(t) || t[0].startsWith('keySignature') || t[0].startsWith('timeSignature');

/** Length in quarter notes; null for grace notes and multi-bar rests. */
export function duration(rhythm) {
  const code = rhythm.slice(rhythm.indexOf('_') + 1);
  const m = /^(\d+)(\.*)$/.exec(code);
  if (!m) return null;
  const dots = 2 ** m[2].length;
  return new Frac(4 * (2 * dots - 1), (Number(m[1]) || 1) * dots);
}

const timedLength = (t) => (isTimed(t) ? duration(t[0]) : null);

/** Chords as {members, start, end}; start..end is the slice of symbols. */
function groups(symbols) {
  const out = [];
  let wait = false;
  symbols.forEach((t, i) => {
    if (t[0] === 'chord') { wait = true; return; }
    if (wait && out.length) {
      out[out.length - 1].members.push(t);
      out[out.length - 1].end = i + 1;
    } else out.push({ members: [t], start: i, end: i + 1 });
    wait = false;
  });
  return out;
}

const CHORD = ['chord', '.', '.', '.', '.', '.'];
const flatten = (chords) => chords.flatMap((members) => members.flatMap((t, i) => (i ? [[...CHORD], t] : [t])));

/** [{tokens, sum, whole, timed}] per bar of one staff; sum is null for a multi-bar rest. */
export function splitBars(symbols) {
  const out = [];
  let start = null, end = 0, total = ZERO, whole = false, timedGroups = 0, multi = false, anyTimed = false;
  const push = () => {
    out.push({ start, end, sum: multi ? null : total, whole: whole && timedGroups === 1, timed: timedGroups });
    start = null; total = ZERO; whole = false; timedGroups = 0; multi = false; anyTimed = false;
  };
  for (const g of groups(symbols)) {
    start ??= g.start;
    end = g.end;
    if (g.members.some(isTimed)) anyTimed = true;
    // Lower-position tokens do not count: the app reads a staff without them.
    const members = g.members.filter((t) => t[3] !== 'lower');
    if (members.length && isBarline(members[0])) { push(); continue; }
    const timed = members.filter(isTimed);
    if (!timed.length) continue;
    if (timed.some((t) => t[0].endsWith('m'))) { multi = true; continue; }
    const lengths = timed.map((t) => duration(t[0])).filter(Boolean);
    if (lengths.length) {
      total = total.add(minOf(lengths));
      timedGroups++;
      whole = timed.length === 1 && timed[0][0] === 'rest_1';
    }
  }
  if (start !== null && anyTimed) push();
  else if (start !== null && out.length) out[out.length - 1].end = end;
  return out.map(({ start: a, end: b, ...bar }) => ({ tokens: symbols.slice(a, b), ...bar }));
}

/** The most frequent positive value, or null when there is none or a tie. */
function majority(values, minCount = 1) {
  const counts = new Map();
  for (const v of values) {
    if (v == null || v.n <= 0) continue;
    const key = String(v);
    const entry = counts.get(key) ?? { value: v, count: 0 };
    entry.count++;
    counts.set(key, entry);
  }
  const [first, second] = [...counts.values()].sort((a, b) => b.count - a.count);
  if (!first || (second && second.count === first.count)) return null;
  return first.count >= minCount ? first.value : null;
}

const sameSum = (a, b) => (a === null || b === null ? a === b : a.eq(b));

/**
 * Bar count and bar lengths of a system from its voice staves (lone whole rests
 * do not vote). Bars the voices leave open take the common length.
 */
export function barLengths(voices, rh, lh) {
  const hands = () => [splitBars(rh), splitBars(lh)];
  let n, lengths;
  if (voices.length) {
    const parsed = voices.map(splitBars);
    const counts = new Map();
    for (const bars of parsed) counts.set(bars.length, (counts.get(bars.length) ?? 0) + 1);
    n = [...counts].sort((a, b) => b[1] - a[1])[0][0];
    const agreeing = parsed.filter((bars) => bars.length === n);
    lengths = Array.from({ length: n }, (_, k) => majority(agreeing.filter((v) => !v[k].whole).map((v) => v[k].sum)));
  } else {
    const [r, l] = hands();
    n = Math.max(r.length, l.length);
    lengths = new Array(n).fill(null);
  }
  let fallback = majority(lengths);
  if (fallback === null) {
    const [r, l] = hands();
    const agreed = r.slice(0, l.length).filter((a, k) => sameSum(a.sum, l[k].sum) && !a.whole).map((a) => a.sum);
    fallback = majority(agreed, 2);
  }
  return { barCount: n, lengths: lengths.map((v) => v ?? fallback) };
}

/** True when a bar fills its target length (a lone whole rest or multi-bar rest fills any). */
export function fits(bar, length) {
  if (bar.sum === null) return true;
  if (length === null) return false;
  return bar.sum.eq(length) || (bar.whole && bar.timed === 1);
}

const fitCount = (bars, lengths) => lengths.reduce(
  (count, length, k) => count + (k < bars.length && length !== null && fits(bars[k], length) ? 1 : 0), 0);

const misfit = (bars, n, lengths) => bars.length !== n
  || lengths.some((length, k) => length !== null && !fits(bars[k], length));

/**
 * True when a staff has real curvature (not ordinary linear scan tilt).
 * Phone scans like tanpopo have slight linear tilt that the grand crop handles
 * cleanly, whereas strongly arched staves would need per-column straightening.
 */
function curved(staff) {
  const profile = staff.profile;
  if (!Array.isArray(profile) || profile.length < 3) return false;
  const sp = (staff.lines[4] - staff.lines[0]) / 4;
  if (!(sp > 0)) return false;
  const [x0, y0] = profile[0];
  const [x1, y1] = profile[profile.length - 1];
  const dx = x1 - x0;
  let maxDev = 0;
  for (let i = 1; i < profile.length - 1; i++) {
    const [x, y] = profile[i];
    const lineY = dx !== 0 ? y0 + (y1 - y0) * ((x - x0) / dx) : y0;
    maxDev = Math.max(maxDev, Math.abs(y - lineY));
  }
  return maxDev >= 0.5 * sp;
}

/**
 * Braced piano pairs with a wrong bar count or a bar that does not fit the
 * voices. systems: systemToMap() form with indices into staves (top to bottom);
 * staves: [{symbols, lines, profile}]. On three-staff pianos only the braced
 * pair is repaired (piano_extra stays untouched); strongly curved staves are
 * left alone.
 */
export function findBrokenPianoSystems(systems, staves) {
  const out = [];
  systems.forEach((system, index) => {
    if (system.has_brace !== true || !system.piano_pair) return;
    const [r, l] = system.piano_pair;
    const ri = system.staves[r], li = system.staves[l];
    const rh = staves[ri], lh = staves[li];
    if (!rh || !lh || curved(rh) || curved(lh)) return;
    const extra = system.piano_extra;
    const voices = system.staves.filter((_, i) => i !== r && i !== l && i !== extra).map((i) => staves[i].symbols);
    const { barCount, lengths } = barLengths(voices, rh.symbols, lh.symbols);
    if (![rh, lh].some((hand) => misfit(splitBars(hand.symbols), barCount, lengths))) return;
    out.push({ system: index, ri, li, barCount, targetBarLengths: lengths });
  });
  return out;
}

const clamp = (v, lo, hi) => Math.min(Math.max(v, lo), hi);

/** homr's merged-staff region, not past the neighbouring staves' lines. */
export function grandCropBounds(grayW, grayH, rh, lh, prev = null, next = null, margin = 6) {
  const sp = ((rh.lines[4] - rh.lines[0]) + (lh.lines[4] - lh.lines[0])) / 8;
  const left = clamp(Math.floor(Math.min(rh.left, lh.left) - 2 * sp), 0, grayW - 1);
  const right = clamp(Math.ceil(Math.max(rh.right, lh.right) + 2 * sp), left + 1, grayW);
  const topLimit = prev ? prev.lines[prev.lines.length - 1] : 0;
  const bottomLimit = next ? next.lines[0] : grayH;
  const top = clamp(Math.floor(Math.max(topLimit, rh.lines[0] - margin * sp)), 0, grayH - 1);
  const bottom = clamp(Math.ceil(Math.min(bottomLimit, lh.lines[4] + margin * sp)), top + 1, grayH);
  return { left, top, right, bottom };
}

/* ------------------------------ hand splitting ------------------------------ */

const HANDS = ['upper', 'lower'];
const handOf = (t) => (!isShared(t) && (t[3] === 'upper' || t[3] === 'lower') ? t[3] : null);

function asUpper(t) {
  if (t[3] !== 'lower') return t;
  const copy = [...t];
  copy[3] = 'upper';
  return copy;
}

/** Filter by position; a chord with no hand at all (barline, key, time) goes to both. */
export function splitNaive(joint) {
  const out = { upper: [], lower: [] };
  for (const { members } of groups(joint)) {
    const shared = members.every((t) => handOf(t) === null);
    for (const hand of HANDS) {
      const own = members.filter((t) => shared || handOf(t) === hand).map(asUpper);
      if (own.length) out[hand].push(own);
    }
  }
  return { rh: flatten(out.upper), lh: flatten(out.lower) };
}

const TRIPLET_RESTS = [[4, 3, 'rest_3'], [2, 3, 'rest_6'], [1, 3, 'rest_12'], [1, 6, 'rest_24'], [1, 12, 'rest_48']]
  .map(([n, d, name]) => [new Frac(n, d), name]);
const PLAIN_RESTS = [[4, 1, 'rest_1'], [3, 1, 'rest_2.'], [2, 1, 'rest_2'], [3, 2, 'rest_4.'], [1, 1, 'rest_4'],
  [3, 4, 'rest_8.'], [1, 2, 'rest_8'], [3, 8, 'rest_16.'], [1, 4, 'rest_16'], [1, 8, 'rest_32'], [1, 16, 'rest_64']]
  .map(([n, d, name]) => [new Frac(n, d), name]);

/** One-rest chords that add up to length. */
function rests(length, x) {
  const out = [];
  while (length.n > 0) {
    const table = length.d % 3 === 0 ? TRIPLET_RESTS : PLAIN_RESTS;
    const step = table.find(([value]) => value.cmp(length) <= 0);
    if (!step) break;
    length = length.sub(step[0]);
    const row = [step[1], '_', '_', 'upper', '_', '_'];
    out.push([x === undefined ? row : [...row, x]]);
  }
  return out;
}

/** Chords of the joint stream, cut after each barline chord. */
function jointBars(joint) {
  const out = [];
  let body = [];
  for (const { members } of groups(joint)) {
    if (isBarline(members[0])) { out.push({ body, close: members }); body = []; }
    else body.push(members);
  }
  if (body.length) out.push({ body, close: null });
  return out;
}

/** Per hand streams whose onsets follow homr's grand-staff cursor (pending releases). */
export function splitTimed(joint) {
  const out = { upper: [], lower: [] };
  for (const { body, close } of jointBars(joint)) {
    const all = body.flat();
    // A hand whose only timed token is a whole rest does not move the cursor.
    const lone = {};
    for (const hand of HANDS) {
      const mine = all.filter((t) => handOf(t) === hand && isTimed(t));
      lone[hand] = mine.length === 1 && mine[0][0] === 'rest_1'
        && all.some((t) => isTimed(t) && handOf(t) !== hand);
    }
    let cursor = ZERO, pending = [];
    const events = body.map((members) => {
      const onset = cursor;
      const lengths = members.filter((t) => timedLength(t) && !lone[handOf(t) ?? 'upper']).map((t) => duration(t[0]));
      if (lengths.length) {
        pending = pending.filter((e) => e.cmp(cursor) > 0).concat(lengths.map((d) => cursor.add(d)));
        cursor = cursor.add(minOf([minOf(lengths), minOf(pending).sub(cursor)]));
      }
      return [onset, members];
    });
    const length = cursor;
    const closing = close ? close.map(asUpper) : null;
    for (const hand of HANDS) {
      if (lone[hand]) {
        out[hand].push(...all.filter((t) => handOf(t) === hand || isShared(t)).map((t) => [asUpper(t)]));
        if (closing) out[hand].push(closing);
        continue;
      }
      const items = [];
      for (const [onset, members] of events) {
        const own = members.filter((t) => handOf(t) === hand || handOf(t) === null).map(asUpper);
        if (own.length) items.push({ onset, members: own, lengths: own.map(timedLength).filter(Boolean) });
      }
      const notes = items.filter((item) => item.lengths.length);
      const ends = notes.flatMap((item) => item.lengths.map((d) => item.onset.add(d)));
      const reach = ends.length ? maxOf(ends) : ZERO;
      let c = ZERO, seen = 0;
      for (const { onset, members, lengths } of items) {
        if (!lengths.length) { out[hand].push(members); continue; }
        const x = members.find((t) => t.length > 6)?.[6];
        if (onset.cmp(c) > 0) { out[hand].push(...rests(onset.sub(c), x)); c = onset; }
        let shortest = minOf(lengths);
        const later = notes[++seen]?.onset ?? null;
        const nxt = later ?? (reach.cmp(length) >= 0 ? length : onset.add(shortest));
        let chord = members, filler = [];
        if (onset.cmp(nxt) < 0 && nxt.cmp(onset.add(shortest)) < 0) {
          const pieces = rests(nxt.sub(onset), x);
          if (pieces.length) {
            chord = members.concat(pieces[0]);
            filler = pieces.slice(1);
            shortest = nxt.sub(onset);
          }
        }
        out[hand].push(chord, ...filler);
        c = onset.add(maxOf([ZERO, minOf([shortest, nxt.sub(onset)])]));
        if (later === null && nxt.cmp(c) > 0) { out[hand].push(...rests(nxt.sub(c), x)); c = nxt; }
      }
      if (!notes.length && length.n > 0) out[hand].push(...rests(length, undefined));
      if (closing) out[hand].push(closing);
    }
  }
  return { rh: flatten(out.upper), lh: flatten(out.lower) };
}

/** Per bar and hand: the naive split when it fills the bar, else the timed one. */
export function splitGrandStaffAutoT(grandSymbols, targetBarLengths) {
  const naive = splitNaive(grandSymbols), timed = splitTimed(grandSymbols);
  const n = targetBarLengths.length;
  const choose = (hand) => {
    const a = splitBars(naive[hand]), b = splitBars(timed[hand]);
    if (a.length !== n || b.length !== n) return timed[hand];
    return targetBarLengths.flatMap((length, k) => (length !== null && fits(a[k], length) ? a[k] : b[k]).tokens);
  };
  return { rh: choose('rh'), lh: choose('lh') };
}

/* ---------------------------------- merging --------------------------------- */

/** A bar as clef/key/time lead, notes, and its closing barline with what follows. */
function barParts(tokens) {
  const chords = groups(tokens);
  const first = chords.findIndex((g) => g.members.some(isTimed) || isBarline(g.members[0]));
  const close = chords.findLastIndex((g) => isBarline(g.members[0]));
  const a = first < 0 ? tokens.length : chords[first].start;
  const b = close < 0 ? tokens.length : chords[close].start;
  return { lead: tokens.slice(0, a), body: tokens.slice(a, b), close: tokens.slice(b) };
}

/** The other reading's notes between the original lead and the original barline. */
function swapBar(base, other) {
  const a = barParts(base), b = barParts(other);
  if (!b.body.length) return base;
  return [...(a.lead.length ? a.lead : b.lead), ...b.body, ...a.close];
}

/**
 * One hand's staff with the bars the grand reading repairs. The whole staff is
 * taken only when the original bar count is wrong and more bars then fit.
 */
export function mergeGrandPianoHand(baseSymbols, grandHandSymbols, voiceBarCount, targetBarLengths, grandReachedEos) {
  const unchanged = { symbols: baseSymbols, changedBars: [], replacedStaff: false };
  if (!grandReachedEos) return unchanged;
  const base = splitBars(baseSymbols), grand = splitBars(grandHandSymbols);
  if (grand.length !== voiceBarCount) return unchanged;
  if (base.length !== voiceBarCount) {
    const gFits = fitCount(grand, targetBarLengths);
    const bFits = fitCount(base, targetBarLengths);
    if (grandHandSymbols.length > 608 || gFits === 0 || gFits < bFits) {
      return unchanged;
    }
    return { symbols: grandHandSymbols, changedBars: grand.map((_, k) => k), replacedStaff: true };
  }
  const changedBars = [];
  const symbols = base.flatMap((bar, k) => {
    const length = targetBarLengths[k];
    if (length === null || fits(bar, length) || !fits(grand[k], length)) return bar.tokens;
    const tokens = swapBar(bar.tokens, grand[k].tokens);
    if (tokens !== bar.tokens) changedBars.push(k);
    return tokens;
  });
  if (!changedBars.length || symbols.length > 608) return unchanged;
  return { symbols, changedBars, replacedStaff: false };
}
