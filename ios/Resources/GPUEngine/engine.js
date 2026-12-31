// The keyboard's GPU page: runs the speech and cleanup models on the GPU for KeyboardGPUEngine,
// which calls `window.tm.*` one at a time and reads model files through its `models/` scheme.
// Nothing here decides a dictation's text: the host sends every prompt core built and applies
// every rule to what comes back.
//
// Every call answers { ok: true, ... } or { ok: false, kind, message }. `kind` is:
//   "unsupported"  the probe found this device cannot run the page (no WebGPU or shader-f16)
//   "modelUnsupported"  this model does not fit this GPU's limits; the other model carries on
//   "dead"         the page cannot be trusted any more (GPU device lost, with `lost`, or the GPU
//                  stopped running work while the page was visible)
//   "interrupted"  the keyboard was hidden while the call ran, so its GPU work may not have run;
//                  nothing it touched is kept
//   "failed"       this model failed (a missing file, an error in this call); the other model
//                  and the page carry on
// iOS drops GPU work from a hidden keyboard and reads back zeros, so no call starts while the
// page is hidden, and a call during which the page was hidden, or after which the GPU no longer
// answers, keeps nothing.
import { GPUDeviceLostError, GPUExecutionError, GPUUnsupportedError, initWebGPU, verifyGPUExecution } from "./gpu.js";
import { DEFAULT_DEC_BITS, MAX_SAMPLES, WebGPUCohere } from "./cohere.js";
import { WebGPULLM } from "./llm.js";

const SPEECH_DIR = "models/cohere-transcribe-2.0-nano";
const log = (text) => { try { webkit.messageHandlers.gpu.postMessage({ type: "log", text }); } catch {} };

let device = null;
let lost = null;
let speech = null;
const previews = new Map();
let previewSession = null; // { key, samples: Float32Array, length, tokens }
let cleanup = null; // { llm, file }
let visible = false;
let hideEpoch = 0;
let recordingEpoch = 0;

class Interrupted extends Error {
  constructor(label) {
    super(`${label}: the keyboard was hidden (host ${visible ? "visible" : "hidden"}, document ${document.visibilityState})`);
    this.name = "Interrupted";
  }
}

const isVisible = () => visible && document.visibilityState !== "hidden";
document.addEventListener("visibilitychange", () => { if (document.visibilityState === "hidden") hideEpoch++; });

function answer(e, kind) {
  return { ok: false, kind, message: `${e?.name ?? "Error"}: ${e?.message ?? e}`, lost: e instanceof GPUDeviceLostError };
}

// Whether the GPU runs work now. Right after the keyboard reappears it may take a moment.
async function gpuAnswers() {
  for (let i = 0; i < 4; i++) {
    const c = await verifyGPUExecution(device);
    if (c.ok) return true;
    if (!isVisible()) return false;
    await new Promise((r) => setTimeout(r, 120));
  }
  return false;
}

// Runs `work` only while the page is visible, and keeps its result only if the page stayed
// visible and the GPU still answers afterwards. `discard` drops what the work left behind.
async function guarded(label, work, discard = async () => {}) {
  if (lost) return answer(lost, "dead");
  if (!device) return answer(new Error("the page has no GPU device"), "failed");
  if (!isVisible()) return answer(new Interrupted(label), "interrupted");
  const epoch = hideEpoch;
  const stillVisible = () => isVisible() && hideEpoch === epoch;
  try {
    if (!(await gpuAnswers())) {
      if (!stillVisible()) return answer(new Interrupted(label), "interrupted");
      return answer(new GPUExecutionError(label, "the GPU did not answer before the call"), "dead");
    }
    const result = await work();
    const answered = await verifyGPUExecution(device);
    if (!stillVisible()) {
      await discard().catch(() => {});
      return answer(new Interrupted(label), "interrupted");
    }
    if (!answered.ok) {
      await discard().catch(() => {});
      return answer(new GPUExecutionError(label, "the GPU stopped answering"), "dead");
    }
    return { ok: true, ...result };
  } catch (e) {
    await discard().catch(() => {});
    if (lost || e instanceof GPUDeviceLostError) return answer(lost ?? e, "dead");
    if (!stillVisible() || e instanceof Interrupted || e?.name === "AbortError") return answer(e, "interrupted");
    if (e instanceof GPUExecutionError) return answer(e, "dead");
    if (e instanceof GPUUnsupportedError) return answer(e, "modelUnsupported");
    return answer(e, "failed");
  }
}

function base64ToFloats(b64) {
  const bin = atob(b64);
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  return new Float32Array(bytes.buffer, 0, bytes.length >> 2);
}

async function dropCleanup() {
  const c = cleanup;
  cleanup = null;
  if (c) await c.llm.destroy().catch(() => {});
}

function resolvePreviewAudio(key, incoming, appendOffset) {
  if (appendOffset > 0) {
    if (!previewSession || previewSession.key !== key || previewSession.length !== appendOffset) {
      throw new Interrupted(`preview audio offset mismatch (${appendOffset} vs ${previewSession?.length ?? "none"})`);
    }
    const nextLen = previewSession.length + incoming.length;
    if (nextLen > MAX_SAMPLES) {
      throw new RangeError(`Preview audio exceeds ${MAX_SAMPLES} samples`);
    }
    if (nextLen > previewSession.samples.length) {
      const grown = new Float32Array(Math.min(MAX_SAMPLES, Math.max(nextLen, previewSession.samples.length * 2)));
      grown.set(previewSession.samples.subarray(0, previewSession.length));
      previewSession.samples = grown;
    }
    previewSession.samples.set(incoming, previewSession.length);
    previewSession.length = nextLen;
  } else {
    const cap = Math.min(MAX_SAMPLES, Math.max(incoming.length, 16000 * 8));
    const buf = new Float32Array(cap);
    buf.set(incoming);
    const keepTokens = previewSession && previewSession.key === key ? previewSession.tokens : [];
    previewSession = { key, samples: buf, length: incoming.length, tokens: keepTokens };
  }
  return previewSession;
}

window.tm = {
  setVisible(v) {
    if (!v && visible) hideEpoch++;
    visible = !!v;
  },

  // Asks for the GPU device. Without WebGPU or shader-f16 the device is unsupported; no adapter
  // right now is a failure that a later page may not have.
  async probe() {
    if (device) return { ok: true };
    try {
      const gpu = await initWebGPU(log, { requireF16: true });
      device = gpu.device;
      device.lost.then((info) => {
        lost = new GPUDeviceLostError(info);
        log(`device lost: ${info?.reason} ${info?.message}`);
      });
      const l = gpu.limits;
      return { ok: true, maxBufferSize: l.maxBufferSize, maxStorageBufferBindingSize: l.maxStorageBufferBindingSize };
    } catch (e) {
      return answer(e, e instanceof GPUUnsupportedError ? "unsupported" : "failed");
    }
  },

  async loadSpeech({ decBits = DEFAULT_DEC_BITS, chunkMB = 2 } = {}) {
    if (speech) return { ok: true, already: true };
    let loading = null;
    const res = await guarded("load speech", async () => {
      loading = new WebGPUCohere(device);
      const info = await loading.load(SPEECH_DIR, { decBits, chunkBytes: chunkMB * 1048576 });
      return { loadMS: info.totalLoadMS, gpuMB: loading.gpuMB };
    }, async () => { if (loading) await loading.destroy(); loading = null; });
    if (res.ok) speech = loading;
    return res;
  },

  // Loads the cleanup model in `file` (under models/) and evaluates `prefix`, the prompt up to
  // the transcript that core builds for the style, ahead of the dictation.
  async loadCleanup({ file, prefix, chunkMB = 2 }) {
    if (cleanup && cleanup.file !== file) await dropCleanup();
    const kept = cleanup;
    let loading = null;
    const res = await guarded("load cleanup", async () => {
      let info = null;
      if (!kept) {
        loading = new WebGPULLM(device);
        info = await loading.load(`models/${file}`, { chunkBytes: chunkMB * 1048576 });
      }
      const llm = loading ?? kept.llm;
      const prime = await llm.primePrefix(prefix);
      return { loadMS: info?.loadMS ?? 0, primeMS: prime.primeMS, gpuMB: llm.gpuMB, maxContext: llm.maxContext };
    }, async () => {
      if (loading) await loading.destroy();
      else kept?.llm.resetCache();
      loading = null;
    });
    if (res.ok && loading) cleanup = { llm: loading, file };
    return res;
  },

  // Extend only the current cache. The next full prompt validates every token.
  async readAhead({ prefix }) {
    if (!cleanup) return { ok: true };
    const { llm } = cleanup;
    const epoch = recordingEpoch;
    return guarded("read ahead", async () => {
      if (epoch === recordingEpoch) await llm.primePrefix(prefix, { temporary: true });
    }, async () => llm.resetCache());
  },

  discardReadAhead() {
    recordingEpoch++;
    cleanup?.llm.discardReadAhead().catch(() => {});
  },

  cancelPreview(id) {
    previews.get(id)?.abort();
  },

  // Transcribes one window of 16 kHz mono Float32 samples, sent as base64.
  // Live previews with `previewKey` reuse the window's buffered samples and previous
  // tokens (`draftTokens`) so each pass verifies existing words in batched steps.
  async transcribe({ samples, previewID, previewKey, appendOffset = 0 }) {
    if (!speech) return answer(new Error("the speech model is not loaded"), "failed");
    const preview = previewID ? new AbortController() : null;
    if (preview) previews.set(previewID, preview);
    try {
      return await guarded("transcribe", async () => {
        const incoming = base64ToFloats(samples);
        if (preview && previewKey) {
          const session = resolvePreviewAudio(previewKey, incoming, appendOffset);
          const draftTokens = session.tokens.length ? session.tokens : null;
          const options = { signal: preview.signal, batchSteps: 8, draftTokens };
          const r = await speech.transcribe(session.samples.subarray(0, session.length), options);
          session.tokens = r.tokens;
          return { text: r.text, finish: r.finishReason, ms: r.totalMS, melMS: r.melMS, encMS: r.encMS, decMS: r.decMS,
                   calls: r.calls, tokens: r.tokens.length, cachedLength: session.length };
        }
        previewSession = null;
        // Submitted GPU commands cannot be recalled. Only previews use
        // small batches so Stop can interrupt a long decode between them.
        const options = preview ? { signal: preview.signal, batchSteps: 8 } : {};
        const r = await speech.transcribe(incoming, options);
        return { text: r.text, finish: r.finishReason, ms: r.totalMS, melMS: r.melMS, encMS: r.encMS, decMS: r.decMS,
                 calls: r.calls, tokens: r.tokens.length };
      });
    } finally {
      if (preview) previews.delete(previewID);
    }
  },

  tokenCount({ text }) {
    if (!cleanup) return answer(new Error("the cleanup model is not loaded"), "failed");
    try {
      return { ok: true, count: cleanup.llm.tokenCount(text) };
    } catch (e) {
      return answer(e, "failed");
    }
  },

  // One model turn, as native TextCleaner's Session.complete runs it (see WebGPULLM.clean). A turn
  // whose reply may not fit this page's context, which is smaller than the model's trained one
  // native uses, runs nothing: the host cleans it natively.
  // `endMarker` is the turn's end marker core gives (CleanupPrompt.endMarker).
  async complete({ prompt, draftSource, replyLimit, endMarker }) {
    if (!cleanup) return answer(new Error("the cleanup model is not loaded"), "failed");
    const llm = cleanup.llm;
    let remaining;
    try {
      remaining = llm.maxContext - llm.tokenCount(prompt);
    } catch (e) {
      return answer(e, "failed");
    }
    if (remaining <= replyLimit) return { ok: true, pieces: [], eog: false, remaining, finish: "context", ms: 0 };
    return guarded("complete", async () => {
      const r = await llm.clean(prompt, draftSource, { replyLimit, endMarker });
      return { pieces: r.pieces, eog: r.eog, remaining: r.remaining, finish: r.finishReason, ms: r.totalMS };
    }, async () => llm.resetCache());
  },

};

window.onerror = (m, s, l) => log(`error: ${m} ${s}:${l}`);
window.onunhandledrejection = (e) => log(`rejection: ${e?.reason?.message ?? e?.reason}`);
webkit.messageHandlers.gpu.postMessage({ type: "ready" });
