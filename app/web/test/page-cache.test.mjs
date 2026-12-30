// Node tests for web/js/page-cache.js and its cleanup hook (not deployed).
//
//   node --test "web/test/*.test.mjs"
//
// FAKE_INDEXEDDB (path to fake-indexeddb's auto/index.mjs) also runs the IndexedDB test.
import test from 'node:test';
import assert from 'node:assert/strict';
import { pathToFileURL } from 'node:url';
import * as pageCache from '../js/page-cache.js';
import * as storage from '../js/storage.js';

const fakeIdb = process.env.FAKE_INDEXEDDB;
if (fakeIdb) await import(pathToFileURL(fakeIdb).href);

/** The part of the Cache API the module uses; keys() returns Request-like objects. */
function mockCaches() {
  const stores = new Map();
  const counts = { match: 0, put: 0 };
  const open = async (name) => {
    if (!stores.has(name)) stores.set(name, new Map());
    const entries = stores.get(name);
    return {
      match: async (url) => { counts.match++; return entries.get(url)?.clone(); },
      put: async (url, response) => { counts.put++; entries.set(url, response); },
      keys: async () => [...entries.keys()].map((url) => ({ url })),
      delete: async (request) => entries.delete(request.url ?? request),
    };
  };
  return {
    counts, open,
    delete: async (name) => stores.delete(name),
    urls: () => [...(stores.get(pageCache.PAGE_CACHE)?.keys() ?? [])],
  };
}

function renderer() {
  const calls = [];
  const render = (label) => async () => { calls.push(label); return new TextEncoder().encode(label); };
  return { calls, render };
}

const text = (bytes) => new TextDecoder().decode(bytes);
const [A, B] = ['a'.repeat(64), 'b'.repeat(64)];
let fresh = 0;
/** A new module instance: an empty memory tier, as after a reload. */
const reload = () => import(`../js/page-cache.js?reload=${++fresh}`);

async function setup(caches = mockCaches()) {
  globalThis.caches = caches;
  return { caches, cache: await reload(), ...renderer() };
}

test('a page is rendered once: memory first, the Cache API after a reload', async () => {
  const { caches, cache, calls, render } = await setup();
  const first = await cache.cachedPage(A, 0, render('a0'));
  assert.equal(text(first), 'a0');
  assert.deepEqual(caches.urls(), [`https://ototori.cache/pages/${A}/0.jpg`]);
  const reads = caches.counts.match;
  assert.equal(await cache.cachedPage(A, 0, render('again')), first);
  assert.equal(caches.counts.match, reads);

  const reloaded = await reload();
  assert.equal(text(await reloaded.cachedPage(A, 0, render('again'))), 'a0');
  assert.deepEqual(calls, ['a0']);
});

test('concurrent requests share one render; a failed render is retried', async () => {
  const { cache, calls, render } = await setup();
  let release;
  const gate = new Promise((resolve) => { release = resolve; });
  const slow = async () => { await gate; return render('a0')(); };
  const one = cache.cachedPage(A, 0, slow), two = cache.cachedPage(A, 0, slow);
  assert.equal(one, two);
  release();
  assert.equal(await one, await two);
  assert.deepEqual(calls, ['a0']);

  await assert.rejects(cache.cachedPage(A, 1, async () => { throw new Error('no PDF'); }), /no PDF/);
  assert.equal(text(await cache.cachedPage(A, 1, render('a1'))), 'a1');
});

test('the memory tier keeps the most recently used pages', async () => {
  const { caches, cache, calls, render } = await setup();
  for (let p = 0; p < pageCache.PAGE_MEM_MAX; p++) await cache.cachedPage(A, p, render(`a${p}`));
  await cache.cachedPage(A, 0, render('again')); // page 0 is now the newest, page 1 the oldest
  await cache.cachedPage(B, 0, render('b0'));
  const before = caches.counts.match;
  await cache.cachedPage(A, 0, render('again'));
  assert.equal(caches.counts.match, before);
  await cache.cachedPage(A, 1, render('again'));
  assert.equal(caches.counts.match, before + 1); // read from the persistent tier
  assert.equal(calls.length, pageCache.PAGE_MEM_MAX + 1);
});

test('eviction forgets every page of the deleted PDFs in both tiers', async () => {
  const { caches, cache, calls, render } = await setup();
  await cache.cachedPage(A, 0, render('a0'));
  await cache.cachedPage(A, 1, render('a1'));
  await cache.cachedPage(B, 0, render('b0'));
  await cache.evictPageCache([A]);
  assert.deepEqual(caches.urls(), [`https://ototori.cache/pages/${B}/0.jpg`]);
  await cache.cachedPage(B, 0, render('again'));
  await cache.cachedPage(A, 0, render('a0 again'));
  assert.deepEqual(calls, ['a0', 'a1', 'b0', 'a0 again']);
});

test('a render that ends after its PDF was deleted is not kept', async () => {
  const { caches, cache, render } = await setup();
  let release, started;
  const gate = new Promise((resolve) => { release = resolve; });
  const running = new Promise((resolve) => { started = resolve; });
  const late = cache.cachedPage(A, 0, async () => { started(); await gate; return render('stale')(); });
  await running;
  await cache.evictPageCache([A]);
  release();
  assert.equal(text(await late), 'stale');
  assert.deepEqual(caches.urls(), []);
  assert.equal(text(await cache.cachedPage(A, 0, render('new'))), 'new');
});

test('clearPageCache empties both tiers', async () => {
  const { caches, cache, calls, render } = await setup();
  await cache.cachedPage(A, 0, render('a0'));
  await cache.clearPageCache();
  assert.deepEqual(caches.urls(), []);
  await cache.cachedPage(A, 0, render('a0'));
  assert.equal(calls.length, 2);
});

test('without a usable Cache API the memory tier still works', async () => {
  const refuse = async () => { throw new Error('SecurityError'); };
  const full = mockCaches();
  const quota = { ...full, open: async (name) => ({ ...(await full.open(name)), put: refuse }) };
  for (const caches of [undefined, { open: refuse, delete: refuse }, quota]) {
    globalThis.caches = caches;
    const cache = await reload(), { calls, render } = renderer();
    assert.equal(text(await cache.cachedPage(A, 0, render('a0'))), 'a0');
    assert.equal(text(await cache.cachedPage(A, 0, render('again'))), 'a0');
    await cache.evictPageCache([A]);
    await cache.cachedPage(A, 0, render('a0'));
    await cache.clearPageCache();
    assert.equal(calls.length, 2);
  }
});

test('orphan cleanup reports the deleted PDFs, whose pages are then evicted', { skip: !fakeIdb && 'set FAKE_INDEXEDDB' }, async () => {
  const { caches, cache, render } = await setup();
  const kept = await storage.importPdf(new TextEncoder().encode('%PDF kept'));
  const id = await storage.saveProject(null, JSON.stringify({ title: 't', staves: [{ measures: [] }], meta: { source_hash: kept } }));
  const gone = await storage.importPdf(new TextEncoder().encode('%PDF gone'));
  // Saved and deleted again, so it no longer counts as an unsaved import.
  const temp = await storage.saveProject(null, JSON.stringify({ title: 'u', staves: [{ measures: [] }], meta: { source_hash: gone } }));
  await storage.deleteProject(temp);
  await cache.cachedPage(kept, 0, render('kept'));
  await cache.cachedPage(gone, 0, render('gone'));

  const removed = [];
  const counts = await storage.cleanupOrphans({ onRemovedPdfs: (hashes) => removed.push(...hashes) });
  assert.deepEqual(counts, { removedPdfs: 1, removedRecognitionPages: 0 });
  assert.deepEqual(removed, [gone]);
  await cache.evictPageCache(removed);
  assert.deepEqual(caches.urls(), [`https://ototori.cache/pages/${kept}/0.jpg`]);

  await storage.cleanupOrphans({ onRemovedPdfs: () => assert.fail('nothing to remove') });
  await storage.deleteProject(id);
});
