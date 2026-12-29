// Node tests for the MusicXML reader of web/js/files.js (not deployed).
//
//   node --test web/test/musicxml-pick.test.mjs
import test from 'node:test';
import assert from 'node:assert/strict';
import { zipSync } from '../vendor/fflate/browser.js';
import { extractMusicXmlFromBytes } from '../js/files.js';

const enc = new TextEncoder();
const XML = '<?xml version="1.0" encoding="UTF-8"?><score-partwise><work><work-title>混声 合唱</work-title></work></score-partwise>';
const container = (path) => enc.encode(
  `<?xml version="1.0" encoding="UTF-8"?><container><rootfiles><rootfile full-path="${path}" `
  + 'media-type="application/vnd.recordare.musicxml+xml"/></rootfiles></container>');
const bom = (bytes) => Uint8Array.from([0xef, 0xbb, 0xbf, ...bytes]);

test('plain .musicxml is decoded as UTF-8', () => {
  assert.equal(extractMusicXmlFromBytes(enc.encode(XML), 'song.musicxml'), XML);
});

test('a UTF-8 BOM is stripped', () => {
  assert.equal(extractMusicXmlFromBytes(bom(enc.encode(XML)), 'song.xml'), XML);
});

test('UTF-16 with a BOM is decoded', () => {
  const bytes = new Uint8Array(2 + XML.length * 2);
  bytes.set([0xff, 0xfe]);
  for (let i = 0; i < XML.length; i++) new DataView(bytes.buffer).setUint16(2 + i * 2, XML.charCodeAt(i), true);
  assert.equal(extractMusicXmlFromBytes(bytes, 'song.xml'), XML);
});

test('a declared Shift_JIS encoding is honoured', () => {
  const head = enc.encode('<?xml version="1.0" encoding="Shift_JIS"?><t>');
  const bytes = Uint8Array.from([...head, 0x89, 0xcc, ...enc.encode('</t>')]);
  assert.match(extractMusicXmlFromBytes(bytes, 'song.xml'), /<t>歌<\/t>/);
});

for (const [label, level] of [['stored', 0], ['deflated', 9]]) {
  test(`${label} .mxl: container.xml names the score`, () => {
    const zip = zipSync({
      'other.xml': enc.encode('<wrong/>'),
      'META-INF/container.xml': container('score/歌 &amp; 曲.xml'),
      'score/歌 & 曲.xml': bom(enc.encode(XML)),
    }, { level });
    assert.equal(extractMusicXmlFromBytes(zip, 'song.mxl'), XML);
  });
}

test('.mxl without container.xml: the first score entry outside META-INF', () => {
  const zip = zipSync({
    mimetype: enc.encode('application/vnd.recordare.musicxml'),
    'META-INF/other.xml': enc.encode('<wrong/>'),
    'score.musicxml': enc.encode(XML),
  });
  assert.equal(extractMusicXmlFromBytes(zip, 'song.mxl'), XML);
});

const mxl = (containerBytes, entries) => zipSync({ 'META-INF/container.xml': containerBytes, ...entries });

test('.mxl: a percent-encoded rootfile path finds the score', () => {
  const zip = mxl(container('./my%20song.xml'), { 'other.xml': enc.encode('<wrong/>'), 'my song.xml': enc.encode(XML) });
  assert.equal(extractMusicXmlFromBytes(zip, 'song.mxl'), XML);
});

test('.mxl: a rootfile path differing only in case is found', () => {
  const zip = mxl(container('/Score.XML'), { 'other.xml': enc.encode('<wrong/>'), 'score.xml': enc.encode(XML) });
  assert.equal(extractMusicXmlFromBytes(zip, 'song.mxl'), XML);
});

test('.mxl: a commented-out rootfile is not the score', () => {
  const commented = enc.encode('<container><rootfiles><!-- <rootfile full-path="old.xml"/> -->'
    + '<rootfile full-path="score.xml"/></rootfiles></container>');
  const zip = mxl(commented, { 'old.xml': enc.encode('<wrong/>'), 'score.xml': enc.encode(XML) });
  assert.equal(extractMusicXmlFromBytes(zip, 'song.mxl'), XML);
});

test('.mxl: a missing declared rootfile is refused, not replaced by another entry', () => {
  const zip = mxl(container('score.xml'), { 'other.xml': enc.encode(XML) });
  assert.throws(() => extractMusicXmlFromBytes(zip, 'song.mxl'), /指す楽譜が中にありません/);
});

test('archives without a score, broken .mxl files and empty files are refused', () => {
  assert.throws(() => extractMusicXmlFromBytes(zipSync({ 'a.txt': enc.encode('x') }), 'a.mxl'), /楽譜が見つかりません/);
  assert.throws(() => extractMusicXmlFromBytes(enc.encode(XML), 'a.mxl'), /壊れています/);
  assert.throws(() => extractMusicXmlFromBytes(new Uint8Array(0), 'a.xml'), /空です/);
  const cut = zipSync({ 'score.xml': enc.encode(XML) }).subarray(0, 40);
  assert.throws(() => extractMusicXmlFromBytes(cut, 'a.mxl'), /ZIP/);
});
