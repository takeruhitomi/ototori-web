/*
 * Rendered source pages, so a saved song shows its PDF again without
 * re-rendering: an in-memory LRU, then the persistent Cache API (which also
 * spares reading the PDF and starting pdf.js after a reload). Keys are the
 * PDF's content hash and the page, so an entry never goes stale.
 */

/** Bump the version when the rendering of renderSourcePage changes. */
export const PAGE_CACHE = 'ototori-pages-v1';
export const PAGE_MEM_MAX = 24;
const BASE = 'https://ototori.cache/pages/';

const memory = new Map();   // "hash:page" -> bytes, least recently used first
const inflight = new Map(); // "hash:page" -> Promise<bytes>
const evictions = new Map(); // hash -> times evicted, so a late render is not stored
let clears = 0;

export const pageUrl = (hash, page) => `${BASE}${hash}/${page}.jpg`;
const hashOf = (key) => key.slice(0, key.lastIndexOf(':'));
const stampOf = (hash) => `${clears}/${evictions.get(hash) ?? 0}`;

/** null where there is no usable Cache API (private browsing, insecure origin). */
async function openCache() {
  try { return (await globalThis.caches?.open(PAGE_CACHE)) ?? null; } catch { return null; }
}

async function readStored(cache, url) {
  try {
    const response = await cache?.match(url);
    if (!response) return null;
    const bytes = new Uint8Array(await response.arrayBuffer());
    return bytes.length ? bytes : null;
  } catch { return null; }
}

async function store(cache, url, bytes, fresh) {
  if (!cache || !fresh()) return;
  try {
    await cache.put(url, new Response(bytes, { headers: { 'Content-Type': 'image/jpeg' } }));
    if (!fresh()) await cache.delete(url);
  } catch { /* quota or blocked storage: the page is just rendered again next time */ }
}

function remember(key, bytes) {
  memory.delete(key);
  memory.set(key, bytes);
  while (memory.size > PAGE_MEM_MAX) memory.delete(memory.keys().next().value);
}

/** The page's image bytes; render() runs only when neither tier has them. */
export function cachedPage(hash, page, render) {
  const key = `${hash}:${page}`;
  const hit = memory.get(key);
  if (hit) { remember(key, hit); return Promise.resolve(hit); }
  if (inflight.has(key)) return inflight.get(key);
  const stamp = stampOf(hash);
  const fresh = () => stampOf(hash) === stamp;
  const running = (async () => {
    const url = pageUrl(hash, page);
    const cache = await openCache();
    let bytes = await readStored(cache, url);
    if (!bytes) {
      bytes = await render();
      await store(cache, url, bytes, fresh);
    }
    if (fresh()) remember(key, bytes);
    return bytes;
  })().finally(() => { if (inflight.get(key) === running) inflight.delete(key); });
  inflight.set(key, running);
  return running;
}

/** Forgets every page of the given PDFs (they were deleted). */
export async function evictPageCache(hashes) {
  const gone = new Set(hashes);
  if (!gone.size) return;
  for (const hash of gone) evictions.set(hash, (evictions.get(hash) ?? 0) + 1);
  for (const map of [memory, inflight]) {
    for (const key of [...map.keys()]) if (gone.has(hashOf(key))) map.delete(key);
  }
  const cache = await openCache();
  if (!cache) return;
  try {
    for (const request of await cache.keys()) {
      const url = typeof request === 'string' ? request : request.url;
      if (url.startsWith(BASE) && gone.has(url.slice(BASE.length).split('/')[0])) await cache.delete(request);
    }
  } catch { /* blocked storage */ }
}

export async function clearPageCache() {
  clears++;
  memory.clear();
  inflight.clear();
  try { await globalThis.caches?.delete(PAGE_CACHE); } catch { /* not available */ }
}
