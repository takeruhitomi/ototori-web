/*
 * Snaps recognised tokens onto the page image. Port of the 音鳥 Android
 * app's SymbolPlacement.kt (layout version 5, bar-level DP note placement).
 *
 * - Staff lines are measured at the start of the staff and at every barline
 *   (heights of the five lines there), so a tilted or slightly bent staff is
 *   followed bar by bar; between two barlines the lines are interpolated.
 * - Barlines snap to the nearest full-height vertical line. The final barline
 *   prefers the staff's right edge (a chord stem can look like a barline),
 *   and suspicious internal/final barlines are refined against staff-wide
 *   vertical-line candidates.
 * - Each bar is split into timed events (chords and rests); durations give
 *   the expected beat fraction of every event.
 * - For every note chord, the whole bar is scanned for printed noteheads at
 *   each member's pitch. Local maxima become candidate chord positions;
 *   each candidate is scored by a fast head scorer, the decoder attention
 *   (capped penalty), the expected beat position and the bar's background
 *   ink baseline.
 * - A monotone DP chooses one candidate or UNSNAPPED per chord with hard
 *   minimum spacing between consecutive chords. Unsnapped runs are placed
 *   afterwards by beat interpolation between their snapped neighbours, so
 *   they cannot overlap or sit on top of a neighbour.
 *
 * mask is 1 for ink (omr-image.js inkMask). Tokens: {rhythm, pitch, x|null}
 * with x in page pixels. A place (TokenPlace) is
 * {x, y|null, confidence, snapped, lines|null}; placeToList gives the stored form.
 */
const BARLINES = new Set(['barline', 'doublebarline', 'bolddoublebarline', 'repeatStart', 'repeatEnd', 'repeatEndStart']);

const r1 = (v) => Math.round(v * 10) / 10;

/** TokenPlace.toList: [x, y|null, confidence, snapped, ...five line heights]. */
export function placeToList(p) {
  if (p == null) return null;
  const out = [r1(p.x), p.y == null ? null : r1(p.y), Math.round(p.confidence * 100) / 100, p.snapped];
  if (p.lines) for (const v of p.lines) out.push(r1(v));
  return out;
}

const tokenPlace = (x, y, confidence, snapped, lines = null) => ({ x, y, confidence, snapped, lines });

const LETTERS = 'CDEFGAB';

/** Diatonic step number of "C5" etc. */
export function diatonic(pitch) {
  const m = /^([A-G])(\d)$/.exec(pitch);
  return m ? Number(m[2]) * 7 + LETTERS.indexOf(m[1]) : null;
}

/** Diatonic step of the bottom staff line for a clef token (clef_G2, clef_F4, clef_C3, ...). */
export function clefBottom(rhythm) {
  const m = /^clef_([GFC])(\d)/.exec(rhythm);
  if (!m) return null;
  const clefPitch = m[1] === 'G' ? diatonic('G4') : m[1] === 'F' ? diatonic('F3') : diatonic('C4');
  return clefPitch - 2 * (Number(m[2]) - 1);
}

function hollow(rhythm) {
  const code = rhythm.replace(/^note_/, '').replace(/G/g, '').replace(/\.+$/, '');
  return code === '1' || code === '2' || code === '0';
}

function isNote(rhythm) { return rhythm.startsWith('note_'); }
function isRest(rhythm) { return rhythm.startsWith('rest_'); }

/** Duration of a note/rest rhythm in quarter beats (grace notes are 0). */
function durationBeats(rhythm) {
  const m = /^(\d+)(G?)(\.{0,2})$/.exec(rhythm.slice(rhythm.indexOf('_') + 1));
  if (!m) return 0;
  if (m[2] === 'G') return 0;
  const base = parseInt(m[1], 10);
  let dur = 4 / (base === 0 ? 1 : base);
  let inc = dur;
  for (let i = 0; i < m[3].length; i++) { inc /= 2; dur += inc; }
  return dur;
}

export const DEFAULTS = {
  minGap: 1.15,       // space between consecutive non-grace chords
  graceGap: 0.8,      // space when either neighbour is a grace chord
  edgeGap: 0.4,       // reserve from barline to nearest chord / boundary sentinel
  scanMargin: 0.45,   // bar search excludes a strip next to the barline
  dyFactors: [0.0, -0.08, 0.08],
  profileStep: 2,     // scan spacing (px) for the fast head profile
  profileDy: [0.0],   // vertical offsets used for candidate detection (exact eval uses dyFactors)
  secondOffset: 0.95, // space offset allowed for a printed second in a chord
  secondSearch: 1.3,  // per-member search half-width around the chord x (sp)
  candidateCut: 0.42, // minimum fast combined head score for a peak
  maxCandidates: 10,
  beamRatio: 0.7,     // background > ratio * chosen => beam/staff line, not a head
  visWeight: 1.0,
  attWeight: 0.22,
  attCap: 2.0,        // cap attention distance (sp)
  beatWeight: 0.12,
  beatCap: 3.0,
  spaceWeight: 0.035,
  spaceCap: 2.0,
  unsnappedCost: 0.22,
  beatPadLeft: 1.0,
  beatPadRight: 0.8,
  attNudge: 0.35,
};

/* ------------------------------------------------------------------ */
/* Fast head scorer: precomputed ellipse row spans over the mask.       */
/* ------------------------------------------------------------------ */

function makeFastTable(sp, isHollow) {
  const rx = 0.6 * sp, ry = 0.48 * sp;
  const R = Math.ceil(ry);
  const rows = [];
  for (let dy = -R; dy <= R; dy++) {
    const dyN = dy / ry;
    if (Math.abs(dyN) > 1) continue;
    const outerHalf = Math.floor(rx * Math.sqrt(Math.max(0, 1 - dyN * dyN)) + 1e-9);
    if (outerHalf < 0) continue;
    let coreHalf = -1;
    if (Math.abs(dyN) <= 0.72) {
      coreHalf = Math.floor(0.75 * rx * Math.sqrt(Math.max(0, 1 - (dyN / 0.72) * (dyN / 0.72))) + 1e-9);
    }
    rows.push({ dy, outerHalf, coreHalf });
  }
  return { rows, isHollow };
}

/**
 * Ink inside a notehead-sized ellipse (filled core) or in its rim (hollow),
 * the weaker of the left and right halves: a head is inked on both sides,
 * while a stem, barline or accidental beside it fills only one.
 */
function fastHeadScore(mask, width, height, cx, cy, table) {
  const ci = Math.round(cx);
  const cyi = Math.round(cy);
  const rows = table.rows;
  let inkL = 0, totL = 0, inkR = 0, totR = 0;
  if (!table.isHollow) {
    for (let r = 0; r < rows.length; r++) {
      const row = rows[r];
      const ch = row.coreHalf;
      if (ch < 0) continue;
      const yy = cyi + row.dy;
      if (yy < 0 || yy >= height) continue;
      const yb = yy * width;
      let a = ci - ch, b = ci - 1;
      if (b >= 0 && a < width) {
        if (a < 0) a = 0;
        if (b >= width) b = width - 1;
        if (b >= a) {
          totL += b - a + 1;
          for (let p = yb + a, e = yb + b; p <= e; p++) if (mask[p] !== 0) inkL++;
        }
      }
      a = ci; b = ci + ch;
      if (b >= 0 && a < width) {
        if (a < 0) a = 0;
        if (b >= width) b = width - 1;
        if (b >= a) {
          totR += b - a + 1;
          for (let p = yb + a, e = yb + b; p <= e; p++) if (mask[p] !== 0) inkR++;
        }
      }
    }
  } else {
    for (let r = 0; r < rows.length; r++) {
      const row = rows[r];
      const oh = row.outerHalf, ch = row.coreHalf;
      const yy = cyi + row.dy;
      if (yy < 0 || yy >= height) continue;
      const yb = yy * width;
      let lx0, lx1, rx0, rx1;
      if (ch >= 0) { lx0 = ci - oh; lx1 = ci - ch - 1; rx0 = ci + ch + 1; rx1 = ci + oh; }
      else { lx0 = ci - oh; lx1 = ci - 1; rx0 = ci; rx1 = ci + oh; }
      if (lx1 >= lx0 && lx1 >= 0 && lx0 < width) {
        let a = lx0, b = lx1;
        if (a < 0) a = 0;
        if (b >= width) b = width - 1;
        if (b >= a) {
          totL += b - a + 1;
          for (let p = yb + a, e = yb + b; p <= e; p++) if (mask[p] !== 0) inkL++;
        }
      }
      if (rx1 >= rx0 && rx1 >= 0 && rx0 < width) {
        let a = rx0, b = rx1;
        if (a < 0) a = 0;
        if (b >= width) b = width - 1;
        if (b >= a) {
          totR += b - a + 1;
          for (let p = yb + a, e = yb + b; p <= e; p++) if (mask[p] !== 0) inkR++;
        }
      }
    }
  }
  if (totL === 0 || totR === 0) return 0;
  const fL = inkL / totL, fR = inkR / totR;
  return fL < fR ? fL : fR;
}

/* ------------------------------------------------------------------ */
/* Staff line model (unchanged from v4).                               */
/* ------------------------------------------------------------------ */

/** Staff lines measured at several x, interpolated in straight lines between them. */
class LineModel {
  constructor(mask, width, height, base, left, right) {
    Object.assign(this, { mask, width, height, base, left, right });
    this.sp = (base[4] - base[0]) / 4;
    this.points = [];  // [x, lines], sorted by x (Kotlin sortedMapOf)
  }

  reset() { this.points = []; }

  at(x) {
    const p = this.points;
    if (p.length === 0) return this.base;
    let lower = null, upper = null;
    for (const e of p) { if (e[0] < x + 1e-9) lower = e; }          // headMap(x + 1e-9).lastKey
    for (const e of p) { if (e[0] >= x) { upper = e; break; } }      // tailMap(x).firstKey
    if (lower == null) return upper[1];
    if (upper == null || upper[0] === lower[0]) return lower[1];
    const t = (x - lower[0]) / (upper[0] - lower[0]);
    const a = lower[1], b = upper[1];
    return a.map((v, k) => v + t * (b[k] - v));
  }

  /** Nearest measured x (first in x order on ties), or null. */
  nearest(x) {
    let best = null, bestD = Infinity;
    for (const [k] of this.points) { const d = Math.abs(k - x); if (d < bestD) { bestD = d; best = k; } }
    return best;
  }

  /** Measure at xs, each guessed from the nearest measured point (tilt allowance grows with distance). */
  measureAll(xs) {
    const pending = xs.filter((x) => x >= this.left && x <= this.right);
    while (pending.length > 0) {
      let next = 0, bestD = Infinity;
      pending.forEach((x, i) => {
        const d = this.points.length === 0 ? Math.abs(x - (this.left + this.right) / 2) : Math.abs(this.nearest(x) - x);
        if (d < bestD) { bestD = d; next = i; }
      });
      const [x] = pending.splice(next, 1);
      this.measure(x);
    }
  }

  measure(x) {
    const nearest = this.nearest(x);
    const guess = nearest == null ? this.base : this.points.find((e) => e[0] === nearest)[1];
    const range = nearest == null ? 2.0 * this.sp : Math.min(2.5 * this.sp, 0.4 * this.sp + 0.07 * Math.abs(x - nearest));
    const fitted = this.fit(x, guess, range);
    if (fitted == null) return;
    const existing = this.points.findIndex((e) => e[0] === x);
    if (existing >= 0) { this.points[existing][1] = fitted; return; }
    let at = this.points.findIndex((e) => e[0] > x);
    if (at < 0) at = this.points.length;
    this.points.splice(at, 0, [x, fitted]);
  }

  /** Best vertical shift of the five lines in a narrow window, then each line refined. */
  fit(x, guess, range) {
    const { mask, width, height, sp } = this;
    const half = Math.max(3, Math.round(1.5 * sp));
    const x0 = Math.max(Math.max(0, this.left), Math.round(x) - half);
    const x1 = Math.min(Math.min(width, this.right), Math.round(x) + half);
    if (x1 - x0 < 3) return null;
    const yLo = Math.max(0, Math.trunc(guess[0] - range - sp));
    const yHi = Math.min(height - 1, Math.trunc(guess[4] + range + sp) + 1);
    if (yHi <= yLo) return null;
    const ink = new Float64Array(yHi - yLo + 1);
    for (let y = yLo; y <= yHi; y++) {
      let c = 0;
      for (let xx = x0; xx < x1; xx++) if (mask[y * width + xx] !== 0) c++;
      ink[y - yLo] = c / (x1 - x0);
    }
    const rowInk = (y) => (y < yLo || y > yHi ? 0 : ink[y - yLo]);
    const near = (y) => { const r = Math.round(y); return Math.max(rowInk(r - 1), Math.max(rowInk(r), rowInk(r + 1))); };
    let bestD = 0, best = -1;
    const r = Math.round(range);
    for (let d = -r; d <= r; d++) {
      let s = 0;
      for (const g of guess) s += near(g + d);
      s -= 0.002 * Math.abs(d);
      if (s > best) { best = s; bestD = d; }
    }
    if (best / 5 < 0.4) return null;  // no staff lines here (text, a gap)
    return guess.map((g) => {
      const c = g + bestD;
      const lo = Math.round(c - 0.3 * sp), hi = Math.round(c + 0.3 * sp);
      let peak = -Infinity;
      for (let y = lo; y <= hi; y++) peak = Math.max(peak, rowInk(y));
      let sw = 0, sy = 0;
      for (let y = lo; y <= hi; y++) { const v = rowInk(y); if (v >= 0.6 * peak) { sw += v; sy += v * y; } }
      return sw > 0 ? sy / sw : c;
    });
  }
}

/** Nearest full-height vertical line to x: [x or null, confidence]. */
function snapBarline(mask, width, height, lines, x, sp, left, right) {
  const top = Math.max(0, Math.round(lines[0])), bottom = Math.min(height - 1, Math.round(lines[4]));
  if (bottom <= top) return [null, 0];
  const c0 = Math.max(Math.max(0, left - 1), Math.trunc(x - 2.5 * sp));
  const c1 = Math.min(Math.min(width - 1, right + 1), Math.trunc(x + 3.5 * sp));
  const fill = new Float64Array(Math.max(0, c1 - c0 + 1));
  for (let k = 0; k < fill.length; k++) {
    const c = c0 + k;
    let n = 0;
    for (let y = top; y <= bottom; y++) {
      // Tolerate a pixel of skew: ink in this or a neighbouring column.
      const o = y * width + c;
      if (mask[o] !== 0 || (c > 0 && mask[o - 1] !== 0) || (c + 1 < width && mask[o + 1] !== 0)) n++;
    }
    fill[k] = n / (bottom - top + 1);
  }
  const runs = [];
  let k = 0;
  while (k < fill.length) {
    if (fill[k] < 0.92) { k++; continue; }
    const s = k;
    while (k < fill.length && fill[k] >= 0.92) k++;
    if (k - s <= 1.2 * sp + 2) runs.push([s, k - 1]);
  }
  if (runs.length === 0) return [null, 0];
  const centers = runs.map(([s, e]) => c0 + (s + e) / 2);
  let bi = 0;
  for (let i = 1; i < centers.length; i++) if (Math.abs(centers[i] - x) < Math.abs(centers[bi] - x)) bi = i;
  const best = centers[bi];
  let peak = 0;
  for (let i = runs[bi][0]; i <= runs[bi][1]; i++) peak = Math.max(peak, fill[i]);
  const strong = peak >= 0.97;
  const conf = centers.some((c) => Math.abs(c - best) > 0.8 * sp) ? 0.6  // several lines within reach
    : strong ? 1.0 : 0.8;
  return [best, conf];
}

/** Staff-wide vertical-line candidates (columns filled across the staff lines). */
function verticalLineCandidates(mask, width, height, model, left, right) {
  const x0 = Math.max(0, Math.floor(left));
  const x1 = Math.min(width - 1, Math.ceil(right));
  const n = Math.max(0, x1 - x0 + 1);
  if (n <= 0) return [];
  const fill = new Float32Array(n);
  for (let j = 0; j < n; j++) {
    const x = x0 + j;
    const l = model.at(x);
    const top = Math.max(0, Math.round(l[0]));
    const bottom = Math.min(height - 1, Math.round(l[4]));
    if (bottom <= top) continue;
    let count = 0;
    for (let y = top; y <= bottom; y++) {
      const o = y * width + x;
      if (mask[o] !== 0 || (x > 0 && mask[o - 1] !== 0) || (x + 1 < width && mask[o + 1] !== 0)) count++;
    }
    fill[j] = count / (bottom - top + 1);
  }
  const runs = [];
  let j = 0;
  const maxW = 1.2 * model.sp + 2;
  while (j < n) {
    if (fill[j] < 0.92) { j++; continue; }
    const s = j;
    let peak = 0;
    while (j < n && fill[j] >= 0.92) { if (fill[j] > peak) peak = fill[j]; j++; }
    const e = j - 1;
    if (e - s + 1 <= maxW) runs.push({ x: x0 + (s + e) / 2, width: e - s + 1, peak });
  }
  return runs;
}

/* ------------------------------------------------------------------ */
/* Main entry                                                          */
/* ------------------------------------------------------------------ */

/** SymbolPlacement.place: one place (or null) per token. */
export function place(mask, width, height, lines, left, right, tokens, options = {}) {
  if (lines.length !== 5 || tokens.length === 0) return tokens.map(() => null);
  const P = options.__defaults ? options : { ...DEFAULTS, ...options };
  const model = new LineModel(mask, width, height, lines, left, right);
  const spBase = model.sp;

  // 1. Staff lines at the start and at each barline (attention x first).
  // Measuring starts near the middle of the staff and walks outwards, so a
  // tilt accumulates gradually.
  const start = left + model.sp;
  const end = right - model.sp;
  const bars = [];
  tokens.forEach((t, i) => { if (BARLINES.has(t.rhythm) && t.x != null) bars.push(i); });
  model.measureAll([start, end, ...bars.map((i) => tokens[i].x)]);

  // 2. Barlines snap to the vertical line; re-measure the lines there.
  const out = new Array(tokens.length).fill(null);
  const snappedBars = [];
  for (const i of bars) {
    const x = tokens[i].x;
    let [bx, conf] = snapBarline(mask, width, height, model.at(x), x, model.sp, left, right);
    if (i === bars[bars.length - 1]) {
      // The final barline sits at the staff's right edge, but the decoder's
      // attention often lands on the last chord (or earlier). A chord stem can
      // look like a full-height vertical line, so prefer a strong line near the
      // right edge when the nearest-line snap landed elsewhere.
      const [ex, econf] = snapBarline(mask, width, height, model.at(right), right - 1.0, model.sp, left, right);
      if (ex != null && Math.abs(ex - right) <= 4.0 * model.sp &&
          (bx == null || Math.abs(bx - right) > Math.abs(ex - right) + 0.3 * model.sp)) {
        bx = ex; conf = econf;
      }
    }
    snappedBars.push(bx ?? x);
    out[i] = tokenPlace(bx ?? x, null, conf, bx != null);
  }

  // 2b. Refine suspicious barlines (unsnapped, or left of the bar's last note).
  // The decoder's barline attention is biased left and can miss by many spaces;
  // search the gap between the last note of this bar and the first note of the
  // next bar for a vertical line using the staff-wide candidate list.
  {
    const prevAtt = new Array(tokens.length).fill(null);
    const nextAtt = new Array(tokens.length).fill(null);
    let lastNote = null;
    for (let i = 0; i < tokens.length; i++) {
      const t = tokens[i];
      if (BARLINES.has(t.rhythm)) { prevAtt[i] = lastNote; lastNote = null; }
      else if ((isNote(t.rhythm) || isRest(t.rhythm)) && t.x != null) lastNote = t.x;
    }
    let nextNote = null;
    for (let i = tokens.length - 1; i >= 0; i--) {
      const t = tokens[i];
      if (BARLINES.has(t.rhythm)) { nextAtt[i] = nextNote; nextNote = null; }
      else if ((isNote(t.rhythm) || isRest(t.rhythm)) && t.x != null) nextNote = t.x;
    }
    const suspect = [];
    for (let bi = 0; bi < bars.length; bi++) {
      const i = bars[bi], p = out[i];
      const isLast = bi === bars.length - 1;
      let need = !p.snapped;
      if (!need && prevAtt[i] != null && prevAtt[i] > p.x + 0.5 * model.sp) need = true;
      if (!need && isLast && Math.abs(right - p.x) > 4.0 * model.sp) need = true;
      if (need) suspect.push({ bi, i, isLast });
    }
    if (suspect.length > 0) {
      const candidates = verticalLineCandidates(mask, width, height, model, left, right);
      for (const s of suspect) {
        const i = s.i;
        const prev = prevAtt[i], next = nextAtt[i];
        let lo, hi, prior;
        if (s.isLast) {
          lo = Math.max(prev != null ? prev + 0.7 * model.sp : left, right - 7.0 * model.sp);
          hi = right + 0.5 * model.sp;
          prior = right;
        } else {
          lo = prev != null ? prev + 0.7 * model.sp : left + 0.5 * model.sp;
          hi = next != null ? next + 1.5 * model.sp : right;
          prior = next != null ? next - 2.2 * model.sp : (out[i].x + 1.5 * model.sp);
        }
        if (hi < lo) continue;
        let best = null, bestScore = Infinity;
        for (const c of candidates) {
          if (c.x < lo || c.x > hi) continue;
          const d = Math.abs(c.x - prior) / model.sp;
          const score = d + (c.peak < 0.97 ? 0.6 : 0) + (s.isLast ? (right - c.x) / (7 * model.sp) : 0);
          if (score < bestScore) { bestScore = score; best = c; }
        }
        if (best) {
          snappedBars[s.bi] = best.x;
          out[i] = tokenPlace(best.x, null, best.peak >= 0.97 ? 1.0 : 0.8, true);
        }
      }
    }
  }
  model.reset();
  model.measureAll([start, end, ...snappedBars]);
  for (const i of bars) out[i] = { ...out[i], lines: model.at(out[i].x) };

  // Lazy staff geometry / head profiles shared by all bars of the staff.
  const geom = buildStaffGeometry(model, left, right, width);
  const profileCache = new Map();
  const profileKey = (step, hol, grace) => `${step}|${hol ? 'h' : 'f'}|${grace ? 'g' : 'n'}`;
  const tables = {
    fn: makeFastTable(spBase, false),
    hn: makeFastTable(spBase, true),
    fg: makeFastTable(spBase * 0.7, false),
    hg: makeFastTable(spBase * 0.7, true),
  };
  const tableFor = (hol, grace) => tables[(hol ? 'h' : 'f') + (grace ? 'g' : 'n')];
  const pStep = P.profileStep;
  const getProfile = (step, hol, grace) => {
    const key = profileKey(step, hol, grace);
    let arr = profileCache.get(key);
    if (arr) return arr;
    const pN = Math.ceil(geom.n / pStep);
    arr = new Float32Array(pN);
    const table = tableFor(hol, grace);
    const profileDy = P.profileDy;
    for (let i = 0; i < pN; i++) {
      const j = Math.min(geom.n - 1, i * pStep);
      const sp = geom.sp[j];
      const cy0 = geom.line4[j] - step * sp / 2;
      let best = 0;
      for (let d = 0; d < profileDy.length; d++) {
        const s = fastHeadScore(mask, width, height, geom.x0 + j, cy0 + profileDy[d] * sp, table);
        if (s > best) best = s;
      }
      arr[i] = best;
    }
    profileCache.set(key, arr);
    return arr;
  };

  // 3. Process bar segments in token order.
  let bottomLine = diatonic('E4');
  let startGiven = false;
  const tokenBottom = new Array(tokens.length);
  const segPlan = [];
  let segStart = 0;
  let segLeft = left;
  for (const b of bars) {
    segPlan.push({ start: segStart, end: b - 1, leftX: segLeft, rightX: out[b].x });
    segStart = b + 1;
    segLeft = out[b].x;
  }
  if (segStart < tokens.length) segPlan.push({ start: segStart, end: tokens.length - 1, leftX: segLeft, rightX: right });

  for (const seg of segPlan) {
    if (seg.end < seg.start) continue;
    const events = [];
    let pendingChord = false;
    let cursor = 0;
    let headerAtt = null;
    let seenTimed = false;
    for (let i = seg.start; i <= seg.end; i++) {
      const t = tokens[i], r = t.rhythm;
      if (r === 'chord') { pendingChord = true; out[i] = null; continue; }
      if (r.startsWith('clef_')) {
        const bottom = clefBottom(r);
        if (bottom != null) bottomLine = bottom;
        if (!seenTimed && t.x != null && (headerAtt == null || t.x > headerAtt)) headerAtt = t.x;
        if (!startGiven) { out[i] = tokenPlace(left, null, 1.0, true, model.at(start)); startGiven = true; }
        pendingChord = false;
        continue;
      }
      if (r.startsWith('keySignature_') || r.startsWith('timeSignature/')) {
        if (!seenTimed && t.x != null && (headerAtt == null || t.x > headerAtt)) headerAtt = t.x;
        pendingChord = false;
        continue;
      }
      if (isNote(r) || isRest(r)) {
        seenTimed = true;
        tokenBottom[i] = bottomLine;
        if (pendingChord && events.length > 0) {
          events[events.length - 1].tokenIdx.push(i);
          pendingChord = false;
        } else {
          events.push({ tokenIdx: [i] });
          pendingChord = false;
        }
        continue;
      }
      if (BARLINES.has(r)) { /* null-attention barline: not a segment boundary */ out[i] = null; pendingChord = false; continue; }
      // key signature / time signature / other header tokens stay null
    }
    // Finalize events: chord heads, durations, onset and beat fraction.
    for (const ev of events) {
      const heads = [];
      let firstAtt = null;
      for (const ti of ev.tokenIdx) {
        const t = tokens[ti];
        if (t.x != null && firstAtt == null) firstAtt = t.x;
        if (!isNote(t.rhythm)) continue;
        const d = diatonic(t.pitch);
        const att = t.x;
        heads.push({
          tokenIdx: ti, rhythm: t.rhythm, pitch: t.pitch, att,
          step: d == null ? null : d - tokenBottom[ti],
          hollow: hollow(t.rhythm), grace: t.rhythm.replace(/^note_/, '').includes('G'),
          valid: d != null,
        });
      }
      const validHeads = heads.filter((h) => h.valid);
      const durs = ev.tokenIdx.map((ti) => durationBeats(tokens[ti].rhythm)).filter((d) => d > 0);
      const duration = durs.length ? Math.min(...durs) : 0;
      const grace = duration === 0 && heads.length > 0 && heads.every((h) => h.grace);
      ev.heads = heads;
      ev.validHeads = validHeads;
      ev.kind = heads.length > 0 ? 'note' : 'rest';
      ev.onset = cursor;
      ev.duration = duration;
      ev.grace = grace;
      const atts = validHeads.map((h) => h.att).filter((a) => typeof a === 'number' && Number.isFinite(a)).sort((a, b) => a - b);
      ev.att = atts.length ? atts[atts.length >> 1] : (typeof firstAtt === 'number' ? firstAtt : null);
      if (duration > 0) cursor += duration;
    }
    const totalBeats = cursor > 0 ? cursor : 1;
    for (const ev of events) ev.frac = Math.max(0, Math.min(1, ev.onset / totalBeats));

    const noteEvs = events.filter((ev) => ev.validHeads.length > 0);
    // Rest tokens and note tokens without a usable pitch keep the v4 behaviour.
    for (const ev of events) {
      for (const ti of ev.tokenIdx) {
        const t = tokens[ti];
        if (isRest(t.rhythm)) {
          if (t.x != null) out[ti] = tokenPlace(t.x, null, 0, false);
        } else if (isNote(t.rhythm) && diatonic(t.pitch) == null) {
          if (t.x != null) out[ti] = tokenPlace(t.x, null, 0, false);
        }
      }
    }
    if (noteEvs.length === 0) continue;
    const contentLeft = headerAtt != null ? Math.max(seg.leftX, headerAtt) : seg.leftX;
    alignBar({
      barLeft: seg.leftX, beatLeft: contentLeft, barRight: seg.rightX, noteEvs,
      model, mask, width, height, geom, spBase, P, getProfile, tableFor, out, tokens,
    });
  }
  return out;
}

/* ------------------------------------------------------------------ */
/* Bar alignment                                                       */
/* ------------------------------------------------------------------ */

function buildStaffGeometry(model, left, right, width) {
  const x0 = Math.max(0, Math.floor(left));
  const x1 = Math.min(width - 1, Math.ceil(right));
  const n = Math.max(1, x1 - x0 + 1);
  const line4 = new Float32Array(n);
  const sp = new Float32Array(n);
  for (let j = 0; j < n; j++) {
    const l = model.at(x0 + j);
    line4[j] = l[4];
    sp[j] = (l[4] - l[0]) / 4;
  }
  return { x0, x1, n, line4, sp };
}

function medianOfRange(arr, j0, j1, excludeLo = -1, excludeHi = -1) {
  const vals = [];
  for (let j = j0; j <= j1; j++) {
    if (j >= excludeLo && j <= excludeHi) continue;
    vals.push(arr[j]);
  }
  if (!vals.length) return 0;
  vals.sort((a, b) => a - b);
  return vals[vals.length >> 1];
}

function confFromScore(raw, hol) {
  const low = hol ? 0.3 : 0.4, high = hol ? 0.65 : 0.85;
  return Math.min(Math.max((raw - low) / (high - low), 0), 1);
}

function alignBar(ctx) {
  const { barLeft, beatLeft, barRight, noteEvs, mask, width, height, geom, spBase, P,
    getProfile, tableFor, out, tokens } = ctx;
  const K = noteEvs.length;
  if (K === 0) return;
  const sp = spBase;
  const pStep = P.profileStep;
  const scoreHead = (x, yVal, hol, grace) =>
    fastHeadScore(mask, width, height, x, yVal, tableFor(hol, grace));

  // Bar search column range (staff geometry indices).
  const xLo = Math.max(geom.x0, Math.ceil(barLeft + P.scanMargin * sp));
  const xHi = Math.min(geom.x1, Math.floor(barRight - P.scanMargin * sp));
  if (xHi < xLo) {
    placeAllUnsnapped(ctx);
    return;
  }
  const jLo = xLo - geom.x0, jHi = xHi - geom.x0;
  const pLo = Math.ceil(jLo / pStep), pHi = Math.floor(jHi / pStep);
  if (pHi < pLo) {
    placeAllUnsnapped(ctx);
    return;
  }

  // Geometry helpers (use the staff geometry arrays instead of re-walking LineModel).
  const yOf = (step, x) => {
    let j = Math.round(x - geom.x0);
    if (j < 0) j = 0; else if (j >= geom.n) j = geom.n - 1;
    const s = geom.sp[j];
    return { y: geom.line4[j] - step * s / 2, sp: s };
  };
  const baselineCache = new Map();

  // Candidate list per event.
  const events = [];
  for (let k = 0; k < K; k++) {
    const ev = noteEvs[k];
    const members = ev.validHeads.map((h) => ({ ...h }));
    // A chord containing a printed second may be engraved in two columns
    // (the displaced group can include several heads), so every member may
    // use the +/- second offset when the chord has an adjacent-step pair.
    const second = hasSecond(members);
    const offsetCols = Math.max(1, Math.round((P.secondOffset * sp) / pStep));
    // Combined fast profile over the bar range.
    const arrs = members.map((m) => getProfile(m.step, m.hollow, m.grace));
    const baselines = arrs.map((arr) => {
      let b = baselineCache.get(arr);
      if (b === undefined) { b = medianOfRange(arr, pLo, pHi); baselineCache.set(arr, b); }
      return b;
    });
    let peakX = [];
    {
      const prof = new Float32Array(pHi - pLo + 1);
      for (let j = pLo; j <= pHi; j++) {
        let sum = 0;
        for (let mi = 0; mi < members.length; mi++) {
          const a = arrs[mi];
          let v = a[j];
          if (second) {
            if (j - offsetCols >= 0) v = Math.max(v, a[j - offsetCols]);
            if (j + offsetCols < a.length) v = Math.max(v, a[j + offsetCols]);
          }
          sum += v;
        }
        prof[j - pLo] = sum / members.length;
      }
      peakX = localMaxima(prof, P.candidateCut);
    }
    // Candidate refinement list.
    const cands = [];
    // Keep peaks sorted by score descending if too many.
    peakX.sort((a, b) => b.score - a.score);
    if (peakX.length > P.maxCandidates) peakX.length = P.maxCandidates;
    peakX.sort((a, b) => a.x - b.x);
    for (const pk of peakX) {
      const baseX = geom.x0 + (pLo + pk.x) * pStep;
      if (baseX < barLeft + P.scanMargin * sp - 1.5 - pStep || baseX > barRight - P.scanMargin * sp + 1.5 + pStep) continue;
      const headPlaces = [];
      let snappedCount = 0;
      let qualitySum = 0;
      for (let mi = 0; mi < members.length; mi++) {
        const m = members[mi];
        const hol = m.hollow;
        const barBaseline = baselines[mi];
        // Evaluate baseX, plus (for a printed second) the member's own profile
        // peaks within a small window either side of the chord x.
        const evalXs = [baseX];
        if (second) {
          const maxDx = P.secondSearch * sp;
          const baseIdx = Math.round((baseX - geom.x0) / pStep);
          const half = Math.ceil(maxDx / pStep);
          const arr = arrs[mi];
          let i0 = Math.max(1, baseIdx - half), i1 = Math.min(arr.length - 2, baseIdx + half);
          for (let j = i0; j <= i1; j++) {
            const v = arr[j];
            if (v < P.candidateCut) continue;
            if (arr[j - 1] > v || arr[j + 1] > v) continue;
            let b = j;
            while (b + 1 <= i1 + 1 && arr[b + 1] === v) b++;
            const x = geom.x0 + (j + b) * 0.5 * pStep;
            if (Math.abs(x - baseX) <= maxDx) evalXs.push(x);
            j = b;
          }
          for (const off of [-P.secondOffset * sp, P.secondOffset * sp]) {
            const x = baseX + off;
            if (Math.abs(off) <= maxDx) evalXs.push(x);
          }
        }
        let best = null;
        for (const x of evalXs) {
          if (x < barLeft + P.scanMargin * sp - 1.0 || x > barRight - P.scanMargin * sp + 1.0) continue;
          if (x < 0 || x >= width) continue;
          let rawBest = -1, dyBest = 0;
          for (const dyF of P.dyFactors) {
            const yInfo = yOf(m.step, x);
            const raw = scoreHead(x, yInfo.y + dyF * yInfo.sp, hol, m.grace);
            if (raw > rawBest || (raw === rawBest && Math.abs(dyF) < Math.abs(dyBest))) { rawBest = raw; dyBest = dyF; }
          }
          if (rawBest < 0) continue;
          // Background baseline from this member's fast profile over the whole bar.
          let conf = confFromScore(rawBest, hol);
          const beamHalved = barBaseline > P.beamRatio * rawBest;
          if (beamHalved) conf *= 0.5;
          const snapped = conf >= 0.5;
          if (!best || (snapped && !best.snapped) || (snapped === best.snapped && conf > best.conf)) {
            const yInfo = yOf(m.step, x);
            best = {
              tokenIdx: m.tokenIdx, pitch: m.pitch, step: m.step, hollow: hol,
              x, y: yInfo.y + dyBest * yInfo.sp, dy: dyBest, xOffset: x - baseX,
              raw: rawBest, conf, snapped, beamHalved,
            };
          }
        }
        if (!best) {
          const yInfo = yOf(m.step, baseX);
          best = { tokenIdx: m.tokenIdx, pitch: m.pitch, step: m.step, hollow: hol, x: baseX,
            y: yInfo.y, dy: 0, xOffset: 0, raw: 0, conf: 0, snapped: false, beamHalved: false };
        }
        headPlaces.push(best);
        if (best.snapped) { snappedCount++; qualitySum += best.conf; }
      }
      if (snappedCount === 0) continue;
      const quality = qualitySum / members.length;
      cands.push({ x: baseX, heads: headPlaces, quality, snappedCount, snappedMemberFrac: snappedCount / members.length });
    }
    // Dedupe nearby candidates.
    cands.sort((a, b) => a.x - b.x);
    const dedup = [];
    for (const c of cands) {
      const last = dedup[dedup.length - 1];
      if (last && c.x - last.x < 0.45 * sp) {
        if (c.quality > last.quality) dedup[dedup.length - 1] = c;
      } else dedup.push(c);
    }
    events.push({ ev, members, cands: dedup, att: ev.att, frac: ev.frac, grace: ev.grace });
  }

  // Expected x from beat fraction (start after any clef/key/time header).
  const interiorLeft = beatLeft + P.beatPadLeft * sp;
  const interiorRight = barRight - P.beatPadRight * sp;
  const interiorW = interiorRight - interiorLeft;
  for (const e of events) {
    const f = e.frac;
    e.expX = Math.abs(interiorW) > 1 ? interiorLeft + interiorW * f : (barLeft + barRight) / 2;
  }

  // Hard spacing between consecutive chords, including room reserved for
  // skipped (unsnapped) events that are placed afterwards by interpolation.
  const gapBetween = (a, b) => (a.grace || b.grace ? P.graceGap : P.minGap) * sp;
  const edgeGap = P.edgeGap * sp;
  const cumLeft = new Array(K);
  for (let k = 0; k < K; k++) {
    cumLeft[k] = (k === 0 ? edgeGap : cumLeft[k - 1] + gapBetween(events[k - 1].ev, events[k].ev));
  }
  const cumRight = new Array(K);
  for (let k = K - 1; k >= 0; k--) {
    cumRight[k] = (k === K - 1 ? edgeGap : cumRight[k + 1] + gapBetween(events[k].ev, events[k + 1].ev));
  }

  // DP over candidate nodes per event.
  const dp = new Array(K); // dp[k][ci] = {cost, prevK, prevCi, skipped}

  const nodeCost = (k, c) => {
    const e = events[k];
    let cost = -P.visWeight * c.quality;
    if (e.att != null && Number.isFinite(e.att)) {
      const d = Math.abs(c.x - e.att) / sp;
      cost += P.attWeight * Math.min(d, P.attCap);
    }
    const db = Math.abs(c.x - e.expX) / sp;
    cost += P.beatWeight * Math.min(db, P.beatCap);
    return cost;
  };

  for (let k = 0; k < K; k++) {
    const e = events[k];
    const list = [];
    for (let ci = 0; ci < e.cands.length; ci++) {
      const c = e.cands[ci];
      const nc = nodeCost(k, c);
      let best = { cost: Infinity, prevK: -1, prevCi: -1, skipped: k };
      // From sentinel left (events 0..k-1 skipped).
      if (c.x - barLeft >= cumLeft[k] - 1e-6) {
        const cost = nc + k * P.unsnappedCost;
        if (cost < best.cost) best = { cost, prevK: -1, prevCi: -1, skipped: k };
      }
      // From earlier snapped event j.
      for (let j = k - 1; j >= 0; j--) {
        const prevList = dp[j];
        const req = cumLeft[k] - cumLeft[j];
        for (let pj = 0; pj < prevList.length; pj++) {
          const prev = prevList[pj];
          if (!prev) continue;
          if (c.x - prev.x < req - 1e-6) continue;
          const skipped = k - j - 1;
          let cost = prev.cost + nc + skipped * P.unsnappedCost;
          // Soft expected spacing bonus.
          const expDiff = (e.expX - events[j].expX) / sp;
          const actDiff = (c.x - prev.x) / sp;
          cost += P.spaceWeight * Math.min(Math.abs(actDiff - expDiff), P.spaceCap);
          if (cost < best.cost) best = { cost, prevK: j, prevCi: pj, skipped };
        }
      }
      list.push(best.cost < Infinity ? { ...best, x: c.x, cand: c } : null);
    }
    dp[k] = list;
  }

  // Choose best end: trailing unsnapped costs + right edge requirement.
  let endCandidate = { cost: Infinity, k: -1, ci: -1 };
  for (let k = 0; k < K; k++) {
    const list = dp[k];
    for (let ci = 0; ci < list.length; ci++) {
      const st = list[ci];
      if (!st) continue;
      const remaining = K - 1 - k;
      let cost = st.cost + remaining * P.unsnappedCost;
      if (barRight - st.x < cumRight[k] - 1e-6) cost = Infinity;
      if (cost < endCandidate.cost) endCandidate = { cost, k, ci };
    }
  }
  // Compare with all-unsnapped path.
  const allUnsnappedCost = K * P.unsnappedCost;
  const chosen = new Array(K).fill(null); // candidate or null
  if (endCandidate.cost < allUnsnappedCost) {
    let k = endCandidate.k, ci = endCandidate.ci;
    while (k >= 0) {
      const st = dp[k][ci];
      const cand = events[k].cands[ci];
      chosen[k] = cand;
      const pk = st.prevK, pci = st.prevCi;
      k = pk; ci = pci;
    }
  }

  // Write places for snapped events.
  const eventBaseX = new Array(K).fill(null);
  for (let k = 0; k < K; k++) {
    const ev = noteEvs[k];
    const cand = chosen[k];
    if (!cand) continue;
    eventBaseX[k] = cand.x;
    const byToken = new Map(cand.heads.map((h) => [h.tokenIdx, h]));
    for (const h of ev.heads) {
      if (h.valid) {
        const hc = byToken.get(h.tokenIdx);
        if (!hc) continue;
        if (hc.snapped) {
          out[h.tokenIdx] = tokenPlace(hc.x, hc.y, hc.conf, true);
        } else {
          // Wrong pitch inside a snapped chord: same chord x, own pitch height, unsnapped.
          const info = yOf(h.step, cand.x);
          let rawBest = 0;
          for (const dyF of P.dyFactors) {
            const r = scoreHead(cand.x, info.y + dyF * info.sp, h.hollow, h.grace);
            if (r > rawBest) rawBest = r;
          }
          out[h.tokenIdx] = tokenPlace(cand.x, info.y, Math.min(confFromScore(rawBest, h.hollow), 0.49), false);
        }
      }
    }
  }

  // Post-placement for runs of unsnapped events: proportional beat
  // interpolation between the snapped neighbours, clamped to the feasible
  // minimum-gap range (never the old 0.6-sp overlap clamp).
  let k = 0;
  while (k < K) {
    if (chosen[k]) { k++; continue; }
    let runStart = k;
    while (k < K && !chosen[k]) k++;
    let runEnd = k - 1;
    const L = runStart - 1;
    const R = k;
    const hasL = L >= 0;
    const hasR = R < K;
    const leftSnapX = hasL ? eventBaseX[L] : null;
    const rightSnapX = hasR ? eventBaseX[R] : null;
    // Feasible lower/upper bounds from the snapped neighbours or bar edges.
    const m = runEnd - runStart + 1;
    const lo = new Array(m), hi = new Array(m);
    const gapAt = (idx) => (idx === 0
      ? (hasL ? gapBetween(noteEvs[L], noteEvs[runStart]) : edgeGap)
      : gapBetween(noteEvs[runStart + idx - 1], noteEvs[runStart + idx]));
    lo[0] = hasL ? leftSnapX + gapAt(0) : barLeft + edgeGap;
    for (let idx = 1; idx < m; idx++) lo[idx] = lo[idx - 1] + gapBetween(noteEvs[runStart + idx - 1], noteEvs[runStart + idx]);
    const rightGap = hasR ? gapBetween(noteEvs[runEnd], noteEvs[R]) : edgeGap;
    hi[m - 1] = hasR ? rightSnapX - rightGap : barRight - edgeGap;
    for (let idx = m - 2; idx >= 0; idx--) hi[idx] = hi[idx + 1] - gapBetween(noteEvs[runStart + idx], noteEvs[runStart + idx + 1]);

    // Reference span for proportional beat interpolation.
    const leftRef = hasL ? leftSnapX : beatLeft + P.beatPadLeft * sp;
    const rightRef = hasR ? rightSnapX : barRight - P.beatPadRight * sp;
    const fL = hasL ? noteEvs[L].frac : 0;
    const fR = hasR ? noteEvs[R].frac : 1;
    const targets = new Array(m);
    for (let idx = 0; idx < m; idx++) {
      const t = runStart + idx;
      const e = noteEvs[t];
      let fracT;
      if (fR > fL + 1e-9) fracT = Math.max(0, Math.min(1, (e.frac - fL) / (fR - fL)));
      else fracT = m === 1 ? 0.5 : (idx + 1) / (m + 1);
      const beatX = leftRef + (rightRef - leftRef) * fracT;
      let target = beatX;
      // Nudge toward attention only when it sits strictly inside the safe range.
      if (e.att != null && Number.isFinite(e.att) &&
          e.att > lo[idx] && e.att < hi[idx] &&
          Math.abs(e.att - beatX) <= 2.5 * sp) {
        target = beatX + P.attNudge * (e.att - beatX);
      }
      targets[idx] = target;
    }
    const ys = new Array(m);
    if (lo[m - 1] > hi[m - 1] + 1e-5) {
      // Not enough room for all minimum gaps (overfull/spurious tokens):
      // distribute evenly between the fixed neighbours.
      const start = hasL ? leftSnapX : lo[0];
      const end = hasR ? rightSnapX : hi[m - 1];
      for (let idx = 0; idx < m; idx++) ys[idx] = start + (end - start) * (idx + 1) / (m + 1);
    } else {
      for (let idx = 0; idx < m; idx++) {
        let v = Math.min(Math.max(targets[idx], lo[idx]), hi[idx]);
        if (idx > 0) v = Math.max(v, ys[idx - 1] + gapBetween(noteEvs[runStart + idx - 1], noteEvs[runStart + idx]));
        ys[idx] = Math.min(v, hi[idx]);
      }
    }
    // Write unsnapped event places.
    for (let idx = 0; idx < m; idx++) {
      const t = runStart + idx;
      const ev = noteEvs[t];
      const x = ys[idx];
      for (const h of ev.heads) {
        if (h.valid) {
          const info = yOf(h.step, x);
          let rawBest = 0;
          for (const dyF of P.dyFactors) {
            const r = scoreHead(x, info.y + dyF * info.sp, h.hollow, h.grace);
            if (r > rawBest) rawBest = r;
          }
          const conf = Math.min(confFromScore(rawBest, h.hollow), 0.49);
          out[h.tokenIdx] = tokenPlace(x, info.y, conf, false);
        }
      }
    }
  }
}

function placeAllUnsnapped(ctx) {
  const { barLeft, barRight, noteEvs, model, out, tokens } = ctx;
  const K = noteEvs.length;
  const sp = model.sp;
  const x0 = barLeft + 0.8 * sp, x1 = barRight - 0.8 * sp;
  for (let idx = 0; idx < K; idx++) {
    const ev = noteEvs[idx];
    const x = x0 + (x1 - x0) * (K === 1 ? 0.5 : (idx + 1) / (K + 1));
    for (const h of ev.heads) {
      if (h.valid) {
        const l = model.at(x);
        const s = (l[4] - l[0]) / 4;
        out[h.tokenIdx] = tokenPlace(x, l[4] - h.step * s / 2, 0, false);
      } else if (out[h.tokenIdx] == null && tokens[h.tokenIdx].x != null) {
        out[h.tokenIdx] = tokenPlace(tokens[h.tokenIdx].x, null, 0, false);
      }
    }
  }
}

function hasSecond(members) {
  for (let i = 0; i < members.length; i++) {
    for (let j = i + 1; j < members.length; j++) {
      if (Math.abs(members[i].step - members[j].step) === 1) return true;
    }
  }
  return false;
}

function localMaxima(prof, cut) {
  const out = [];
  const n = prof.length;
  let i = 0;
  while (i < n) {
    const v = prof[i];
    let b = i;
    while (b + 1 < n && prof[b + 1] === v) b++;
    if (v >= cut) {
      const leftOk = i === 0 || prof[i - 1] < v;
      const rightOk = b === n - 1 || prof[b + 1] < v;
      if (leftOk && rightOk && (i === 0 || prof[i - 1] <= v) && (b === n - 1 || prof[b + 1] <= v)) {
        out.push({ x: (i + b) / 2, score: v });
      }
    }
    i = b + 1;
  }
  return out;
}
