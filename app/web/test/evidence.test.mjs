// Node tests for barline evidence on straight, tilted and bowed pages (not deployed).
//
//   node --test "web/test/*.test.mjs"
import test from 'node:test';
import assert from 'node:assert/strict';
import { corroboratedEnds, sharesBarlines, systemStaves } from '../js/omr-evidence.js';

const WIDTH = 1920, HEIGHT = 1100, SP = 16, LEFT = 200, RIGHT = 1700;
const TOPS = [120, 280, 440, 600];
const BARS = [520, 800, 1090, 1380, RIGHT];

const straight = () => 0;
const tilted = (degrees) => (x) => Math.tan(degrees * Math.PI / 180) * (x - 950);
const bowed = (depth) => (x) => depth * ((x - 950) / 750) ** 2;

/** A blank page whose staves follow curve; strokes stay square to the staff lines. */
function page(curve = straight, tops = TOPS) {
  const gray = new Uint8Array(WIDTH * HEIGHT).fill(255);
  const slope = (x) => (curve(x + 1) - curve(x - 1)) / 2;
  const dot = (x, y) => {
    const px = Math.round(x), py = Math.round(y);
    if (px >= 0 && px < WIDTH && py >= 0 && py < HEIGHT) gray[py * WIDTH + px] = 0;
  };
  // (x, y) are on the level page: x along the staff, y down from the top.
  const put = (x, y) => {
    const s = slope(x), shiftedX = x - s * (y - 440);
    dot(shiftedX, y + curve(shiftedX));
  };
  const block = (x0, y0, x1, y1) => {
    for (let y = y0; y <= y1; y += 0.5) for (let x = x0; x <= x1; x += 0.5) put(x, y);
  };
  const staves = tops.map((top) => {
    // The staff ends move sideways with the barlines that close them.
    const left = Math.round(LEFT - slope(LEFT) * (top + 2 * SP - 440));
    const right = Math.round(RIGHT - slope(RIGHT) * (top + 2 * SP - 440));
    for (let x = left; x <= right; x++) for (let line = 0; line < 5; line++) {
      const y = top + line * SP + curve(x);
      dot(x, y);
      dot(x, y + 1);
    }
    const profile = [];
    for (let x = 180; x < RIGHT + 60; x += 120) profile.push([x, Math.round(curve(x))]);
    return { left, right, lines: [0, 1, 2, 3, 4].map((i) => top + i * SP), spacing: SP, profile };
  });
  const bar = (staff, x, thickness = 2) => block(x - thickness + 1, tops[staff], x, tops[staff] + 4 * SP);
  const bars = (xs = BARS) => tops.forEach((_, staff) => xs.forEach((x) => bar(staff, x)));
  /** A stem-up note: a notehead left of a stem that reaches `stem` spaces above it. */
  const note = (staff, x, step, stem = 3.5) => {
    const y = tops[staff] + step * SP;
    for (let dy = -0.5 * SP; dy <= 0.5 * SP; dy += 0.5) {
      const half = 0.65 * SP * Math.sqrt(1 - (dy / (0.5 * SP)) ** 2);
      for (let dx = -half; dx <= half; dx += 0.5) put(x - 0.65 * SP + dx, y + dy);
    }
    block(x - 1, y - stem * SP, x, y);
  };
  /** Two stacked "4"s: a full-height column of ink, as a time signature makes. */
  const fours = (staff, x) => {
    for (const top of [tops[staff], tops[staff] + 2 * SP]) {
      block(x - 2, top, x, top + 2 * SP);
      for (let d = 0; d <= 0.9 * SP; d += 0.5) block(x - d - 2, top + d * 1.5, x - d, top + d * 1.5 + 1);
      block(x - 0.9 * SP, top + 1.35 * SP, x + 0.3 * SP, top + 1.35 * SP + 2);
    }
  };
  return { gray, staves, bar, bars, note, fours, block };
}

const endsOf = (sheet, index) => corroboratedEnds(sheet.gray, WIDTH, HEIGHT, sheet.staves[index],
  systemStaves(sheet.staves, index));

/** Ends are at each staff's middle, where a tilted barline has moved sideways. */
function assertBars(ends, expected, curve, top, label) {
  assert.equal(ends.length, expected.length, `${label}: ${ends}`);
  ends.forEach((x, i) => {
    const slope = (curve(expected[i] + 1) - curve(expected[i] - 1)) / 2;
    const want = expected[i] - slope * (top + 2 * SP - 440);
    assert.ok(Math.abs(x - want) <= 4, `${label}: bar ${i} at ${x}, expected ${want.toFixed(1)}`);
  });
}

/** The former scan: fixed rows and upright columns, ignoring the profile. */
function levelScan(gray, staff) {
  const top = Math.round(staff.lines[0] + SP * 0.65), bottom = Math.round(staff.lines[4] - SP * 0.65);
  const found = [];
  for (let x = staff.left + 5 * SP; x <= staff.right + 1; x++) {
    let dark = 0;
    for (let y = top; y < bottom; y++) {
      const o = y * WIDTH + x;
      if (gray[o - 1] < 130 || gray[o] < 130 || gray[o + 1] < 130) dark++;
    }
    if (dark / (bottom - top) >= 0.82 && (found.length === 0 || x - found[found.length - 1] > SP)) found.push(x);
  }
  return found;
}

test('a straight system: top, middle and bottom staves all get their barlines', () => {
  const sheet = page();
  sheet.bars();
  for (let i = 0; i < 4; i++) assertBars(endsOf(sheet, i), BARS, straight, TOPS[i], `staff ${i + 1}`);
});

for (const degrees of [2.5, -2.5]) {
  test(`a page tilted ${degrees} degrees keeps every barline that a level scan loses`, () => {
    const curve = tilted(degrees);
    const sheet = page(curve);
    sheet.bars();
    for (let i = 0; i < 4; i++) {
      assert.ok(levelScan(sheet.gray, sheet.staves[i]).length < BARS.length, `level scan, staff ${i + 1}`);
      assertBars(endsOf(sheet, i), BARS, curve, TOPS[i], `staff ${i + 1}`);
    }
  });
}

for (const depth of [20, -20]) {
  test(`a gently bowed page (${depth} px) keeps every barline`, () => {
    const curve = bowed(depth);
    const sheet = page(curve);
    sheet.bars();
    for (let i = 0; i < 4; i++) assertBars(endsOf(sheet, i), BARS, curve, TOPS[i], `staff ${i + 1}`);
  });
}

test('full-height strokes on one staff only are not corroborated', () => {
  const sheet = page();
  sheet.bars();
  for (const x of [640, 950, 1230]) sheet.bar(1, x);
  for (let i = 0; i < 4; i++) assertBars(endsOf(sheet, i), BARS, straight, TOPS[i], `staff ${i + 1}`);
});

test('stems that line up across every staff are not barlines', () => {
  const sheet = page();
  sheet.bars();
  for (let staff = 0; staff < 4; staff++) {
    sheet.note(staff, 640, 3);      // ordinary stem through the middle of the staff
    sheet.note(staff, 950, 4);      // starting on the bottom line
    sheet.note(staff, 1230, 3, 4);  // long enough to cross the whole staff
  }
  for (let i = 0; i < 4; i++) assertBars(endsOf(sheet, i), BARS, straight, TOPS[i], `staff ${i + 1}`);
});

test('a time signature on every staff is not a barline', () => {
  const sheet = page();
  sheet.bars();
  for (let staff = 0; staff < 4; staff++) sheet.fours(staff, 330);
  for (let i = 0; i < 4; i++) assertBars(endsOf(sheet, i), BARS, straight, TOPS[i], `staff ${i + 1}`);
});

test('double and final barlines count once', () => {
  const sheet = page();
  for (let staff = 0; staff < 4; staff++) {
    for (const x of [520, 790, 800, 1090, 1380]) sheet.bar(staff, x);
    sheet.bar(staff, RIGHT - 11);
    sheet.bar(staff, RIGHT, 7);
  }
  for (let i = 0; i < 4; i++) {
    const ends = endsOf(sheet, i);
    assert.equal(ends.length, 5, `staff ${i + 1}: ${ends}`);
    assert.ok(Math.abs(ends[1] - 800) <= 2 || Math.abs(ends[1] - 790) <= 2);
    assert.ok(RIGHT - ends[4] <= 12);
  }
});

test('the two-neighbour call still works, and a single neighbour must span the same width', () => {
  const sheet = page();
  sheet.bars();
  const [a, b, c] = sheet.staves;
  assertBars(corroboratedEnds(sheet.gray, WIDTH, HEIGHT, b, a, c), BARS, straight, TOPS[1], 'both neighbours');
  assertBars(corroboratedEnds(sheet.gray, WIDTH, HEIGHT, a, null, b), BARS, straight, TOPS[0], 'one neighbour');
  assert.deepEqual(corroboratedEnds(sheet.gray, WIDTH, HEIGHT, a, null, null), []);
  assert.deepEqual(corroboratedEnds(sheet.gray, WIDTH, HEIGHT, a, []), []);
  assert.deepEqual(corroboratedEnds(sheet.gray, WIDTH, HEIGHT, a, null, { ...b, left: LEFT + 4 * SP }), []);
});

test('system staves stop at a wide gap or a different width', () => {
  const staff = (top, left = LEFT) => ({ left, right: RIGHT, spacing: SP, lines: [0, 1, 2, 3, 4].map((i) => top + i * SP) });
  const geometries = [staff(0), staff(160), staff(320), staff(720), staff(880), staff(1040, LEFT + 6 * SP)];
  const at = (index) => systemStaves(geometries, index).map((s) => geometries.indexOf(s));
  assert.deepEqual(at(0), [1, 2]);
  assert.deepEqual(at(1), [0, 2]);
  assert.deepEqual(at(3), [4]);
  assert.deepEqual(at(5), []);
});

// The second pair has other inner barlines; the closing one coincides.
for (const [label, tops, second] of [
  ['a wider gap between them', [120, 240, 420, 540], [650, 1000, 1330, RIGHT]],
  ['even gaps', [120, 240, 360, 480], [650, 1000, 1330, RIGHT]],
  ['one inner barline in common', [120, 240, 360, 480], [650, BARS[1], 1330, RIGHT]],
]) {
  test(`two nearby two-staff systems with different barlines keep both pairs: ${label}`, () => {
    const sheet = page(straight, tops);
    for (const staff of [0, 1]) for (const x of BARS) sheet.bar(staff, x);
    for (const staff of [2, 3]) for (const x of second) sheet.bar(staff, x);
    for (const i of [0, 1]) assertBars(endsOf(sheet, i), BARS, straight, tops[i], `staff ${i + 1}`);
    for (const i of [2, 3]) assertBars(endsOf(sheet, i), second, straight, tops[i], `staff ${i + 1}`);
    // Also with every other staff handed over as a sibling.
    assertBars(corroboratedEnds(sheet.gray, WIDTH, HEIGHT, sheet.staves[1],
      sheet.staves.filter((_, k) => k !== 1)), BARS, straight, tops[1], 'all siblings');
  });
}

test('a gap far wider than both of its neighbours separates systems', () => {
  const staff = (top) => ({ left: LEFT, right: RIGHT, spacing: SP, lines: [0, 1, 2, 3, 4].map((i) => top + i * SP) });
  const at = (tops, index) => {
    const geometries = tops.map(staff);
    return systemStaves(geometries, index).map((s) => geometries.indexOf(s));
  };
  assert.deepEqual(at([0, 120, 280, 400], 1), [0]);
  assert.deepEqual(at([0, 120, 280, 400], 2), [3]);
  // A voice set apart from its piano stays with it.
  assert.deepEqual(at([0, 224, 360], 0), [1, 2]);
});

test('a staff of another system with its own barlines does not share them', () => {
  const sheet = page();
  for (const staff of [0, 1, 2]) for (const x of BARS) sheet.bar(staff, x);
  for (const x of [650, 1000, 1330, RIGHT]) sheet.bar(3, x);
  const ends = endsOf(sheet, 0);
  assertBars(ends, BARS, straight, TOPS[0], 'staff 1');
  const shares = (i) => sharesBarlines(sheet.gray, WIDTH, HEIGHT, sheet.staves[0], sheet.staves[i], ends);
  assert.deepEqual([1, 2, 3].map(shares), [true, true, false]);
});
