/*
 * Image evidence for retrying inference, never a source of invented
 * measures. Port of the 音鳥 Android app's BarlineEvidence.kt, extended on the
 * Web to follow tilted and bowed pages and to use every staff of a system.
 * Staves are StaffGeometry objects (omr-geometry.js); gray is the 1920-wide page.
 */

import { staffOffsetAt, staffLinesAt } from './omr-geometry.js';

const MAX_SYSTEM_GAP = 20;  // staff spaces between consecutive staves
const MAX_SLOPE = 0.12;     // about 7 degrees

const sameExtent = (a, b, limit) => Math.abs(a.left - b.left) <= limit && Math.abs(a.right - b.right) <= limit;

/** The other staves of geometries[index]'s system; geometries are ordered top to bottom. */
export function systemStaves(geometries, index) {
  const staff = geometries[index];
  const spacing = staff.spacing;
  const gapBelow = (k) => (k >= 0 && k + 1 < geometries.length
    ? geometries[k + 1].lines[0] - geometries[k].lines[geometries[k].lines.length - 1] : null);
  // A gap far wider than the one on each side of it lies between two systems.
  const separates = (k) => {
    const above = gapBelow(k - 1), below = gapBelow(k + 1);
    return above > 0 && below > 0 && gapBelow(k) > 1.5 * Math.max(above, below);
  };
  const found = [];
  for (const step of [-1, 1]) {
    for (let k = index + step; k >= 0 && k < geometries.length; k += step) {
      const upper = geometries[step < 0 ? k : k - 1], lower = geometries[step < 0 ? k + 1 : k];
      const gap = lower.lines[0] - upper.lines[upper.lines.length - 1];
      if (gap <= 0 || gap > MAX_SYSTEM_GAP * spacing || !sameExtent(geometries[k], staff, 5 * spacing) ||
          separates(step < 0 ? k : k - 1)) break;
      found.push(geometries[k]);
    }
  }
  return found.sort((a, b) => a.lines[0] - b.lines[0]);
}

/**
 * Barline x positions of this staff agreed by other staves of its system; []
 * when not usable. Call with an array of siblings (and optionally a Map that
 * caches each staff's strokes for one page), or with the two neighbours.
 */
export function corroboratedEnds(gray, width, height, staff, before, after) {
  const siblings = Array.isArray(before) ? before : [before, after].filter(Boolean);
  const memo = Array.isArray(before) && after instanceof Map ? after : new Map();
  const ordered = [staff, ...siblings.filter((it) => it !== staff)].sort((a, b) => a.lines[0] - b.lines[0]);
  const system = systemStaves(ordered, ordered.indexOf(staff));
  const spacing = staff.spacing;
  if (system.length === 0 || (system.length === 1 && !sameExtent(system[0], staff, 3 * spacing))) return [];

  const strokesOf = (s) => strokesFor(gray, width, height, s, memo);
  const own = strokesOf(staff).filter((stroke) => stroke.x > staff.left + 5 * spacing);
  const meetsOn = (stroke, other) => strokesOf(other).some((it) => meets(stroke, it, spacing));
  // This staff's strokes seen on at least needed of the staves, as barline ends.
  const endsAgreed = (staves, needed) => {
    const ends = [];
    for (const stroke of own) {
      if (staves.filter((other) => meetsOn(stroke, other)).length < needed) continue;
      // Collapse the two strokes of a double/final barline.
      if (ends.length > 0 && stroke.x - ends[ends.length - 1] < 1.2 * spacing) ends[ends.length - 1] = stroke.x;
      else ends.push(stroke.x);
    }
    if (ends.length < 2 || ends.length > 32 || staff.right - ends[ends.length - 1] > 3 * spacing) return [];
    return ends;
  };
  const byAll = endsAgreed(system, Math.min(2, system.length));
  const pair = coherentPair(staff, system, own, endsAgreed, meetsOn);
  return pair.length > byAll.length ? pair : byAll;
}

/**
 * Ends shared with one neighbouring staff only, as between the two staves of a
 * system when another two-staff system with other barlines is close by: []
 * unless the rest of the nearby staves show different barlines from them.
 */
function coherentPair(staff, system, own, endsAgreed, meetsOn) {
  const spacing = staff.spacing;
  const at = system.filter((it) => it.lines[0] < staff.lines[0]).length;
  let best = [];
  for (const partner of [system[at - 1], system[at]]) {
    if (!partner || !sameExtent(partner, staff, 3 * spacing)) continue;
    const ends = endsAgreed([partner], 1);
    // The closing barline lines up across systems of one width: judge the rest.
    const inner = own.filter((stroke) => ends.includes(stroke.x) && staff.right - stroke.x > 3 * spacing);
    if (inner.length === 0) continue;
    const shares = (other) => inner.filter((stroke) => meetsOn(stroke, other)).length > inner.length / 2;
    if (system.some((other) => other !== partner && shares(other))) continue;
    if (ends.length > best.length) best = ends;
  }
  return best;
}

/** True when sibling has a stroke in line with each of this staff's barline ends. */
export function sharesBarlines(gray, width, height, staff, sibling, ends, memo = new Map()) {
  const others = strokesFor(gray, width, height, sibling, memo);
  return strokesFor(gray, width, height, staff, memo)
    .filter((stroke) => ends.includes(stroke.x))
    .every((stroke) => others.some((other) => meets(stroke, other, staff.spacing)));
}

function strokesFor(gray, width, height, staff, memo) {
  let found = memo.get(staff);
  if (!found) memo.set(staff, found = verticals(gray, width, height, staff));
  return found;
}

/** A barline is square to the staves, so on a tilted page its x moves with y. */
function meets(stroke, other, spacing) {
  const slope = (stroke.slope + other.slope) / 2;
  return Math.abs(other.x - slope * (stroke.yMid - other.yMid) - stroke.x) <= Math.max(3.5, spacing * 0.7);
}

/** dy/dx of the staff lines around x, over about one profile step each side. */
function slopeAt(staff, x) {
  const profile = staff.profile;
  if (!profile || profile.length < 2) return 0;
  const first = profile[0][0], last = profile[profile.length - 1][0];
  const reach = (last - first) / (profile.length - 1);
  const centre = Math.min(Math.max(x, first), last);
  const a = Math.max(first, centre - reach), b = Math.min(last, centre + reach);
  if (!(b > a)) return 0;
  const slope = (staffOffsetAt(staff, b) - staffOffsetAt(staff, a)) / (b - a);
  return Math.min(Math.max(slope, -MAX_SLOPE), MAX_SLOPE);
}

/** The line through (x, staff middle) square to the staff lines at x. */
function strokeAt(staff, x, width, height) {
  const lines = staffLinesAt(staff, x);
  const first = lines[0], last = lines[lines.length - 1];
  const inset = staff.spacing * 0.1;
  const top = Math.min(Math.max(Math.round(first + inset), 0), height - 1);
  const bottom = Math.min(Math.max(Math.round(last - inset), top + 1), height);
  const slope = slopeAt(staff, x), yMid = (first + last) / 2;
  const column = (y) => Math.min(Math.max(Math.round(x - slope * (y - yMid)), 1), width - 2);
  return { x, yMid, slope, lines, top, bottom, column };
}

/** Strokes spanning the whole staff with nothing attached: x at the middle, that y, and the slope. */
function verticals(gray, width, height, staff) {
  const peaks = [];
  for (let x = Math.max(1, staff.left); x < Math.min(width - 1, staff.right + 1); x++) {
    const { lines, top, bottom, column } = strokeAt(staff, x, width, height);
    let dark = 0;
    for (let y = top; y < bottom; y++) {
      const o = y * width + column(y);
      if (gray[o - 1] < 130 || gray[o] < 130 || gray[o + 1] < 130) dark++;
    }
    // A stem of normal length stops short of one of the outer lines.
    if (dark / (bottom - top) >= 0.95 && standsClear(gray, width, height, staff.spacing, lines, top, bottom, column)) {
      peaks.push(x);
    }
  }
  const result = [];
  let start = 0;
  while (start < peaks.length) {
    let end = start;
    while (end + 1 < peaks.length && peaks[end + 1] - peaks[end] <= 3) end++;
    if (peaks[end] - peaks[start] <= Math.max(5.0, 1.5 * staff.spacing)) {
      const { x, yMid, slope } = strokeAt(staff, (peaks[start] + peaks[end]) >> 1, width, height);
      result.push({ x, yMid, slope });
    }
    start = end + 1;
  }
  return result;
}

/**
 * False for note stems and time-signature digits, which line up across the
 * staves of a system as barlines do: no notehead or beam may stick out of the
 * stroke, and the space just left of it must be mostly blank (a double
 * barline's left stroke passes, whatever follows on the right).
 */
function standsClear(gray, width, height, spacing, lines, top, bottom, column) {
  const dark = (x, y) => x >= 0 && x < width && gray[y * width + x] < 130;
  const onLine = (y) => lines.some((line) => Math.abs(y - line) <= 0.25 * spacing);
  const reach = Math.round(0.8 * spacing);
  const first = Math.max(0, Math.round(lines[0] - 0.5 * spacing));
  const last = Math.min(height, Math.round(lines[lines.length - 1] + 0.5 * spacing));
  let rows = 0, attached = 0;
  for (let y = first; y < last; y++) {
    if (onLine(y)) continue;
    const x = column(y);
    rows++;
    for (const side of [-1, 1]) {
      let run = 0;
      while (run < reach && dark(x + side * (run + 1), y)) run++;
      if (run >= reach) { attached++; break; }
    }
  }
  if (attached > 0.12 * rows) return false;
  const near = Math.round(0.35 * spacing), far = Math.round(0.9 * spacing);
  let inner = 0, crowded = 0;
  for (let y = top; y < bottom; y++) {
    if (onLine(y)) continue;
    const x = column(y);
    inner++;
    for (let d = near; d <= far; d++) if (dark(x - d, y)) { crowded++; break; }
  }
  return crowded <= 0.3 * inner;
}

/**
 * Count only populated measures, with the same lower-staff filter as Dart.
 * symbols: [rhythm, pitch, lift, position, articulation, slur, ...].
 */
export function measureCount(symbols) {
  let populated = false, count = 0;
  for (const s of symbols) {
    const rhythm = s[0];
    if (rhythm.endsWith('barline')) {
      if (populated) count++;
      populated = false;
    } else if (s[3] !== 'lower' && (rhythm.startsWith('note_') || rhythm.startsWith('rest_'))) {
      populated = true;
    }
  }
  return count + (populated ? 1 : 0);
}
