/*
 * Recognition engine: homr 0.7.0 segmentation + transformer decoding with
 * ONNX Runtime Web, ported from the 音鳥 Android app (PageSegmentation.kt,
 * StaffDecoder.kt, PageOmr.kt, PdfOmrEngine.kt, PageSymbolData.kt).
 * recognizePageData returns the same map as Android's recognizePage
 * (RecognizedPdfPage.symbolData() with the page layout).
 * homr is Copyright (c) Christian Liebhardt and contributors, AGPL-3.0.
 *
 * The segmentation and encoder models run with WebGPU when available
 * (falling back to WASM on any session or inference failure); the decoder
 * runs in parallel single-threaded WASM workers (one ORT session per worker)
 * to keep mobile memory bounded and the UI unblocked.
 */
import { detectStaves, restoreLeft } from './omr-geometry.js';
import { clahe, resizeLinear, pageX, prepareStaff, canvasFor, canvasOf, crop, inkMask } from './omr-image.js';
import { analyze, systemToMap } from './omr-layout.js';
import { place, placeToList } from './omr-placement.js';
import { corroboratedEnds, measureCount } from './omr-evidence.js';
import { findBrokenPianoSystems, grandCropBounds, splitGrandStaffAutoT, mergeGrandPianoHand } from './omr-grand-piano.js';

const ORT_VERSION = '1.31.1';
const ORT_BASE = new URL('../vendor/onnxruntime-web/', import.meta.url).href;

const MODEL_CACHE = 'ototori-models-homr-0.7';
const MODELS = ['segnet.onnx', 'encoder.onnx', 'decoder.onnx'];
const MODEL_SIZES = { 'segnet.onnx': 54.7e6, 'encoder.onnx': 50.4e6, 'decoder.onnx': 45.1e6 };
const WINDOW = 320;

const nav = typeof navigator !== 'undefined' ? navigator : {};
const isIOS = /iPhone|iPad|iPod/i.test(nav.userAgent || '') ||
  ((nav.maxTouchPoints || 0) > 1 && /Macintosh/i.test(nav.userAgent || ''));
const isMobile = isIOS || /Android|Mobile/i.test(nav.userAgent || '');

/**
 * Version of the page-layout rules stored with cached pages (PdfOmrEngine.kt).
 * 2: a straight choir bracket is no longer a brace; a brace broken at its
 *    middle point is joined.
 * 3: token positions (snapped barlines/noteheads, staff lines per bar).
 * 4: a note head snaps to the found head nearest the decoder's x and right
 *    of the previous chord's head.
 * 5: bar-level monotone DP notehead placement, suspicious/final barline
 *    refinement, beat-interpolated unsnapped placement and chord alignment.
 */
export const LAYOUT_VERSION = 5;

/** Version of the grand-staff piano fallback, stored in a recognised page's layout. */
export const GRAND_PIANO_VERSION = 1;

const WASM_BUILD = 'ort.wasm.min.mjs';

let ort = null;
let ortBuild = null;
// {seg: {key, name, session, ep}, enc: {...}, dec, pool, info}
let sessions = null;
let vocabulary = null;
let loading = null;      // Promise of the first ensureLoaded
let busy = Promise.resolve();  // one page at a time (the sessions are shared)

const now = () => performance.now();

function cancelledError() {
  const e = new Error('認識を中止しました。');
  e.name = 'Cancelled';
  return e;
}
const checkCancelled = (cancelled) => { if (cancelled && cancelled()) throw cancelledError(); };

function disposeTensor(tensor) {
  try { tensor?.dispose?.(); } catch (e) { /* ignore */ }
}

/** The browser downloads the models on first use (Android: modelsReady after installing the bundle). */
export function modelsReady() { return true; }

export function isLoaded() { return sessions != null; }

const modelUrl = (name) => new URL('../models/' + name, import.meta.url).href;

async function openModelCache() {
  try { return await caches.open(MODEL_CACHE); } catch (e) { return null; }
}

async function isCached(cache, name) {
  try { return Boolean(await cache?.match(modelUrl(name))); } catch (e) { return false; }
}

/** Downloads a model into the Cache API; persisted is false when it could not be kept there. */
async function downloadModel(cache, name, onBytes) {
  const url = modelUrl(name);
  const response = await fetch(url);
  if (!response.ok) throw new Error(`${name} を取得できませんでした (${response.status})`);
  const reader = response.body.getReader();
  const chunks = [];
  let received = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    chunks.push(value); received += value.length; onBytes(received, false);
  }
  const buf = new Uint8Array(received);
  let offset = 0;
  for (let i = 0; i < chunks.length; i++) {
    buf.set(chunks[i], offset); offset += chunks[i].length; chunks[i] = null;
  }
  let persisted = false;
  if (cache) {
    // Response copies the bytes itself; no copy of our own on top of that.
    try {
      await cache.put(url, new Response(buf, { headers: { 'content-type': 'application/octet-stream' } }));
      persisted = true;
    } catch (e) { console.warn('モデルを端末に保存できませんでした（次回も再ダウンロードします）:', e); }
  }
  return { buffer: buf.buffer, persisted };
}

async function fetchModel(name, onBytes = () => {}) {
  const cache = await openModelCache();
  const cached = cache ? await cache.match(modelUrl(name)) : null;
  if (cached) { const buf = await cached.arrayBuffer(); onBytes(buf.byteLength, true); return buf; }
  return (await downloadModel(cache, name, onBytes)).buffer;
}

async function probeWebGPU() {
  if (!nav.gpu) return false;
  try {
    const adapter = await nav.gpu.requestAdapter();
    if (!adapter) return false;
    const device = await adapter.requestDevice();
    if (!device) return false;
    try { device.destroy?.(); } catch (e) { /* ignore */ }
    return true;
  } catch (e) {
    return false;
  }
}

function defaultDecWorkers() {
  if (isIOS) return 1;
  if (isMobile) {
    return ((nav.deviceMemory || 4) >= 6 && (nav.hardwareConcurrency || 4) >= 4) ? 2 : 1;
  }
  return Math.min(4, Math.max(1, nav.hardwareConcurrency || 4));
}

async function createSessionForModel(key, name, buffer, preferGpu) {
  if (preferGpu) {
    try {
      const session = await ort.InferenceSession.create(buffer, {
        executionProviders: ['webgpu'], graphOptimizationLevel: 'all',
      });
      return { key, name, session, ep: 'webgpu' };
    } catch (e) {
      console.warn(`[ototori-omr] ${name}: WebGPU session failed, using WASM`, e);
    }
  }
  try {
    const session = await ort.InferenceSession.create(buffer, {
      executionProviders: ['wasm'], graphOptimizationLevel: 'all',
    });
    return { key, name, session, ep: 'wasm' };
  } catch (e) {
    if (!preferGpu) throw e;
    console.warn(`[ototori-omr] ${name}: retrying WASM session from a fresh model buffer`, e);
    const fresh = await fetchModel(name);
    const session = await ort.InferenceSession.create(fresh, {
      executionProviders: ['wasm'], graphOptimizationLevel: 'all',
    });
    return { key, name, session, ep: 'wasm' };
  }
}

async function switchSessionToWasm(entry) {
  const old = entry.session;
  await releaseSession(old);
  const buffer = await fetchModel(entry.name);
  const session = await ort.InferenceSession.create(buffer, {
    executionProviders: ['wasm'], graphOptimizationLevel: 'all',
  });
  entry.session = session;
  entry.ep = 'wasm';
  if (sessions && sessions.info && sessions.info.providers) sessions.info.providers[entry.key] = 'wasm';
}

// ORT leaves session.run pending for ever when the GPU device is lost, so the
// loss itself has to fail the call for the WASM fallback to start.
let gpuLost = false;
const lostWaiters = new Set();
const gpuLostError = () => new Error('WebGPU device was lost');

export function watchGpuDevice(device) {
  gpuLost = false;
  device?.lost?.then(() => {
    gpuLost = true;
    for (const reject of lostWaiters) reject(gpuLostError());
    lostWaiters.clear();
  });
}

export function unlessGpuLost(start) {
  if (gpuLost) return Promise.reject(gpuLostError());
  return new Promise((resolve, reject) => {
    lostWaiters.add(reject);
    start().then(resolve, reject).finally(() => lostWaiters.delete(reject));
  });
}

/** session.run that always frees the input tensors, also when it fails. */
async function runFeeds(entry, feeds) {
  const run = () => entry.session.run(feeds);
  try { return await (entry.ep === 'webgpu' ? unlessGpuLost(run) : run()); }
  finally { for (const tensor of Object.values(feeds)) disposeTensor(tensor); }
}

/** Releases a session; one on a lost device may never finish, so it is not awaited. */
async function releaseSession(session) {
  const released = Promise.resolve(session?.release?.()).catch(() => {});
  if (!gpuLost) await released;
}

/** True when a failed WebGPU session was replaced by WASM, so the call can be retried. */
async function fallbackToWasm(entry, err) {
  if (err && err.name === 'Cancelled') return false;
  const stuck = gpuLost && ortBuild !== WASM_BUILD;
  if (!stuck && entry.ep !== 'webgpu') return false;
  console.warn(`[ototori-omr] ${entry.name}: WebGPU inference failed, falling back to WASM`, err);
  if (stuck) await leaveLostRuntime();
  else await switchSessionToWasm(entry);
  return true;
}

/**
 * After a lost device the WebGPU build stays inside the unfinished run
 * ("Session already started"), so every main-thread session moves to the
 * WASM-only build, which has its own runtime instance.
 */
async function leaveLostRuntime() {
  await importOrt(WASM_BUILD, sessions.info.threads);
  for (const entry of [sessions.seg, sessions.enc]) await switchSessionToWasm(entry);
  sessions.dec = null;  // ensureMainDecoder() makes it again in the new runtime
  sessions.info.backend = 'wasm';
  sessions.info.ortBuild = WASM_BUILD;
}

async function importOrt(build, threads) {
  const runtime = await import(new URL(build, ORT_BASE).href);
  try { runtime.env.logLevel = 'error'; } catch (e) { /* ignore */ }
  runtime.env.wasm.wasmPaths = ORT_BASE;
  runtime.env.wasm.numThreads = self.crossOriginIsolated ? Math.max(1, threads) : 1;
  if (self.crossOriginIsolated && runtime.env.wasm.numThreads > 1) {
    try { runtime.env.wasm.proxy = false; } catch (e) { /* ignore */ }
  }
  ort = runtime;
  ortBuild = build;
}

async function runModel(entry, makeFeeds) {
  try {
    return await runFeeds(entry, makeFeeds());
  } catch (err) {
    if (!(await fallbackToWasm(entry, err))) throw err;
    return await runFeeds(entry, makeFeeds());
  }
}

/**
 * Runs `total` items in batches. batchSize() is asked before every batch, so a
 * fallback can shrink it; when infer fails and fallback resolves true, the same
 * start is run again. consume only sees successful batches.
 */
export async function runBatches(total, { batchSize, infer, consume, fallback }) {
  let start = 0;
  while (start < total) {
    const n = Math.max(1, Math.min(batchSize(), total - start));
    let out;
    try { out = await infer(start, n); }
    catch (err) {
      if (await fallback(err)) continue;
      throw err;
    }
    consume(out, start, n);
    start += n;
  }
}

/* --------------------------- decoder worker pool --------------------------- */

export async function createDecPool(size, ortBase, modelBuffer, { onCrash = () => {} } = {}) {
  const entries = [];
  const idle = [];
  const queue = [];
  const pending = new Map();
  const state = { nextId: 1, generation: 0, heapUsed: 0, healthy: true };

  const terminate = (reason) => {
    state.healthy = false;
    for (const entry of entries) {
      entry.task = null;
      try { entry.worker.terminate(); } catch (e) { /* ignore */ }
    }
    idle.length = 0;
    queue.length = 0;
    const tasks = [...pending.values()];
    pending.clear();
    for (const task of tasks) task.reject(reason);
  };

  // A crashed or out-of-memory worker takes the whole pool down.
  const crash = (error) => {
    if (!state.healthy) return;
    console.warn('[ototori-omr] decoder worker crashed', error);
    onCrash(error);
    terminate(error);
  };

  const send = (worker, msg, transfer) => {
    if (transfer && transfer.length) worker.postMessage(msg, transfer);
    else worker.postMessage(msg);
  };

  const dispatch = (entry, task) => {
    entry.task = task;
    send(entry.worker, {
      type: 'decode', id: task.id, contextData: task.contextData,
      contextDims: task.contextDims, maxSteps: task.maxSteps,
    }, [task.contextData.buffer]);
  };

  const pump = () => {
    while (idle.length > 0 && queue.length > 0) {
      const task = queue.shift();
      const entry = idle.pop();
      if (task.generation !== state.generation) {
        pending.delete(task.id);
        task.reject(cancelledError());
        idle.push(entry);
        continue;
      }
      dispatch(entry, task);
    }
  };

  const handleResult = (entry, msg) => {
    if (!state.healthy) return;
    if (msg.type === 'error' && msg.fatal) { crash(new Error(msg.message || 'decoder worker failed')); return; }
    const task = pending.get(msg.id);
    pending.delete(msg.id);
    if (entry.task && entry.task.id === msg.id) entry.task = null;
    if (msg.type === 'result') {
      if (msg.heapUsed) state.heapUsed = Math.max(state.heapUsed, msg.heapUsed);
      if (task) {
        if (task.generation !== state.generation) {
          task.reject(cancelledError());
        } else {
          task.resolve({
            tokens: msg.tokens, reachedEos: msg.reachedEos,
            decoderMs: msg.decoderMs, steps: msg.steps,
          });
        }
      }
    } else if (task) {
      const err = new Error(msg.message || 'decoder worker failed');
      if (msg.name) err.name = msg.name;
      task.reject(err);
    }
    idle.push(entry);
    pump();
  };

  const initOne = (worker) => new Promise((resolve, reject) => {
    worker.onmessage = (ev) => {
      const msg = ev.data;
      if (msg.type === 'ready') resolve(msg);
      else if (msg.type === 'init-error') {
        const err = new Error(msg.message || 'decoder worker init failed');
        if (msg.name) err.name = msg.name;
        reject(err);
      }
    };
    worker.onerror = (ev) => reject(new Error((ev && ev.message) || 'decoder worker init error'));
  });

  try {
    for (let i = 0; i < size; i++) {
      const worker = new Worker(new URL('./decoder-worker.js', import.meta.url), { type: 'module' });
      entries.push({ worker, task: null, ready: null });
    }
    // Slice the model for workers 1..N-1 before transferring the original
    // buffer to worker 0, leaving no duplicate buffer on the main thread.
    const payloads = entries.map((entry, i) => i === 0 ? modelBuffer : modelBuffer.slice(0));
    for (let i = 0; i < entries.length; i++) entries[i].ready = initOne(entries[i].worker);
    for (let i = 0; i < entries.length; i++) {
      const payload = payloads[i];
      send(entries[i].worker, { type: 'init', ortBase, decoderBuffer: payload }, [payload]);
    }
    const readyMsgs = await Promise.all(entries.map((e) => e.ready));

    let maxSessionMs = 0;
    for (let i = 0; i < entries.length; i++) {
      const entry = entries[i];
      const msg = readyMsgs[i];
      if (msg.heapUsed) state.heapUsed = Math.max(state.heapUsed, msg.heapUsed);
      maxSessionMs = Math.max(maxSessionMs, msg.sessionMs || 0);
      entry.worker.onmessage = (ev) => handleResult(entry, ev.data);
      entry.worker.onerror = (ev) => crash(new Error((ev && ev.message) || 'decoder worker error'));
      idle.push(entry);
    }

    return {
      size,
      sessionMs: maxSessionMs,
      heapUsed: () => state.heapUsed,
      healthy: () => state.healthy,
      decode(contextData, contextDims, maxSteps) {
        return new Promise((resolve, reject) => {
          if (!state.healthy) { reject(new Error('decoder worker pool has stopped')); return; }
          const id = state.nextId++;
          const task = {
            id, contextData, contextDims: contextDims || [1, 1280, 512], maxSteps,
            generation: state.generation, resolve, reject,
          };
          pending.set(id, task);
          const entry = idle.pop();
          if (entry) dispatch(entry, task);
          else queue.push(task);
        });
      },
      cancel() {
        state.generation++;
        for (const task of queue.splice(0)) {
          pending.delete(task.id);
          task.reject(cancelledError());
        }
        for (const task of pending.values()) task.reject(cancelledError());
        pending.clear();
        for (const entry of entries) {
          if (entry.task) {
            try { entry.worker.postMessage({ type: 'cancel' }); } catch (e) { /* ignore */ }
          }
        }
      },
      terminate() { terminate(cancelledError()); },
    };
  } catch (err) {
    for (const entry of entries) {
      try { entry.worker.terminate(); } catch (e) { /* ignore */ }
    }
    throw err;
  }
}

/**
 * Downloads (or reads from the Cache API) the three models and creates the
 * ORT sessions, once. onProgress(stage, done, total): 'download' in bytes,
 * then 'session' 0..3.
 */
export function ensureLoaded({ threads = 4, decWorkers = null, onProgress = () => {} } = {}) {
  if (sessions) return Promise.resolve(sessions.info);
  if (!loading) {
    loading = load(threads, decWorkers, onProgress).catch((e) => { loading = null; throw e; });
  }
  return loading;
}

async function releaseSessions({ seg, enc, dec, pool }) {
  pool?.terminate();
  for (const session of [seg?.session, enc?.session, dec]) await releaseSession(session);
}

const createWasmSession = (buffer) => ort.InferenceSession.create(buffer, {
  executionProviders: ['wasm'], graphOptimizationLevel: 'all',
});

/** The main-thread decoder, created on first need (no pool, or the pool crashed). */
async function ensureMainDecoder() {
  if (!sessions.dec) sessions.dec = await createWasmSession(await fetchModel('decoder.onnx'));
  return sessions.dec;
}

function dropPool(crashed) {
  if (!sessions || sessions.pool !== crashed) return;
  sessions.pool = null;
  sessions.info.providers.dec = 'wasm';
  sessions.info.decWorkers = 0;
  sessions.info.poolFallback = true;
}

async function load(threads, decWorkersOverride, onProgress) {
  // After a lost device the WebGPU build of this page stays unusable.
  const useGpu = !gpuLost && await probeWebGPU();
  // ORT 1.31.1's ort.webgpu.min.mjs needs the asyncify WASM (not vendored);
  // the default min build uses the vendored JSEP WebGPU+WASM runtime.
  await importOrt(useGpu ? 'ort.min.mjs' : WASM_BUILD, threads);
  const t0 = now();
  const vocab = await (await fetch(new URL('../models/vocabulary.json', import.meta.url))).json();
  const total = Object.values(MODEL_SIZES).reduce((a, b) => a + b, 0);
  const progress = {};
  const report = (name, bytes) => {
    progress[name] = bytes;
    onProgress('download', Object.values(progress).reduce((a, b) => a + b, 0), total);
  };

  // Download what is missing straight into the Cache API, so that at most one
  // model buffer is held while the sessions are built.
  const cache = await openModelCache();
  const missing = [];
  for (const name of MODELS) {
    if (await isCached(cache, name)) progress[name] = MODEL_SIZES[name];
    else missing.push(name);
  }
  let fromCache = missing.length === 0;
  const held = new Map();  // a download the Cache API did not keep
  if (cache) {
    for (const name of missing) {
      const { buffer, persisted } = await downloadModel(cache, name, (bytes) => report(name, bytes));
      // Storage is full: the rest are fetched one by one as their sessions are made.
      if (!persisted) { held.set(name, buffer); break; }
    }
  }
  const downloadMs = now() - t0;
  const take = async (name) => {
    const buffer = held.get(name) ?? await fetchModel(name, (bytes, cached) => {
      if (!cached) { fromCache = false; report(name, bytes); }
    });
    held.delete(name);
    return buffer;
  };

  const decWorkers = decWorkersOverride == null
    ? defaultDecWorkers()
    : Math.max(0, Math.trunc(Number(decWorkersOverride) || 0));
  let seg = null, enc = null, dec = null, pool = null;
  let poolInitMs = 0;
  let poolError = null;
  const t1 = now();
  try {
    onProgress('session', 0, 3);
    seg = await createSessionForModel('seg', 'segnet.onnx', await take('segnet.onnx'), useGpu);
    onProgress('session', 1, 3);
    enc = await createSessionForModel('enc', 'encoder.onnx', await take('encoder.onnx'), useGpu);
    onProgress('session', 2, 3);
    if (decWorkers >= 1) {
      const tPool = now();
      try {
        const created = await createDecPool(decWorkers, ORT_BASE, await take('decoder.onnx'),
          { onCrash: () => dropPool(created) });
        pool = created;
        poolInitMs = now() - tPool;
      } catch (e) {
        poolError = e;
        console.warn('[ototori-omr] decoder worker pool failed; using main-thread WASM decoder:', e);
      }
    }
    if (seg.ep === 'webgpu' || enc.ep === 'webgpu') watchGpuDevice(ort.env.webgpu?.device);
    // The pool took (detached) its buffer, so a fallback reads the model again.
    if (!pool) dec = await createWasmSession(await take('decoder.onnx'));
    onProgress('session', 3, 3);
  } catch (e) {
    await releaseSessions({ seg, enc, dec, pool });
    throw e;
  }

  const info = {
    threads: ort.env.wasm.numThreads, isolated: self.crossOriginIsolated, fromCache,
    downloadMs: Math.round(downloadMs), sessionMs: Math.round(now() - t1), ort: ORT_VERSION,
    ortBuild, backend: useGpu ? 'webgpu' : 'wasm',
    decWorkers, poolInitMs: Math.round(poolInitMs),
    workerSessionMs: pool ? Math.round(pool.sessionMs || 0) : 0,
    providers: {
      seg: seg.ep,
      enc: enc.ep,
      dec: pool ? 'wasm-workers-1t' : 'wasm',
    },
  };
  if (poolError) info.poolFallback = true;
  vocabulary = vocab;
  sessions = { seg, enc, dec, pool, info };
  console.info('[ototori-omr] loaded', info);
  return info;
}

/** State of the recognition runtime and of the downloaded models, for the settings screen. */
export async function getRuntimeInfo() {
  let cachedModels = 0;
  const cache = await openModelCache();
  for (const name of MODELS) if (await isCached(cache, name)) cachedModels++;
  const info = sessions?.info;
  return {
    loaded: sessions != null,
    backend: info?.backend ?? null,
    providers: info ? { ...info.providers } : null,
    decWorkers: sessions?.pool?.size ?? 0,
    isolated: Boolean(globalThis.crossOriginIsolated),
    modelsCached: cachedModels === MODELS.length,
    cachedModels,
    totalModels: MODELS.length,
  };
}

/** Releases the sessions and deletes the downloaded models; the next recognition downloads them again. */
export async function clearModelCache() {
  await loading?.catch(() => {});
  await busy;
  const old = sessions;
  sessions = null;
  loading = null;
  if (old) await releaseSessions(old);
  if (typeof caches !== 'undefined') await caches.delete(MODEL_CACHE);
}

/* ----------------------------- segmentation ----------------------------- */

function fillPatchF32(gray, width, c, patch, plane) {
  patch.fill(255);
  const w = c.x1 - c.x0, h = c.y1 - c.y0;
  for (let py = 0; py < h; py++) {
    let src = (c.y0 + py) * width + c.x0;
    const dst = py * WINDOW;
    for (let px = 0; px < w; px++) {
      const v = gray[src++];
      patch[dst + px] = v;
      patch[plane + dst + px] = v;
      patch[2 * plane + dst + px] = v;
    }
  }
}

/** PageSegmentation: 320 px patches, per-pixel argmax, overlaps averaged (integer). */
async function segment(gray, width, height, cancelled, onPatch) {
  const sums = new Uint16Array(gray.length);
  const counts = new Uint8Array(gray.length);
  const rows = Math.max(1, Math.ceil(Math.max(height, WINDOW) / WINDOW));
  const cols = Math.max(1, Math.ceil(Math.max(width, WINDOW) / WINDOW));
  const total = rows * cols;
  const coords = [];
  for (let row = 0; row < Math.max(height, WINDOW); row += WINDOW) {
    const y = Math.min(row, height - WINDOW);
    for (let column = 0; column < Math.max(width, WINDOW); column += WINDOW) {
      const x = Math.min(column, width - WINDOW);
      coords.push({
        x, y, x0: Math.max(0, x), y0: Math.max(0, y),
        x1: Math.min(width, x + WINDOW), y1: Math.min(height, y + WINDOW),
      });
    }
  }
  const plane = WINDOW * WINDOW;
  const f32Patch = new Float32Array(3 * plane);
  let done = 0;
  await runBatches(coords.length, {
    batchSize: () => {
      checkCancelled(cancelled);
      return sessions.seg.ep === 'webgpu' ? (isMobile ? 4 : 8) : 1;
    },
    infer: (start, n) => {
      const inputData = n === 1 ? f32Patch : new Float32Array(n * 3 * plane);
      for (let j = 0; j < n; j++) {
        const patch = n === 1 ? f32Patch : inputData.subarray(j * 3 * plane, (j + 1) * 3 * plane);
        fillPatchF32(gray, width, coords[start + j], patch, plane);
      }
      return runFeeds(sessions.seg, {
        input: new ort.Tensor('float32', inputData, [n, 3, WINDOW, WINDOW]),
      });
    },
    // After the switch batchSize() is 1: WASM never gets a multi-patch batch.
    fallback: (err) => fallbackToWasm(sessions.seg, err),
    consume: (out, start, n) => {
      try {
        const logits = out.output.data;
        for (let j = 0; j < n; j++) {
          checkCancelled(cancelled);
          const { x0, y0, x1, y1 } = coords[start + j];
          const base = j * 6 * plane;
          for (let py = 0; py < y1 - y0; py++) {
            for (let px = 0; px < x1 - x0; px++) {
              const i = py * WINDOW + px;
              let best = -Infinity, label = 0;
              for (let c = 0; c < 6; c++) {
                const v = logits[base + c * plane + i];
                if (v > best) { best = v; label = c; }
              }
              const d = (y0 + py) * width + x0 + px;
              sums[d] += label; counts[d]++;
            }
          }
          done++;
          onPatch(done, total);
        }
      } finally {
        disposeTensor(out.output);
      }
    },
  });
  const labels = new Uint8Array(gray.length);
  for (let i = 0; i < labels.length; i++) labels[i] = counts[i] === 0 ? 0 : Math.trunc(sums[i] / counts[i]);
  return labels;
}

function argmax(data) {
  let best = -Infinity, index = 0;
  for (let i = 0; i < data.length; i++) if (data[i] > best) { best = data[i]; index = i; }
  return index;
}

const int64 = (v) => new ort.Tensor('int64', BigInt64Array.from([BigInt(v)]), [1, 1]);

async function encodeCanvas(canvas) {
  const pixels = new Float32Array(canvas.length);
  for (let i = 0; i < canvas.length; i++) pixels[i] = (canvas[i] / 255 - 0.7931) / 0.1738;
  const t = now();
  const out = await runModel(sessions.enc, () => ({
    input: new ort.Tensor('float32', pixels, [1, 1, 256, 1280]),
  }));
  return { output: out.output, ms: now() - t };
}

function contextFromEncodedTensor(tensor) {
  const dims = tensor.dims || [1, 1280, 512];
  let data;
  try {
    data = tensor.data instanceof Float32Array
      ? new Float32Array(tensor.data)
      : Float32Array.from(tensor.data);
  } finally {
    disposeTensor(tensor);
  }
  return { data, dims };
}

/**
 * StaffDecoder.decode on the main thread (fallback when no decoder worker
 * pool is available). Context is the encoder output tensor.
 */
async function decodeStaffMain(canvas, cancelled, maxSteps = 608) {
  const t0 = now();
  const encoded = await encodeCanvas(canvas);
  const context = encoded.output;
  await ensureMainDecoder();  // after the encoder, which may have changed runtimes
  const encoderMs = now() - t0;
  let reduced = null;
  let cache = [];
  const tokens = [];
  let rhythm = 1, pitch = 0, lift = 0, articulation = 0, slur = 0, eos = false;
  const t1 = now();
  try {
    reduced = new ort.Tensor('float32', context.data.slice(0, 512), [1, 1, 512]);
    for (let i = 0; i < 32; i++) cache.push(new ort.Tensor('float32', new Float32Array(0), [1, 8, 0, 64]));
    for (let step = 0; step < maxSteps; step++) {
      checkCancelled(cancelled);
      const rhythms = int64(rhythm);
      const pitchs = int64(pitch);
      const lifts = int64(lift);
      const articulations = int64(articulation);
      const slurs = int64(slur);
      const cacheLen = new ort.Tensor('int64', BigInt64Array.from([BigInt(step)]), [1]);
      const stepTensors = [rhythms, pitchs, lifts, articulations, slurs, cacheLen];
      const feeds = {
        rhythms, pitchs, lifts, articulations, slurs,
        context: step === 0 ? context : reduced,
        cache_len: cacheLen,
      };
      for (let i = 0; i < 32; i++) feeds['cache_in' + i] = cache[i];
      let out;
      try {
        out = await sessions.dec.run(feeds);
      } finally {
        for (const t of stepTensors) disposeTensor(t);
      }
      const rhythmVal = argmax(out.out_rhythms.data);
      const pitchVal = argmax(out.out_pitchs.data);
      const liftVal = argmax(out.out_lifts.data);
      const positionVal = argmax(out.out_positions.data);
      const articulationVal = argmax(out.out_articulations.data);
      const slurVal = argmax(out.out_slurs.data);
      const eosNow = rhythmVal === 2;
      let attentionX = NaN;
      if (!eosNow) {
        const att = out.attention;
        if (att && att.data && att.data.length > 0) attentionX = att.data[0];
      }
      const nextCache = [];
      for (let i = 0; i < 32; i++) nextCache.push(out['cache_out' + i]);
      for (let i = 0; i < 32; i++) disposeTensor(cache[i]);
      cache = nextCache;
      for (const name of ['out_rhythms', 'out_pitchs', 'out_lifts', 'out_positions',
        'out_articulations', 'out_slurs', 'attention']) disposeTensor(out[name]);
      rhythm = rhythmVal; pitch = pitchVal; lift = liftVal;
      articulation = articulationVal; slur = slurVal;
      if (eosNow) { eos = true; break; }
      tokens.push([rhythm, pitch, lift, positionVal, articulation, slur, attentionX]);
    }
  } finally {
    for (let i = 0; i < cache.length; i++) disposeTensor(cache[i]);
    disposeTensor(reduced);
    disposeTensor(context);
  }
  return { tokens, reachedEos: eos, encoderMs, decoderMs: now() - t1 };
}

/** SymbolVocabulary.decode: the six names of a token. */
function named(token) {
  const v = vocabulary;
  return [v.rhythm[token[0]], v.pitch[token[1]], v.lift[token[2]], v.position[token[3]], v.articulation[token[4]], v.slur[token[5]]];
}

/** Rendered RGBA page -> grayscale at the recognition width 1920 (as PdfPageRasterizer). */
export function pageGray(rgba, w, h) {
  const full = new Uint8Array(w * h);
  for (let i = 0, p = 0; i < full.length; i++, p += 4) full[i] = (77 * rgba[p] + 150 * rgba[p + 1] + 29 * rgba[p + 2] + 128) >> 8;
  const height = Math.round(h * (1920 / w));
  if (!(height > 0 && 1920 * height <= 16_000_000)) throw new Error('ページの縦横比が大きすぎます。');
  return { gray: resizeLinear(full, w, h, 1920, height), width: 1920, height };
}

/** FNV-1a of a canvas, for the decode memo (PageOmr's Pixels key). */
function hashPixels(bytes) {
  let h = 0x811c9dc5;
  for (let i = 0; i < bytes.length; i++) h = Math.imul(h ^ bytes[i], 0x01000193);
  return h >>> 0;
}

const sameBytes = (a, b) => {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
  return true;
};

const sameSymbols = (a, b) => a.length === b.length && a.every((s, i) => s.every((v, k) => v === b[i][k]));
const noteCount = (symbols) => symbols.filter((s) => s[0].startsWith('note_') && s[1] !== '.').length;
const header = (symbols) => symbols.filter((s) => s[0].startsWith('clef_') || s[0].startsWith('keySignature_'));

/**
 * PageOmr.recognize on prepared staves (main-thread decoder fallback):
 * decodes every staff, retries a staff whose measure count disagrees with
 * barlines corroborated by both neighbours, and collects the warnings.
 */
async function recognizeStaves(gray, width, height, geometries, cancelled, onProgress, timing) {
  const warnings = [];
  if (geometries.length === 0) {
    warnings.push('五線を検出できませんでした。元のページを確認してください。');
    return { staves: [], warnings };
  }
  const memo = new Map();  // hash -> [{pixels, result}]
  async function decode(pixels) {
    const key = hashPixels(pixels);
    const hit = (memo.get(key) || []).find((m) => sameBytes(m.pixels, pixels));
    if (hit) return hit.result;
    checkCancelled(cancelled);
    const result = await decodeStaffMain(pixels, cancelled);
    timing.encoder = (timing.encoder || 0) + result.encoderMs;
    timing.decoder = (timing.decoder || 0) + result.decoderMs;
    timing.staves = (timing.staves || 0) + 1;
    if (!memo.has(key)) memo.set(key, []);
    memo.get(key).push({ pixels, result });
    return result;
  }
  const primary = geometries.map((geometry, index) => {
    const neighbours = [];
    for (let k = Math.max(0, index - 2); k <= Math.min(geometries.length - 1, index + 2); k++) if (k !== index) neighbours.push(geometries[k]);
    const restored = restoreLeft(geometry, neighbours);
    return [restored, prepareStaff(gray, width, height, restored, geometries[index - 1], geometries[index + 1])];
  });
  const output = [];
  for (let index = 0; index < geometries.length; index++) {
    checkCancelled(cancelled);
    const before = geometries[index - 1], after = geometries[index + 1];
    const geometry = primary[index][0];
    if (geometry !== geometries[index]) warnings.push(`五線 ${index + 1}: 欠落を避けるため、左右の範囲を隣接する五線から補いました。`);
    if (geometry.inferredLine) warnings.push(`五線 ${index + 1}: 1 本の位置を推定しました。`);
    let canvas = primary[index][1];
    onProgress('staff', index, geometries.length);
    let decoded = await decode(canvas.pixels);
    let symbols = decoded.tokens.map(named);
    const ends = corroboratedEnds(gray, width, height, geometry, before, after);
    let neighboursAgree = ends.length > 0 && measureCount(symbols) !== ends.length &&
      output.length > 0 && measureCount(output[output.length - 1].symbols) === ends.length && after != null;
    if (neighboursAgree) {
      const next = prepareStaff(gray, width, height, after, geometry, geometries[index + 2]);
      neighboursAgree = measureCount((await decode(next.pixels)).tokens.map(named)) === ends.length;
    }
    if (neighboursAgree) {
      const originalNotes = noteCount(symbols);
      const originalHeader = header(symbols);
      for (const extra of [2.0, 6.0]) {
        checkCancelled(cancelled);
        const top = Math.max(0, Math.max(
          Math.trunc((before ? before.lines[before.lines.length - 1] : 0) + geometry.spacing),
          Math.trunc(canvas.bounds.top - extra * geometry.spacing)));
        if (top >= canvas.bounds.top) continue;
        const bounds = { ...canvas.bounds, top };
        const retryCanvas = { pixels: canvasFor(gray, width, height, geometry, bounds), bounds };
        const retry = await decode(retryCanvas.pixels);
        const retrySymbols = retry.tokens.map(named);
        if (retry.reachedEos && measureCount(retrySymbols) === ends.length &&
            noteCount(retrySymbols) >= originalNotes && sameSymbols(header(retrySymbols), originalHeader)) {
          const oldCount = measureCount(symbols);
          canvas = retryCanvas; decoded = retry; symbols = retrySymbols;
          warnings.push(`五線 ${index + 1}: 原譜と隣接する2本の五線の小節線を照合し、切り出し範囲を広げて再認識しました（${oldCount} → ${ends.length}小節）。音符は原譜で確認してください。`);
          break;
        }
      }
      if (measureCount(symbols) !== ends.length) {
        warnings.push(`五線 ${index + 1}: 原譜の小節線は${ends.length}小節、認識記号は${measureCount(symbols)}小節です。再認識では一致せず、原譜の確認が必要です。`);
      }
    }
    if (!decoded.reachedEos) warnings.push(`五線 ${index + 1}: 記号の生成が上限に達しました。`);
    output.push({ geometry, crop: canvas.bounds, decoded, symbols });
  }
  onProgress('staff', geometries.length, geometries.length);
  return { staves: output, warnings };
}

/**
 * PageOmr.recognize with parallel single-threaded WASM decoder workers.
 * Primary staves are encoded on the main thread and immediately enqueued to
 * the worker pool (transferring each context); the corroboration / retry
 * pass uses the same pool and memoization.
 */
async function recognizeStavesWorkers(gray, width, height, geometries, cancelled, onProgress, timing) {
  const warnings = [];
  if (geometries.length === 0) {
    warnings.push('五線を検出できませんでした。元のページを確認してください。');
    return { staves: [], warnings };
  }
  const pool = sessions.pool;
  if (!pool) throw new Error('decoder worker pool is not initialised');
  const encodeMemo = new Map();  // contexts not yet handed to a worker
  const decodeMemo = new Map();
  const inflight = new Map();

  async function encodePixels(pixels) {
    const key = hashPixels(pixels);
    const hit = (encodeMemo.get(key) || []).find((m) => sameBytes(m.pixels, pixels));
    if (hit) return hit.ctx;
    checkCancelled(cancelled);
    const encoded = await encodeCanvas(pixels);
    timing.encoder = (timing.encoder || 0) + encoded.ms;
    timing.encodeCalls = (timing.encodeCalls || 0) + 1;
    const ctx = contextFromEncodedTensor(encoded.output);
    if (!encodeMemo.has(key)) encodeMemo.set(key, []);
    encodeMemo.get(key).push({ pixels, ctx });
    return ctx;
  }

  // pool.decode transfers (detaches) the buffer, so a context has a single owner.
  function takeContext(key, ctx) {
    encodeMemo.set(key, (encodeMemo.get(key) || []).filter((m) => m.ctx !== ctx));
  }

  const isDecoding = (key, pixels) => [decodeMemo, inflight]
    .some((map) => (map.get(key) || []).some((m) => sameBytes(m.pixels, pixels)));

  function startDecode(pixels) {
    const key = hashPixels(pixels);
    const hit = (decodeMemo.get(key) || []).find((m) => sameBytes(m.pixels, pixels));
    if (hit) return Promise.resolve(hit.result);
    const pend = (inflight.get(key) || []).find((m) => sameBytes(m.pixels, pixels));
    if (pend) return pend.promise;
    const promise = (async () => {
      const ctx = await encodePixels(pixels);
      checkCancelled(cancelled);
      takeContext(key, ctx);
      const out = await pool.decode(ctx.data, ctx.dims, 608);
      const result = { tokens: out.tokens, reachedEos: out.reachedEos, decoderMs: out.decoderMs };
      timing.decoder = (timing.decoder || 0) + result.decoderMs;
      timing.decodeSteps = (timing.decodeSteps || 0) + (out.steps || 0);
      timing.staves = (timing.staves || 0) + 1;
      if (!decodeMemo.has(key)) decodeMemo.set(key, []);
      decodeMemo.get(key).push({ pixels, result });
      return result;
    })();
    const entry = { pixels, promise };
    if (!inflight.has(key)) inflight.set(key, []);
    inflight.get(key).push(entry);
    promise.then(() => {
      const arr = inflight.get(key);
      if (!arr) return;
      const at = arr.indexOf(entry);
      if (at >= 0) arr.splice(at, 1);
      if (arr.length === 0) inflight.delete(key);
    }, () => {});
    return promise;
  }

  const primary = geometries.map((geometry, index) => {
    const neighbours = [];
    for (let k = Math.max(0, index - 2); k <= Math.min(geometries.length - 1, index + 2); k++) if (k !== index) neighbours.push(geometries[k]);
    const restored = restoreLeft(geometry, neighbours);
    return [restored, prepareStaff(gray, width, height, restored, geometries[index - 1], geometries[index + 1])];
  });

  try {
    let completed = 0;
    const reportDone = () => {
      completed++;
      onProgress('staff', completed, geometries.length);
    };
    onProgress('staff', 0, geometries.length);
    const primaryPromises = new Array(geometries.length);
    for (let index = 0; index < geometries.length; index++) {
      checkCancelled(cancelled);
      const pixels = primary[index][1].pixels;
      if (!pool.healthy()) throw new Error('decoder worker pool has stopped');
      if (!isDecoding(hashPixels(pixels), pixels)) await encodePixels(pixels);
      checkCancelled(cancelled);
      const p = startDecode(pixels);
      p.catch(() => {});
      p.then(reportDone, () => {});
      primaryPromises[index] = p;
    }
    const results = await Promise.all(primaryPromises);

    const output = [];
    for (let index = 0; index < geometries.length; index++) {
      checkCancelled(cancelled);
      const before = geometries[index - 1], after = geometries[index + 1];
      const geometry = primary[index][0];
      if (geometry !== geometries[index]) warnings.push(`五線 ${index + 1}: 欠落を避けるため、左右の範囲を隣接する五線から補いました。`);
      if (geometry.inferredLine) warnings.push(`五線 ${index + 1}: 1 本の位置を推定しました。`);
      let canvas = primary[index][1];
      let decoded = results[index];
      let symbols = decoded.tokens.map(named);
      const ends = corroboratedEnds(gray, width, height, geometry, before, after);
      let neighboursAgree = ends.length > 0 && measureCount(symbols) !== ends.length &&
        output.length > 0 && measureCount(output[output.length - 1].symbols) === ends.length && after != null;
      if (neighboursAgree) {
        const next = prepareStaff(gray, width, height, after, geometry, geometries[index + 2]);
        neighboursAgree = measureCount((await startDecode(next.pixels)).tokens.map(named)) === ends.length;
      }
      if (neighboursAgree) {
        const originalNotes = noteCount(symbols);
        const originalHeader = header(symbols);
        for (const extra of [2.0, 6.0]) {
          checkCancelled(cancelled);
          const top = Math.max(0, Math.max(
            Math.trunc((before ? before.lines[before.lines.length - 1] : 0) + geometry.spacing),
            Math.trunc(canvas.bounds.top - extra * geometry.spacing)));
          if (top >= canvas.bounds.top) continue;
          const bounds = { ...canvas.bounds, top };
          const retryCanvas = { pixels: canvasFor(gray, width, height, geometry, bounds), bounds };
          const retry = await startDecode(retryCanvas.pixels);
          const retrySymbols = retry.tokens.map(named);
          if (retry.reachedEos && measureCount(retrySymbols) === ends.length &&
              noteCount(retrySymbols) >= originalNotes && sameSymbols(header(retrySymbols), originalHeader)) {
            const oldCount = measureCount(symbols);
            canvas = retryCanvas; decoded = retry; symbols = retrySymbols;
            warnings.push(`五線 ${index + 1}: 原譜と隣接する2本の五線の小節線を照合し、切り出し範囲を広げて再認識しました（${oldCount} → ${ends.length}小節）。音符は原譜で確認してください。`);
            break;
          }
        }
        if (measureCount(symbols) !== ends.length) {
          warnings.push(`五線 ${index + 1}: 原譜の小節線は${ends.length}小節、認識記号は${measureCount(symbols)}小節です。再認識では一致せず、原譜の確認が必要です。`);
        }
      }
      if (!decoded.reachedEos) warnings.push(`五線 ${index + 1}: 記号の生成が上限に達しました。`);
      output.push({ geometry, crop: canvas.bounds, decoded, symbols });
    }
    onProgress('staff', geometries.length, geometries.length);
    return { staves: output, warnings };
  } catch (e) {
    try { pool.cancel(); } catch (e2) { /* ignore */ }
    throw e;
  }
}

/* --------------------------- grand-staff fallback -------------------------- */

/** Encodes here and decodes in a worker; result resolves to null without a usable pool. */
async function readInPool(pixels, cancelled, timing) {
  const pool = sessions.pool;
  if (!pool) return { result: null };
  const encoded = await encodeCanvas(pixels);
  timing.encoder = (timing.encoder || 0) + encoded.ms;
  timing.encodeCalls = (timing.encodeCalls || 0) + 1;
  const ctx = contextFromEncodedTensor(encoded.output);
  checkCancelled(cancelled);
  const result = pool.decode(ctx.data, ctx.dims, 608).catch((e) => {
    if (sessions.pool || e?.name === 'Cancelled') throw e;
    return null;
  });
  result.catch(() => {});
  return { result };  // wrapped, so that awaiting this call does not await the decoder
}

/**
 * Decodes each braced piano pair with a broken bar once more as a grand staff
 * and replaces what the new reading repairs (omr-grand-piano.js). staves are
 * ordered top to bottom and updated in place; their symbols carry page x.
 */
async function repairPianoStaves(gray, width, height, staves, systems, cancelled, onProgress, timing) {
  const warnings = [];
  const broken = findBrokenPianoSystems(systems.map(systemToMap),
    staves.map((s) => ({ symbols: s.symbols, lines: s.geometry.lines, profile: s.geometry.profile })));
  if (!broken.length) return warnings;
  const started = now();
  let changed = 0;
  try {
    const reads = [];
    for (const item of broken) {
      checkCancelled(cancelled);
      const bounds = grandCropBounds(width, height, staves[item.ri].geometry, staves[item.li].geometry,
        staves[item.ri - 1]?.geometry, staves[item.li + 1]?.geometry);
      const pixels = canvasOf(crop(gray, width, bounds), bounds.right - bounds.left, bounds.bottom - bounds.top);
      reads.push({ item, bounds, pixels, pooled: await readInPool(pixels, cancelled, timing) });
    }
    for (let n = 0; n < reads.length; n++) {
      checkCancelled(cancelled);
      onProgress('piano', n, reads.length);
      const { item, bounds, pixels, pooled } = reads[n];
      let decoded = await pooled.result;
      if (!decoded) {
        decoded = await decodeStaffMain(pixels, cancelled);
        timing.encoder = (timing.encoder || 0) + decoded.encoderMs;
      }
      timing.decoder = (timing.decoder || 0) + decoded.decoderMs;
      const joint = decoded.tokens.map((token) => {
        const x = tokenPageX(bounds, token);
        return x == null ? named(token) : [...named(token), x];
      });
      const hands = splitGrandStaffAutoT(joint, item.targetBarLengths);
      for (const [index, symbols] of [[item.ri, hands.rh], [item.li, hands.lh]]) {
        const staff = staves[index];
        const merged = mergeGrandPianoHand(staff.symbols, symbols, item.barCount, item.targetBarLengths, decoded.reachedEos);
        if (!merged.changedBars.length) continue;
        staff.symbols = merged.symbols;
        if (merged.replacedStaff) staff.decoded = { ...staff.decoded, reachedEos: true };
        changed++;
        warnings.push(`五線 ${staff.number}: ピアノの小節の長さが合わないため、上下の段をまとめて読み直しました（${merged.changedBars.length}小節を置き換え）。音符は原譜で確認してください。`);
      }
    }
    onProgress('piano', reads.length, reads.length);
  } catch (e) {
    if (e?.name === 'Cancelled') throw e;
    checkCancelled(cancelled);
    // The page is already read; a failed second reading only leaves it as it was.
    console.warn('[ototori-omr] grand-staff piano reading failed', e);
    warnings.push('ピアノの段をまとめて読み直せませんでした。小節の長さを原譜で確認してください。');
  }
  timing.grand_piano_decodes = broken.length;
  timing.grand_piano_staves = changed;
  timing.grand_piano_ms = now() - started;
  return warnings;
}

/**
 * PdfOmrEngine.analyzeLayout: ink mask, systems/braces/false staves, and
 * (when tokens are given for every staff) token places.
 * staves: [{lines, left, right, profile}]; tokens: per staff [{rhythm, pitch, x|null}].
 */
export function analyzeLayout(gray, width, height, staves, tokens = null) {
  const mask = inkMask(gray, width, height);
  const layout = analyze(mask, width, height, staves);
  if (tokens == null || tokens.length !== staves.length) return layout;
  layout.places = placeTokens(mask, width, height, staves, tokens);
  return layout;
}

const placeTokens = (mask, width, height, staves, tokens) =>
  staves.map((s, i) => place(mask, width, height, s.lines, s.left, s.right, tokens[i]));

/** PageLayoutResult.toData */
export function layoutToData(layout, grandPianoVersion) {
  const out = {
    systems: layout.systems.map(systemToMap),
    layout: { version: LAYOUT_VERSION, dropped_staves: layout.dropped, line_ink: layout.lineInk },
  };
  if (grandPianoVersion != null) out.layout.grand_piano_version = grandPianoVersion;
  // Per staff, per token: null or [x, y|null, confidence, snapped, (five line heights)].
  if (layout.places) out.places = layout.places.map((staff) => staff.map(placeToList));
  return out;
}

/** Attention x in page pixels, or null when the decoder gave none. */
function tokenPageX(crop, token) {
  const x = token ? token[6] : NaN;
  return Number.isFinite(x) ? pageX(crop, x) : null;
}

/**
 * Recognises one rendered page (RGBA at 300 dpi, see PdfPageRasterizer).
 * Returns Android's recognizePage map: staves[{lines, left, right, profile,
 * crop, reachedEos, symbols}], warnings, width, height, systems,
 * layout{version, dropped_staves, line_ink}, places, timing.
 * cancelled(): true stops with an Error named 'Cancelled'.
 * onProgress(stage, done, total): 'segment' (patches), then 'staff'.
 */
export function recognizePageData(args) {
  const run = busy.then(() => recognizeNow(args));
  busy = run.catch(() => {});
  return run;
}

async function recognizeNow({ rgba, srcWidth, srcHeight, cancelled = () => false, onProgress = () => {} }) {
  if (!sessions) throw new Error('認識モデルを読み込んでいません。');
  checkCancelled(cancelled);
  const started = now();
  const timing = {};
  let cancelSent = false;
  const cancelTimer = setInterval(() => {
    if (cancelSent) return;
    let stop = false;
    try { stop = Boolean(cancelled()); } catch (e) { stop = false; }
    if (!stop) return;
    cancelSent = true;
    if (sessions && sessions.pool) {
      try { sessions.pool.cancel(); } catch (e) { /* ignore */ }
    }
  }, 50);
  try {
    let t = now();
    const lap = (name) => { const n = now(); timing[name] = (timing[name] || 0) + (n - t); t = n; };
    const { gray, width, height } = pageGray(rgba, srcWidth, srcHeight);
    lap('gray');
    // PageOmr.detectStaves
    const adjusted = clahe(gray, width, height); lap('clahe');
    const labels = await segment(adjusted, width, height, cancelled, (done, total) => onProgress('segment', done, total));
    lap('segmentation');
    const geometries = detectStaves(labels, width, height); lap('geometry');
    checkCancelled(cancelled);
    const decodeStart = now();
    let page = null;
    if (sessions.pool) {
      try {
        page = await recognizeStavesWorkers(gray, width, height, geometries, cancelled, onProgress, timing);
      } catch (e) {
        // A crash has already cleared sessions.pool: finish this page on the main thread.
        if (sessions.pool || e?.name === 'Cancelled') throw e;
        checkCancelled(cancelled);
        console.warn('[ototori-omr] retrying the page with the main-thread decoder', e);
      }
    }
    page ??= await recognizeStaves(gray, width, height, geometries, cancelled, onProgress, timing);
    timing.decode_wall = now() - decodeStart;
    // Attention x in page pixels (grand-staff timing) as a 7th field; omitted when unknown.
    page.staves.forEach((s, index) => {
      s.number = index + 1;
      s.symbols = s.symbols.map((sym, i) => {
        const x = tokenPageX(s.crop, s.decoded.tokens[i]);
        return x == null ? [...sym] : [...sym, x];
      });
    });
    const boxes = page.staves.map((s) => ({ lines: s.geometry.lines, left: s.geometry.left, right: s.geometry.right, profile: s.geometry.profile }));
    let layoutStart = now();
    const mask = inkMask(gray, width, height);
    const layout = analyze(mask, width, height, boxes);
    timing.layout = now() - layoutStart;
    // System staff indices are ranks from the top (PageLayout).
    const ranked = [...page.staves].sort((a, b) => a.geometry.lines[0] - b.geometry.lines[0]);
    page.warnings.push(...await repairPianoStaves(gray, width, height, ranked, layout.systems, cancelled, onProgress, timing));
    // Places are found for the final symbols, so that they match one to one.
    layoutStart = now();
    layout.places = placeTokens(mask, width, height, boxes, page.staves.map((s) => s.symbols.map((sym) => (
      { rhythm: sym[0], pitch: sym[1], x: sym[6] ?? null }))));
    timing.layout += now() - layoutStart;
    timing.total = now() - started;
    timing.threads = sessions.info.threads;
    timing.decWorkers = sessions.pool ? sessions.pool.size : 0;
    timing.parallel_staves = sessions.pool ? sessions.pool.size : 1;
    // PageSymbolData.kt symbolData()
    const staves = page.staves.map((s) => {
      const c = s.crop;
      return {
        lines: s.geometry.lines, left: s.geometry.left, right: s.geometry.right,
        // (x, offset of the lines) along a tilted or bent staff; empty when straight.
        profile: (s.geometry.profile || []).map(([x, o]) => [Math.round(x * 10) / 10, Math.round(o * 100) / 100]),
        crop: [c.left, c.top, c.right, c.bottom],
        reachedEos: s.decoded.reachedEos,
        symbols: s.symbols,
      };
    });
    const timingOut = {};
    for (const [k, v] of Object.entries(timing)) timingOut[k] = Math.round(v);
    console.info('[ototori-omr] page', {
      total: timingOut.total, segment: timingOut.segmentation,
      encode: timingOut.encoder || 0, decode: timingOut.decoder || 0,
      layout: timingOut.layout, staves: page.staves.length,
      workers: timing.parallel_staves, backend: sessions.info.backend,
    });
    return { staves, warnings: page.warnings, width, height, ...layoutToData(layout, GRAND_PIANO_VERSION), timing: timingOut };
  } finally {
    clearInterval(cancelTimer);
  }
}

/**
 * PdfOmrEngine.layoutForCached: layout and token places for a page cached
 * with an older LAYOUT_VERSION, from the rendered page (no model inference).
 * Returns {systems, layout, places}.
 */
export function relayoutPageData({ rgba, srcWidth, srcHeight, data }) {
  const { gray, width, height } = pageGray(rgba, srcWidth, srcHeight);
  if (height !== data.height) throw new Error('ページの描画サイズが保存結果と一致しません。');
  const items = data.staves || [];
  const staves = items.map((staff) => ({
    lines: (staff.lines || []).map(Number),
    left: Number.isInteger(staff.left) ? staff.left : staff.crop[0],
    right: Number.isInteger(staff.right) ? staff.right : staff.crop[2],
    profile: (staff.profile || []).filter((p) => Array.isArray(p) && p.length === 2).map(([x, o]) => [Number(x), Number(o)]),
  }));
  const tokens = items.map((staff) => staff.symbols.map((s) => ({
    rhythm: s[0], pitch: s[1], x: typeof s[6] === 'number' ? s[6] : null })));
  // A new layout does not add the piano fallback: keep what the page was read with.
  return layoutToData(analyzeLayout(gray, width, height, staves, tokens), data.layout?.grand_piano_version);
}

/** True for a cached page whose layout is missing or older than targetVersion. */
export function needsRelayout(cached, targetVersion = LAYOUT_VERSION) {
  return Boolean(cached) && !(cached.layout && Number(cached.layout.version) >= targetVersion);
}

/**
 * A cached page with the current layout: as it is, or re-laid out from
 * render() (RGBA, no models) and saved with write(). Null when the cache does
 * not fit the rendered page and it has to be recognised again.
 */
export async function upgradeCachedPage(cached, { render, write, cancelled = () => false }) {
  if (!needsRelayout(cached)) return cached;
  checkCancelled(cancelled);
  const image = await render();
  checkCancelled(cancelled);
  let upgraded;
  try {
    upgraded = { ...cached, ...relayoutPageData({ rgba: image.rgba, srcWidth: image.width, srcHeight: image.height, data: cached }) };
  } catch (e) {
    console.warn('[ototori-omr] cached page cannot be re-laid out; recognising it again', e);
    return null;
  }
  await write(upgraded);
  return upgraded;
}
