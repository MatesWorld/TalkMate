// Lean WebGPU core utilities for TalkMate custom WebGPU inference engines.
// Zero external dependencies, zero WASM, minimal CPU heap.

// The device cannot run an engine (missing WebGPU, adapter or feature).
export class GPUUnsupportedError extends Error {
  constructor(message) {
    super(message);
    this.name = "GPUUnsupportedError";
  }
}

// The GPU device was lost (`reason` is "destroyed" or "unknown"). Every pending and later call
// on an engine that used it rejects with this; make a new device and load again.
export class GPUDeviceLostError extends Error {
  constructor(info) {
    super(`GPU device lost (${info?.reason ?? "unknown"}): ${info?.message ?? ""}`);
    this.name = "GPUDeviceLostError";
    this.reason = info?.reason ?? "unknown";
  }
}

// WebGPU reported a validation or out-of-memory error for an engine's commands, so its output
// cannot be trusted. `kind` is "validation" or "out-of-memory".
export class GPUCommandError extends Error {
  constructor(label, kind, gpuError) {
    super(`${label}: GPU ${kind} error: ${gpuError?.message ?? gpuError}`);
    this.name = "GPUCommandError";
    this.kind = kind;
  }
}

// GPU command buffer resolved without writing expected output (for example iOS dropping GPU
// submits while a WKWebView in a keyboard extension is hidden).
export class GPUExecutionError extends Error {
  constructor(label, detail = "") {
    super(`${label}: GPU did not execute commands${detail ? ` (${detail})` : ""}`);
    this.name = "GPUExecutionError";
  }
}

// Requests the device. The speech engine's shaders need `shader-f16`; without it this throws
// GPUUnsupportedError instead of building shaders that would fail later.
export async function initWebGPU(log = () => {}, { requireF16 = true } = {}) {
  if (!navigator.gpu) throw new GPUUnsupportedError("WebGPU unavailable");
  const adapter = await navigator.gpu.requestAdapter({ powerPreference: "high-performance" });
  // No adapter can be passing (the GPU busy or the page just starting), so it is not "unsupported".
  if (!adapter) throw new Error("No WebGPU adapter right now");
  const requiredFeatures = [];
  const hasF16 = adapter.features.has("shader-f16");
  if (requireF16 && !hasF16) throw new GPUUnsupportedError("Unsupported device: the GPU has no shader-f16 support");
  if (hasF16) requiredFeatures.push("shader-f16");
  const lim = adapter.limits;
  const requiredLimits = {
    maxBufferSize: lim.maxBufferSize,
    maxStorageBufferBindingSize: lim.maxStorageBufferBindingSize,
    maxComputeWorkgroupStorageSize: lim.maxComputeWorkgroupStorageSize,
    maxComputeInvocationsPerWorkgroup: lim.maxComputeInvocationsPerWorkgroup,
    maxComputeWorkgroupSizeX: lim.maxComputeWorkgroupSizeX,
    maxStorageBuffersPerShaderStage: Math.min(lim.maxStorageBuffersPerShaderStage, 16),
  };
  const device = await adapter.requestDevice({ requiredFeatures, requiredLimits });
  deviceState(device).lost.catch((e) => log("GPU DEVICE LOST: " + e.message));
  device.addEventListener("uncapturederror", (e) => log("GPU UNCAPTURED ERROR: " + (e.error && e.error.message)));
  return { adapter, device, hasF16, limits: device.limits };
}

// Throws GPUUnsupportedError unless `device` has every feature in `features`.
export function requireFeatures(device, features, engineName) {
  for (const f of features) {
    if (!device.features.has(f)) throw new GPUUnsupportedError(`Unsupported device: ${engineName} needs the GPU feature "${f}"`);
  }
}

// Per-device loss tracking, shared by every engine on the device.
const DEVICE_STATES = new WeakMap();
function deviceState(device) {
  let state = DEVICE_STATES.get(device);
  if (state) return state;
  state = { error: null, pending: new Set(), lost: null };
  state.lost = device.lost.then((info) => {
    state.error = new GPUDeviceLostError(info);
    for (const reject of state.pending) reject(state.error);
    state.pending.clear();
    throw state.error;
  });
  state.lost.catch(() => {});
  DEVICE_STATES.set(device, state);
  return state;
}

// Runs an engine's calls one at a time, in order. Engines share one uniform arena, readback
// buffer and caches per instance, so overlapping calls would corrupt each other. Once the
// device is lost, the running call and every queued or later call reject with GPUDeviceLostError.
export class GPUCallQueue {
  constructor(device, name) {
    this.state = deviceState(device);
    this.name = name;
    this.tail = Promise.resolve();
    this.closed = null;
  }

  run(work) {
    const call = this.tail.then(() => this._start(work));
    this.tail = call.catch(() => {});
    return call;
  }

  _start(work) {
    if (this.state.error) return Promise.reject(this.state.error);
    if (this.closed) return Promise.reject(new Error(`${this.name} was ${this.closed}`));
    return new Promise((resolve, reject) => {
      this.state.pending.add(reject);
      Promise.resolve()
        .then(work)
        .then(resolve, reject)
        .finally(() => this.state.pending.delete(reject));
    });
  }

  // Lets the running call finish, then runs `finalWork` (even after device loss). Queued and
  // later calls reject with "<name> was <why>".
  close(why, finalWork = () => {}) {
    this.closed = why;
    const done = this.tail.then(() => finalWork());
    this.tail = done.catch(() => {});
    return done;
  }
}

// Runs `record` (synchronous GPU calls: buffer creation, encoding, submit) inside validation and
// out-of-memory error scopes. Returns its result and a promise that rejects with GPUCommandError
// if WebGPU reported either. JavaScript is single-threaded, so no other engine's calls can land
// inside these scopes.
export function withErrorScopes(device, label, record) {
  device.pushErrorScope("out-of-memory");
  device.pushErrorScope("validation");
  let result;
  let thrown = null;
  try {
    result = record();
  } catch (e) {
    thrown = e;
  }
  const validation = device.popErrorScope();
  const oom = device.popErrorScope();
  const errors = Promise.all([validation, oom]).then(([v, o]) => {
    if (o) throw new GPUCommandError(label, "out-of-memory", o);
    if (v) throw new GPUCommandError(label, "validation", v);
  });
  if (thrown) {
    errors.catch(() => {});
    throw thrown;
  }
  return { result, errors };
}

// Creates buffers and keeps their total size, so an engine can report the GPU memory it holds.
export class GPUBufferSet {
  constructor(device) {
    this.device = device;
    this.buffers = new Set();
    this.bytes = 0;
  }
  create(desc) {
    const buf = this.device.createBuffer(desc);
    this.buffers.add(buf);
    this.bytes += desc.size;
    return buf;
  }
  release(buf) {
    if (!buf || !this.buffers.has(buf)) return;
    this.buffers.delete(buf);
    this.bytes -= buf.size;
    buf.destroy();
  }
  releaseAll() {
    for (const buf of this.buffers) buf.destroy();
    this.buffers.clear();
    this.bytes = 0;
  }
  get megabytes() {
    return this.bytes / 1048576;
  }
}

export async function fetchSlice(url, from, size) {
  const sep = url.includes("?") ? "&" : "?";
  const r = await fetch(`${url}${sep}from=${from}&size=${size}`);
  if (!r.ok) throw new Error(`fetchSlice failed ${r.status} for ${url} @${from}+${size}`);
  return { buf: await r.arrayBuffer(), total: Number(r.headers.get("X-Total") || 0) };
}

export async function fetchFileSize(url) {
  const r = await fetch(`${url}?from=0&size=0`);
  if (!r.ok) throw new Error(`fetchFileSize failed ${r.status} for ${url}`);
  return Number(r.headers.get("X-Total") || 0);
}

// Stream [fileOffset .. fileOffset + byteLength) straight into a single GPUBuffer in chunks.
// `buffers` (a GPUBufferSet) creates the buffer when given, so it counts toward the engine's total.
export async function streamFileToGPUBuffer(
  device, url, fileOffset, byteLength,
  chunkBytes = 4 * 1024 * 1024,
  usage = GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST,
  buffers = null
) {
  const alignedSize = (byteLength + 31) & ~31;
  if (alignedSize > device.limits.maxBufferSize) {
    throw new GPUUnsupportedError(`Unsupported device: ${url} needs a ${alignedSize}-byte GPU buffer; the limit is ${device.limits.maxBufferSize}`);
  }
  const desc = { size: alignedSize, usage };
  const gpuBuf = buffers ? buffers.create(desc) : device.createBuffer(desc);
  let pos = 0;
  while (pos < byteLength) {
    const n = Math.min(chunkBytes, byteLength - pos);
    const { buf } = await fetchSlice(url, fileOffset + pos, n);
    if (buf.byteLength !== n) throw new Error(`Short read from ${url} at ${fileOffset + pos}: wanted ${n} bytes, got ${buf.byteLength}`);
    // writeBuffer requires multiple of 4 bytes
    const rem = buf.byteLength & 3;
    if (rem === 0) {
      device.queue.writeBuffer(gpuBuf, pos, buf);
    } else {
      const padded = new Uint8Array((buf.byteLength + 3) & ~3);
      padded.set(new Uint8Array(buf));
      device.queue.writeBuffer(gpuBuf, pos, padded);
    }
    pos += n;
  }
  return gpuBuf;
}

// Dynamic uniform ring buffer (each slot is 64 bytes >= minUniformBufferOffsetAlignment 32).
export class UniformArena {
  constructor(device, maxSlots = 4096, slotBytes = 64, buffers = null) {
    this.device = device;
    this.slotBytes = slotBytes;
    this.slotU32 = slotBytes >> 2;
    this.maxSlots = maxSlots;
    this.u32 = new Uint32Array(maxSlots * this.slotU32);
    this.f32 = new Float32Array(this.u32.buffer);
    this.cursor = 0;
    const desc = { size: maxSlots * slotBytes, usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST };
    this.buffer = buffers ? buffers.create(desc) : device.createBuffer(desc);
  }
  reset() {
    this.cursor = 0;
  }
  // Allocates one slot, writes u32 values and returns the byte offset.
  pushU32(vals) {
    const slot = this.cursor++;
    if (slot >= this.maxSlots) throw new Error("UniformArena overflow");
    const base = slot * this.slotU32;
    for (let i = 0; i < vals.length; i++) this.u32[base + i] = vals[i];
    return slot * this.slotBytes;
  }
  pushMixed(u32Vals, f32Pairs = []) {
    const offset = this.pushU32(u32Vals);
    const base = offset / Uint32Array.BYTES_PER_ELEMENT;
    for (let i = 0; i < f32Pairs.length; i++) this.f32[base + f32Pairs[i][0]] = f32Pairs[i][1];
    return offset;
  }
  flush() {
    if (this.cursor > 0) {
      this.device.queue.writeBuffer(this.buffer, 0, this.u32.buffer, 0, this.cursor * this.slotBytes);
    }
  }
  destroy() {
    this.buffer.destroy();
  }
}

export const rmsNormBody = (weight) => /* wgsl */ `
@compute @workgroup_size(64, 1, 1)
fn main(
  @builtin(workgroup_id) wgid: vec3<u32>,
  @builtin(local_invocation_id) lid: vec3<u32>
) {
  let m = wgid.x;
  let tid = lid.x;
  if (m >= p.M) { return; }
  let xb = p.x_off + m * p.D;
  var ssq: f32 = 0.0;
  for (var i: u32 = tid; i < p.D; i += 64u) {
    let v = X[xb + i];
    ssq += v * v;
  }
  smem[tid] = ssq;
  workgroupBarrier();
  if (tid < 32u) { smem[tid] += smem[tid + 32u]; } workgroupBarrier();
  if (tid < 16u) { smem[tid] += smem[tid + 16u]; } workgroupBarrier();
  if (tid < 8u)  { smem[tid] += smem[tid + 8u]; }  workgroupBarrier();
  if (tid < 4u)  { smem[tid] += smem[tid + 4u]; }  workgroupBarrier();
  if (tid < 2u)  { smem[tid] += smem[tid + 2u]; }  workgroupBarrier();
  let inv = inverseSqrt((smem[0] + smem[1]) / f32(p.D) + p.eps);
  let yb = p.y_off + m * p.D;
  for (var i: u32 = tid; i < p.D; i += 64u) {
    Y[yb + i] = X[xb + i] * inv * ${weight};
  }
}
`.trim();

// Helper to create compute pipeline with explicit bind group layout
export function makeComputePipeline(device, code, entryPoint, bindGroupLayout) {
  const module = device.createShaderModule({ code });
  const layout = device.createPipelineLayout({ bindGroupLayouts: [bindGroupLayout] });
  return device.createComputePipeline({
    layout,
    compute: { module, entryPoint },
  });
}

// Fast JS f16 -> f32 lookup table (65536 entries, 256 KB)
export const F16_TO_F32 = (() => {
  const tbl = new Float32Array(65536);
  const f32 = new Float32Array(1);
  const u32 = new Uint32Array(f32.buffer);
  for (let h = 0; h < 65536; h++) {
    const s = (h >> 15) & 1;
    let e = (h >> 10) & 31;
    let m = h & 1023;
    if (e === 0) {
      if (m === 0) {
        u32[0] = s << 31;
      } else {
        while ((m & 1024) === 0) { m <<= 1; e--; }
        e++;
        m &= 1023;
        u32[0] = (s << 31) | ((e + 112) << 23) | (m << 13);
      }
    } else if (e === 31) {
      u32[0] = (s << 31) | 0x7f800000 | (m << 13);
    } else {
      u32[0] = (s << 31) | ((e + 112) << 23) | (m << 13);
    }
    tbl[h] = f32[0];
  }
  return tbl;
})();

const WGSL_CANARY = /* wgsl */ `
struct Params { nonce: u32, p0: u32, p1: u32, p2: u32 };
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read_write> Out: array<u32>;
@compute @workgroup_size(1, 1, 1)
fn main() {
  Out[0] = p.nonce;
}
`;

export class GPUCanary {
  constructor(device) {
    this.device = device;
    this.seq = 0;
    this.tail = Promise.resolve();
    const bgl = device.createBindGroupLayout({
      entries: [
        { binding: 0, visibility: GPUShaderStage.COMPUTE, buffer: { type: "uniform" } },
        { binding: 1, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
      ],
    });
    this.pipeline = makeComputePipeline(device, WGSL_CANARY, "main", bgl);
    this.uBuf = device.createBuffer({ size: 16, usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST });
    this.outBuf = device.createBuffer({ size: 16, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST | GPUBufferUsage.COPY_SRC });
    this.rbBuf = device.createBuffer({ size: 16, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST });
    this.bg = device.createBindGroup({
      layout: bgl,
      entries: [{ binding: 0, resource: { buffer: this.uBuf } }, { binding: 1, resource: { buffer: this.outBuf } }],
    });
  }

  verify() {
    const p = this.tail.then(() => this._run());
    this.tail = p.catch(() => {});
    return p;
  }

  async _run() {
    const t0 = performance.now();
    this.seq = (this.seq + 1) & 0xffff;
    const expected = (0xA5A50000 | Math.max(1, this.seq)) >>> 0;
    const { errors } = withErrorScopes(this.device, "GPUCanary", () => {
      this.device.queue.writeBuffer(this.uBuf, 0, new Uint32Array([expected, 0, 0, 0]));
      this.device.queue.writeBuffer(this.outBuf, 0, new Uint32Array([0, 0, 0, 0]));
      const enc = this.device.createCommandEncoder();
      const pass = enc.beginComputePass();
      pass.setPipeline(this.pipeline);
      pass.setBindGroup(0, this.bg);
      pass.dispatchWorkgroups(1, 1, 1);
      pass.end();
      enc.copyBufferToBuffer(this.outBuf, 0, this.rbBuf, 0, 4);
      this.device.queue.submit([enc.finish()]);
    });
    const [mapped, checked] = await Promise.allSettled([this.rbBuf.mapAsync(GPUMapMode.READ, 0, 4), errors]);
    if (checked.status === "rejected") {
      if (mapped.status === "fulfilled") this.rbBuf.unmap();
      throw checked.reason;
    }
    if (mapped.status === "rejected") throw mapped.reason;
    const got = new Uint32Array(this.rbBuf.getMappedRange(0, 4))[0] >>> 0;
    this.rbBuf.unmap();
    return { ok: got === expected, expected, got, ms: performance.now() - t0 };
  }
}

const CANARIES = new WeakMap();

export function verifyGPUExecution(device) {
  let canary = CANARIES.get(device);
  if (!canary) {
    canary = new GPUCanary(device);
    CANARIES.set(device, canary);
  }
  return canary.verify();
}

export async function assertGPUExecution(device, label) {
  const res = await verifyGPUExecution(device);
  if (!res.ok) {
    throw new GPUExecutionError(label, `expected=0x${res.expected.toString(16)} got=0x${res.got.toString(16)}`);
  }
  return res;
}

export async function readNonZeroCheck(device, gpuBuf, byteOffset = 0, byteLen = 16) {
  const alignedOff = byteOffset & ~3;
  const alignedLen = Math.max(4, (byteLen + 3) & ~3);
  const rb = device.createBuffer({ size: alignedLen, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST });
  try {
    const { errors } = withErrorScopes(device, "readNonZeroCheck", () => {
      const enc = device.createCommandEncoder();
      enc.copyBufferToBuffer(gpuBuf, alignedOff, rb, 0, alignedLen);
      device.queue.submit([enc.finish()]);
    });
    const [mapped, checked] = await Promise.allSettled([rb.mapAsync(GPUMapMode.READ, 0, alignedLen), errors]);
    if (checked.status === "rejected") {
      if (mapped.status === "fulfilled") rb.unmap();
      throw checked.reason;
    }
    if (mapped.status === "rejected") throw mapped.reason;
    const words = new Uint32Array(rb.getMappedRange(0, alignedLen));
    const nonZero = words.some((w) => w !== 0);
    const sample = Array.from(words.slice(0, Math.min(4, words.length)));
    rb.unmap();
    return { nonZero, sample };
  } finally {
    rb.destroy();
  }
}
