/*
 * Decoder worker: runs decoder.onnx's autoregressive loop with ONNX Runtime
 * Web WASM (1 thread) inside a module Worker. The decoder model buffer and
 * each encoded staff context are transferred to avoid copies on the main
 * thread; KV-cache and output tensors are disposed every step so long pages
 * do not leak memory.
 */
const DEFAULT_ORT_BASE = new URL('../vendor/onnxruntime-web/', import.meta.url).href;

let ort = null;
let session = null;
let cancelled = false;

const now = () => performance.now();

function cancelledError() {
  const e = new Error('認識を中止しました。');
  e.name = 'Cancelled';
  return e;
}

// After a WASM abort or an allocation failure the session cannot be trusted:
// the pool is torn down and the main thread decodes instead.
function isFatal(err) {
  if (err?.name === 'Cancelled') return false;
  return err instanceof RangeError || (typeof WebAssembly !== 'undefined' && err instanceof WebAssembly.RuntimeError) ||
    /abort|out of memory|memory access|allocation|bad_alloc/i.test(String(err?.message ?? err));
}

function dispose(tensor) {
  try { tensor?.dispose?.(); } catch (e) { /* ignore */ }
}

function argmax(data) {
  let best = -Infinity, index = 0;
  for (let i = 0; i < data.length; i++) {
    const v = data[i];
    if (v > best) { best = v; index = i; }
  }
  return index;
}

function heapUsed() {
  return self.performance && performance.memory ? performance.memory.usedJSHeapSize : null;
}

async function handleInit(msg) {
  cancelled = false;
  const t0 = now();
  const base = msg.ortBase || DEFAULT_ORT_BASE;
  const distUrl = base.endsWith('/') ? base : base + '/';
  ort = await import(new URL('ort.wasm.min.mjs', distUrl).href);
  ort.env.wasm.wasmPaths = distUrl;
  ort.env.wasm.numThreads = 1;
  try { ort.env.wasm.proxy = false; } catch (e) { /* ignore */ }
  session = await ort.InferenceSession.create(msg.decoderBuffer, {
    executionProviders: ['wasm'],
    graphOptimizationLevel: 'all',
  });
  self.postMessage({ type: 'ready', sessionMs: now() - t0, heapUsed: heapUsed() });
}

async function handleDecode(msg) {
  cancelled = false;
  const t1 = now();
  const raw = msg.contextData;
  const received = raw instanceof Float32Array ? raw : new Float32Array(raw);
  const dims = msg.contextDims || [1, 1280, 512];
  const seq = dims[1] || 1280;
  const perCtx = seq * 512;
  const maxSteps = msg.maxSteps || 608;

  let fullData = received;
  if (fullData.length !== perCtx) {
    fullData = new Float32Array(perCtx);
    fullData.set(received.subarray(0, Math.min(perCtx, received.length)));
  }
  const reducedData = received.slice(0, 512);
  const fullCtx = new ort.Tensor('float32', fullData, [1, seq, 512]);
  const reducedCtx = new ort.Tensor('float32', reducedData, [1, 1, 512]);
  const makeEmpty = () => new ort.Tensor('float32', new Float32Array(0), [1, 8, 0, 64]);
  let cache = [];
  for (let i = 0; i < 32; i++) cache.push(makeEmpty());

  const tokens = [];
  let rhythm = 1, pitch = 0, lift = 0, articulation = 0, slur = 0, eos = false;
  let steps = 0;
  const mkInt = (v) => new ort.Tensor('int64', BigInt64Array.from([BigInt(v)]), [1, 1]);

  try {
    for (let step = 0; step < maxSteps; step++) {
      if (cancelled) throw cancelledError();
      const rhythms = mkInt(rhythm);
      const pitchs = mkInt(pitch);
      const lifts = mkInt(lift);
      const articulations = mkInt(articulation);
      const slurs = mkInt(slur);
      const cacheLen = new ort.Tensor('int64', BigInt64Array.from([BigInt(step)]), [1]);
      const stepTensors = [rhythms, pitchs, lifts, articulations, slurs, cacheLen];
      const feeds = {
        rhythms, pitchs, lifts, articulations, slurs,
        context: step === 0 ? fullCtx : reducedCtx,
        cache_len: cacheLen,
      };
      for (let i = 0; i < 32; i++) feeds['cache_in' + i] = cache[i];
      let out;
      try {
        out = await session.run(feeds);
      } finally {
        for (const t of stepTensors) dispose(t);
      }
      steps++;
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
      for (let i = 0; i < 32; i++) dispose(cache[i]);
      cache = nextCache;
      for (const name of ['out_rhythms', 'out_pitchs', 'out_lifts', 'out_positions',
        'out_articulations', 'out_slurs', 'attention']) dispose(out[name]);
      rhythm = rhythmVal; pitch = pitchVal; lift = liftVal;
      articulation = articulationVal; slur = slurVal;
      if (eosNow) { eos = true; break; }
      tokens.push([rhythm, pitch, lift, positionVal, articulation, slur, attentionX]);
    }
    return { tokens, reachedEos: eos, decoderMs: now() - t1, steps, heapUsed: heapUsed() };
  } finally {
    for (let i = 0; i < 32; i++) dispose(cache[i]);
    dispose(fullCtx);
    dispose(reducedCtx);
  }
}

self.onmessage = async (e) => {
  const msg = e.data;
  if (msg.type === 'init') {
    try { await handleInit(msg); }
    catch (err) {
      self.postMessage({ type: 'init-error', name: err?.name || '', message: String(err?.stack || err) });
    }
    return;
  }
  if (msg.type === 'cancel') { cancelled = true; return; }
  if (msg.type === 'decode') {
    try {
      const result = await handleDecode(msg);
      self.postMessage({ type: 'result', id: msg.id, ...result });
    } catch (err) {
      self.postMessage({
        type: 'error', id: msg.id, name: err?.name || '', message: String(err?.stack || err), fatal: isFatal(err),
      });
    }
  }
};
