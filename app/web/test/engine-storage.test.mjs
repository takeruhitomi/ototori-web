// Node tests for the web engine's cache upgrade, crash recovery, model cache,
// storage cleanup and song-file drop (not deployed).
//
//   node --test "web/test/*.test.mjs"
//
// FAKE_INDEXEDDB (path to fake-indexeddb's auto/index.mjs) also runs the IndexedDB tests.
import test from 'node:test';
import assert from 'node:assert/strict';
import { pathToFileURL } from 'node:url';
import * as engine from '../js/omr-engine.js';
import * as files from '../js/files.js';
import * as storage from '../js/storage.js';

const fakeIdb = process.env.FAKE_INDEXEDDB;
if (fakeIdb) await import(pathToFileURL(fakeIdb).href);

const HEIGHT = 400;
const blankImage = (height = HEIGHT) => ({ rgba: new Uint8ClampedArray(1920 * height * 4).fill(255), width: 1920, height });

function cachedPage(version) {
  return {
    width: 1920, height: HEIGHT, warnings: ['kept'], timing: { total: 1 },
    staves: [{
      lines: [100, 110, 120, 130, 140], left: 10, right: 1900, profile: [], crop: [0, 60, 1920, 200], reachedEos: true,
      symbols: [['note_4', 'C4', '.', 'upper', '.', '.', 400], ['barline', '.', '.', '.', '.', '.']],
    }],
    ...(version === undefined ? {} : { layout: { version, dropped_staves: [], line_ink: [] } }),
  };
}

test('needsRelayout: only a missing or older layout', () => {
  const current = engine.LAYOUT_VERSION;
  assert.equal(engine.needsRelayout(null), false);
  assert.equal(engine.needsRelayout(undefined), false);
  assert.equal(engine.needsRelayout(cachedPage()), true);
  assert.equal(engine.needsRelayout(cachedPage(current - 1)), true);
  assert.equal(engine.needsRelayout({ layout: {} }), true);
  assert.equal(engine.needsRelayout(cachedPage(current)), false);
  assert.equal(engine.needsRelayout(cachedPage(current + 1)), false);
  assert.equal(engine.needsRelayout(cachedPage(current), current + 1), true);
});

test('upgradeCachedPage re-lays out an old page without models and saves it', async () => {
  const written = [];
  let renders = 0;
  const io = { render: async () => { renders++; return blankImage(); }, write: async (data) => written.push(data) };
  const current = cachedPage(engine.LAYOUT_VERSION);
  assert.equal(await engine.upgradeCachedPage(current, io), current);
  assert.equal(renders, 0);

  const old = cachedPage(4);
  const upgraded = await engine.upgradeCachedPage(old, io);
  assert.equal(renders, 1);
  assert.deepEqual(written, [upgraded]);
  assert.equal(upgraded.layout.version, engine.LAYOUT_VERSION);
  assert.equal(upgraded.places[0].length, 2);
  assert.deepEqual(upgraded.staves, old.staves);
  assert.deepEqual(upgraded.warnings, ['kept']);
  storage.validateRecognition(upgraded);
});

test('upgradeCachedPage: incompatible cache is recognised again, cancel and render errors stop', async (t) => {
  t.mock.method(console, 'warn', () => {});
  const written = [];
  const write = async (data) => written.push(data);
  assert.equal(await engine.upgradeCachedPage(cachedPage(4), { render: async () => blankImage(HEIGHT + 10), write }), null);
  let cancelled = false;
  await assert.rejects(engine.upgradeCachedPage(cachedPage(4), {
    render: async () => { cancelled = true; return blankImage(); }, write, cancelled: () => cancelled,
  }), { name: 'Cancelled' });
  await assert.rejects(engine.upgradeCachedPage(cachedPage(4), {
    render: async () => { throw new Error('no PDF'); }, write,
  }), /no PDF/);
  assert.deepEqual(written, []);
});

test('runBatches: a failed batch is run again one item at a time', async () => {
  let size = 4;
  const calls = [], consumed = [];
  await engine.runBatches(10, {
    batchSize: () => size,
    infer: async (start, n) => {
      calls.push([start, n]);
      if (start === 4 && n > 1) throw new Error('device lost');
      return { start, n };
    },
    fallback: async () => { if (size === 1) return false; size = 1; return true; },
    consume: (out, start, n) => { assert.deepEqual(out, { start, n }); for (let i = 0; i < n; i++) consumed.push(start + i); },
  });
  assert.deepEqual(calls.slice(0, 4), [[0, 4], [4, 4], [4, 1], [5, 1]]);
  assert.ok(calls.slice(2).every(([, n]) => n === 1));
  assert.deepEqual(consumed, [0, 1, 2, 3, 4, 5, 6, 7, 8, 9]);
  await assert.rejects(engine.runBatches(2, {
    batchSize: () => 1, infer: async () => { throw new Error('wasm failed'); }, fallback: async () => false, consume: () => {},
  }), /wasm failed/);
});

test('a lost GPU device fails a run that would otherwise never settle', async () => {
  let lose;
  engine.watchGpuDevice({ lost: new Promise((resolve) => { lose = resolve; }) });
  assert.equal(await engine.unlessGpuLost(async () => 'done'), 'done');
  const hung = engine.unlessGpuLost(() => new Promise(() => {}));
  lose();
  await assert.rejects(hung, /device was lost/);
  let started = false;
  await assert.rejects(engine.unlessGpuLost(async () => { started = true; }), /device was lost/);
  assert.equal(started, false);
  engine.watchGpuDevice(null);
});

/** Stands in for decoder-worker.js; transfers detach buffers as in a browser. */
class FakeWorker {
  static all = [];
  constructor() { this.received = []; this.terminated = false; FakeWorker.all.push(this); }
  postMessage(message, transfer = []) {
    const copy = structuredClone(message, { transfer });
    this.received.push(copy);
    if (copy.type === 'init') queueMicrotask(() => this.reply({ type: 'ready', sessionMs: 1 }));
  }
  reply(data) { this.onmessage({ data }); }
  terminate() { this.terminated = true; }
}

async function fakePool(t, size) {
  FakeWorker.all = [];
  const before = globalThis.Worker;
  globalThis.Worker = FakeWorker;
  t.after(() => { globalThis.Worker = before; });
  t.mock.method(console, 'warn', () => {});
  const crashes = [];
  const pool = await engine.createDecPool(size, 'ort/', new ArrayBuffer(8), { onCrash: (e) => crashes.push(e) });
  return { pool, crashes, workers: FakeWorker.all };
}

test('decoder pool: a worker error stops the whole pool and rejects every task', async (t) => {
  const { pool, crashes, workers } = await fakePool(t, 2);
  const contexts = [new Float32Array(4), new Float32Array(4), new Float32Array(4)];
  const tasks = contexts.map((c) => pool.decode(c, [1, 1, 4], 8));
  assert.deepEqual(contexts.map((c) => c.length), [0, 0, 4]); // two dispatched (detached), one queued
  workers[1].onerror({ message: 'out of memory' });
  for (const task of tasks) await assert.rejects(task, /out of memory/);
  assert.equal(crashes.length, 1);
  assert.equal(pool.healthy(), false);
  assert.ok(workers.every((w) => w.terminated));
  workers[0].onerror({ message: 'again' });
  assert.equal(crashes.length, 1);
  await assert.rejects(pool.decode(new Float32Array(4), [1, 1, 4], 8), /stopped/);
});

test('decoder pool: a fatal decode error is a crash, an ordinary one is not', async (t) => {
  const { pool, crashes, workers } = await fakePool(t, 1);
  const first = pool.decode(new Float32Array(1), [1, 1, 1], 1);
  const id = () => workers[0].received.at(-1).id;
  workers[0].reply({ type: 'error', id: id(), message: 'bad input', fatal: false });
  await assert.rejects(first, /bad input/);
  assert.equal(pool.healthy(), true);
  const second = pool.decode(new Float32Array(1), [1, 1, 1], 1);
  workers[0].reply({ type: 'error', id: id(), message: 'Aborted()', fatal: true });
  await assert.rejects(second, /Aborted/);
  assert.equal(crashes.length, 1);
  assert.equal(pool.healthy(), false);
});

test('runtime info and clearing the model cache', async (t) => {
  const none = await engine.getRuntimeInfo(); // Node has no Cache API
  assert.deepEqual(none, { loaded: false, backend: null, providers: null, decWorkers: 0, isolated: false,
    modelsCached: false, cachedModels: 0, totalModels: 3 });
  await engine.clearModelCache();

  const stored = new Set(['segnet.onnx', 'encoder.onnx']);
  const deleted = [];
  const before = globalThis.caches;
  globalThis.caches = {
    open: async () => ({ match: async (url) => (stored.has(url.split('/').pop()) ? {} : undefined) }),
    delete: async (name) => { deleted.push(name); stored.clear(); return true; },
  };
  t.after(() => { globalThis.caches = before; });
  let info = await engine.getRuntimeInfo();
  assert.deepEqual([info.cachedModels, info.modelsCached], [2, false]);
  stored.add('decoder.onnx');
  info = await engine.getRuntimeInfo();
  assert.deepEqual([info.cachedModels, info.modelsCached], [3, true]);
  await engine.clearModelCache();
  assert.deepEqual(deleted, ['ototori-models-homr-0.7']);
  assert.equal((await engine.getRuntimeInfo()).cachedModels, 0);
});

test('orphans: hashes referenced by projects and unfinished jobs are kept; complete jobs do not pin deleted songs', () => {
  const [a, b, c, d, e] = ['a', 'b', 'c', 'd', 'e'].map((x) => x.repeat(64));
  const referenced = [
    ...storage.referencedHashes(JSON.stringify({ meta: { source_hash: a } }), 'meta'),
    ...storage.referencedHashes(JSON.stringify({ status: 'cancelled', settings: { source_hash: b } }), 'settings'),
    ...storage.referencedHashes(JSON.stringify({ status: 'complete', settings: { source_hash: e } }), 'settings'),
    ...storage.referencedHashes('{}', 'meta'),
    ...storage.referencedHashes('null', 'meta'),
    ...storage.referencedHashes(undefined, 'meta'),
    ...storage.referencedHashes(`{"meta":{"source_hash":"${c}"`, 'meta'), // unreadable: keep what it names
  ];
  assert.deepEqual(referenced, [a, b, c]);
  const keys = [a, b, c, d, e].map((hash) => [storage.NAMESPACE, hash, 300, 0]);
  keys.push(['old-namespace', d, 400, 1], ['old-namespace', a, 400, 1]);
  const orphans = storage.findOrphanHashes(referenced, [a, b, c, d, e], keys);
  assert.deepEqual(orphans.pdfs, [d, e]);
  assert.deepEqual(orphans.recognitionKeys, [
    [storage.NAMESPACE, d, 300, 0],
    [storage.NAMESPACE, e, 300, 0],
    ['old-namespace', d, 400, 1],
  ]);
});

test('dropping a song file stages it; other files are left to the browser', async (t) => {
  const listeners = {};
  const before = globalThis.window;
  globalThis.window = { addEventListener: (type, fn) => { listeners[type] = fn; } };
  t.after(() => { globalThis.window = before; });
  files.installSongDropHandler();

  const fire = (type, dataTransfer, defaultPrevented = false) => {
    const event = { dataTransfer, defaultPrevented, prevented: false, preventDefault() { this.prevented = true; } };
    listeners[type](event);
    return event.prevented;
  };
  const item = (type) => ({ items: [{ kind: 'file', type }] });
  assert.equal(fire('dragover', item('')), true);
  assert.equal(fire('dragover', item('application/zip')), true);
  assert.equal(fire('dragover', item('application/pdf')), false);
  assert.equal(fire('dragover', { items: [{ kind: 'string', type: '' }] }), false);

  const zip = await files.writeArchive([['project.json', new TextEncoder().encode('{"staves":[{}]}')]]);
  const file = (name) => ({ name, size: zip.length, arrayBuffer: async () => zip.slice().buffer });
  assert.equal(fire('drop', { files: [file('score.pdf')] }), false);
  assert.equal(fire('drop', { files: [file('song.ototori')] }, true), false);
  assert.equal(await files.takeIncomingProject(), null);

  const arrived = new Promise((resolve) => { globalThis.ototoriNotifyIncoming = resolve; });
  t.after(() => { delete globalThis.ototoriNotifyIncoming; });
  assert.equal(fire('drop', { files: [file('score.pdf'), file('SONG.OTOTORI')] }), true);
  await arrived;
  assert.equal((await files.takeIncomingProject()).text, '{"staves":[{}]}');
});

test('IndexedDB: storage summary and orphan cleanup', { skip: !fakeIdb }, async () => {
  const enc = new TextEncoder();
  const score = (hash) => JSON.stringify({ title: 't', staves: [{}], meta: { source_hash: hash } });
  const used = await storage.importPdf(enc.encode('%PDF used by a project'));
  const job = await storage.importPdf(enc.encode('%PDF used by a job'));
  const gone = await storage.importPdf(enc.encode('%PDF of a deleted project'));
  const picked = await storage.importPdf(enc.encode('%PDF picked, not saved yet'));
  for (const hash of [used, job, gone, picked]) await storage.writeRecognition(hash, 0, 300, cachedPage(5));
  await storage.saveProject(null, score(used));
  await storage.saveConversion(null, JSON.stringify({ version: 1, status: 'cancelled', completed_pages: [0],
    settings: { source_hash: job, dpi: 300, pages: 1 } }));
  await storage.saveConversion(null, JSON.stringify({ version: 1, status: 'complete', completed_pages: [0],
    settings: { source_hash: gone, dpi: 300, pages: 1 } }));
  await storage.deleteProject(await storage.saveProject(null, score(gone)));

  const summary = await storage.storageSummary();
  assert.deepEqual({ ...summary, pdfBytes: 0 }, { projects: 1, conversions: 2, pdfs: 4, pdfBytes: 0,
    recognitionPages: 4, orphanPdfs: 1, orphanRecognitionPages: 1, quotaBytes: null, usageBytes: null });
  assert.equal(summary.pdfBytes, '%PDF used by a project%PDF used by a job%PDF of a deleted project%PDF picked, not saved yet'.length);

  assert.deepEqual(await storage.cleanupOrphans(), { removedPdfs: 1, removedRecognitionPages: 1 });
  assert.equal(await storage.hasPdf(gone), false);
  assert.equal(await storage.readRecognition(gone, 0, 300), null);
  for (const hash of [used, job, picked]) {
    assert.equal(await storage.hasPdf(hash), true);
    assert.ok(await storage.readRecognition(hash, 0, 300));
  }
  assert.deepEqual(await storage.cleanupOrphans(), { removedPdfs: 0, removedRecognitionPages: 0 });
});
