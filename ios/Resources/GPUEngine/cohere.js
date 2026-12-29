// Custom WebGPU Cohere Transcribe 2.0 Nano Speech Engine (Apache-2.0 weights).
// The mel front end and decoding follow FluidAudio's Cohere pipeline (Apache License 2.0; see
// Resources/Notices/FluidAudio-LICENSE.txt). The weights are Cohere Transcribe 2 Nano (Apache-2.0).
// Reads TalkMate's ALREADY-INSTALLED CoreML .mlmodelc files directly:
//   - cohere_encoder.mlmodelc (model.mil + weights/weight.bin, INT8 per-channel)
//   - cohere_decoder_cache_external_v3.mlmodelc (model.mil + weights/weight.bin, FP16)
//   - vocab.json
// Optimizations:
//   - 2-real-in-1-complex FFT mel spectrogram
//   - Shared-memory f16-tiled conv1x1 for subsampler
//   - BM=64, BN=64, BK=32 f16 outer-product FMA Q8 GEMM with pre-scaled Bs & f32 accumulation
//   - Pipelined 4-chunk encoder submissions (keeps Metal CBs short with zero inter-chunk stalls)
//   - Decoder weights in FP16 as shipped (default, same weights as native), or quantized on the GPU at
//     load time to Q8_0 / Q4_0 with split vec4<u32> qs + f16 scales
//   - Precomputed Cross-KV, batched prompt prefill, speculative draft verification

import {
  GPUBufferSet, GPUCallQueue, GPUExecutionError, UniformArena, assertGPUExecution, fetchFileSize, makeComputePipeline, readNonZeroCheck, requireFeatures, streamFileToGPUBuffer, withErrorScopes,
} from "./gpu.js";

// ============================================================================
// 1. Fast Exact Cohere Mel Spectrogram (2-real-in-1-complex 512-pt FFT)
// ============================================================================
const N_FFT = 512;
const WIN_LEN = 400;
const HOP_LEN = 160;
const N_MELS = 128;
const N_BINS = N_FFT / 2 + 1; // 257

const MEL_TABLES = (() => {
  const win = new Float32Array(N_FFT);
  const padLeft = (N_FFT - WIN_LEN) >> 1; // 56
  for (let n = 0; n < WIN_LEN; n++) {
    win[padLeft + n] = 0.5 * (1.0 - Math.cos((2.0 * Math.PI * n) / (WIN_LEN - 1)));
  }

  const fSp = 200.0 / 3.0;
  const minLogHz = 1000.0;
  const minLogMel = 15.0;
  const logStep = Math.log(6.4) / 27.0;
  const hzToMel = (hz) => (hz >= minLogHz ? minLogMel + Math.log(hz / minLogHz) / logStep : hz / fSp);
  const melToHz = (mel) => (mel >= minLogMel ? minLogHz * Math.exp(logStep * (mel - minLogMel)) : fSp * mel);

  const melMin = hzToMel(0.0);
  const melMax = hzToMel(8000.0);
  const hzPts = new Float32Array(N_MELS + 2);
  const step = (melMax - melMin) / (N_MELS + 1);
  for (let i = 0; i < N_MELS + 2; i++) hzPts[i] = melToHz(melMin + i * step);

  const fftFreqs = new Float32Array(N_BINS);
  for (let k = 0; k < N_BINS; k++) fftFreqs[k] = (16000.0 * k) / N_FFT;

  const melStart = new Int32Array(N_MELS);
  const melEnd = new Int32Array(N_MELS);
  const melWeights = new Float32Array(N_MELS * N_BINS);
  for (let m = 0; m < N_MELS; m++) {
    const lo = hzPts[m], ce = hzPts[m + 1], hi = hzPts[m + 2];
    const lDen = Math.max(ce - lo, 1e-10);
    const rDen = Math.max(hi - ce, 1e-10);
    const enorm = 2.0 / Math.max(hi - lo, 1e-10);
    let s = N_BINS, e = 0;
    for (let k = 0; k < N_BINS; k++) {
      const f = fftFreqs[k];
      if (f < lo || f > hi) continue;
      const w = (f <= ce ? (f - lo) / lDen : (hi - f) / rDen) * enorm;
      if (w !== 0) {
        melWeights[m * N_BINS + k] = w;
        if (k < s) s = k;
        if (k + 1 > e) e = k + 1;
      }
    }
    melStart[m] = s;
    melEnd[m] = e;
  }

  const bitRev = new Uint16Array(N_FFT);
  for (let i = 0; i < N_FFT; i++) {
    let x = i, r = 0;
    for (let b = 0; b < 9; b++) { r = (r << 1) | (x & 1); x >>= 1; }
    bitRev[i] = r;
  }
  const cosT = new Float32Array(N_FFT >> 1);
  const sinT = new Float32Array(N_FFT >> 1);
  for (let k = 0; k < (N_FFT >> 1); k++) {
    const ang = (-2.0 * Math.PI * k) / N_FFT;
    cosT[k] = Math.cos(ang);
    sinT[k] = Math.sin(ang);
  }
  // Reusable scratch buffers (zero GC per call)
  const re = new Float32Array(N_FFT);
  const im = new Float32Array(N_FFT);
  const pwr0 = new Float32Array(N_BINS);
  const pwr1 = new Float32Array(N_BINS);
  const padded = new Float32Array(3500 * HOP_LEN + N_FFT + 64);
  return { win, melWeights, melStart, melEnd, bitRev, cosT, sinT, re, im, pwr0, pwr1, padded };
})();

// Audio limits per call, as the native speech recognizer windows it: at most 35 s (3500 mel frames,
// which the encoder buffers hold), and at least 0.5 s (shorter audio is padded with silence).
export const SAMPLE_RATE = 16000;
export const MAX_SAMPLES = 3500 * HOP_LEN; // 35 s
export const MIN_SAMPLES = SAMPLE_RATE / 2; // 0.5 s

export function computeCohereMel(samples) {
  const n = samples.length;
  if (n > MAX_SAMPLES) throw new RangeError(`Audio of ${(n / SAMPLE_RATE).toFixed(2)} s exceeds the 35 s a call takes; split it into windows first`);
  const validFrames = Math.floor(n / HOP_LEN);
  if (validFrames <= 1) throw new RangeError(`Audio of ${n} samples is too short for a mel spectrogram`);

  const { win, melWeights, melStart, melEnd, bitRev, cosT, sinT, re, im, pwr0, pwr1, padded } = MEL_TABLES;
  const padSize = N_FFT >> 1;
  const totalPad = n + 2 * padSize;
  padded.fill(0, 0, padSize);
  padded[padSize] = samples[0];
  for (let i = 1; i < n; i++) padded[padSize + i] = samples[i] - 0.97 * samples[i - 1];
  padded.fill(0, padSize + n, totalPad);

  const mel = new Float32Array(validFrames * N_MELS);
  const logGuard = 5.960464477539063e-8; // 2^-24

  const applyMel = (pwr, outBase) => {
    for (let m = 0; m < N_MELS; m++) {
      const s = melStart[m], e = melEnd[m];
      const wBase = m * N_BINS;
      let sum = 0.0;
      for (let k = s; k < e; k++) sum += melWeights[wBase + k] * pwr[k];
      mel[outBase + m] = Math.log(sum + logGuard);
    }
  };

  // Process 2 real frames per single complex 512-pt FFT!
  for (let f = 0; f < validFrames; f += 2) {
    const start0 = f * HOP_LEN;
    const has1 = f + 1 < validFrames;
    const start1 = has1 ? (f + 1) * HOP_LEN : 0;

    // Bit-reversed windowed load: frame0 -> re, frame1 -> im (only non-zero in [56..455]!)
    re.fill(0);
    im.fill(0);
    if (has1) {
      for (let i = 56; i < 456; i++) {
        const bi = bitRev[i];
        const w = win[i];
        re[bi] = padded[start0 + i] * w;
        im[bi] = padded[start1 + i] * w;
      }
    } else {
      for (let i = 56; i < 456; i++) {
        re[bitRev[i]] = padded[start0 + i] * win[i];
      }
    }

    // Stage 1 (size=2, twiddle=1) unrolled
    for (let i = 0; i < N_FFT; i += 2) {
      const r0 = re[i], i0 = im[i], r1 = re[i + 1], i1 = im[i + 1];
      re[i] = r0 + r1; im[i] = i0 + i1;
      re[i + 1] = r0 - r1; im[i + 1] = i0 - i1;
    }
    // Stages 2..9 (size=4..512)
    for (let size = 4; size <= N_FFT; size <<= 1) {
      const half = size >> 1;
      const stride = N_FFT / size;
      for (let i = 0; i < N_FFT; i += size) {
        // j=0 (twiddle=1)
        {
          const u = i, v = i + half;
          const r0 = re[u], i0 = im[u], r1 = re[v], i1 = im[v];
          re[u] = r0 + r1; im[u] = i0 + i1;
          re[v] = r0 - r1; im[v] = i0 - i1;
        }
        for (let j = 1; j < half; j++) {
          const tw = j * stride;
          const wr = cosT[tw], wi = sinT[tw];
          const u = i + j, v = u + half;
          const rv = re[v], iv = im[v];
          const vr = rv * wr - iv * wi;
          const vi = rv * wi + iv * wr;
          re[v] = re[u] - vr;
          im[v] = im[u] - vi;
          re[u] = re[u] + vr;
          im[u] = im[u] + vi;
        }
      }
    }

    // Separate two real spectra from Z(k) = X0(k) + i*X1(k)
    pwr0[0] = re[0] * re[0];
    pwr1[0] = im[0] * im[0];
    pwr0[256] = re[256] * re[256];
    pwr1[256] = im[256] * im[256];
    for (let k = 1; k < 256; k++) {
      const nk = N_FFT - k;
      const rk = re[k], ik = im[k], rnk = re[nk], ink = im[nk];
      const r0 = 0.5 * (rk + rnk), i0 = 0.5 * (ik - ink);
      pwr0[k] = r0 * r0 + i0 * i0;
      if (has1) {
        const r1 = 0.5 * (ik + ink), i1 = 0.5 * (rnk - rk);
        pwr1[k] = r1 * r1 + i1 * i1;
      }
    }

    applyMel(pwr0, f * N_MELS);
    if (has1) applyMel(pwr1, (f + 1) * N_MELS);
  }

  // Per-feature CMVN (ddof=1, eps=1e-5) over validFrames using Float32 arithmetic to match
  // FluidAudio CohereMelSpectrogram (ensures identical behavior on constant/silent frames).
  if (validFrames > 1) {
    const f32 = Math.fround;
    const invN = f32(validFrames);
    const invNm1 = f32(validFrames - 1);
    const eps = f32(1e-5);
    for (let m = 0; m < N_MELS; m++) {
      let sum = f32(0.0);
      for (let f = 0; f < validFrames; f++) sum = f32(sum + mel[f * N_MELS + m]);
      const mean = f32(sum / invN);
      let ssq = f32(0.0);
      for (let f = 0; f < validFrames; f++) {
        const d = f32(mel[f * N_MELS + m] - mean);
        ssq = f32(ssq + f32(d * d));
      }
      const std = f32(Math.sqrt(f32(ssq / invNm1)));
      const inv = Number.isFinite(std) ? f32(std + eps) : eps;
      for (let f = 0; f < validFrames; f++) {
        mel[f * N_MELS + m] = f32(f32(mel[f * N_MELS + m] - mean) / inv);
      }
    }
  }
  return { data: mel, validFrames };
}

// ============================================================================
// 2. CoreML MIL Parser (reads tensor offsets from model.mil for weight.bin)
// ============================================================================
function parseMILWeights(milText) {
  const map = new Map();
  const dwOrder = [];
  const linBiasMap = new Map();
  const convBiasMap = new Map();

  const lines = milText.split("\n");
  const reDeq = /tensor<[^,]+,\s*\[([^\]]*)\]>\s+(\w+)\s*=\s*constexpr_affine_dequantize\(\)\[(.*)\]/;
  const reConst = /tensor<[^,]+,\s*\[([^\]]*)\]>\s+(\w+)\s*=\s*const\(\)\[.*BLOBFILE\(.*offset\s*=\s*tensor<uint64,\s*\[\]>\((\d+)\)/;
  const reLin = /linear\(bias\s*=\s*(\w+),\s*weight\s*=\s*(\w+)/;
  const reConv = /conv\(bias\s*=\s*(\w+),.*weight\s*=\s*(\w+)/;
  const parseHexOrDecFloat = (s) => {
    const t = s.trim();
    const hm = /^([+-]?)0x([0-9a-fA-F]+)(?:\.([0-9a-fA-F]+))?[pP]([+-]?\d+)$/.exec(t);
    if (hm) {
      const sign = hm[1] === "-" ? -1 : 1;
      const intPart = parseInt(hm[2], 16);
      const fracHex = hm[3] || "";
      const fracPart = fracHex ? parseInt(fracHex, 16) / (16 ** fracHex.length) : 0;
      return sign * (intPart + fracPart) * (2 ** Number(hm[4]));
    }
    return Number(t);
  };

  for (let i = 0; i < lines.length; i++) {
    const l = lines[i];
    if (l.includes("constexpr_affine_dequantize")) {
      const m = reDeq.exec(l);
      if (m) {
        const shape = m[1].split(",").map((s) => Number(s.trim()));
        const name = m[2];
        const body = m[3];
        const qm = /quantized_data\s*=\s*tensor<[^>]+>\(BLOBFILE\([^;]*?offset\s*=\s*tensor<uint64,\s*\[\]>\((\d+)\)/.exec(body);
        const sm = /scale\s*=\s*tensor<[^>]+>\(BLOBFILE\([^;]*?offset\s*=\s*tensor<uint64,\s*\[\]>\((\d+)\)/.exec(body);
        const zm = /zero_point\s*=\s*tensor<[^>]+>\(BLOBFILE\([^;]*?offset\s*=\s*tensor<uint64,\s*\[\]>\((\d+)\)/.exec(body);
        if (qm && sm && zm) {
          map.set(name, {
            kind: "deq",
            shape,
            qOff: Number(qm[1]) + 64,
            sOff: Number(sm[1]) + 64,
            zOff: Number(zm[1]) + 64,
          });
          if (shape.length === 3 && shape[0] === 768 && shape[1] === 1 && shape[2] === 9) {
            dwOrder.push(name);
          }
        } else if (qm) {
          const sScalar = /scale\s*=\s*tensor<[^>]+>\(([^)]+)\)/.exec(body);
          const zScalar = /zero_point\s*=\s*tensor<[^>]+>\(([^)]+)\)/.exec(body);
          if (sScalar && zScalar) {
            map.set(name, {
              kind: "deqScalar",
              shape,
              qOff: Number(qm[1]) + 64,
              scale: parseHexOrDecFloat(sScalar[1]),
              zeroPoint: Number(zScalar[1].trim()),
            });
          }
        }
      }
    } else if (l.includes("BLOBFILE")) {
      const m = reConst.exec(l);
      if (m) {
        const shape = m[1] ? m[1].split(",").map((s) => Number(s.trim())) : [];
        map.set(m[2], { kind: "const", shape, off: Number(m[3]) + 64 });
      }
    } else if (l.includes(" = linear(")) {
      const m = reLin.exec(l);
      if (m && !linBiasMap.has(m[2])) linBiasMap.set(m[2], m[1]);
    } else if (l.includes(" = conv(")) {
      const m = reConv.exec(l);
      if (m && !convBiasMap.has(m[2])) convBiasMap.set(m[2], m[1]);
    }
  }
  return { map, dwOrder, linBiasMap, convBiasMap };
}

// ============================================================================
// 3. High-Performance WGSL Compute Shaders
// ============================================================================

// V2 Encoder Q8 GEMM: BM=64, BN=64, BK=32, pre-scaled f16 Bs[BK, BN], vec4<f16> outer-product FMA
// accumulated into vec4<f32> per K-tile! 2x less weight DRAM reads + 2x Apple GPU f16 ALU!
const WGSL_Q8_GEMM = /* wgsl */ `
enable f16;

struct Params {
  M: u32,
  N: u32,
  K: u32,
  q_u32_off: u32,
  s_u16_off: u32,
  z_byte_off: u32,
  b_u16_off: u32,
  flags: u32,        // bit 0: add bias, bit 1: add res_scale * out to Y in-place
  res_scale: f32,
  pad0: u32,
  pad1: u32,
  pad2: u32,
};
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> W: array<u32>;
@group(0) @binding(2) var<storage, read> X: array<vec4<f32>>;
@group(0) @binding(3) var<storage, read_write> Y: array<f32>;

// As: [BM=64, BK/4=8] vec4<f16> = 4 KB
// Bs: [BK=32, BN/4=16] vec4<f16> = 4 KB (4x4 transposed in registers so outer-product loads are 4 vec4<f16>s)
var<workgroup> As: array<vec4<f16>, 512>;
var<workgroup> Bs: array<vec4<f16>, 512>;
var<workgroup> Zp: array<f32, 64>;
var<workgroup> Sc: array<f32, 64>;

fn read_i8_at(byte_off: u32) -> f32 {
  let u = W[byte_off >> 2u];
  return f32(extractBits(i32(u), (byte_off & 3u) * 8u, 8u));
}
fn read_f16_idx(idx: u32) -> f32 {
  let w = W[idx >> 1u];
  let h = select(w & 0xFFFFu, w >> 16u, (idx & 1u) != 0u);
  return unpack2x16float(h).x;
}
fn unpack_i8x4(word: u32) -> vec4<f32> {
  let w = i32(word);
  return vec4<f32>(
    f32(extractBits(w, 0u, 8u)),
    f32(extractBits(w, 8u, 8u)),
    f32(extractBits(w, 16u, 8u)),
    f32(extractBits(w, 24u, 8u))
  );
}
fn store_y_row(gm: u32, col0: u32, vals: vec4<f32>, add_res: bool) {
  if (gm < p.M) {
    let yb = gm * p.N + col0;
    for (var j: u32 = 0u; j < 4u; j++) {
      if (col0 + j < p.N) {
        if (add_res) {
          Y[yb + j] = Y[yb + j] + p.res_scale * vals[j];
        } else {
          Y[yb + j] = vals[j];
        }
      }
    }
  }
}

@compute @workgroup_size(16, 8, 1)
fn main(
  @builtin(workgroup_id) wgid: vec3<u32>,
  @builtin(local_invocation_id) lid: vec3<u32>
) {
  let tx = lid.x; // 0..15 -> 4 cols each = 64 cols
  let ty = lid.y; // 0..7  -> 8 rows each = 64 rows
  let tid = ty * 16u + tx; // 0..127
  let m0 = wgid.y * 64u;
  let n0 = wgid.x * 64u;
  let k_u32 = p.K >> 2u;

  if (tid < 64u) {
    let gn = n0 + tid;
    Zp[tid] = select(0.0, read_i8_at(p.z_byte_off + gn), gn < p.N);
    Sc[tid] = select(0.0, read_f16_idx(p.s_u16_off + gn), gn < p.N);
  }
  workgroupBarrier();

  let ng = tid >> 3u;  // 0..15 (group of 4 N-cols)
  let kc4 = tid & 7u;  // 0..7  (group of 4 K-dims)
  let b_gn0 = n0 + ng * 4u;
  let zp0 = Zp[ng * 4u + 0u]; let zp1 = Zp[ng * 4u + 1u];
  let zp2 = Zp[ng * 4u + 2u]; let zp3 = Zp[ng * 4u + 3u];
  let sc0 = Sc[ng * 4u + 0u]; let sc1 = Sc[ng * 4u + 1u];
  let sc2 = Sc[ng * 4u + 2u]; let sc3 = Sc[ng * 4u + 3u];

  var c0 = vec4<f32>(0.0); var c1 = vec4<f32>(0.0); var c2 = vec4<f32>(0.0); var c3 = vec4<f32>(0.0);
  var c4 = vec4<f32>(0.0); var c5 = vec4<f32>(0.0); var c6 = vec4<f32>(0.0); var c7 = vec4<f32>(0.0);

  let nloc = tx * 4u;
  let ar0 = (ty * 8u + 0u) * 8u;
  let ar1 = (ty * 8u + 1u) * 8u;
  let ar2 = (ty * 8u + 2u) * 8u;
  let ar3 = (ty * 8u + 3u) * 8u;
  let ar4 = (ty * 8u + 4u) * 8u;
  let ar5 = (ty * 8u + 5u) * 8u;
  let ar6 = (ty * 8u + 6u) * 8u;
  let ar7 = (ty * 8u + 7u) * 8u;

  for (var k0: u32 = 0u; k0 < p.K; k0 += 32u) {
    let k0_u32 = k0 >> 2u;
    // Load As: 64 rows x 8 vec4 = 512 vec4 -> 128 threads x 4 loads each
    for (var s: u32 = 0u; s < 4u; s++) {
      let idx = tid + s * 128u;
      let mr = idx >> 3u;
      let akc4 = idx & 7u;
      let gm = m0 + mr;
      if (gm < p.M) {
        As[idx] = vec4<f16>(X[gm * k_u32 + k0_u32 + akc4]);
      } else {
        As[idx] = vec4<f16>(0.0h);
      }
    }
    // Load Bs: each thread loads 4 N-rows at kc4, transposes 4x4 in registers, stores 4 vec4<f16>s
    let qw_base = p.q_u32_off + b_gn0 * k_u32 + k0_u32 + kc4;
    let v0 = select(vec4<f16>(0.0h), vec4<f16>((unpack_i8x4(W[qw_base + 0u * k_u32]) - vec4<f32>(zp0)) * sc0), b_gn0 + 0u < p.N);
    let v1 = select(vec4<f16>(0.0h), vec4<f16>((unpack_i8x4(W[qw_base + 1u * k_u32]) - vec4<f32>(zp1)) * sc1), b_gn0 + 1u < p.N);
    let v2 = select(vec4<f16>(0.0h), vec4<f16>((unpack_i8x4(W[qw_base + 2u * k_u32]) - vec4<f32>(zp2)) * sc2), b_gn0 + 2u < p.N);
    let v3 = select(vec4<f16>(0.0h), vec4<f16>((unpack_i8x4(W[qw_base + 3u * k_u32]) - vec4<f32>(zp3)) * sc3), b_gn0 + 3u < p.N);
    let kb_base = kc4 * 64u + ng;
    Bs[kb_base + 0u]  = vec4<f16>(v0.x, v1.x, v2.x, v3.x);
    Bs[kb_base + 16u] = vec4<f16>(v0.y, v1.y, v2.y, v3.y);
    Bs[kb_base + 32u] = vec4<f16>(v0.z, v1.z, v2.z, v3.z);
    Bs[kb_base + 48u] = vec4<f16>(v0.w, v1.w, v2.w, v3.w);
    workgroupBarrier();

    // Inner product in native f16 outer-product FMA, accumulated into f32 per K-tile!
    var t0 = vec4<f16>(0.0h); var t1 = vec4<f16>(0.0h); var t2 = vec4<f16>(0.0h); var t3 = vec4<f16>(0.0h);
    var t4 = vec4<f16>(0.0h); var t5 = vec4<f16>(0.0h); var t6 = vec4<f16>(0.0h); var t7 = vec4<f16>(0.0h);

    for (var kk: u32 = 0u; kk < 8u; kk++) {
      let bb = kk * 64u + tx;
      let b0 = Bs[bb + 0u];
      let b1 = Bs[bb + 16u];
      let b2 = Bs[bb + 32u];
      let b3 = Bs[bb + 48u];

      let a0 = As[ar0 + kk];
      t0 = fma(vec4<f16>(a0.x), b0, t0); t0 = fma(vec4<f16>(a0.y), b1, t0);
      t0 = fma(vec4<f16>(a0.z), b2, t0); t0 = fma(vec4<f16>(a0.w), b3, t0);

      let a1 = As[ar1 + kk];
      t1 = fma(vec4<f16>(a1.x), b0, t1); t1 = fma(vec4<f16>(a1.y), b1, t1);
      t1 = fma(vec4<f16>(a1.z), b2, t1); t1 = fma(vec4<f16>(a1.w), b3, t1);

      let a2 = As[ar2 + kk];
      t2 = fma(vec4<f16>(a2.x), b0, t2); t2 = fma(vec4<f16>(a2.y), b1, t2);
      t2 = fma(vec4<f16>(a2.z), b2, t2); t2 = fma(vec4<f16>(a2.w), b3, t2);

      let a3 = As[ar3 + kk];
      t3 = fma(vec4<f16>(a3.x), b0, t3); t3 = fma(vec4<f16>(a3.y), b1, t3);
      t3 = fma(vec4<f16>(a3.z), b2, t3); t3 = fma(vec4<f16>(a3.w), b3, t3);

      let a4 = As[ar4 + kk];
      t4 = fma(vec4<f16>(a4.x), b0, t4); t4 = fma(vec4<f16>(a4.y), b1, t4);
      t4 = fma(vec4<f16>(a4.z), b2, t4); t4 = fma(vec4<f16>(a4.w), b3, t4);

      let a5 = As[ar5 + kk];
      t5 = fma(vec4<f16>(a5.x), b0, t5); t5 = fma(vec4<f16>(a5.y), b1, t5);
      t5 = fma(vec4<f16>(a5.z), b2, t5); t5 = fma(vec4<f16>(a5.w), b3, t5);

      let a6 = As[ar6 + kk];
      t6 = fma(vec4<f16>(a6.x), b0, t6); t6 = fma(vec4<f16>(a6.y), b1, t6);
      t6 = fma(vec4<f16>(a6.z), b2, t6); t6 = fma(vec4<f16>(a6.w), b3, t6);

      let a7 = As[ar7 + kk];
      t7 = fma(vec4<f16>(a7.x), b0, t7); t7 = fma(vec4<f16>(a7.y), b1, t7);
      t7 = fma(vec4<f16>(a7.z), b2, t7); t7 = fma(vec4<f16>(a7.w), b3, t7);
    }
    c0 += vec4<f32>(t0); c1 += vec4<f32>(t1); c2 += vec4<f32>(t2); c3 += vec4<f32>(t3);
    c4 += vec4<f32>(t4); c5 += vec4<f32>(t5); c6 += vec4<f32>(t6); c7 += vec4<f32>(t7);
    workgroupBarrier();
  }

  let col0 = n0 + nloc;
  var bi = vec4<f32>(0.0);
  let has_bias = (p.flags & 1u) != 0u;
  let add_res = (p.flags & 2u) != 0u;
  if (has_bias) {
    for (var j: u32 = 0u; j < 4u; j++) {
      let gn = col0 + j;
      if (gn < p.N) { bi[j] = read_f16_idx(p.b_u16_off + gn); }
    }
  }
  let gm0 = m0 + ty * 8u;
  store_y_row(gm0 + 0u, col0, c0 + bi, add_res);
  store_y_row(gm0 + 1u, col0, c1 + bi, add_res);
  store_y_row(gm0 + 2u, col0, c2 + bi, add_res);
  store_y_row(gm0 + 3u, col0, c3 + bi, add_res);
  store_y_row(gm0 + 4u, col0, c4 + bi, add_res);
  store_y_row(gm0 + 5u, col0, c5 + bi, add_res);
  store_y_row(gm0 + 6u, col0, c6 + bi, add_res);
  store_y_row(gm0 + 7u, col0, c7 + bi, add_res);
}
`;

// Subsampler Conv2d: fast 3x3 stride-2 + SHARED-MEMORY f16 TILED 1x1 conv + transpose!
const WGSL_SUBSAMPLER = /* wgsl */ `
enable f16;

struct Params {
  C_in: u32,
  C_out: u32,
  H_in: u32,
  W_in: u32,
  H_out: u32,
  W_out: u32,
  groups: u32,
  silu: u32,
  q_byte_off: u32,
  s_u16_off: u32,
  z_byte_off: u32,
  b_u16_off: u32,
};
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> W: array<u32>;
@group(0) @binding(2) var<storage, read> X: array<f32>;
@group(0) @binding(3) var<storage, read_write> Y: array<f32>;

var<workgroup> As: array<vec4<f16>, 512>; // [64 Cout, 32/4 Cin]
var<workgroup> Bs: array<f16, 2048>;      // [32 Cin, 64 pixels]
var<workgroup> Zp: array<f32, 64>;
var<workgroup> Sc: array<f32, 64>;

fn read_i8_at(byte_off: u32) -> f32 {
  let u = (W[byte_off >> 2u] >> ((byte_off & 3u) * 8u)) & 0xFFu;
  return f32(select(i32(u), i32(u) - 256, u >= 128u));
}
fn read_f16_idx(idx: u32) -> f32 {
  let w = W[idx >> 1u];
  let h = select(w & 0xFFFFu, w >> 16u, (idx & 1u) != 0u);
  return unpack2x16float(h).x;
}
fn unpack_i8x4(word: u32) -> vec4<f32> {
  let b0 = i32(word & 0xFFu);
  let b1 = i32((word >> 8u) & 0xFFu);
  let b2 = i32((word >> 16u) & 0xFFu);
  let b3 = i32((word >> 24u) & 0xFFu);
  return vec4<f32>(
    f32(select(b0, b0 - 256, b0 >= 128)),
    f32(select(b1, b1 - 256, b1 >= 128)),
    f32(select(b2, b2 - 256, b2 >= 128)),
    f32(select(b3, b3 - 256, b3 >= 128))
  );
}

@compute @workgroup_size(16, 16, 1)
fn conv3x3_s2(@builtin(global_invocation_id) gid: vec3<u32>) {
  let ow = gid.x;
  let oh = gid.y;
  let oc = gid.z;
  if (ow >= p.W_out || oh >= p.H_out || oc >= p.C_out) { return; }

  let ic = select(0u, oc, p.groups > 1u);
  let zp = read_i8_at(p.z_byte_off + oc);
  let sc = read_f16_idx(p.s_u16_off + oc);
  let bi = read_f16_idx(p.b_u16_off + oc);
  let w_base = p.q_byte_off + oc * 9u;
  let x_c_base = ic * p.H_in * p.W_in;

  var acc: f32 = 0.0;
  for (var kh: i32 = 0; kh < 3; kh++) {
    let ih = i32(oh * 2u) + kh - 1;
    if (ih >= 0 && ih < i32(p.H_in)) {
      for (var kw: i32 = 0; kw < 3; kw++) {
        let iw = i32(ow * 2u) + kw - 1;
        if (iw >= 0 && iw < i32(p.W_in)) {
          let wq = read_i8_at(w_base + u32(kh * 3 + kw)) - zp;
          acc += X[x_c_base + u32(ih) * p.W_in + u32(iw)] * wq;
        }
      }
    }
  }
  var val = acc * sc + bi;
  if (p.silu != 0u) { val = val / (1.0 + exp(-val)); }
  Y[(oc * p.H_out + oh) * p.W_out + ow] = val;
}

// Tiled f16 1x1 conv: Y[C_out, P] = W[C_out, C_in] * X[C_in, P] + bias[C_out]
// BM=64 (Cout), BN=64 (pixels P=H*W), BK=32 (Cin), C_in=256, C_out=256!
@compute @workgroup_size(16, 8, 1)
fn conv1x1_tiled(
  @builtin(workgroup_id) wgid: vec3<u32>,
  @builtin(local_invocation_id) lid: vec3<u32>
) {
  let tx = lid.x; // 0..15 -> 4 pixels each = 64 pixels
  let ty = lid.y; // 0..7  -> 8 Cout rows each = 64 Cout
  let tid = ty * 16u + tx;
  let P = p.H_out * p.W_out;
  let c0 = wgid.y * 64u;
  let p0 = wgid.x * 64u;
  let k_u32 = p.C_in >> 2u;
  let q_u32_off = p.q_byte_off >> 2u;

  if (tid < 64u) {
    let gc = c0 + tid;
    Zp[tid] = select(0.0, read_i8_at(p.z_byte_off + gc), gc < p.C_out);
    Sc[tid] = select(0.0, read_f16_idx(p.s_u16_off + gc), gc < p.C_out);
  }
  workgroupBarrier();

  var acc0 = vec4<f32>(0.0); var acc1 = vec4<f32>(0.0); var acc2 = vec4<f32>(0.0); var acc3 = vec4<f32>(0.0);
  var acc4 = vec4<f32>(0.0); var acc5 = vec4<f32>(0.0); var acc6 = vec4<f32>(0.0); var acc7 = vec4<f32>(0.0);

  let ploc = tx * 4u;
  let ar0 = (ty * 8u + 0u) * 8u;
  let ar1 = (ty * 8u + 1u) * 8u;
  let ar2 = (ty * 8u + 2u) * 8u;
  let ar3 = (ty * 8u + 3u) * 8u;
  let ar4 = (ty * 8u + 4u) * 8u;
  let ar5 = (ty * 8u + 5u) * 8u;
  let ar6 = (ty * 8u + 6u) * 8u;
  let ar7 = (ty * 8u + 7u) * 8u;

  for (var k0: u32 = 0u; k0 < p.C_in; k0 += 32u) {
    let k0_u32 = k0 >> 2u;
    // Load As: 64 Cout x 8 vec4<f16> from W (pre-scaled!)
    for (var s: u32 = 0u; s < 4u; s++) {
      let idx = tid + s * 128u;
      let cr = idx >> 3u;
      let kc4 = idx & 7u;
      let gc = c0 + cr;
      if (gc < p.C_out) {
        let word = W[q_u32_off + gc * k_u32 + k0_u32 + kc4];
        As[idx] = vec4<f16>((unpack_i8x4(word) - vec4<f32>(Zp[cr])) * Sc[cr]);
      } else {
        As[idx] = vec4<f16>(0.0h);
      }
    }
    // Load Bs: 32 Cin x 64 pixels from X[ic * P + pix] (128 threads x 16 floats = 2048 floats, coalesced!)
    for (var s: u32 = 0u; s < 16u; s++) {
      let idx = tid + s * 128u;
      let kr = idx >> 6u; // 0..31
      let pc = idx & 63u; // 0..63
      let gp = p0 + pc;
      Bs[idx] = select(0.0h, f16(X[(k0 + kr) * P + gp]), gp < P);
    }
    workgroupBarrier();

    var t0 = vec4<f16>(0.0h); var t1 = vec4<f16>(0.0h); var t2 = vec4<f16>(0.0h); var t3 = vec4<f16>(0.0h);
    var t4 = vec4<f16>(0.0h); var t5 = vec4<f16>(0.0h); var t6 = vec4<f16>(0.0h); var t7 = vec4<f16>(0.0h);

    for (var kk: u32 = 0u; kk < 8u; kk++) {
      let kb0 = (kk * 4u + 0u) * 64u + ploc;
      let kb1 = (kk * 4u + 1u) * 64u + ploc;
      let kb2 = (kk * 4u + 2u) * 64u + ploc;
      let kb3 = (kk * 4u + 3u) * 64u + ploc;
      let b0 = vec4<f16>(Bs[kb0], Bs[kb0 + 1u], Bs[kb0 + 2u], Bs[kb0 + 3u]);
      let b1 = vec4<f16>(Bs[kb1], Bs[kb1 + 1u], Bs[kb1 + 2u], Bs[kb1 + 3u]);
      let b2 = vec4<f16>(Bs[kb2], Bs[kb2 + 1u], Bs[kb2 + 2u], Bs[kb2 + 3u]);
      let b3 = vec4<f16>(Bs[kb3], Bs[kb3 + 1u], Bs[kb3 + 2u], Bs[kb3 + 3u]);

      let a0 = As[ar0 + kk];
      t0 = fma(vec4<f16>(a0.x), b0, t0); t0 = fma(vec4<f16>(a0.y), b1, t0);
      t0 = fma(vec4<f16>(a0.z), b2, t0); t0 = fma(vec4<f16>(a0.w), b3, t0);
      let a1 = As[ar1 + kk];
      t1 = fma(vec4<f16>(a1.x), b0, t1); t1 = fma(vec4<f16>(a1.y), b1, t1);
      t1 = fma(vec4<f16>(a1.z), b2, t1); t1 = fma(vec4<f16>(a1.w), b3, t1);
      let a2 = As[ar2 + kk];
      t2 = fma(vec4<f16>(a2.x), b0, t2); t2 = fma(vec4<f16>(a2.y), b1, t2);
      t2 = fma(vec4<f16>(a2.z), b2, t2); t2 = fma(vec4<f16>(a2.w), b3, t2);
      let a3 = As[ar3 + kk];
      t3 = fma(vec4<f16>(a3.x), b0, t3); t3 = fma(vec4<f16>(a3.y), b1, t3);
      t3 = fma(vec4<f16>(a3.z), b2, t3); t3 = fma(vec4<f16>(a3.w), b3, t3);
      let a4 = As[ar4 + kk];
      t4 = fma(vec4<f16>(a4.x), b0, t4); t4 = fma(vec4<f16>(a4.y), b1, t4);
      t4 = fma(vec4<f16>(a4.z), b2, t4); t4 = fma(vec4<f16>(a4.w), b3, t4);
      let a5 = As[ar5 + kk];
      t5 = fma(vec4<f16>(a5.x), b0, t5); t5 = fma(vec4<f16>(a5.y), b1, t5);
      t5 = fma(vec4<f16>(a5.z), b2, t5); t5 = fma(vec4<f16>(a5.w), b3, t5);
      let a6 = As[ar6 + kk];
      t6 = fma(vec4<f16>(a6.x), b0, t6); t6 = fma(vec4<f16>(a6.y), b1, t6);
      t6 = fma(vec4<f16>(a6.z), b2, t6); t6 = fma(vec4<f16>(a6.w), b3, t6);
      let a7 = As[ar7 + kk];
      t7 = fma(vec4<f16>(a7.x), b0, t7); t7 = fma(vec4<f16>(a7.y), b1, t7);
      t7 = fma(vec4<f16>(a7.z), b2, t7); t7 = fma(vec4<f16>(a7.w), b3, t7);
    }
    acc0 += vec4<f32>(t0); acc1 += vec4<f32>(t1); acc2 += vec4<f32>(t2); acc3 += vec4<f32>(t3);
    acc4 += vec4<f32>(t4); acc5 += vec4<f32>(t5); acc6 += vec4<f32>(t6); acc7 += vec4<f32>(t7);
    workgroupBarrier();
  }

  var rows = array<vec4<f32>, 8>(acc0, acc1, acc2, acc3, acc4, acc5, acc6, acc7);
  let gp0 = p0 + ploc;
  for (var r: u32 = 0u; r < 8u; r++) {
    let gc = c0 + ty * 8u + r;
    if (gc < p.C_out) {
      let bi = read_f16_idx(p.b_u16_off + gc);
      var vals = rows[r] + vec4<f32>(bi);
      if (p.silu != 0u) {
        vals = vals / (vec4<f32>(1.0) + exp(-vals));
      }
      let yb = gc * P + gp0;
      for (var j: u32 = 0u; j < 4u; j++) {
        if (gp0 + j < P) { Y[yb + j] = vals[j]; }
      }
    }
  }
}

@compute @workgroup_size(16, 16, 1)
fn transpose_ctw(@builtin(global_invocation_id) gid: vec3<u32>) {
  let w = gid.x;
  let t = gid.y;
  let c = gid.z;
  if (w >= p.W_out || t >= p.H_out || c >= p.C_out) { return; }
  Y[t * (p.C_out * p.W_out) + c * p.W_out + w] = X[(c * p.H_out + t) * p.W_out + w];
}
`;

// RMSNorm reading FP16 weights from CoreML weight.bin (or packed norms buffer)
const WGSL_RMSNORM_F16W = /* wgsl */ `
struct Params {
  M: u32,
  D: u32,
  w_u16_off: u32,
  x_off: u32,
  y_off: u32,
  eps: f32,
  pad0: u32,
  pad1: u32,
};
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> W: array<u32>;
@group(0) @binding(2) var<storage, read> X: array<f32>;
@group(0) @binding(3) var<storage, read_write> Y: array<f32>;

var<workgroup> smem: array<f32, 64>;

fn read_f16_idx(idx: u32) -> f32 {
  let w = W[idx >> 1u];
  let h = select(w & 0xFFFFu, w >> 16u, (idx & 1u) != 0u);
  return unpack2x16float(h).x;
}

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
    Y[yb + i] = X[xb + i] * inv * read_f16_idx(p.w_u16_off + i);
  }
}
`;

// Encoder QK-RMSNorm (FP16 weights) + NEOX RoPE (CoreML cos_5/sin_5 INT8 table or theta=10000 fallback)
const WGSL_ENC_QK_ROPE = /* wgsl */ `
struct Params {
  T: u32,
  n_heads: u32,
  head_dim: u32,
  q_norm_u16_off: u32,
  k_norm_u16_off: u32,
  eps: f32,
  rope_theta: f32,
  use_table: u32,
  cos_byte_off: u32,
  sin_byte_off: u32,
  table_scale: f32,
  pad0: u32,
};
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> W: array<u32>;
@group(0) @binding(2) var<storage, read_write> Q: array<f32>;
@group(0) @binding(3) var<storage, read_write> K: array<f32>;

var<workgroup> smem: array<f32, 64>;

fn read_f16_idx(idx: u32) -> f32 {
  let w = W[idx >> 1u];
  let h = select(w & 0xFFFFu, w >> 16u, (idx & 1u) != 0u);
  return unpack2x16float(h).x;
}
fn read_i8_at(byte_off: u32) -> f32 {
  let u = (W[byte_off >> 2u] >> ((byte_off & 3u) * 8u)) & 0xFFu;
  return f32(select(i32(u), i32(u) - 256, u >= 128u));
}

@compute @workgroup_size(64, 1, 1)
fn main(
  @builtin(workgroup_id) wgid: vec3<u32>,
  @builtin(local_invocation_id) lid: vec3<u32>
) {
  let tid = lid.x;
  let t = wgid.y;
  let h_idx = wgid.x;
  if (t >= p.T || h_idx >= p.n_heads * 2u) { return; }

  let hd = p.head_dim;
  let half_d = hd >> 1u;
  let is_q = h_idx < p.n_heads;
  let h = select(h_idx - p.n_heads, h_idx, is_q);
  let base = (t * p.n_heads + h) * hd;
  let norm_off = select(p.k_norm_u16_off, p.q_norm_u16_off, is_q);

  var ssq: f32 = 0.0;
  for (var i: u32 = tid; i < hd; i += 64u) {
    let v = select(K[base + i], Q[base + i], is_q);
    ssq += v * v;
  }
  smem[tid] = ssq;
  workgroupBarrier();
  if (tid < 32u) { smem[tid] += smem[tid + 32u]; } workgroupBarrier();
  if (tid < 16u) { smem[tid] += smem[tid + 16u]; } workgroupBarrier();
  if (tid < 8u)  { smem[tid] += smem[tid + 8u]; }  workgroupBarrier();
  if (tid < 4u)  { smem[tid] += smem[tid + 4u]; }  workgroupBarrier();
  if (tid < 2u)  { smem[tid] += smem[tid + 2u]; }  workgroupBarrier();
  let inv = inverseSqrt((smem[0] + smem[1]) / f32(hd) + p.eps);

  if (tid < half_d) {
    let v0 = select(K[base + tid], Q[base + tid], is_q) * inv * read_f16_idx(norm_off + tid);
    let v1 = select(K[base + tid + half_d], Q[base + tid + half_d], is_q) * inv * read_f16_idx(norm_off + tid + half_d);
    var c0: f32; var c1: f32; var s0: f32; var s1: f32;
    if (p.use_table != 0u) {
      let row_off = t * hd + tid;
      c0 = read_i8_at(p.cos_byte_off + row_off) * p.table_scale;
      c1 = read_i8_at(p.cos_byte_off + row_off + half_d) * p.table_scale;
      s0 = read_i8_at(p.sin_byte_off + row_off) * p.table_scale;
      s1 = read_i8_at(p.sin_byte_off + row_off + half_d) * p.table_scale;
    } else {
      let angle = f32(t) * pow(p.rope_theta, -f32(tid * 2u) / f32(hd));
      c0 = cos(angle); c1 = c0;
      s0 = sin(angle); s1 = s0;
    }
    let r0 = v0 * c0 - v1 * s0;
    let r1 = v1 * c1 + v0 * s1;
    if (is_q) {
      Q[base + tid] = r0;
      Q[base + tid + half_d] = r1;
    } else {
      K[base + tid] = r0;
      K[base + tid + half_d] = r1;
    }
  }
}
`;

// Encoder Bidirectional Multi-Head Attention (T <= 512, 8 heads, head_dim = 96)
const WGSL_ENC_MHA = /* wgsl */ `
struct Params {
  T: u32,
  n_heads: u32,
  head_dim: u32,
  scale: f32,
};
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> Q: array<vec4<f32>>;
@group(0) @binding(2) var<storage, read> K: array<vec4<f32>>;
@group(0) @binding(3) var<storage, read> V: array<vec4<f32>>;
@group(0) @binding(4) var<storage, read_write> Out: array<f32>;

// Tiled 24-query online-softmax FlashAttention in FP32 (head_dim=96 -> 24 vec4<f32>)
var<workgroup> q_sh: array<vec4<f32>, 576>;  // 24 queries x 24 vec4
var<workgroup> kv_sh: array<vec4<f32>, 384>; // 16 KV frames x 24 vec4 (reused K then V)
var<workgroup> sp_sh: array<f32, 384>;       // 24 x 16 raw scores
var<workgroup> p_sh: array<f32, 384>;        // 24 x 16 exp weights

@compute @workgroup_size(16, 8, 1)
fn main(
  @builtin(workgroup_id) wgid: vec3<u32>,
  @builtin(local_invocation_id) lid: vec3<u32>
) {
  let tx = lid.x; // 0..15 (16 KV columns / 6 output chunks of 16 dims)
  let ty = lid.y; // 0..7  (handles queries ty, ty+8, ty+16)
  let tid = ty * 16u + tx; // 0..127
  let h = wgid.x;
  let m0 = wgid.y * 24u;
  if (h >= p.n_heads || m0 >= p.T) { return; }

  let hd = p.head_dim;     // 96
  let hd4 = hd >> 2u;      // 24
  let stride = p.n_heads * hd;
  let stride4 = stride >> 2u; // 192
  let h_off4 = h * hd4;

  let qr0 = ty; let qr1 = ty + 8u; let qr2 = ty + 16u;
  let tq0 = m0 + qr0; let tq1 = m0 + qr1; let tq2 = m0 + qr2;

  // Cooperatively load Q[m0..m0+23, h] pre-scaled by p.scale
  for (var idx: u32 = tid; idx < 576u; idx += 128u) {
    let mr = idx / 24u;
    let c4 = idx - mr * 24u;
    let gt = m0 + mr;
    q_sh[idx] = select(vec4<f32>(0.0), Q[gt * stride4 + h_off4 + c4] * p.scale, gt < p.T);
  }

  var m_prev0: f32 = -1e30; var m_prev1: f32 = -1e30; var m_prev2: f32 = -1e30;
  var l_prev0: f32 = 0.0;   var l_prev1: f32 = 0.0;   var l_prev2: f32 = 0.0;
  var o0_0: f32 = 0.0; var o0_1: f32 = 0.0; var o0_2: f32 = 0.0; var o0_3: f32 = 0.0; var o0_4: f32 = 0.0; var o0_5: f32 = 0.0;
  var o1_0: f32 = 0.0; var o1_1: f32 = 0.0; var o1_2: f32 = 0.0; var o1_3: f32 = 0.0; var o1_4: f32 = 0.0; var o1_5: f32 = 0.0;
  var o2_0: f32 = 0.0; var o2_1: f32 = 0.0; var o2_2: f32 = 0.0; var o2_3: f32 = 0.0; var o2_4: f32 = 0.0; var o2_5: f32 = 0.0;
  let v_c4 = tx >> 2u;
  let v_comp = tx & 3u;
  let qb0 = qr0 * 24u; let qb1 = qr1 * 24u; let qb2 = qr2 * 24u;

  for (var k0: u32 = 0u; k0 < p.T; k0 += 16u) {
    // 1. Load 16 frames of K coalesced into kv_sh (384 / 128 = 3 loads/thread)
    for (var s: u32 = 0u; s < 3u; s++) {
      let idx = tid + s * 128u;
      let kr = idx / 24u;
      let c4 = idx - kr * 24u;
      let tk = k0 + kr;
      kv_sh[idx] = select(vec4<f32>(0.0), K[tk * stride4 + h_off4 + c4], tk < p.T);
    }
    workgroupBarrier();

    // 2. Score s_ij for 3 queries reusing each K frame in registers
    let n_tile = min(16u, p.T - k0);
    var s0: f32 = -1e30; var s1: f32 = -1e30; var s2: f32 = -1e30;
    if (tx < n_tile) {
      let kb = tx * 24u;
      var a0: f32 = 0.0; var a1: f32 = 0.0; var a2: f32 = 0.0;
      for (var d4: u32 = 0u; d4 < 24u; d4 += 4u) {
        let k0v = kv_sh[kb + d4];
        let k1v = kv_sh[kb + d4 + 1u];
        let k2v = kv_sh[kb + d4 + 2u];
        let k3v = kv_sh[kb + d4 + 3u];
        a0 += dot(q_sh[qb0 + d4], k0v) + dot(q_sh[qb0 + d4 + 1u], k1v) + dot(q_sh[qb0 + d4 + 2u], k2v) + dot(q_sh[qb0 + d4 + 3u], k3v);
        a1 += dot(q_sh[qb1 + d4], k0v) + dot(q_sh[qb1 + d4 + 1u], k1v) + dot(q_sh[qb1 + d4 + 2u], k2v) + dot(q_sh[qb1 + d4 + 3u], k3v);
        a2 += dot(q_sh[qb2 + d4], k0v) + dot(q_sh[qb2 + d4 + 1u], k1v) + dot(q_sh[qb2 + d4 + 2u], k2v) + dot(q_sh[qb2 + d4 + 3u], k3v);
      }
      if (tq0 < p.T) { s0 = a0; }
      if (tq1 < p.T) { s1 = a1; }
      if (tq2 < p.T) { s2 = a2; }
    }
    sp_sh[qr0 * 16u + tx] = s0;
    sp_sh[qr1 * 16u + tx] = s1;
    sp_sh[qr2 * 16u + tx] = s2;
    workgroupBarrier();

    // 3. Overwrite kv_sh with V, compute tile max, alpha, and parallel exp()
    for (var s: u32 = 0u; s < 3u; s++) {
      let idx = tid + s * 128u;
      let kr = idx / 24u;
      let c4 = idx - kr * 24u;
      let tk = k0 + kr;
      kv_sh[idx] = select(vec4<f32>(0.0), V[tk * stride4 + h_off4 + c4], tk < p.T);
    }
    var mt0: f32 = -1e30; var mt1: f32 = -1e30; var mt2: f32 = -1e30;
    let sp0 = qr0 * 16u; let sp1 = qr1 * 16u; let sp2 = qr2 * 16u;
    for (var j: u32 = 0u; j < n_tile; j++) {
      mt0 = max(mt0, sp_sh[sp0 + j]);
      mt1 = max(mt1, sp_sh[sp1 + j]);
      mt2 = max(mt2, sp_sh[sp2 + j]);
    }
    let mn0 = max(m_prev0, mt0); let mn1 = max(m_prev1, mt1); let mn2 = max(m_prev2, mt2);
    let al0 = select(0.0, exp(m_prev0 - mn0), l_prev0 > 0.0);
    let al1 = select(0.0, exp(m_prev1 - mn1), l_prev1 > 0.0);
    let al2 = select(0.0, exp(m_prev2 - mn2), l_prev2 > 0.0);
    o0_0 *= al0; o0_1 *= al0; o0_2 *= al0; o0_3 *= al0; o0_4 *= al0; o0_5 *= al0;
    o1_0 *= al1; o1_1 *= al1; o1_2 *= al1; o1_3 *= al1; o1_4 *= al1; o1_5 *= al1;
    o2_0 *= al2; o2_1 *= al2; o2_2 *= al2; o2_3 *= al2; o2_4 *= al2; o2_5 *= al2;
    p_sh[sp0 + tx] = select(0.0, exp(s0 - mn0), tq0 < p.T && tx < n_tile);
    p_sh[sp1 + tx] = select(0.0, exp(s1 - mn1), tq1 < p.T && tx < n_tile);
    p_sh[sp2 + tx] = select(0.0, exp(s2 - mn2), tq2 < p.T && tx < n_tile);
    workgroupBarrier();

    // 4. Accumulate O += P * V (reusing V in registers across 3 queries)
    var lt0: f32 = 0.0; var lt1: f32 = 0.0; var lt2: f32 = 0.0;
    for (var j: u32 = 0u; j < n_tile; j++) {
      let pv0 = p_sh[sp0 + j]; let pv1 = p_sh[sp1 + j]; let pv2 = p_sh[sp2 + j];
      lt0 += pv0; lt1 += pv1; lt2 += pv2;
      let vb = j * 24u + v_c4;
      let vv0 = kv_sh[vb][v_comp];
      let vv1 = kv_sh[vb + 4u][v_comp];
      let vv2 = kv_sh[vb + 8u][v_comp];
      let vv3 = kv_sh[vb + 12u][v_comp];
      let vv4 = kv_sh[vb + 16u][v_comp];
      let vv5 = kv_sh[vb + 20u][v_comp];
      o0_0 += pv0 * vv0; o0_1 += pv0 * vv1; o0_2 += pv0 * vv2; o0_3 += pv0 * vv3; o0_4 += pv0 * vv4; o0_5 += pv0 * vv5;
      o1_0 += pv1 * vv0; o1_1 += pv1 * vv1; o1_2 += pv1 * vv2; o1_3 += pv1 * vv3; o1_4 += pv1 * vv4; o1_5 += pv1 * vv5;
      o2_0 += pv2 * vv0; o2_1 += pv2 * vv1; o2_2 += pv2 * vv2; o2_3 += pv2 * vv3; o2_4 += pv2 * vv4; o2_5 += pv2 * vv5;
    }
    l_prev0 = l_prev0 * al0 + lt0; m_prev0 = mn0;
    l_prev1 = l_prev1 * al1 + lt1; m_prev1 = mn1;
    l_prev2 = l_prev2 * al2 + lt2; m_prev2 = mn2;
    workgroupBarrier();
  }

  if (tq0 < p.T && l_prev0 > 0.0) {
    let inv = 1.0 / l_prev0; let b = tq0 * stride + h * hd + tx;
    Out[b] = o0_0 * inv; Out[b + 16u] = o0_1 * inv; Out[b + 32u] = o0_2 * inv;
    Out[b + 48u] = o0_3 * inv; Out[b + 64u] = o0_4 * inv; Out[b + 80u] = o0_5 * inv;
  }
  if (tq1 < p.T && l_prev1 > 0.0) {
    let inv = 1.0 / l_prev1; let b = tq1 * stride + h * hd + tx;
    Out[b] = o1_0 * inv; Out[b + 16u] = o1_1 * inv; Out[b + 32u] = o1_2 * inv;
    Out[b + 48u] = o1_3 * inv; Out[b + 64u] = o1_4 * inv; Out[b + 80u] = o1_5 * inv;
  }
  if (tq2 < p.T && l_prev2 > 0.0) {
    let inv = 1.0 / l_prev2; let b = tq2 * stride + h * hd + tx;
    Out[b] = o2_0 * inv; Out[b + 16u] = o2_1 * inv; Out[b + 32u] = o2_2 * inv;
    Out[b + 48u] = o2_3 * inv; Out[b + 64u] = o2_4 * inv; Out[b + 80u] = o2_5 * inv;
  }
}
`;

// Conformer Conv middle: shared-memory GLU tile (24x16) + depthwise Q8 conv1d (k=9, pad=4) + bias + SiLU
const WGSL_CONFORMER_CONV = /* wgsl */ `
struct Params {
  T: u32,
  C: u32,
  q_byte_off: u32,
  s_u16_off: u32,
  z_byte_off: u32,
  b_u16_off: u32,
  pad0: u32,
  pad1: u32,
};
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> W: array<u32>;
@group(0) @binding(2) var<storage, read> In: array<f32>;
@group(0) @binding(3) var<storage, read_write> Out: array<f32>;

var<workgroup> glu_sh: array<f32, 384>; // 24 frames (16 + 2*4 halo) x 16 channels

fn read_i8_at(byte_off: u32) -> f32 {
  let u = (W[byte_off >> 2u] >> ((byte_off & 3u) * 8u)) & 0xFFu;
  return f32(select(i32(u), i32(u) - 256, u >= 128u));
}
fn read_f16_idx(idx: u32) -> f32 {
  let w = W[idx >> 1u];
  let h = select(w & 0xFFFFu, w >> 16u, (idx & 1u) != 0u);
  return unpack2x16float(h).x;
}

@compute @workgroup_size(16, 16, 1)
fn main(
  @builtin(workgroup_id) wgid: vec3<u32>,
  @builtin(local_invocation_id) lid: vec3<u32>
) {
  let c = wgid.x * 16u + lid.x;
  let t0 = wgid.y * 16u;
  let c2 = p.C * 2u;

  {
    let tt = i32(t0) + i32(lid.y) - 4;
    var g: f32 = 0.0;
    if (c < p.C && tt >= 0 && tt < i32(p.T)) {
      let base = u32(tt) * c2;
      let a = In[base + c];
      let b = In[base + p.C + c];
      g = a / (1.0 + exp(-b));
    }
    glu_sh[lid.y * 16u + lid.x] = g;
  }
  if (lid.y < 8u) {
    let tt = i32(t0) + i32(lid.y + 16u) - 4;
    var g: f32 = 0.0;
    if (c < p.C && tt >= 0 && tt < i32(p.T)) {
      let base = u32(tt) * c2;
      let a = In[base + c];
      let b = In[base + p.C + c];
      g = a / (1.0 + exp(-b));
    }
    glu_sh[(lid.y + 16u) * 16u + lid.x] = g;
  }
  workgroupBarrier();

  let t = t0 + lid.y;
  if (c >= p.C || t >= p.T) { return; }

  let zp = read_i8_at(p.z_byte_off + c);
  let sc = read_f16_idx(p.s_u16_off + c);
  let bi = read_f16_idx(p.b_u16_off + c);
  let w_base = p.q_byte_off + c * 9u;

  var acc: f32 = 0.0;
  for (var k: u32 = 0u; k < 9u; k++) {
    let g = glu_sh[(lid.y + k) * 16u + lid.x];
    let wq = read_i8_at(w_base + k) - zp;
    acc += g * wq;
  }
  let v = acc * sc + bi;
  Out[t * p.C + c] = v / (1.0 + exp(-v));
}
`;

// ============================================================================
// On-GPU Decoder Weight Quantizer (FP16 -> Q4_0 or Q8_0, group size = 32)
// Split layout for 100% coalesced 128-bit vec4<u32> GPU loads:
//   Q4_0: Q is array<vec4<u32>> (1 vec4 = 32 nibbles, offset +8), S is array<f16> (1 scale/32w)
//   Q8_0: Q is array<vec4<u32>> (2 vec4 = 32 bytes, offset +128), S is array<f16> (1 scale/32w)
// ============================================================================
const WGSL_QUANTIZE = /* wgsl */ `
enable f16;

struct Params {
  src_u32_off: u32, // FP16 source offset in u32 (half2) units
  dst_blk_off: u32, // destination block offset (1 block = 32 weights)
  n_blocks: u32,
  mode: u32,        // 4 = Q4_0 (group 32), 8 = Q8_0 (group 32)
};
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> Src: array<u32>;
@group(0) @binding(2) var<storage, read_write> Q: array<vec4<u32>>;
@group(0) @binding(3) var<storage, read_write> S: array<f16>;

@compute @workgroup_size(128, 1, 1)
fn quantize(@builtin(global_invocation_id) gid: vec3<u32>) {
  let bi = gid.x;
  if (bi >= p.n_blocks) { return; }
  let sbase = p.src_u32_off + bi * 16u;
  var vals: array<f32, 32>;
  var amax: f32 = 0.0;
  for (var j: u32 = 0u; j < 16u; j++) {
    let v = unpack2x16float(Src[sbase + j]);
    vals[j * 2u] = v.x;
    vals[j * 2u + 1u] = v.y;
    amax = max(amax, max(abs(v.x), abs(v.y)));
  }

  let out_bi = p.dst_blk_off + bi;
  if (p.mode == 4u) {
    let sc = amax / 7.0;
    let inv = select(0.0, 7.0 / amax, amax > 1e-12);
    S[out_bi] = f16(sc);
    var words = vec4<u32>(0u);
    for (var w: u32 = 0u; w < 4u; w++) {
      var u: u32 = 0u;
      for (var k: u32 = 0u; k < 8u; k++) {
        let q = u32(clamp(i32(round(vals[w * 8u + k] * inv)) + 8, 0, 15));
        u |= (q << (k * 4u));
      }
      words[w] = u;
    }
    Q[out_bi] = words;
  } else {
    let sc = amax / 127.0;
    let inv = select(0.0, 127.0 / amax, amax > 1e-12);
    S[out_bi] = f16(sc);
    var w0 = vec4<u32>(0u);
    var w1 = vec4<u32>(0u);
    for (var w: u32 = 0u; w < 4u; w++) {
      var u0: u32 = 0u;
      var u1: u32 = 0u;
      for (var k: u32 = 0u; k < 4u; k++) {
        let q0 = u32(clamp(i32(round(vals[w * 4u + k] * inv)) + 128, 1, 255));
        let q1 = u32(clamp(i32(round(vals[16u + w * 4u + k] * inv)) + 128, 1, 255));
        u0 |= (q0 << (k * 8u));
        u1 |= (q1 << (k * 8u));
      }
      w0[w] = u0;
      w1[w] = u1;
    }
    Q[out_bi * 2u] = w0;
    Q[out_bi * 2u + 1u] = w1;
  }
}
`;

// Decoder MatVec / Batched MatMul over Q4_0, Q8_0 or FP16 weights (mode 4, 8 or 16).
// Uses 128-bit coalesced vec4<u32> weight reads + shared Xs + precomputed xsum trick!
// FP16: Q holds the weights as shipped, 4 vec4<u32> (32 halves) per block of 32; S is unused.
const WGSL_DEC_QMM = /* wgsl */ `
enable f16;

struct Params {
  M: u32,
  N: u32,
  K: u32,         // multiple of 1024 (32 blocks of 32)
  blk_off: u32,   // starting block index in Q/S
  x_off: u32,     // in f32 units
  y_off: u32,     // in f32 units
  flags: u32,     // bit 1: add in-place to Y
  mode: u32,      // 4 = Q4_0, 8 = Q8_0, 16 = FP16
  blk_off2: u32,  // second matrix block offset for fused gate+up
  pad0: u32,
  pad1: u32,
  pad2: u32,
};
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> Q: array<vec4<u32>>;
@group(0) @binding(2) var<storage, read> S: array<f16>;
@group(0) @binding(3) var<storage, read> X: array<vec4<f32>>;
@group(0) @binding(4) var<storage, read_write> Y: array<f32>;

// Shared tile of 1024 X values (256 vec4<f32> = 4 KB) + 32 block sums (128 B)
// Shared across all 8 rows in workgroup_size(32, 8, 1)!!
var<workgroup> Xs: array<vec4<f32>, 256>;
var<workgroup> Xsum: array<f32, 32>;
var<workgroup> smem: array<f32, 256>;
var<workgroup> smem2: array<vec2<f32>, 256>;

fn dot_q4_blk(qw: vec4<u32>, x_base4: u32, sc: f32, xsum: f32) -> f32 {
  var acc: f32 = 0.0;
  let mask = 0xFu;
  for (var w: u32 = 0u; w < 4u; w++) {
    let u = qw[w];
    let v0 = vec4<f32>(f32(u & mask), f32((u >> 4u) & mask), f32((u >> 8u) & mask), f32((u >> 12u) & mask));
    let v1 = vec4<f32>(f32((u >> 16u) & mask), f32((u >> 20u) & mask), f32((u >> 24u) & mask), f32((u >> 28u) & mask));
    acc += dot(v0, Xs[x_base4 + w * 2u]) + dot(v1, Xs[x_base4 + w * 2u + 1u]);
  }
  return sc * (acc - 8.0 * xsum);
}

// 8 FP16 weights from one vec4<u32>: elements 0..3 and 4..7.
fn f16x8_lo(u: vec4<u32>) -> vec4<f32> { return vec4<f32>(unpack2x16float(u.x), unpack2x16float(u.y)); }
fn f16x8_hi(u: vec4<u32>) -> vec4<f32> { return vec4<f32>(unpack2x16float(u.z), unpack2x16float(u.w)); }

fn dot_f16_blk(bi: u32, x_base4: u32) -> f32 {
  var acc: f32 = 0.0;
  for (var w: u32 = 0u; w < 4u; w++) {
    let u = Q[bi * 4u + w];
    acc += dot(f16x8_lo(u), Xs[x_base4 + w * 2u]) + dot(f16x8_hi(u), Xs[x_base4 + w * 2u + 1u]);
  }
  return acc;
}

fn dot_q8_blk(w0: vec4<u32>, w1: vec4<u32>, x_base4: u32, sc: f32, xsum: f32) -> f32 {
  var acc: f32 = 0.0;
  let mask = 0xFFu;
  for (var w: u32 = 0u; w < 4u; w++) {
    let u0 = w0[w];
    let v0 = vec4<f32>(f32(u0 & mask), f32((u0 >> 8u) & mask), f32((u0 >> 16u) & mask), f32((u0 >> 24u) & mask));
    acc += dot(v0, Xs[x_base4 + w]);
    let u1 = w1[w];
    let v1 = vec4<f32>(f32(u1 & mask), f32((u1 >> 8u) & mask), f32((u1 >> 16u) & mask), f32((u1 >> 24u) & mask));
    acc += dot(v1, Xs[x_base4 + 4u + w]);
  }
  return sc * (acc - 128.0 * xsum);
}

// Fast M=1 MatVec: 8 output rows per workgroup (256 threads), shared Xs[1024] loaded once!
@compute @workgroup_size(32, 8, 1)
fn main_mv(
  @builtin(workgroup_id) wgid: vec3<u32>,
  @builtin(local_invocation_id) lid: vec3<u32>
) {
  let lane = lid.x; // 0..31 -> 1 block of 32 weights per chunk of 1024
  let r_loc = lid.y; // 0..7
  let tid = r_loc * 32u + lane; // 0..255
  let row = wgid.x * 8u + r_loc;
  let nb_row = p.K >> 5u; // K / 32 (32 or 96)
  let x_base4 = p.x_off >> 2u;
  let row_blk = p.blk_off + row * nb_row;

  var acc: f32 = 0.0;
  for (var k0: u32 = 0u; k0 < p.K; k0 += 1024u) {
    // All 256 threads cooperatively load 256 vec4<f32> = 1024 floats into Xs!
    Xs[tid] = X[x_base4 + (k0 >> 2u) + tid];
    workgroupBarrier();
    if (tid < 32u) {
      let b4 = tid * 8u;
      var s: f32 = 0.0;
      for (var j: u32 = 0u; j < 8u; j++) {
        let xv = Xs[b4 + j];
        s += xv.x + xv.y + xv.z + xv.w;
      }
      Xsum[tid] = s;
    }
    workgroupBarrier();

    if (row < p.N) {
      let bi = row_blk + (k0 >> 5u) + lane;
      let lb4 = lane * 8u;
      if (p.mode == 16u) {
        acc += dot_f16_blk(bi, lb4);
      } else if (p.mode == 4u) {
        acc += dot_q4_blk(Q[bi], lb4, f32(S[bi]), Xsum[lane]);
      } else {
        acc += dot_q8_blk(Q[bi * 2u], Q[bi * 2u + 1u], lb4, f32(S[bi]), Xsum[lane]);
      }
    }
    workgroupBarrier();
  }

  smem[tid] = acc;
  workgroupBarrier();
  if (lane < 16u) { smem[tid] += smem[tid + 16u]; } workgroupBarrier();
  if (lane < 8u)  { smem[tid] += smem[tid + 8u]; }  workgroupBarrier();
  if (lane < 4u)  { smem[tid] += smem[tid + 4u]; }  workgroupBarrier();
  if (lane < 2u)  { smem[tid] += smem[tid + 2u]; }  workgroupBarrier();
  if (lane == 0u && row < p.N) {
    let val = smem[tid] + smem[tid + 1u];
    if ((p.flags & 2u) != 0u) { Y[p.y_off + row] += val; } else { Y[p.y_off + row] = val; }
  }
}

// Fast coalesced M=1 FP16 MatVec: 2 rows/thread (16 rows/WG), zero Xsum/2nd-barrier, 512B warp bursts!
@compute @workgroup_size(32, 8, 1)
fn main_mv_f16(
  @builtin(workgroup_id) wgid: vec3<u32>,
  @builtin(local_invocation_id) lid: vec3<u32>
) {
  let lane = lid.x; // 0..31
  let r_loc = lid.y; // 0..7
  let tid = r_loc * 32u + lane; // 0..255
  let row0 = wgid.x * 16u + r_loc * 2u;
  let row1 = row0 + 1u;
  let nb_row = p.K >> 5u;
  let x_base4 = p.x_off >> 2u;
  let q_row0 = p.blk_off + row0 * nb_row;
  let q_row1 = q_row0 + nb_row;

  var acc0: f32 = 0.0;
  var acc1: f32 = 0.0;
  for (var k0: u32 = 0u; k0 < p.K; k0 += 1024u) {
    Xs[tid] = X[x_base4 + (k0 >> 2u) + tid];
    workgroupBarrier();

    let kb = k0 >> 5u;
    if (row0 < p.N) {
      let qb0 = (q_row0 + kb) * 4u;
      for (var w: u32 = 0u; w < 4u; w++) {
        let idx = w * 32u + lane;
        let u = Q[qb0 + idx];
        acc0 += dot(f16x8_lo(u), Xs[idx * 2u]) + dot(f16x8_hi(u), Xs[idx * 2u + 1u]);
      }
    }
    if (row1 < p.N) {
      let qb1 = (q_row1 + kb) * 4u;
      for (var w: u32 = 0u; w < 4u; w++) {
        let idx = w * 32u + lane;
        let u = Q[qb1 + idx];
        acc1 += dot(f16x8_lo(u), Xs[idx * 2u]) + dot(f16x8_hi(u), Xs[idx * 2u + 1u]);
      }
    }
    workgroupBarrier();
  }

  smem2[tid] = vec2<f32>(acc0, acc1);
  workgroupBarrier();
  if (lane < 16u) { smem2[tid] += smem2[tid + 16u]; } workgroupBarrier();
  if (lane < 8u)  { smem2[tid] += smem2[tid + 8u]; }  workgroupBarrier();
  if (lane < 4u)  { smem2[tid] += smem2[tid + 4u]; }  workgroupBarrier();
  if (lane < 2u)  { smem2[tid] += smem2[tid + 2u]; }  workgroupBarrier();
  if (lane == 0u) {
    let vals = smem2[tid] + smem2[tid + 1u];
    let add = (p.flags & 2u) != 0u;
    if (row0 < p.N) {
      if (add) { Y[p.y_off + row0] += vals.x; } else { Y[p.y_off + row0] = vals.x; }
    }
    if (row1 < p.N) {
      if (add) { Y[p.y_off + row1] += vals.y; } else { Y[p.y_off + row1] = vals.y; }
    }
  }
}

// High-occupancy M=1 FP16 MatVec (4 rows/WG = 1 row/thread, 256 WGs on N=1024)
@compute @workgroup_size(32, 4, 1)
fn main_mv_f16_4(
  @builtin(workgroup_id) wgid: vec3<u32>,
  @builtin(local_invocation_id) lid: vec3<u32>
) {
  let lane = lid.x; // 0..31
  let r_loc = lid.y; // 0..3
  let tid = r_loc * 32u + lane; // 0..127
  let row = wgid.x * 4u + r_loc;
  let nb_row = p.K >> 5u;
  let x_base4 = p.x_off >> 2u;
  let q_row = p.blk_off + row * nb_row;

  var acc: f32 = 0.0;
  for (var k0: u32 = 0u; k0 < p.K; k0 += 1024u) {
    Xs[tid] = X[x_base4 + (k0 >> 2u) + tid];
    Xs[tid + 128u] = X[x_base4 + (k0 >> 2u) + tid + 128u];
    workgroupBarrier();

    if (row < p.N) {
      let qb = (q_row + (k0 >> 5u)) * 4u;
      for (var w: u32 = 0u; w < 4u; w++) {
        let idx = w * 32u + lane;
        let u = Q[qb + idx];
        acc += dot(f16x8_lo(u), Xs[idx * 2u]) + dot(f16x8_hi(u), Xs[idx * 2u + 1u]);
      }
    }
    workgroupBarrier();
  }

  smem[tid] = acc;
  workgroupBarrier();
  if (lane < 16u) { smem[tid] += smem[tid + 16u]; } workgroupBarrier();
  if (lane < 8u)  { smem[tid] += smem[tid + 8u]; }  workgroupBarrier();
  if (lane < 4u)  { smem[tid] += smem[tid + 4u]; }  workgroupBarrier();
  if (lane < 2u)  { smem[tid] += smem[tid + 2u]; }  workgroupBarrier();
  if (lane == 0u && row < p.N) {
    let val = smem[tid] + smem[tid + 1u];
    if ((p.flags & 2u) != 0u) { Y[p.y_off + row] += val; } else { Y[p.y_off + row] = val; }
  }
}

// Fused Gate + Up + SwiGLU M=1 MatVec (8 rows/WG, Q4/Q8/FP16)
@compute @workgroup_size(32, 8, 1)
fn main_mv_gate_up_swiglu(
  @builtin(workgroup_id) wgid: vec3<u32>,
  @builtin(local_invocation_id) lid: vec3<u32>
) {
  let lane = lid.x;
  let r_loc = lid.y;
  let tid = r_loc * 32u + lane;
  let row = wgid.x * 8u + r_loc;
  let nb_row = p.K >> 5u;
  let x_base4 = p.x_off >> 2u;
  let row_g = p.blk_off + row * nb_row;
  let row_u = p.blk_off2 + row * nb_row;

  var accG: f32 = 0.0;
  var accU: f32 = 0.0;
  for (var k0: u32 = 0u; k0 < p.K; k0 += 1024u) {
    Xs[tid] = X[x_base4 + (k0 >> 2u) + tid];
    workgroupBarrier();
    if (p.mode != 16u) {
      if (tid < 32u) {
        let b4 = tid * 8u;
        var s: f32 = 0.0;
        for (var j: u32 = 0u; j < 8u; j++) {
          let xv = Xs[b4 + j];
          s += xv.x + xv.y + xv.z + xv.w;
        }
        Xsum[tid] = s;
      }
      workgroupBarrier();
    }

    if (row < p.N) {
      if (p.mode == 16u) {
        let kb = k0 >> 5u;
        let qg = (row_g + kb) * 4u;
        let qu = (row_u + kb) * 4u;
        for (var w: u32 = 0u; w < 4u; w++) {
          let idx = w * 32u + lane;
          let xlo = Xs[idx * 2u];
          let xhi = Xs[idx * 2u + 1u];
          let ug = Q[qg + idx];
          let uu = Q[qu + idx];
          accG += dot(f16x8_lo(ug), xlo) + dot(f16x8_hi(ug), xhi);
          accU += dot(f16x8_lo(uu), xlo) + dot(f16x8_hi(uu), xhi);
        }
      } else {
        let big = row_g + (k0 >> 5u) + lane;
        let biu = row_u + (k0 >> 5u) + lane;
        let lb4 = lane * 8u;
        let xs = Xsum[lane];
        if (p.mode == 4u) {
          accG += dot_q4_blk(Q[big], lb4, f32(S[big]), xs);
          accU += dot_q4_blk(Q[biu], lb4, f32(S[biu]), xs);
        } else {
          accG += dot_q8_blk(Q[big * 2u], Q[big * 2u + 1u], lb4, f32(S[big]), xs);
          accU += dot_q8_blk(Q[biu * 2u], Q[biu * 2u + 1u], lb4, f32(S[biu]), xs);
        }
      }
    }
    workgroupBarrier();
  }

  smem2[tid] = vec2<f32>(accG, accU);
  workgroupBarrier();
  if (lane < 16u) { smem2[tid] += smem2[tid + 16u]; } workgroupBarrier();
  if (lane < 8u)  { smem2[tid] += smem2[tid + 8u]; }  workgroupBarrier();
  if (lane < 4u)  { smem2[tid] += smem2[tid + 4u]; }  workgroupBarrier();
  if (lane < 2u)  { smem2[tid] += smem2[tid + 2u]; }  workgroupBarrier();
  if (lane == 0u && row < p.N) {
    let vals = smem2[tid] + smem2[tid + 1u];
    Y[p.y_off + row] = (vals.x / (1.0 + exp(-vals.x))) * vals.y;
  }
}

// Batched M > 1 (prompt prefill, draft verification, Cross-KV!): up to 8 tokens per WG, weight read ONCE!
@compute @workgroup_size(32, 4, 1)
fn main_mm8(
  @builtin(workgroup_id) wgid: vec3<u32>,
  @builtin(local_invocation_id) lid: vec3<u32>
) {
  let lane = lid.x;
  let r_loc = lid.y;
  let row = wgid.x * 4u + r_loc;
  let m0 = wgid.y * 8u;
  let m_cnt = min(8u, p.M - m0);
  let nb_row = p.K >> 5u;
  let k4 = p.K >> 2u;
  let x_base4 = (p.x_off >> 2u) + m0 * k4;
  let row_blk = p.blk_off + row * nb_row;

  var a0: f32 = 0.0; var a1: f32 = 0.0; var a2: f32 = 0.0; var a3: f32 = 0.0;
  var a4: f32 = 0.0; var a5: f32 = 0.0; var a6: f32 = 0.0; var a7: f32 = 0.0;

  if (row < p.N) {
    for (var b: u32 = lane; b < nb_row; b += 32u) {
      let bi = row_blk + b;
      var wv: array<vec4<f32>, 8>;
      if (p.mode == 16u) {
        for (var w: u32 = 0u; w < 4u; w++) {
          let u = Q[bi * 4u + w];
          wv[w * 2u] = f16x8_lo(u);
          wv[w * 2u + 1u] = f16x8_hi(u);
        }
      } else if (p.mode == 4u) {
        let sc = f32(S[bi]);
        let qw = Q[bi];
        let mask = 0xFu;
        for (var w: u32 = 0u; w < 4u; w++) {
          let u = qw[w];
          wv[w * 2u] = (vec4<f32>(f32(u & mask), f32((u >> 4u) & mask), f32((u >> 8u) & mask), f32((u >> 12u) & mask)) - vec4<f32>(8.0)) * sc;
          wv[w * 2u + 1u] = (vec4<f32>(f32((u >> 16u) & mask), f32((u >> 20u) & mask), f32((u >> 24u) & mask), f32((u >> 28u) & mask)) - vec4<f32>(8.0)) * sc;
        }
      } else {
        let sc = f32(S[bi]);
        let w0 = Q[bi * 2u];
        let w1 = Q[bi * 2u + 1u];
        let mask = 0xFFu;
        for (var w: u32 = 0u; w < 4u; w++) {
          let u0 = w0[w];
          wv[w] = (vec4<f32>(f32(u0 & mask), f32((u0 >> 8u) & mask), f32((u0 >> 16u) & mask), f32((u0 >> 24u) & mask)) - vec4<f32>(128.0)) * sc;
          let u1 = w1[w];
          wv[4u + w] = (vec4<f32>(f32(u1 & mask), f32((u1 >> 8u) & mask), f32((u1 >> 16u) & mask), f32((u1 >> 24u) & mask)) - vec4<f32>(128.0)) * sc;
        }
      }

      let b4 = b * 8u;
      for (var j: u32 = 0u; j < 8u; j++) {
        let wt = wv[j];
        var xb = x_base4 + b4 + j;
        a0 += dot(wt, X[xb]);
        if (m_cnt > 1u) { xb += k4; a1 += dot(wt, X[xb]); }
        if (m_cnt > 2u) { xb += k4; a2 += dot(wt, X[xb]); }
        if (m_cnt > 3u) { xb += k4; a3 += dot(wt, X[xb]); }
        if (m_cnt > 4u) { xb += k4; a4 += dot(wt, X[xb]); }
        if (m_cnt > 5u) { xb += k4; a5 += dot(wt, X[xb]); }
        if (m_cnt > 6u) { xb += k4; a6 += dot(wt, X[xb]); }
        if (m_cnt > 7u) { xb += k4; a7 += dot(wt, X[xb]); }
      }
    }
  }

  let s_idx = r_loc * 32u + lane;
  var accs = array<f32, 8>(a0, a1, a2, a3, a4, a5, a6, a7);
  for (var m: u32 = 0u; m < m_cnt; m++) {
    smem[s_idx] = accs[m];
    workgroupBarrier();
    if (lane < 16u) { smem[s_idx] += smem[s_idx + 16u]; } workgroupBarrier();
    if (lane < 8u)  { smem[s_idx] += smem[s_idx + 8u]; }  workgroupBarrier();
    if (lane < 4u)  { smem[s_idx] += smem[s_idx + 4u]; }  workgroupBarrier();
    if (lane < 2u)  { smem[s_idx] += smem[s_idx + 2u]; }  workgroupBarrier();
    if (lane == 0u && row < p.N) {
      let val = smem[s_idx] + smem[s_idx + 1u];
      let idx = p.y_off + (m0 + m) * p.N + row;
      if ((p.flags & 2u) != 0u) { Y[idx] += val; } else { Y[idx] = val; }
    }
    workgroupBarrier();
  }
}
`;

// Dedicated tiny quantized embedding lookup (reads TokIds[in_off + m])
const WGSL_DEC_EMBED_Q = /* wgsl */ `
enable f16;

struct Params {
  M: u32,
  D: u32,
  blk_off: u32,
  mode: u32,   // 4 = Q4_0, 8 = Q8_0, 16 = FP16
  in_off: u32, // starting index in TokIds
  pad0: u32,
  pad1: u32,
  pad2: u32,
};
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> Q: array<vec4<u32>>;
@group(0) @binding(2) var<storage, read> S: array<f16>;
@group(0) @binding(3) var<storage, read> TokIds: array<u32>;
@group(0) @binding(4) var<storage, read_write> Out: array<f32>;

@compute @workgroup_size(32, 1, 1)
fn main(
  @builtin(workgroup_id) wgid: vec3<u32>,
  @builtin(local_invocation_id) lid: vec3<u32>
) {
  let m = wgid.x;
  let lane = lid.x;
  if (m >= p.M) { return; }
  let tok = TokIds[p.in_off + m];
  let nb_row = p.D >> 5u; // 32
  let bi = p.blk_off + tok * nb_row + lane;
  let ob = m * p.D + lane * 32u;
  if (p.mode == 16u) {
    for (var w: u32 = 0u; w < 4u; w++) {
      let u = Q[bi * 4u + w];
      for (var c: u32 = 0u; c < 4u; c++) {
        let v = unpack2x16float(u[c]);
        Out[ob + w * 8u + c * 2u] = v.x;
        Out[ob + w * 8u + c * 2u + 1u] = v.y;
      }
    }
    return;
  }
  let sc = f32(S[bi]);
  if (p.mode == 4u) {
    let qw = Q[bi];
    let mask = 0xFu;
    for (var w: u32 = 0u; w < 4u; w++) {
      let u = qw[w];
      for (var k: u32 = 0u; k < 8u; k++) {
        Out[ob + w * 8u + k] = (f32((u >> (k * 4u)) & mask) - 8.0) * sc;
      }
    }
  } else {
    let w0 = Q[bi * 2u];
    let w1 = Q[bi * 2u + 1u];
    let mask = 0xFFu;
    for (var w: u32 = 0u; w < 4u; w++) {
      let u0 = w0[w];
      let u1 = w1[w];
      for (var k: u32 = 0u; k < 4u; k++) {
        Out[ob + w * 4u + k] = (f32((u0 >> (k * 8u)) & mask) - 128.0) * sc;
        Out[ob + 16u + w * 4u + k] = (f32((u1 >> (k * 8u)) & mask) - 128.0) * sc;
      }
    }
  }
}
`;

// Tiled Cross-KV Q4/Q8/FP16 GEMM: [T, 1024] x [1024, 1024] using BM=32, BN=64, BK=32 (runs in ~3 ms!)
const WGSL_DEC_QGEMM = /* wgsl */ `
enable f16;

struct Params {
  M: u32,
  N: u32,
  K: u32,
  blk_off: u32,
  x_off: u32,
  y_off: u32,
  flags: u32,
  mode: u32,
};
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> Q: array<vec4<u32>>;
@group(0) @binding(2) var<storage, read> S: array<f16>;
@group(0) @binding(3) var<storage, read> X: array<vec4<f32>>;
@group(0) @binding(4) var<storage, read_write> Y: array<f32>;

var<workgroup> As: array<vec4<f16>, 512>; // [BM=64, BK/4=8]
var<workgroup> Bs: array<f16, 2048>;      // [BK=32, BN=64]

@compute @workgroup_size(16, 8, 1)
fn main(
  @builtin(workgroup_id) wgid: vec3<u32>,
  @builtin(local_invocation_id) lid: vec3<u32>
) {
  let tx = lid.x;
  let ty = lid.y;
  let tid = ty * 16u + tx;
  let m0 = wgid.y * 64u;
  let n0 = wgid.x * 64u;
  let k_u32 = p.K >> 2u;
  let nb_row = p.K >> 5u;

  var c0 = vec4<f32>(0.0); var c1 = vec4<f32>(0.0); var c2 = vec4<f32>(0.0); var c3 = vec4<f32>(0.0);
  var c4 = vec4<f32>(0.0); var c5 = vec4<f32>(0.0); var c6 = vec4<f32>(0.0); var c7 = vec4<f32>(0.0);

  let nloc = tx * 4u;
  let ar0 = (ty * 8u + 0u) * 8u; let ar1 = (ty * 8u + 1u) * 8u;
  let ar2 = (ty * 8u + 2u) * 8u; let ar3 = (ty * 8u + 3u) * 8u;
  let ar4 = (ty * 8u + 4u) * 8u; let ar5 = (ty * 8u + 5u) * 8u;
  let ar6 = (ty * 8u + 6u) * 8u; let ar7 = (ty * 8u + 7u) * 8u;

  for (var b: u32 = 0u; b < nb_row; b++) {
    let k0_u32 = b * 8u;
    for (var s: u32 = 0u; s < 4u; s++) {
      let idx = tid + s * 128u;
      let mr = idx >> 3u;
      let kc4 = idx & 7u;
      let gm = m0 + mr;
      As[idx] = select(vec4<f16>(0.0h), vec4<f16>(X[(p.x_off >> 2u) + gm * k_u32 + k0_u32 + kc4]), gm < p.M);
    }
    // 64 rows in Bs -> first 64 threads each unpack 1 block of 32 weights!
    if (tid < 64u) {
      let gn = n0 + tid;
      if (gn < p.N) {
        let bi = p.blk_off + gn * nb_row + b;
        if (p.mode == 16u) {
          for (var w: u32 = 0u; w < 4u; w++) {
            let u = Q[bi * 4u + w];
            for (var c: u32 = 0u; c < 4u; c++) {
              let v = unpack2x16float(u[c]);
              Bs[(w * 8u + c * 2u) * 64u + tid] = f16(v.x);
              Bs[(w * 8u + c * 2u + 1u) * 64u + tid] = f16(v.y);
            }
          }
        } else if (p.mode == 4u) {
          let sc = f32(S[bi]);
          let qw = Q[bi];
          let mask = 0xFu;
          for (var w: u32 = 0u; w < 4u; w++) {
            let u = qw[w];
            for (var k: u32 = 0u; k < 8u; k++) {
              Bs[(w * 8u + k) * 64u + tid] = f16((f32((u >> (k * 4u)) & mask) - 8.0) * sc);
            }
          }
        } else {
          let sc = f32(S[bi]);
          let w0 = Q[bi * 2u];
          let w1 = Q[bi * 2u + 1u];
          let mask = 0xFFu;
          for (var w: u32 = 0u; w < 4u; w++) {
            let u0 = w0[w];
            let u1 = w1[w];
            for (var k: u32 = 0u; k < 4u; k++) {
              Bs[(w * 4u + k) * 64u + tid] = f16((f32((u0 >> (k * 8u)) & mask) - 128.0) * sc);
              Bs[(16u + w * 4u + k) * 64u + tid] = f16((f32((u1 >> (k * 8u)) & mask) - 128.0) * sc);
            }
          }
        }
      } else {
        for (var k: u32 = 0u; k < 32u; k++) { Bs[k * 64u + tid] = 0.0h; }
      }
    }
    workgroupBarrier();

    var t0 = vec4<f16>(0.0h); var t1 = vec4<f16>(0.0h); var t2 = vec4<f16>(0.0h); var t3 = vec4<f16>(0.0h);
    var t4 = vec4<f16>(0.0h); var t5 = vec4<f16>(0.0h); var t6 = vec4<f16>(0.0h); var t7 = vec4<f16>(0.0h);
    for (var kk: u32 = 0u; kk < 8u; kk++) {
      let kb0 = (kk * 4u + 0u) * 64u + nloc;
      let kb1 = (kk * 4u + 1u) * 64u + nloc;
      let kb2 = (kk * 4u + 2u) * 64u + nloc;
      let kb3 = (kk * 4u + 3u) * 64u + nloc;
      let b0 = vec4<f16>(Bs[kb0], Bs[kb0 + 1u], Bs[kb0 + 2u], Bs[kb0 + 3u]);
      let b1 = vec4<f16>(Bs[kb1], Bs[kb1 + 1u], Bs[kb1 + 2u], Bs[kb1 + 3u]);
      let b2 = vec4<f16>(Bs[kb2], Bs[kb2 + 1u], Bs[kb2 + 2u], Bs[kb2 + 3u]);
      let b3 = vec4<f16>(Bs[kb3], Bs[kb3 + 1u], Bs[kb3 + 2u], Bs[kb3 + 3u]);

      let a0 = As[ar0 + kk]; t0 = fma(vec4<f16>(a0.x), b0, t0); t0 = fma(vec4<f16>(a0.y), b1, t0); t0 = fma(vec4<f16>(a0.z), b2, t0); t0 = fma(vec4<f16>(a0.w), b3, t0);
      let a1 = As[ar1 + kk]; t1 = fma(vec4<f16>(a1.x), b0, t1); t1 = fma(vec4<f16>(a1.y), b1, t1); t1 = fma(vec4<f16>(a1.z), b2, t1); t1 = fma(vec4<f16>(a1.w), b3, t1);
      let a2 = As[ar2 + kk]; t2 = fma(vec4<f16>(a2.x), b0, t2); t2 = fma(vec4<f16>(a2.y), b1, t2); t2 = fma(vec4<f16>(a2.z), b2, t2); t2 = fma(vec4<f16>(a2.w), b3, t2);
      let a3 = As[ar3 + kk]; t3 = fma(vec4<f16>(a3.x), b0, t3); t3 = fma(vec4<f16>(a3.y), b1, t3); t3 = fma(vec4<f16>(a3.z), b2, t3); t3 = fma(vec4<f16>(a3.w), b3, t3);
      let a4 = As[ar4 + kk]; t4 = fma(vec4<f16>(a4.x), b0, t4); t4 = fma(vec4<f16>(a4.y), b1, t4); t4 = fma(vec4<f16>(a4.z), b2, t4); t4 = fma(vec4<f16>(a4.w), b3, t4);
      let a5 = As[ar5 + kk]; t5 = fma(vec4<f16>(a5.x), b0, t5); t5 = fma(vec4<f16>(a5.y), b1, t5); t5 = fma(vec4<f16>(a5.z), b2, t5); t5 = fma(vec4<f16>(a5.w), b3, t5);
      let a6 = As[ar6 + kk]; t6 = fma(vec4<f16>(a6.x), b0, t6); t6 = fma(vec4<f16>(a6.y), b1, t6); t6 = fma(vec4<f16>(a6.z), b2, t6); t6 = fma(vec4<f16>(a6.w), b3, t6);
      let a7 = As[ar7 + kk]; t7 = fma(vec4<f16>(a7.x), b0, t7); t7 = fma(vec4<f16>(a7.y), b1, t7); t7 = fma(vec4<f16>(a7.z), b2, t7); t7 = fma(vec4<f16>(a7.w), b3, t7);
    }
    c0 += vec4<f32>(t0); c1 += vec4<f32>(t1); c2 += vec4<f32>(t2); c3 += vec4<f32>(t3);
    c4 += vec4<f32>(t4); c5 += vec4<f32>(t5); c6 += vec4<f32>(t6); c7 += vec4<f32>(t7);
    workgroupBarrier();
  }

  let col0 = n0 + nloc;
  var rows = array<vec4<f32>, 8>(c0, c1, c2, c3, c4, c5, c6, c7);
  for (var r: u32 = 0u; r < 8u; r++) {
    let gm = m0 + ty * 8u + r;
    if (gm < p.M) {
      let yb = p.y_off + gm * p.N + col0;
      let vals = rows[r];
      for (var j: u32 = 0u; j < 4u; j++) {
        if (col0 + j < p.N) { Y[yb + j] = vals[j]; }
      }
    }
  }
}
`;

// Decoder QK-RMSNorm (FP16 weights) + NEOX RoPE + FP16 KV Cache Write
const WGSL_DEC_QK_ROPE_KV = /* wgsl */ `
struct Params {
  M: u32,
  pos0: u32,
  n_heads: u32,
  n_kv_heads: u32,
  head_dim: u32,
  q_norm_u16_off: u32,
  k_norm_u16_off: u32,
  kv_layer_off2: u32,
  max_seq: u32,
  eps: f32,
  rope_theta: f32,
  apply_rope: u32,
};
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> W: array<u32>;
@group(0) @binding(2) var<storage, read_write> Q: array<f32>;
@group(0) @binding(3) var<storage, read> K_in: array<f32>;
@group(0) @binding(4) var<storage, read> V_in: array<f32>;
@group(0) @binding(5) var<storage, read_write> K_cache: array<u32>;
@group(0) @binding(6) var<storage, read_write> V_cache: array<u32>;

var<workgroup> smem: array<f32, 64>;

fn read_f16_idx(idx: u32) -> f32 {
  let w = W[idx >> 1u];
  let h = select(w & 0xFFFFu, w >> 16u, (idx & 1u) != 0u);
  return unpack2x16float(h).x;
}

@compute @workgroup_size(64, 1, 1)
fn main(
  @builtin(workgroup_id) wgid: vec3<u32>,
  @builtin(local_invocation_id) lid: vec3<u32>
) {
  let tid = lid.x;
  let m = wgid.y;
  let h_idx = wgid.x;
  if (m >= p.M || h_idx >= p.n_heads + p.n_kv_heads) { return; }

  let hd = p.head_dim; // 128
  let half_d = hd >> 1u; // 64
  let pos = f32(p.pos0 + m);
  let is_q = h_idx < p.n_heads;

  if (is_q) {
    let q_base = (m * p.n_heads + h_idx) * hd;
    var ssq: f32 = 0.0;
    for (var i: u32 = tid; i < hd; i += 64u) { let v = Q[q_base + i]; ssq += v * v; }
    smem[tid] = ssq;
    workgroupBarrier();
    if (tid < 32u) { smem[tid] += smem[tid + 32u]; } workgroupBarrier();
    if (tid < 16u) { smem[tid] += smem[tid + 16u]; } workgroupBarrier();
    if (tid < 8u)  { smem[tid] += smem[tid + 8u]; }  workgroupBarrier();
    if (tid < 4u)  { smem[tid] += smem[tid + 4u]; }  workgroupBarrier();
    if (tid < 2u)  { smem[tid] += smem[tid + 2u]; }  workgroupBarrier();
    let inv = inverseSqrt((smem[0] + smem[1]) / f32(hd) + p.eps);
    if (tid < half_d) {
      let x0 = Q[q_base + tid] * inv * read_f16_idx(p.q_norm_u16_off + tid);
      let x1 = Q[q_base + tid + half_d] * inv * read_f16_idx(p.q_norm_u16_off + tid + half_d);
      if (p.apply_rope != 0u) {
        let angle = pos * pow(p.rope_theta, -f32(tid * 2u) / f32(hd));
        let c = cos(angle); let s = sin(angle);
        Q[q_base + tid] = x0 * c - x1 * s;
        Q[q_base + tid + half_d] = x0 * s + x1 * c;
      } else {
        Q[q_base + tid] = x0;
        Q[q_base + tid + half_d] = x1;
      }
    }
  } else {
    let kvh = h_idx - p.n_heads;
    let kv_in_base = (m * p.n_kv_heads + kvh) * hd;
    var ssq: f32 = 0.0;
    for (var i: u32 = tid; i < hd; i += 64u) { let v = K_in[kv_in_base + i]; ssq += v * v; }
    smem[tid] = ssq;
    workgroupBarrier();
    if (tid < 32u) { smem[tid] += smem[tid + 32u]; } workgroupBarrier();
    if (tid < 16u) { smem[tid] += smem[tid + 16u]; } workgroupBarrier();
    if (tid < 8u)  { smem[tid] += smem[tid + 8u]; }  workgroupBarrier();
    if (tid < 4u)  { smem[tid] += smem[tid + 4u]; }  workgroupBarrier();
    if (tid < 2u)  { smem[tid] += smem[tid + 2u]; }  workgroupBarrier();
    let inv = inverseSqrt((smem[0] + smem[1]) / f32(hd) + p.eps);

    let dst_base2 = p.kv_layer_off2 + (kvh * p.max_seq + (p.pos0 + m)) * half_d;
    var k0: f32 = 0.0; var k1: f32 = 0.0;
    if (tid < half_d) {
      let x0 = K_in[kv_in_base + tid] * inv * read_f16_idx(p.k_norm_u16_off + tid);
      let x1 = K_in[kv_in_base + tid + half_d] * inv * read_f16_idx(p.k_norm_u16_off + tid + half_d);
      if (p.apply_rope != 0u) {
        let angle = pos * pow(p.rope_theta, -f32(tid * 2u) / f32(hd));
        let c = cos(angle); let s = sin(angle);
        k0 = x0 * c - x1 * s;
        k1 = x0 * s + x1 * c;
      } else {
        k0 = x0; k1 = x1;
      }
    }
    workgroupBarrier();
    if (tid < half_d) { smem[tid] = k0; }
    workgroupBarrier();
    if (tid < (half_d >> 1u)) {
      K_cache[dst_base2 + tid] = pack2x16float(vec2<f32>(smem[tid * 2u], smem[tid * 2u + 1u]));
    }
    workgroupBarrier();
    if (tid < half_d) { smem[tid] = k1; }
    workgroupBarrier();
    if (tid < (half_d >> 1u)) {
      K_cache[dst_base2 + (half_d >> 1u) + tid] = pack2x16float(vec2<f32>(smem[tid * 2u], smem[tid * 2u + 1u]));
    }
    if (tid < half_d) {
      V_cache[dst_base2 + tid] = pack2x16float(vec2<f32>(V_in[kv_in_base + tid * 2u], V_in[kv_in_base + tid * 2u + 1u]));
    }
  }
}
`;

// Unified Decoder Attention (causal self-attn & cross-attn over FP16 cache)
const WGSL_DEC_ATTN = /* wgsl */ `
struct Params {
  M: u32,
  pos0: u32,
  kv_len: u32,
  is_causal: u32,
  n_heads: u32,
  n_kv_heads: u32,
  head_dim: u32,
  kv_layer_off2: u32,
  max_seq: u32,
  scale: f32,
  pad0: u32,
  pad1: u32,
};
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> Q: array<vec4<f32>>;
@group(0) @binding(2) var<storage, read> K_cache: array<vec4<u32>>;
@group(0) @binding(3) var<storage, read> V_cache: array<vec4<u32>>;
@group(0) @binding(4) var<storage, read_write> Out: array<vec4<f32>>;

var<workgroup> scores: array<f32, 512>;
var<workgroup> q_sh: array<vec4<f32>, 32>;
var<workgroup> dot_sh: array<vec2<f32>, 256>;
var<workgroup> sum_sh: array<f32, 256>;
var<workgroup> max_sh: array<f32, 16>;
var<workgroup> v_red0: array<vec4<f32>, 256>;
var<workgroup> v_red1: array<vec4<f32>, 256>;

@compute @workgroup_size(16, 16, 1)
fn main(
  @builtin(workgroup_id) wgid: vec3<u32>,
  @builtin(local_invocation_id) lid: vec3<u32>
) {
  let tx = lid.x; // 0..15 -> 8 dims (1 vec4<u32>)
  let ty = lid.y; // 0..15 -> 32 frames per round (2 frames per row)
  let tid = ty * 16u + tx; // 0..255
  let qh = wgid.x;
  let m = wgid.y;
  if (m >= p.M || qh >= p.n_heads) { return; }

  let gqa = p.n_heads / p.n_kv_heads;
  let kvh = qh / gqa;
  let seq_len = select(p.kv_len, p.pos0 + m + 1u, p.is_causal != 0u);
  let q_base4 = (m * p.n_heads + qh) * 32u;

  if (tid < 32u) { q_sh[tid] = Q[q_base4 + tid] * p.scale; }
  workgroupBarrier();

  let kv_head_base4 = (p.kv_layer_off2 >> 2u) + kvh * p.max_seq * 16u;
  let q0 = q_sh[tx * 2u];
  let q1 = q_sh[tx * 2u + 1u];

  var local_max: f32 = -1e30;
  for (var t0: u32 = 0u; t0 < seq_len; t0 += 32u) {
    let t_a = t0 + ty;
    let t_b = t_a + 16u;
    var pa: f32 = 0.0;
    var pb: f32 = 0.0;
    if (t_a < seq_len) {
      let ka = K_cache[kv_head_base4 + t_a * 16u + tx];
      pa = dot(q0, vec4<f32>(unpack2x16float(ka.x), unpack2x16float(ka.y)))
         + dot(q1, vec4<f32>(unpack2x16float(ka.z), unpack2x16float(ka.w)));
    }
    if (t_b < seq_len) {
      let kb = K_cache[kv_head_base4 + t_b * 16u + tx];
      pb = dot(q0, vec4<f32>(unpack2x16float(kb.x), unpack2x16float(kb.y)))
         + dot(q1, vec4<f32>(unpack2x16float(kb.z), unpack2x16float(kb.w)));
    }
    dot_sh[tid] = vec2<f32>(pa, pb);
    workgroupBarrier();
    if (tx < 8u) { dot_sh[tid] += dot_sh[tid + 8u]; } workgroupBarrier();
    if (tx < 4u) { dot_sh[tid] += dot_sh[tid + 4u]; } workgroupBarrier();
    if (tx < 2u) { dot_sh[tid] += dot_sh[tid + 2u]; } workgroupBarrier();
    if (tx == 0u) {
      let dvec = dot_sh[tid] + dot_sh[tid + 1u];
      if (t_a < seq_len) { scores[t_a] = dvec.x; local_max = max(local_max, dvec.x); }
      if (t_b < seq_len) { scores[t_b] = dvec.y; local_max = max(local_max, dvec.y); }
    }
    workgroupBarrier();
  }
  if (tx == 0u) { max_sh[ty] = local_max; }
  workgroupBarrier();
  if (tid < 8u) { max_sh[tid] = max(max_sh[tid], max_sh[tid + 8u]); } workgroupBarrier();
  if (tid < 4u) { max_sh[tid] = max(max_sh[tid], max_sh[tid + 4u]); } workgroupBarrier();
  if (tid < 2u) { max_sh[tid] = max(max_sh[tid], max_sh[tid + 2u]); } workgroupBarrier();
  let max_s = max(max_sh[0], max_sh[1]);

  var local_sum: f32 = 0.0;
  for (var t: u32 = tid; t < seq_len; t += 256u) {
    let e = exp(scores[t] - max_s);
    scores[t] = e;
    local_sum += e;
  }
  sum_sh[tid] = local_sum;
  workgroupBarrier();
  if (tid < 128u) { sum_sh[tid] += sum_sh[tid + 128u]; } workgroupBarrier();
  if (tid < 64u)  { sum_sh[tid] += sum_sh[tid + 64u]; }  workgroupBarrier();
  if (tid < 32u)  { sum_sh[tid] += sum_sh[tid + 32u]; }  workgroupBarrier();
  if (tid < 16u)  { sum_sh[tid] += sum_sh[tid + 16u]; }  workgroupBarrier();
  if (tid < 8u)   { sum_sh[tid] += sum_sh[tid + 8u]; }   workgroupBarrier();
  if (tid < 4u)   { sum_sh[tid] += sum_sh[tid + 4u]; }   workgroupBarrier();
  if (tid < 2u)   { sum_sh[tid] += sum_sh[tid + 2u]; }   workgroupBarrier();
  let inv_sum = 1.0 / (sum_sh[0] + sum_sh[1]);

  var a0 = vec4<f32>(0.0);
  var a1 = vec4<f32>(0.0);
  for (var t: u32 = ty; t < seq_len; t += 16u) {
    let w = scores[t] * inv_sum;
    let v4 = V_cache[kv_head_base4 + t * 16u + tx];
    a0 += w * vec4<f32>(unpack2x16float(v4.x), unpack2x16float(v4.y));
    a1 += w * vec4<f32>(unpack2x16float(v4.z), unpack2x16float(v4.w));
  }
  v_red0[tid] = a0;
  v_red1[tid] = a1;
  workgroupBarrier();
  if (ty < 8u) { v_red0[tid] += v_red0[tid + 128u]; v_red1[tid] += v_red1[tid + 128u]; } workgroupBarrier();
  if (ty < 4u) { v_red0[tid] += v_red0[tid + 64u];  v_red1[tid] += v_red1[tid + 64u];  } workgroupBarrier();
  if (ty < 2u) { v_red0[tid] += v_red0[tid + 32u];  v_red1[tid] += v_red1[tid + 32u];  } workgroupBarrier();
  if (ty == 0u) {
    Out[q_base4 + tx * 2u]      = v_red0[tx] + v_red0[16u + tx];
    Out[q_base4 + tx * 2u + 1u] = v_red1[tx] + v_red1[16u + tx];
  }
}
`;

const WGSL_COHERE_ELEM = /* wgsl */ `
struct Params { count: u32, pad0: u32, pad1: u32, pad2: u32 };
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read_write> A: array<f32>;
@group(0) @binding(2) var<storage, read> B: array<f32>;

@compute @workgroup_size(256, 1, 1)
fn swiglu(@builtin(global_invocation_id) gid: vec3<u32>) {
  let i = gid.x;
  if (i >= p.count) { return; }
  let g = A[i];
  A[i] = (g / (1.0 + exp(-g))) * B[i];
}
`;

const WGSL_COHERE_ARGMAX = /* wgsl */ `
struct Params { M: u32, V: u32, out_off: u32, pad1: u32 };
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> Logits: array<f32>;
@group(0) @binding(2) var<storage, read_write> OutIds: array<u32>;

var<workgroup> s_val: array<f32, 256>;
var<workgroup> s_idx: array<u32, 256>;

@compute @workgroup_size(256, 1, 1)
fn main(
  @builtin(workgroup_id) wgid: vec3<u32>,
  @builtin(local_invocation_id) lid: vec3<u32>
) {
  let m = wgid.x;
  let tid = lid.x;
  if (m >= p.M) { return; }
  let base = m * p.V;
  var bv: f32 = -1e30;
  var bi: u32 = 0u;
  for (var i: u32 = tid; i < p.V; i += 256u) {
    let v = Logits[base + i];
    if (v > bv) { bv = v; bi = i; }
  }
  s_val[tid] = bv; s_idx[tid] = bi;
  workgroupBarrier();
  for (var st: u32 = 128u; st > 0u; st >>= 1u) {
    if (tid < st && s_val[tid + st] > s_val[tid]) {
      s_val[tid] = s_val[tid + st]; s_idx[tid] = s_idx[tid + st];
    }
    workgroupBarrier();
  }
  if (tid == 0u) { OutIds[p.out_off + m] = s_idx[0]; }
}
`;

// ============================================================================
// 4. WebGPUCohere Engine
// ============================================================================
const RMS_EPS = 2.44140625e-10; // 2^-32 from Cohere config.json
const ROPE_THETA = 10000.0;
const VOCAB_SIZE = 16384;
const EOS_TOKEN = 3;
const MAX_T = 448;
const MAX_DEC_SEQ = 256;
// Decoder precision: 16 runs the shipped FP16 weights (what native runs), 8 and 4 quantize them
// on the GPU at load (Q8_0 / Q4_0, group 32). 8 bits is the default: on an iPhone 15 Pro it
// matched native's text on all 28 test clips and was the fastest.
export const DEFAULT_DEC_BITS = 8;

// How a transcription ended: "stop" (end-of-text token) or "length" (the decoder's 256-position
// limit, so the text may be cut off).
export const SPEECH_FINISH = Object.freeze({ STOP: "stop", LENGTH: "length" });

export class WebGPUCohere {
  constructor(device) {
    // Every speech shader with `enable f16` needs this; without it they would fail to build.
    requireFeatures(device, ["shader-f16"], "The speech engine");
    this.device = device;
    this.encRopeTable = true;
    this.queue = new GPUCallQueue(device, "Speech engine");
    this.buffers = new GPUBufferSet(device);
    const built = withErrorScopes(device, "Speech engine shaders", () => this._buildPipelines(device));
    this.pl = built.result;
    this.pipelineErrors = built.errors;
    this.pipelineErrors.catch(() => {});
    // 12288 uniform slots (3 MB) so full-utterance greedy decode and pipelined encoder fit without resetting.
    this.uniforms = new UniformArena(device, 12288, 256, this.buffers);
    this.loaded = false;
  }

  _buildPipelines(device) {
    const uEntry = { binding: 0, visibility: GPUShaderStage.COMPUTE, buffer: { type: "uniform", hasDynamicOffset: true } };
    const bgl3 = (t1, t2, t3) => device.createBindGroupLayout({
      entries: [
        uEntry,
        { binding: 1, visibility: GPUShaderStage.COMPUTE, buffer: { type: t1 } },
        { binding: 2, visibility: GPUShaderStage.COMPUTE, buffer: { type: t2 } },
        { binding: 3, visibility: GPUShaderStage.COMPUTE, buffer: { type: t3 } },
      ],
    });
    const bglMat = bgl3("read-only-storage", "read-only-storage", "storage");
    const bglEncRope = bgl3("read-only-storage", "storage", "storage");
    const bglQuant = bgl3("read-only-storage", "storage", "storage");
    const bglQMM = device.createBindGroupLayout({
      entries: [
        uEntry,
        { binding: 1, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
        { binding: 2, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
        { binding: 3, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
        { binding: 4, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
      ],
    });
    const bglMHA = bglQMM;
    const bglDecRope = device.createBindGroupLayout({
      entries: [
        uEntry,
        { binding: 1, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
        { binding: 2, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
        { binding: 3, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
        { binding: 4, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
        { binding: 5, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
        { binding: 6, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
      ],
    });
    const bglElem = device.createBindGroupLayout({
      entries: [
        uEntry,
        { binding: 1, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
        { binding: 2, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
      ],
    });
    const bglArgmax = device.createBindGroupLayout({
      entries: [
        uEntry,
        { binding: 1, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
        { binding: 2, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
      ],
    });

    const mSub = device.createShaderModule({ code: WGSL_SUBSAMPLER });
    const mQMM = device.createShaderModule({ code: WGSL_DEC_QMM });
    const plMat = device.createPipelineLayout({ bindGroupLayouts: [bglMat] });
    const plQMM = device.createPipelineLayout({ bindGroupLayouts: [bglQMM] });

    return {
      bglMat, bglEncRope, bglQuant, bglQMM, bglMHA, bglDecRope, bglElem, bglArgmax,
      q8_gemm: makeComputePipeline(device, WGSL_Q8_GEMM, "main", bglMat),
      conv3x3_s2: device.createComputePipeline({ layout: plMat, compute: { module: mSub, entryPoint: "conv3x3_s2" } }),
      conv1x1_tiled: device.createComputePipeline({ layout: plMat, compute: { module: mSub, entryPoint: "conv1x1_tiled" } }),
      transpose_ctw: device.createComputePipeline({ layout: plMat, compute: { module: mSub, entryPoint: "transpose_ctw" } }),
      rmsnorm_f16w: makeComputePipeline(device, WGSL_RMSNORM_F16W, "main", bglMat),
      enc_qk_rope: makeComputePipeline(device, WGSL_ENC_QK_ROPE, "main", bglEncRope),
      enc_mha: makeComputePipeline(device, WGSL_ENC_MHA, "main", bglMHA),
      conformer_conv: makeComputePipeline(device, WGSL_CONFORMER_CONV, "main", bglMat),
      quantize: makeComputePipeline(device, WGSL_QUANTIZE, "quantize", bglQuant),
      dec_q_mv: device.createComputePipeline({ layout: plQMM, compute: { module: mQMM, entryPoint: "main_mv" } }),
      dec_mv_f16: device.createComputePipeline({ layout: plQMM, compute: { module: mQMM, entryPoint: "main_mv_f16" } }),
      dec_mv_f16_4: device.createComputePipeline({ layout: plQMM, compute: { module: mQMM, entryPoint: "main_mv_f16_4" } }),
      dec_mv_gate_up: device.createComputePipeline({ layout: plQMM, compute: { module: mQMM, entryPoint: "main_mv_gate_up_swiglu" } }),
      dec_q_mm8: device.createComputePipeline({ layout: plQMM, compute: { module: mQMM, entryPoint: "main_mm8" } }),
      dec_q_gemm: makeComputePipeline(device, WGSL_DEC_QGEMM, "main", bglQMM),
      dec_embed_q: makeComputePipeline(device, WGSL_DEC_EMBED_Q, "main", bglQMM),
      dec_qk_rope_kv: makeComputePipeline(device, WGSL_DEC_QK_ROPE_KV, "main", bglDecRope),
      dec_attn: makeComputePipeline(device, WGSL_DEC_ATTN, "main", bglMHA),
      swiglu: makeComputePipeline(device, WGSL_COHERE_ELEM, "swiglu", bglElem),
      argmax: makeComputePipeline(device, WGSL_COHERE_ARGMAX, "main", bglArgmax),
    };
  }

  // decBits: 16 (FP16 as shipped), 8 (Q8_0, DEFAULT_DEC_BITS) or 4 (Q4_0).
  load(baseUrl = "app-models/cohere-transcribe-2.0-nano", { decBits = DEFAULT_DEC_BITS, chunkBytes = 4 * 1024 * 1024, encCopySrc = false } = {}) {
    return this.queue.run(() => this._load(baseUrl, { decBits, chunkBytes, encCopySrc }));
  }

  async _load(baseUrl, { decBits, chunkBytes, encCopySrc }) {
    if (this.loaded) throw new Error("Speech engine is already loaded");
    if (![4, 8, 16].includes(decBits)) throw new Error(`decBits must be 4, 8 or 16, not ${decBits}`);
    await this.pipelineErrors;
    const t0 = performance.now();
    this.decBits = decBits;

    const fetchOk = async (url) => {
      const r = await fetch(url);
      if (!r.ok) throw new Error(`fetch failed ${r.status} for ${url}`);
      return r;
    };
    const [vocabResp, encMilResp, decMilResp] = await Promise.all([
      fetchOk(`${baseUrl}/vocab.json`),
      fetchOk(`${baseUrl}/cohere_encoder.mlmodelc/model.mil`),
      fetchOk(`${baseUrl}/cohere_decoder_cache_external_v3.mlmodelc/model.mil`),
    ]);
    const rawVocab = await vocabResp.json();
    this.vocab = new Array(VOCAB_SIZE);
    for (const [k, v] of Object.entries(rawVocab)) this.vocab[Number(k)] = v;

    const encMil = parseMILWeights(await encMilResp.text());
    const decMil = parseMILWeights(await decMilResp.text());
    this._bindEncMeta(encMil);
    this._bindDecMeta(decMil);

    const encWUrl = `${baseUrl}/cohere_encoder.mlmodelc/weights/weight.bin`;
    const decWUrl = `${baseUrl}/cohere_decoder_cache_external_v3.mlmodelc/weights/weight.bin`;
    const [encBytes, decBytes] = await Promise.all([fetchFileSize(encWUrl), fetchFileSize(decWUrl)]);

    if (!(encBytes > 0) || !(decBytes > 0)) throw new Error(`Speech weights are missing or empty under ${baseUrl}`);

    try {
      const tEnc0 = performance.now();
      const encUsage = encCopySrc ? (GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST | GPUBufferUsage.COPY_SRC) : undefined;
      this.encWBuf = await streamFileToGPUBuffer(this.device, encWUrl, 0, encBytes, chunkBytes, encUsage, this.buffers);
      const encLoadMS = performance.now() - tEnc0;

      // FP16 keeps the decoder weight.bin as the weight buffer. Q8/Q4 quantize it on the GPU, then
      // free the FP16 copy.
      const tDec0 = performance.now();
      const decF16 = await streamFileToGPUBuffer(
        this.device, decWUrl, 0, decBytes, chunkBytes,
        GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST | GPUBufferUsage.COPY_SRC, this.buffers
      );
      let prep;
      try {
        prep = await this._prepareDecoder(decF16, decBytes);
      } finally {
        if (this.decQBuf !== decF16) this.buffers.release(decF16);
      }
      const { decQBytes, decSBytes, quantMS } = prep;
      const decLoadMS = performance.now() - tDec0;

      const { errors } = withErrorScopes(this.device, "Speech engine buffers", () => {
        this._allocScratch();
        this._createBindGroups();
      });
      await errors;
      this.loaded = true;

      return {
        decBits: this.decBits,
        encMB: encBytes / 1048576,
        decMB: (decQBytes + decSBytes + this.decNormBytes) / 1048576,
        totalMB: (encBytes + decQBytes + decSBytes + this.decNormBytes) / 1048576,
        gpuMB: this.buffers.megabytes,
        encLoadMS,
        decLoadMS,
        quantMS,
        totalLoadMS: performance.now() - t0,
      };
    } catch (e) {
      for (const b of [...this.buffers.buffers]) {
        if (b !== this.uniforms.buffer) this.buffers.release(b);
      }
      throw e;
    }
  }

  // Lays out the decoder weights: FP16 uses `srcF16Buf` as is (a block of 32 weights is 64 bytes,
  // so each matrix must start on a 64-byte boundary); Q8/Q4 quantize it into new buffers.
  async _prepareDecoder(srcF16Buf, srcBytes) {
    const tQ0 = performance.now();
    const d = this.device;
    const fp16 = this.decBits === 16;

    // Pack all tiny FP16 decoder norm vectors (total ~32 KB!) into a compact GPU buffer via copyBufferToBuffer
    const normCopyOps = [];
    let normByteCur = 0;
    const addNorm = (srcOff, elems) => {
      const byteLen = ((elems * 2 + 15) & ~15);
      const dstOff = normByteCur;
      normCopyOps.push({ srcOff, dstOff, byteLen: elems * 2 });
      normByteCur += byteLen;
      return dstOff;
    };

    // Assign contiguous block indices for all quantized weight matrices
    const quantOps = [];
    let blkCur = 0;
    const addMat = (srcOff, rows, cols) => {
      if (srcOff + rows * cols * 2 > srcBytes) throw new Error(`Decoder matrix at byte ${srcOff} (${rows}x${cols}) ends past weight.bin`);
      const nBlocks = (rows * cols) >> 5;
      if (fp16) {
        if (srcOff % 64 !== 0) throw new Error(`Decoder matrix at byte ${srcOff} is not 64-byte aligned; FP16 decoding needs it`);
        return srcOff / 64;
      }
      const dstBlk = blkCur;
      quantOps.push({ srcOff, dstBlk, nBlocks });
      blkCur += nBlocks;
      return dstBlk;
    };

    const raw = this.decRaw;
    this.dec = {
      embedBlk: addMat(raw.embed, VOCAB_SIZE, 1024),
      outNorm: addNorm(raw.outNorm, 1024),
      layers: [],
    };
    for (let i = 0; i < 4; i++) {
      const R = raw.layers[i];
      this.dec.layers.push({
        inNorm: addNorm(R.inNorm, 1024),
        qBlk: addMat(R.q, 1024, 1024),
        kBlk: addMat(R.k, 512, 1024),
        vBlk: addMat(R.v, 512, 1024),
        oBlk: addMat(R.o, 1024, 1024),
        qNorm: addNorm(R.qNorm, 128),
        kNorm: addNorm(R.kNorm, 128),
        postNorm: addNorm(R.postNorm, 1024),
        xqBlk: addMat(R.xq, 1024, 1024),
        xkBlk: addMat(R.xk, 1024, 1024),
        xvBlk: addMat(R.xv, 1024, 1024),
        xoBlk: addMat(R.xo, 1024, 1024),
        xqNorm: addNorm(R.xqNorm, 128),
        xkNorm: addNorm(R.xkNorm, 128),
        finalNorm: addNorm(R.finalNorm, 1024),
        gateBlk: addMat(R.gate, 3072, 1024),
        upBlk: addMat(R.up, 3072, 1024),
        downBlk: addMat(R.down, 1024, 3072),
      });
    }

    const { result: sizes, errors } = withErrorScopes(d, "Speech decoder weights", () => {
      this.decNormBytes = Math.max(64, (normByteCur + 15) & ~15);
      this.decNormBuf = this.buffers.create({
        size: this.decNormBytes,
        usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST | GPUBufferUsage.COPY_SRC,
      });

      let decQBytes;
      let decSBytes;
      if (fp16) {
        this.decQBuf = srcF16Buf;
        this.decSBuf = this.buffers.create({ size: 64, usage: GPUBufferUsage.STORAGE }); // unbound scales
        decQBytes = srcF16Buf.size;
        decSBytes = 0;
      } else {
        const vecsPerBlk = this.decBits === 4 ? 1 : 2;
        decQBytes = blkCur * vecsPerBlk * 16;
        decSBytes = ((blkCur * 2 + 15) & ~15);
        this.decQBuf = this.buffers.create({ size: decQBytes, usage: GPUBufferUsage.STORAGE });
        this.decSBuf = this.buffers.create({ size: decSBytes, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC });
      }

      this.uniforms.reset();
      const enc = d.createCommandEncoder();
      for (const op of normCopyOps) {
        enc.copyBufferToBuffer(srcF16Buf, op.srcOff, this.decNormBuf, op.dstOff, op.byteLen);
      }
      if (!fp16) {
        const uEntry = { binding: 0, resource: { buffer: this.uniforms.buffer, offset: 0, size: 64 } };
        const bgQuant = d.createBindGroup({
          layout: this.pl.bglQuant,
          entries: [
            uEntry,
            { binding: 1, resource: { buffer: srcF16Buf } },
            { binding: 2, resource: { buffer: this.decQBuf } },
            { binding: 3, resource: { buffer: this.decSBuf } },
          ],
        });
        const pass = enc.beginComputePass();
        pass.setPipeline(this.pl.quantize);
        for (const op of quantOps) {
          // Split into <= 65535 workgroups if needed (embed is 524,288 blocks / 128 = 4096 wgs, well under 65535!)
          const uOff = this.uniforms.pushU32([op.srcOff >> 2, op.dstBlk, op.nBlocks, this.decBits]);
          pass.setBindGroup(0, bgQuant, [uOff]);
          pass.dispatchWorkgroups(Math.ceil(op.nBlocks / 128), 1, 1);
        }
        pass.end();
      }
      this.uniforms.flush();
      d.queue.submit([enc.finish()]);
      return { decQBytes, decSBytes };
    });
    await Promise.all([d.queue.onSubmittedWorkDone(), errors]);
    await assertGPUExecution(d, "Speech weight pack");
    const normChk = await readNonZeroCheck(d, this.decNormBuf, 0, Math.min(64, this.decNormBytes));
    if (!normChk.nonZero) {
      throw new GPUExecutionError("Speech weight pack", "decNormBuf stayed zero after submit");
    }
    if (!fp16) {
      const sChk = await readNonZeroCheck(d, this.decSBuf, 0, Math.min(256, sizes.decSBytes));
      if (!sChk.nonZero) {
        throw new GPUExecutionError("Speech weight pack", "decSBuf stayed zero after submit");
      }
    }

    return { ...sizes, quantMS: performance.now() - tQ0 };
  }

  _bindEncMeta({ map, dwOrder, linBiasMap, convBiasMap }) {
    // Every weight must exist, and so must any bias its op names (or, where the op is not found,
    // the bias name this engine was built against). A missing one throws with its name instead of
    // silently running without a bias.
    const getDeq = (name, biasFallback = null) => {
      const w = map.get(name);
      if (!w || w.kind !== "deq") throw new Error("Missing enc weight: " + name);
      const bName = linBiasMap.get(name) || convBiasMap.get(name) || biasFallback;
      if (!bName) return { qOff: w.qOff, sOff: w.sOff, zOff: w.zOff, bOff: -1 };
      const b = map.get(bName);
      if (!b || b.kind !== "const") throw new Error(`Missing enc bias "${bName}" for weight ${name}`);
      return { qOff: w.qOff, sOff: w.sOff, zOff: w.zOff, bOff: b.off };
    };
    if (dwOrder.length !== 24) throw new Error(`Expected 24 depthwise conv weights in the encoder, found ${dwOrder.length}`);
    const getConst = (name) => {
      const c = map.get(name);
      if (!c || c.kind !== "const") throw new Error("Missing enc const: " + name);
      return c.off;
    };

    const cos5 = map.get("cos_5_to_fp16_quantized");
    const sin5 = map.get("sin_5_to_fp16_quantized");
    this.enc = {
      sub0: getDeq("encoder_subsampler_layers_0_weight_to_fp16_quantized", "encoder_subsampler_layers_0_bias_to_fp16"),
      sub2: getDeq("encoder_subsampler_layers_2_weight_to_fp16_quantized", "encoder_subsampler_layers_2_bias_to_fp16"),
      sub3: getDeq("encoder_subsampler_layers_3_weight_to_fp16_quantized", "encoder_subsampler_layers_3_bias_to_fp16"),
      sub5: getDeq("encoder_subsampler_layers_5_weight_to_fp16_quantized", "encoder_subsampler_layers_5_bias_to_fp16"),
      sub6: getDeq("encoder_subsampler_layers_6_weight_to_fp16_quantized", "encoder_subsampler_layers_6_bias_to_fp16"),
      subLin: getDeq("encoder_subsampler_linear_weight_to_fp16_quantized", "encoder_subsampler_linear_bias_to_fp16"),
      outNorm: getConst("encoder_out_norm_weight_to_fp16"),
      proj: getDeq("projector_linear_weight_to_fp16_quantized", "linear_241_bias_0_to_fp16"),
      ropeCosOff: cos5?.qOff ?? 0,
      ropeSinOff: sin5?.qOff ?? 0,
      ropeScale: cos5?.scale ?? 0,
      // The shader dequantizes both tables with one scale and no zero point, for up to MAX_T rows;
      // any other table falls back to computing RoPE.
      hasRopeTable: !!(cos5 && sin5) && cos5.scale === sin5.scale && cos5.zeroPoint === 0 && sin5.zeroPoint === 0
        && cos5.shape?.[2] >= 438 && sin5.shape?.[2] >= 438,
      layers: [],
    };
    for (let i = 0; i < 24; i++) {
      const p = `encoder_layers_${i}`;
      const dwName = dwOrder[i];
      const dwBiasName = convBiasMap.get(dwName) || `const_${77 + 2 * i}_to_fp16`;
      this.enc.layers.push({
        normFF1: getConst(`${p}_norm_feed_forward1_weight_to_fp16`),
        ff1Gate: getDeq(`${p}_feed_forward1_gate_proj_weight_to_fp16_quantized`),
        ff1Up: getDeq(`${p}_feed_forward1_up_proj_weight_to_fp16_quantized`),
        ff1Down: getDeq(`${p}_feed_forward1_down_proj_weight_to_fp16_quantized`),
        normAttn: getConst(`${p}_norm_self_att_weight_to_fp16`),
        qProj: getDeq(`${p}_self_attn_q_proj_weight_to_fp16_quantized`),
        kProj: getDeq(`${p}_self_attn_k_proj_weight_to_fp16_quantized`),
        vProj: getDeq(`${p}_self_attn_v_proj_weight_to_fp16_quantized`),
        oProj: getDeq(`${p}_self_attn_o_proj_weight_to_fp16_quantized`),
        qNorm: getConst(`${p}_self_attn_q_norm_weight_to_fp16`),
        kNorm: getConst(`${p}_self_attn_k_norm_weight_to_fp16`),
        normConv: getConst(`${p}_norm_conv_weight_to_fp16`),
        pw1: getDeq(`${p}_conv_pointwise_conv1_weight_to_fp16_quantized`, `${p}_conv_pointwise_conv1_bias_to_fp16`),
        dw: getDeq(dwName, dwBiasName),
        pw2: getDeq(`${p}_conv_pointwise_conv2_weight_to_fp16_quantized`, `${p}_conv_pointwise_conv2_bias_to_fp16`),
        normFF2: getConst(`${p}_norm_feed_forward2_weight_to_fp16`),
        ff2Gate: getDeq(`${p}_feed_forward2_gate_proj_weight_to_fp16_quantized`),
        ff2Up: getDeq(`${p}_feed_forward2_up_proj_weight_to_fp16_quantized`),
        ff2Down: getDeq(`${p}_feed_forward2_down_proj_weight_to_fp16_quantized`),
      });
    }
  }

  _bindDecMeta({ map }) {
    const get = (name) => {
      const c = map.get(name);
      if (!c || c.kind !== "const") throw new Error("Missing dec tensor: " + name);
      return c.off;
    };
    this.decRaw = {
      embed: get("embed_weight_to_fp16"),
      outNorm: get("norm_weight_to_fp16"),
      layers: [],
    };
    for (let i = 0; i < 4; i++) {
      const p = `layers_${i}`;
      this.decRaw.layers.push({
        inNorm: get(`${p}_input_layernorm_weight_to_fp16`),
        q: get(`${p}_self_attn_q_proj_weight_to_fp16`),
        k: get(`${p}_self_attn_k_proj_weight_to_fp16`),
        v: get(`${p}_self_attn_v_proj_weight_to_fp16`),
        o: get(`${p}_self_attn_o_proj_weight_to_fp16`),
        qNorm: get(`${p}_self_attn_q_norm_weight_to_fp16`),
        kNorm: get(`${p}_self_attn_k_norm_weight_to_fp16`),
        postNorm: get(`${p}_post_attention_layernorm_weight_to_fp16`),
        xq: get(`${p}_encoder_attn_q_proj_weight_to_fp16`),
        xk: get(`${p}_encoder_attn_k_proj_weight_to_fp16`),
        xv: get(`${p}_encoder_attn_v_proj_weight_to_fp16`),
        xo: get(`${p}_encoder_attn_o_proj_weight_to_fp16`),
        xqNorm: get(`${p}_encoder_attn_q_norm_weight_to_fp16`),
        xkNorm: get(`${p}_encoder_attn_k_norm_weight_to_fp16`),
        finalNorm: get(`${p}_final_layernorm_weight_to_fp16`),
        gate: get(`${p}_mlp_gate_proj_weight_to_fp16`),
        up: get(`${p}_mlp_up_proj_weight_to_fp16`),
        down: get(`${p}_mlp_down_proj_weight_to_fp16`),
      });
    }
  }

  _allocScratch() {
    const mk = (bytes) => this.buffers.create({
      size: Math.max(64, (bytes + 15) & ~15),
      usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST | GPUBufferUsage.COPY_SRC,
    });
    this.melBuf = mk(3500 * 128 * 4);
    this.subOutBuf = mk(MAX_T * 4096 * 4);

    this.encX = mk(MAX_T * 768 * 4);
    this.encNorm = mk(MAX_T * 768 * 4);
    this.encBufA = mk(MAX_T * 2304 * 4);
    this.encBufB = mk(MAX_T * 2304 * 4);
    this.encBufC = mk(MAX_T * 768 * 4);
    this.encHidden = mk(MAX_T * 1024 * 4);

    const maxDecM = 16;
    this.decTokIds = mk(MAX_DEC_SEQ * 4); // unified token sequence ring for batched GPU decode!
    this.decX = mk(maxDecM * 1024 * 4);
    this.decNorm = mk(maxDecM * 1024 * 4);
    this.decQ = mk(maxDecM * 1024 * 4);
    this.decK = mk(MAX_T * 1024 * 4);
    this.decV = mk(MAX_T * 1024 * 4);
    this.decAttnOut = mk(maxDecM * 1024 * 4);
    this.decGate = mk(maxDecM * 3072 * 4);
    this.decUp = mk(maxDecM * 3072 * 4);
    this.decLogits = mk(maxDecM * VOCAB_SIZE * 4);
    this.decArgmax = this.decTokIds; // alias so argmax feeds directly into next step's embed!
    this.decReadback = this.buffers.create({ size: MAX_DEC_SEQ * 4, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST });

    const selfKVBytes = 4 * 4 * MAX_DEC_SEQ * 64 * 4;
    this.selfKCache = mk(selfKVBytes);
    this.selfVCache = mk(selfKVBytes);
    const crossKVBytes = 4 * 8 * MAX_T * 64 * 4;
    this.crossKCache = mk(crossKVBytes);
    this.crossVCache = mk(crossKVBytes);
  }

  _createBindGroups() {
    const d = this.device;
    const pl = this.pl;
    const uEntry = { binding: 0, resource: { buffer: this.uniforms.buffer, offset: 0, size: 64 } };
    const mkMat = (wBuf, inBuf, outBuf) => d.createBindGroup({
      layout: pl.bglMat,
      entries: [uEntry, { binding: 1, resource: { buffer: wBuf } }, { binding: 2, resource: { buffer: inBuf } }, { binding: 3, resource: { buffer: outBuf } }],
    });
    const mkQMM = (inBuf, outBuf) => d.createBindGroup({
      layout: pl.bglQMM,
      entries: [
        uEntry,
        { binding: 1, resource: { buffer: this.decQBuf } },
        { binding: 2, resource: { buffer: this.decSBuf } },
        { binding: 3, resource: { buffer: inBuf } },
        { binding: 4, resource: { buffer: outBuf } },
      ],
    });

    this.bg = {
      // Encoder
      subLin: mkMat(this.encWBuf, this.subOutBuf, this.encX),
      encNormX: mkMat(this.encWBuf, this.encX, this.encNorm),
      encNormToA: mkMat(this.encWBuf, this.encNorm, this.encBufA),
      encNormToB: mkMat(this.encWBuf, this.encNorm, this.encBufB),
      encNormToC: mkMat(this.encWBuf, this.encNorm, this.encBufC),
      encAToX: mkMat(this.encWBuf, this.encBufA, this.encX),
      encBToX: mkMat(this.encWBuf, this.encBufB, this.encX),
      encCToX: mkMat(this.encWBuf, this.encBufC, this.encX),
      encConvMid: mkMat(this.encWBuf, this.encBufA, this.encBufB),
      encProj: mkMat(this.encWBuf, this.encNorm, this.encHidden),
      encRope: d.createBindGroup({
        layout: pl.bglEncRope,
        entries: [uEntry, { binding: 1, resource: { buffer: this.encWBuf } }, { binding: 2, resource: { buffer: this.encBufA } }, { binding: 3, resource: { buffer: this.encBufB } }],
      }),
      encMHA: d.createBindGroup({
        layout: pl.bglMHA,
        entries: [uEntry, { binding: 1, resource: { buffer: this.encBufA } }, { binding: 2, resource: { buffer: this.encBufB } }, { binding: 3, resource: { buffer: this.encBufC } }, { binding: 4, resource: { buffer: this.encNorm } }],
      }),
      encNormToX: mkMat(this.encWBuf, this.encNorm, this.encX),
      encSwiglu: d.createBindGroup({
        layout: pl.bglElem,
        entries: [uEntry, { binding: 1, resource: { buffer: this.encBufA } }, { binding: 2, resource: { buffer: this.encBufB } }],
      }),

      // Decoder Cross-KV precompute (quantized tiled GEMM!)
      encHiddenToDecK: mkQMM(this.encHidden, this.decK),
      encHiddenToDecV: mkQMM(this.encHidden, this.decV),
      decCrossKVWrite: d.createBindGroup({
        layout: pl.bglDecRope,
        entries: [
          uEntry,
          { binding: 1, resource: { buffer: this.decNormBuf } },
          { binding: 2, resource: { buffer: this.decQ } },
          { binding: 3, resource: { buffer: this.decK } },
          { binding: 4, resource: { buffer: this.decV } },
          { binding: 5, resource: { buffer: this.crossKCache } },
          { binding: 6, resource: { buffer: this.crossVCache } },
        ],
      }),

      // Decoder step (all quantized matmuls + compact norm buffer!)
      decEmbed: mkQMM(this.decTokIds, this.decX),
      decNormX: mkMat(this.decNormBuf, this.decX, this.decNorm),
      decNormToQ: mkQMM(this.decNorm, this.decQ),
      decNormToK: mkQMM(this.decNorm, this.decK),
      decNormToV: mkQMM(this.decNorm, this.decV),
      decAttnToX: mkQMM(this.decAttnOut, this.decX),
      decNormToGate: mkQMM(this.decNorm, this.decGate),
      decNormToUp: mkQMM(this.decNorm, this.decUp),
      decGateToX: mkQMM(this.decGate, this.decX),
      decNormToLogits: mkQMM(this.decNorm, this.decLogits),
      decSelfRopeKV: d.createBindGroup({
        layout: pl.bglDecRope,
        entries: [
          uEntry,
          { binding: 1, resource: { buffer: this.decNormBuf } },
          { binding: 2, resource: { buffer: this.decQ } },
          { binding: 3, resource: { buffer: this.decK } },
          { binding: 4, resource: { buffer: this.decV } },
          { binding: 5, resource: { buffer: this.selfKCache } },
          { binding: 6, resource: { buffer: this.selfVCache } },
        ],
      }),
      decSelfAttn: d.createBindGroup({
        layout: pl.bglMHA,
        entries: [uEntry, { binding: 1, resource: { buffer: this.decQ } }, { binding: 2, resource: { buffer: this.selfKCache } }, { binding: 3, resource: { buffer: this.selfVCache } }, { binding: 4, resource: { buffer: this.decAttnOut } }],
      }),
      decCrossAttn: d.createBindGroup({
        layout: pl.bglMHA,
        entries: [uEntry, { binding: 1, resource: { buffer: this.decQ } }, { binding: 2, resource: { buffer: this.crossKCache } }, { binding: 3, resource: { buffer: this.crossVCache } }, { binding: 4, resource: { buffer: this.decAttnOut } }],
      }),
      decSwiglu: d.createBindGroup({
        layout: pl.bglElem,
        entries: [uEntry, { binding: 1, resource: { buffer: this.decGate } }, { binding: 2, resource: { buffer: this.decUp } }],
      }),
      decArgmax: d.createBindGroup({
        layout: pl.bglArgmax,
        entries: [uEntry, { binding: 1, resource: { buffer: this.decLogits } }, { binding: 2, resource: { buffer: this.decArgmax } }],
      }),
    };
  }

  _q8MM(pass, w, bg, M, K, N, addRes = false, resScale = 1.0) {
    const flags = (w.bOff >= 0 ? 1 : 0) | (addRes ? 2 : 0);
    const uOff = this.uniforms.pushMixed(
      [M, N, K, w.qOff >> 2, w.sOff >> 1, w.zOff, w.bOff >= 0 ? (w.bOff >> 1) : 0, flags, 0, 0, 0, 0],
      [[8, resScale]]
    );
    pass.setPipeline(this.pl.q8_gemm);
    pass.setBindGroup(0, bg, [uOff]);
    pass.dispatchWorkgroups(Math.ceil(N / 64), Math.ceil(M / 64), 1);
  }

  _decQMM(pass, blkOff, bg, M, K, N, addRes = false, xOff = 0, yOff = 0) {
    const flags = addRes ? 2 : 0;
    const uOff = this.uniforms.pushU32([M, N, K, blkOff, xOff, yOff, flags, this.decBits]);
    if (M === 1) {
      if (this.decBits === 16) {
        if (N <= 1024) {
          pass.setPipeline(this.pl.dec_mv_f16_4);
          pass.setBindGroup(0, bg, [uOff]);
          pass.dispatchWorkgroups(Math.ceil(N / 4), 1, 1);
        } else {
          pass.setPipeline(this.pl.dec_mv_f16);
          pass.setBindGroup(0, bg, [uOff]);
          pass.dispatchWorkgroups(Math.ceil(N / 16), 1, 1);
        }
      } else {
        pass.setPipeline(this.pl.dec_q_mv);
        pass.setBindGroup(0, bg, [uOff]);
        pass.dispatchWorkgroups(Math.ceil(N / 8), 1, 1);
      }
    } else if (M <= 16) {
      pass.setPipeline(this.pl.dec_q_mm8);
      pass.setBindGroup(0, bg, [uOff]);
      pass.dispatchWorkgroups(Math.ceil(N / 4), Math.ceil(M / 8), 1);
    } else {
      // Tiled 64x64x32 GEMM for Cross-KV!
      pass.setPipeline(this.pl.dec_q_gemm);
      pass.setBindGroup(0, bg, [uOff]);
      pass.dispatchWorkgroups(Math.ceil(N / 64), Math.ceil(M / 64), 1);
    }
  }

  _decGateUpSwiglu(pass, gateBlk, upBlk, K, N) {
    const uOff = this.uniforms.pushU32([1, N, K, gateBlk, 0, 0, 0, this.decBits, upBlk]);
    pass.setPipeline(this.pl.dec_mv_gate_up);
    pass.setBindGroup(0, this.bg.decNormToGate, [uOff]);
    pass.dispatchWorkgroups(Math.ceil(N / 8), 1, 1);
  }

  async encode(melData, L0, { profile = false } = {}) {
    const d = this.device;
    const pl = this.pl;
    const bg = this.bg;
    const L1 = Math.floor((L0 - 1) / 2) + 1;
    const L2 = Math.floor((L1 - 1) / 2) + 1;
    const T = Math.floor((L2 - 1) / 2) + 1;

    if (T > MAX_T || L0 > 3500) throw new RangeError(`Encoder input of ${L0} frames exceeds the 3500 it holds`);

    // 1. Subsampler (temporary conv buffers sized to this clip, freed immediately!)
    const mkTmp = (bytes) => this.buffers.create({ size: Math.max(64, (bytes + 15) & ~15), usage: GPUBufferUsage.STORAGE });
    const temps = [];
    try {
    const tSub0 = performance.now();
    {
      const { errors } = withErrorScopes(d, "Speech encoder", () => {
      d.queue.writeBuffer(this.melBuf, 0, melData);
      const subA = mkTmp(256 * L1 * 64 * 4);
      const subB = mkTmp(256 * L2 * 32 * 4);
      const subC = mkTmp(256 * L2 * 32 * 4);
      temps.push(subA, subB, subC);
      const uEntry = { binding: 0, resource: { buffer: this.uniforms.buffer, offset: 0, size: 64 } };
      const mkSubBG = (inB, outB) => d.createBindGroup({
        layout: pl.bglMat,
        entries: [uEntry, { binding: 1, resource: { buffer: this.encWBuf } }, { binding: 2, resource: { buffer: inB } }, { binding: 3, resource: { buffer: outB } }],
      });
      const bgS0 = mkSubBG(this.melBuf, subA);
      const bgS2 = mkSubBG(subA, subB);
      const bgS3 = mkSubBG(subB, subC);
      const bgS5 = mkSubBG(subC, subB);
      const bgS6 = mkSubBG(subB, subC);
      const bgST = mkSubBG(subC, this.subOutBuf);
      this.uniforms.reset();
      const enc = d.createCommandEncoder();
      const pass = enc.beginComputePass();
      const runSub = (pipe, sbg, w, Cin, Cout, Hin, Win, Hout, Wout, groups, silu, tiled1x1 = false) => {
        const uOff = this.uniforms.pushU32([Cin, Cout, Hin, Win, Hout, Wout, groups, silu, w ? w.qOff : 0, w ? (w.sOff >> 1) : 0, w ? w.zOff : 0, w ? (w.bOff >> 1) : 0]);
        pass.setPipeline(pipe);
        pass.setBindGroup(0, sbg, [uOff]);
        if (tiled1x1) {
          pass.dispatchWorkgroups(Math.ceil((Hout * Wout) / 64), Math.ceil(Cout / 64), 1);
        } else {
          pass.dispatchWorkgroups(Math.ceil(Wout / 16), Math.ceil(Hout / 16), Cout);
        }
      };
      runSub(pl.conv3x3_s2,    bgS0, this.enc.sub0, 1, 256, L0, 128, L1, 64, 1, 1);
      runSub(pl.conv3x3_s2,    bgS2, this.enc.sub2, 256, 256, L1, 64, L2, 32, 256, 0);
      runSub(pl.conv1x1_tiled, bgS3, this.enc.sub3, 256, 256, L2, 32, L2, 32, 1, 1, true);
      runSub(pl.conv3x3_s2,    bgS5, this.enc.sub5, 256, 256, L2, 32, T, 16, 256, 0);
      runSub(pl.conv1x1_tiled, bgS6, this.enc.sub6, 256, 256, T, 16, T, 16, 1, 1, true);
      runSub(pl.transpose_ctw, bgST, null, 256, 256, T, 16, T, 16, 1, 0);
      this._q8MM(pass, this.enc.subLin, bg.subLin, T, 4096, 768, false, 1.0);
      pass.end();
      this.uniforms.flush();
      d.queue.submit([enc.finish()]);
      });
      await Promise.all([d.queue.onSubmittedWorkDone(), errors]);
    }
    const subMS = performance.now() - tSub0;
    for (const t of temps.splice(0)) this.buffers.release(t);

    // 2. 24 Conformer blocks split into 4 command buffers (6 layers each), pipelined with ZERO inter-chunk CPU stalls!
    const chunkMS = [];
    this.uniforms.reset();
    const cmdBufs = [];
    const scopes = [];
    for (let chunk = 0; chunk < 4; chunk++) {
      const tC0 = performance.now();
      const recorded = withErrorScopes(d, "Speech encoder", () => {
      const enc = d.createCommandEncoder();
      const pass = enc.beginComputePass();
      const startL = chunk * 6;
      const endL = startL + 6;
      for (let il = startL; il < endL; il++) {
        const L = this.enc.layers[il];

        // FFN 1 (0.5 residual)
        {
          const uOff = this.uniforms.pushMixed([T, 768, L.normFF1 >> 1, 0, 0, 0, 0, 0], [[5, RMS_EPS]]);
          pass.setPipeline(pl.rmsnorm_f16w); pass.setBindGroup(0, bg.encNormX, [uOff]); pass.dispatchWorkgroups(T, 1, 1);
        }
        this._q8MM(pass, L.ff1Gate, bg.encNormToA, T, 768, 2304);
        this._q8MM(pass, L.ff1Up, bg.encNormToB, T, 768, 2304);
        {
          const cnt = T * 2304;
          const uOff = this.uniforms.pushU32([cnt, 0, 0, 0]);
          pass.setPipeline(pl.swiglu); pass.setBindGroup(0, bg.encSwiglu, [uOff]); pass.dispatchWorkgroups(Math.ceil(cnt / 256), 1, 1);
        }
        this._q8MM(pass, L.ff1Down, bg.encAToX, T, 2304, 768, true, 0.5);

        // Self-Attention (8 heads x 96, QK-norm + RoPE)
        {
          const uOff = this.uniforms.pushMixed([T, 768, L.normAttn >> 1, 0, 0, 0, 0, 0], [[5, RMS_EPS]]);
          pass.setPipeline(pl.rmsnorm_f16w); pass.setBindGroup(0, bg.encNormX, [uOff]); pass.dispatchWorkgroups(T, 1, 1);
        }
        this._q8MM(pass, L.qProj, bg.encNormToA, T, 768, 768);
        this._q8MM(pass, L.kProj, bg.encNormToB, T, 768, 768);
        this._q8MM(pass, L.vProj, bg.encNormToC, T, 768, 768);
        {
          const useTbl = (this.encRopeTable && this.enc.hasRopeTable) ? 1 : 0;
          const uOff = this.uniforms.pushMixed(
            [T, 8, 96, L.qNorm >> 1, L.kNorm >> 1, 0, 0, useTbl, this.enc.ropeCosOff, this.enc.ropeSinOff, 0, 0],
            [[5, RMS_EPS], [6, ROPE_THETA], [10, this.enc.ropeScale]]
          );
          pass.setPipeline(pl.enc_qk_rope); pass.setBindGroup(0, bg.encRope, [uOff]); pass.dispatchWorkgroups(16, T, 1);
        }
        {
          const uOff = this.uniforms.pushMixed([T, 8, 96, 0], [[3, 1.0 / Math.sqrt(96)]]);
          pass.setPipeline(pl.enc_mha); pass.setBindGroup(0, bg.encMHA, [uOff]); pass.dispatchWorkgroups(8, Math.ceil(T / 24), 1);
        }
        this._q8MM(pass, L.oProj, bg.encNormToX, T, 768, 768, true, 1.0);

        // Conformer Conv module
        {
          const uOff = this.uniforms.pushMixed([T, 768, L.normConv >> 1, 0, 0, 0, 0, 0], [[5, RMS_EPS]]);
          pass.setPipeline(pl.rmsnorm_f16w); pass.setBindGroup(0, bg.encNormX, [uOff]); pass.dispatchWorkgroups(T, 1, 1);
        }
        this._q8MM(pass, L.pw1, bg.encNormToA, T, 768, 1536);
        {
          const uOff = this.uniforms.pushU32([T, 768, L.dw.qOff, L.dw.sOff >> 1, L.dw.zOff, L.dw.bOff >> 1, 0, 0]);
          pass.setPipeline(pl.conformer_conv); pass.setBindGroup(0, bg.encConvMid, [uOff]);
          pass.dispatchWorkgroups(Math.ceil(768 / 16), Math.ceil(T / 16), 1);
        }
        this._q8MM(pass, L.pw2, bg.encBToX, T, 768, 768, true, 1.0);

        // FFN 2 (0.5 residual)
        {
          const uOff = this.uniforms.pushMixed([T, 768, L.normFF2 >> 1, 0, 0, 0, 0, 0], [[5, RMS_EPS]]);
          pass.setPipeline(pl.rmsnorm_f16w); pass.setBindGroup(0, bg.encNormX, [uOff]); pass.dispatchWorkgroups(T, 1, 1);
        }
        this._q8MM(pass, L.ff2Gate, bg.encNormToA, T, 768, 2304);
        this._q8MM(pass, L.ff2Up, bg.encNormToB, T, 768, 2304);
        {
          const cnt = T * 2304;
          const uOff = this.uniforms.pushU32([cnt, 0, 0, 0]);
          pass.setPipeline(pl.swiglu); pass.setBindGroup(0, bg.encSwiglu, [uOff]); pass.dispatchWorkgroups(Math.ceil(cnt / 256), 1, 1);
        }
        this._q8MM(pass, L.ff2Down, bg.encAToX, T, 2304, 768, true, 0.5);
      }

      if (chunk === 3) {
        {
          const uOff = this.uniforms.pushMixed([T, 768, this.enc.outNorm >> 1, 0, 0, 0, 0, 0], [[5, RMS_EPS]]);
          pass.setPipeline(pl.rmsnorm_f16w); pass.setBindGroup(0, bg.encNormX, [uOff]); pass.dispatchWorkgroups(T, 1, 1);
        }
        this._q8MM(pass, this.enc.proj, bg.encProj, T, 768, 1024);

        for (let dl = 0; dl < 4; dl++) {
          const DL = this.dec.layers[dl];
          this._decQMM(pass, DL.xkBlk, bg.encHiddenToDecK, T, 1024, 1024);
          this._decQMM(pass, DL.xvBlk, bg.encHiddenToDecV, T, 1024, 1024);
          const kvLayerOff2 = dl * 8 * MAX_T * 64;
          const uOff = this.uniforms.pushMixed(
            [T, 0, 0, 8, 128, 0, DL.xkNorm >> 1, kvLayerOff2, MAX_T, 0, 0, 0],
            [[9, RMS_EPS], [10, ROPE_THETA]]
          );
          pass.setPipeline(pl.dec_qk_rope_kv);
          pass.setBindGroup(0, bg.decCrossKVWrite, [uOff]);
          pass.dispatchWorkgroups(8, T, 1);
        }
      }

      pass.end();
      cmdBufs.push(enc.finish());
      if (profile) {
        this.uniforms.flush();
        d.queue.submit([cmdBufs.pop()]);
      }
      });
      scopes.push(recorded.errors);
      if (profile) {
        await Promise.all([d.queue.onSubmittedWorkDone(), recorded.errors]);
        chunkMS.push(Math.round(performance.now() - tC0));
      }
    }

    if (!profile) {
      const submitted = withErrorScopes(d, "Speech encoder", () => {
        this.uniforms.flush();
        for (const cb of cmdBufs) d.queue.submit([cb]);
      });
      scopes.push(submitted.errors);
    }
    await Promise.all([d.queue.onSubmittedWorkDone(), ...scopes]);
    this.lastEncProfile = { subMS: Math.round(subMS), chunkMS };
    return T;
    } finally {
      for (const t of temps) this.buffers.release(t);
    }
  }

  _recordDecodePass(pass, M, inOff, pos0, encT, logitsFrom, outOff) {
    const pl = this.pl;
    const bg = this.bg;

    // 1. Quantized embedding lookup from decTokIds[inOff .. inOff+M-1]
    {
      const uOff = this.uniforms.pushU32([M, 1024, this.dec.embedBlk, this.decBits, inOff, 0, 0, 0]);
      pass.setPipeline(pl.dec_embed_q); pass.setBindGroup(0, bg.decEmbed, [uOff]); pass.dispatchWorkgroups(M, 1, 1);
    }

    // 2. 4 Decoder layers
    for (let il = 0; il < 4; il++) {
      const L = this.dec.layers[il];

      // Self-attention
      {
        const uOff = this.uniforms.pushMixed([M, 1024, L.inNorm >> 1, 0, 0, 0, 0, 0], [[5, RMS_EPS]]);
        pass.setPipeline(pl.rmsnorm_f16w); pass.setBindGroup(0, bg.decNormX, [uOff]); pass.dispatchWorkgroups(M, 1, 1);
      }
      this._decQMM(pass, L.qBlk, bg.decNormToQ, M, 1024, 1024);
      this._decQMM(pass, L.kBlk, bg.decNormToK, M, 1024, 512);
      this._decQMM(pass, L.vBlk, bg.decNormToV, M, 1024, 512);
      const selfOff2 = il * 4 * MAX_DEC_SEQ * 64;
      {
        const uOff = this.uniforms.pushMixed(
          [M, pos0, 8, 4, 128, L.qNorm >> 1, L.kNorm >> 1, selfOff2, MAX_DEC_SEQ, 0, 0, 1],
          [[9, RMS_EPS], [10, ROPE_THETA]]
        );
        pass.setPipeline(pl.dec_qk_rope_kv); pass.setBindGroup(0, bg.decSelfRopeKV, [uOff]); pass.dispatchWorkgroups(12, M, 1);
      }
      {
        const uOff = this.uniforms.pushMixed(
          [M, pos0, 0, 1, 8, 4, 128, selfOff2, MAX_DEC_SEQ, 0, 0, 0],
          [[9, 1.0 / Math.sqrt(128)]]
        );
        pass.setPipeline(pl.dec_attn); pass.setBindGroup(0, bg.decSelfAttn, [uOff]); pass.dispatchWorkgroups(8, M, 1);
      }
      this._decQMM(pass, L.oBlk, bg.decAttnToX, M, 1024, 1024, true);

      // Cross-attention
      {
        const uOff = this.uniforms.pushMixed([M, 1024, L.postNorm >> 1, 0, 0, 0, 0, 0], [[5, RMS_EPS]]);
        pass.setPipeline(pl.rmsnorm_f16w); pass.setBindGroup(0, bg.decNormX, [uOff]); pass.dispatchWorkgroups(M, 1, 1);
      }
      this._decQMM(pass, L.xqBlk, bg.decNormToQ, M, 1024, 1024);
      {
        const uOff = this.uniforms.pushMixed(
          [M, 0, 8, 0, 128, L.xqNorm >> 1, 0, 0, MAX_T, 0, 0, 0],
          [[9, RMS_EPS], [10, ROPE_THETA]]
        );
        pass.setPipeline(pl.dec_qk_rope_kv); pass.setBindGroup(0, bg.decSelfRopeKV, [uOff]); pass.dispatchWorkgroups(8, M, 1);
      }
      const crossOff2 = il * 8 * MAX_T * 64;
      {
        const uOff = this.uniforms.pushMixed(
          [M, 0, encT, 0, 8, 8, 128, crossOff2, MAX_T, 0, 0, 0],
          [[9, 1.0 / Math.sqrt(128)]]
        );
        pass.setPipeline(pl.dec_attn); pass.setBindGroup(0, bg.decCrossAttn, [uOff]); pass.dispatchWorkgroups(8, M, 1);
      }
      this._decQMM(pass, L.xoBlk, bg.decAttnToX, M, 1024, 1024, true);

      // MLP
      {
        const uOff = this.uniforms.pushMixed([M, 1024, L.finalNorm >> 1, 0, 0, 0, 0, 0], [[5, RMS_EPS]]);
        pass.setPipeline(pl.rmsnorm_f16w); pass.setBindGroup(0, bg.decNormX, [uOff]); pass.dispatchWorkgroups(M, 1, 1);
      }
      if (M === 1) {
        this._decGateUpSwiglu(pass, L.gateBlk, L.upBlk, 1024, 3072);
      } else {
        this._decQMM(pass, L.gateBlk, bg.decNormToGate, M, 1024, 3072);
        this._decQMM(pass, L.upBlk, bg.decNormToUp, M, 1024, 3072);
        {
          const cnt = M * 3072;
          const uOff = this.uniforms.pushU32([cnt, 0, 0, 0]);
          pass.setPipeline(pl.swiglu); pass.setBindGroup(0, bg.decSwiglu, [uOff]); pass.dispatchWorkgroups(Math.ceil(cnt / 256), 1, 1);
        }
      }
      this._decQMM(pass, L.downBlk, bg.decGateToX, M, 3072, 1024, true);
    }

    // 3. Final norm + tied lm_head + GPU argmax -> decTokIds[outOff .. outOff+nOut-1]
    const nOut = M - logitsFrom;
    if (nOut > 0) {
      {
        const uOff = this.uniforms.pushMixed([nOut, 1024, this.dec.outNorm >> 1, logitsFrom * 1024, 0, 0, 0, 0], [[5, RMS_EPS]]);
        pass.setPipeline(pl.rmsnorm_f16w); pass.setBindGroup(0, bg.decNormX, [uOff]); pass.dispatchWorkgroups(nOut, 1, 1);
      }
      this._decQMM(pass, this.dec.embedBlk, bg.decNormToLogits, nOut, 1024, VOCAB_SIZE, false, 0, 0);
      {
        const uOff = this.uniforms.pushU32([nOut, VOCAB_SIZE, outOff, 0]);
        pass.setPipeline(pl.argmax); pass.setBindGroup(0, bg.decArgmax, [uOff]); pass.dispatchWorkgroups(nOut, 1, 1);
      }
    }
  }

  // Reads `count` token ids back once `errors` (from withErrorScopes) settles clean.
  async _readTokens(count, errors) {
    const [mapped, checked] = await Promise.allSettled([this.decReadback.mapAsync(GPUMapMode.READ, 0, count * 4), errors]);
    if (checked.status === "rejected") {
      if (mapped.status === "fulfilled") this.decReadback.unmap();
      throw checked.reason;
    }
    if (mapped.status === "rejected") throw mapped.reason;
    const ids = Array.from(new Uint32Array(this.decReadback.getMappedRange(0, count * 4)));
    this.decReadback.unmap();
    for (const id of ids) {
      if (id >= VOCAB_SIZE) throw new Error(`GPU argmax returned token ${id}, outside the ${VOCAB_SIZE}-token vocabulary`);
    }
    return ids;
  }

  async decodeStep(tokens, pos0, encT, logitsFrom = 0) {
    const M = tokens.length;
    const d = this.device;
    const nOut = M - logitsFrom;
    if (M < 1 || M > 16 || pos0 + M > MAX_DEC_SEQ || 2 * M > MAX_DEC_SEQ) throw new Error(`decodeStep of ${M} tokens at ${pos0} is out of range`);
    const { errors } = withErrorScopes(d, "Speech decoder", () => {
      d.queue.writeBuffer(this.decTokIds, 0, new Uint32Array(tokens));
      this.uniforms.reset();
      const enc = d.createCommandEncoder();
      const pass = enc.beginComputePass();
      // Write argmax outputs right after inputs (at offset M) so there is zero overlap
      this._recordDecodePass(pass, M, 0, pos0, encT, logitsFrom, M);
      pass.end();
      if (nOut > 0) enc.copyBufferToBuffer(this.decTokIds, M * 4, this.decReadback, 0, nOut * 4);
      this.uniforms.flush();
      d.queue.submit([enc.finish()]);
    });

    if (nOut <= 0) {
      await Promise.all([d.queue.onSubmittedWorkDone(), errors]);
      return [];
    }
    return this._readTokens(nOut, errors);
  }

  // Runs prefillTokens (optional) + nSteps greedy autoregressive tokens ENTIRELY ON GPU in ONE submit + ONE mapAsync!
  // Eliminates ~2-3 ms/token WKWebView XPC mapAsync latency while remaining 100% bit-exact!
  async decodeGreedyBatch(initTokens, pos0, encT, nSteps, isPrompt = false) {
    const d = this.device;
    const M0 = initTokens.length;
    const totalSteps = Math.min(nSteps, MAX_DEC_SEQ - (pos0 + M0));
    if (M0 < 1 || M0 > 16 || totalSteps < 1 || M0 + totalSteps > MAX_DEC_SEQ) throw new Error(`decodeGreedyBatch of ${M0}+${nSteps} tokens at ${pos0} is out of range`);
    const { errors } = withErrorScopes(d, "Speech decoder", () => {
      d.queue.writeBuffer(this.decTokIds, 0, new Uint32Array(initTokens));
      this.uniforms.reset();
      const cmdBufs = [];
      let s = 0;
      while (s < totalSteps) {
        const end = Math.min(totalSteps, s + 48);
        const enc = d.createCommandEncoder();
        const pass = enc.beginComputePass();
        for (; s < end; s++) {
          if (s === 0) {
            this._recordDecodePass(pass, M0, 0, pos0, encT, isPrompt ? M0 - 1 : 0, M0);
          } else {
            this._recordDecodePass(pass, 1, M0 + s - 1, pos0 + M0 + s - 1, encT, 0, M0 + s);
          }
        }
        pass.end();
        if (s === totalSteps) {
          enc.copyBufferToBuffer(this.decTokIds, M0 * 4, this.decReadback, 0, totalSteps * 4);
        }
        cmdBufs.push(enc.finish());
      }
      this.uniforms.flush();
      d.queue.submit(cmdBufs);
    });
    return this._readTokens(totalSteps, errors);
  }

  detokenize(tokenIds) {
    let out = "";
    const byteBuf = [];
    const td = new TextDecoder("utf-8", { fatal: false });
    const flush = () => {
      if (byteBuf.length) {
        out += td.decode(new Uint8Array(byteBuf));
        byteBuf.length = 0;
      }
    };
    for (const id of tokenIds) {
      if (id <= 4 || id === EOS_TOKEN) continue;
      const piece = this.vocab[id];
      if (!piece || piece.startsWith("<|")) continue;
      if (piece.length === 6 && piece.startsWith("<0x") && piece.endsWith(">")) {
        const b = parseInt(piece.slice(3, 5), 16);
        if (!Number.isNaN(b)) { byteBuf.push(b); continue; }
      }
      flush();
      out += piece;
    }
    flush();
    return out.replaceAll("\u2581", " ").trim();
  }

  // Transcribes one window of 16 kHz mono audio. As the native recognizer: audio under 0.5 s
  // (including none) is padded with silence to 0.5 s; audio over 35 s throws a RangeError, since
  // splitting a recording into windows is the caller's job. `finishReason` is "stop", or "length"
  // when the decoder ran out of positions and the text may be cut off.
  transcribe(samples, options = {}) {
    return this.queue.run(() => this._transcribe(samples, options));
  }

  async _transcribe(samples, { draftTokens = null, langToken = 21, modeToken = 221, profile = false, batchSteps = 0, signal } = {}) {
    signal?.throwIfAborted();
    if (!this.loaded) throw new Error("Speech engine is not loaded");
    if (!samples || typeof samples.length !== "number") throw new TypeError("transcribe needs an array of samples");
    if (samples.length > MAX_SAMPLES) {
      throw new RangeError(`Audio of ${(samples.length / SAMPLE_RATE).toFixed(2)} s exceeds the 35 s a call takes; split it into windows first`);
    }
    const t0 = performance.now();
    const audio = new Float32Array(Math.max(samples.length, MIN_SAMPLES));
    audio.set(samples);
    const { data: melData, validFrames } = computeCohereMel(audio);
    const melMS = performance.now() - t0;

    const tEnc0 = performance.now();
    const encT = await this.encode(melData, validFrames, { profile });
    signal?.throwIfAborted();
    const encMS = performance.now() - tEnc0;

    const tDec0 = performance.now();
    const prompt = [13764, 7, 4, 5, modeToken, langToken];
    const outTokens = [];
    let pos = 0;
    let calls = 0;
    let acceptedDrafts = 0;
    let sawEos = false;

    // Estimate utterance token count (~0.34 tok/encFrame) so 5s/20s/30s finish in 1 GPU submit!
    const estTotal = encT <= 15 ? Math.max(4, Math.round(encT * 0.34)) : Math.max(12, Math.round(encT * 0.34));
    const pickBatch = (isIncTail) => {
      if (batchSteps > 0) return batchSteps;
      const rem = estTotal - outTokens.length;
      if (isIncTail) return Math.max(8, Math.min(24, rem + 2));
      return Math.max(encT <= 15 ? 4 : 8, Math.min(140, rem > 0 ? rem + 4 : 8));
    };

    const runGreedyTail = async (firstTok, isIncTail = false) => {
      let curTok = firstTok;
      while (curTok !== EOS_TOKEN && pos < MAX_DEC_SEQ - 1) {
        signal?.throwIfAborted();
        const stepCnt = Math.min(pickBatch(isIncTail), MAX_DEC_SEQ - 1 - pos);
        if (stepCnt <= 0) break;
        const ids = await this.decodeGreedyBatch([curTok], pos, encT, stepCnt, false);
        calls++;
        let hitEos = false;
        for (const tok of ids) {
          pos++;
          if (tok === EOS_TOKEN) { hitEos = true; sawEos = true; break; }
          outTokens.push(tok);
          curTok = tok;
        }
        if (hitEos) break;
      }
    };

    if (draftTokens && draftTokens.length > 0) {
      const pRes = await this.decodeStep(prompt, 0, encT, prompt.length - 1);
      calls++;
      pos = prompt.length;
      let nextTok = pRes[0];
      if (nextTok === EOS_TOKEN) sawEos = true;
      if (nextTok !== EOS_TOKEN) {
        outTokens.push(nextTok);
        let dIdx = 0;
        if (draftTokens[0] === nextTok) {
          dIdx = 1;
          acceptedDrafts++;
          while (dIdx < draftTokens.length && pos + 1 < MAX_DEC_SEQ) {
            const chunk = draftTokens.slice(dIdx, Math.min(dIdx + 7, draftTokens.length));
            const batch = [nextTok, ...chunk];
            const preds = await this.decodeStep(batch, pos, encT, 0);
            calls++;
            let acc = 0;
            const emitted = [preds[0]];
            while (acc < chunk.length && chunk[acc] === emitted[acc]) {
              acc++;
              emitted.push(preds[acc]);
            }
            pos += 1 + acc;
            acceptedDrafts += acc;
            let hitEos = false;
            for (const tok of emitted) {
              if (tok === EOS_TOKEN) { hitEos = true; sawEos = true; break; }
              outTokens.push(tok);
            }
            if (hitEos) { nextTok = EOS_TOKEN; break; }
            nextTok = emitted[emitted.length - 1];
            if (acc < chunk.length) break;
            dIdx += chunk.length + 1;
            if (dIdx - 1 < draftTokens.length && draftTokens[dIdx - 1] !== nextTok) break;
          }
        }
        if (nextTok !== EOS_TOKEN) await runGreedyTail(nextTok, true);
      }
    } else {
      // One-shot: chain 6-token prompt prefill + first adaptive greedy batch in ONE GPU submit!
      const ids = await this.decodeGreedyBatch(prompt, 0, encT, pickBatch(false), true);
      calls++;
      pos = prompt.length;
      let nextTok = EOS_TOKEN;
      let hitEos = false;
      for (let i = 0; i < ids.length; i++) {
        const tok = ids[i];
        if (i > 0) pos++;
        if (tok === EOS_TOKEN) { hitEos = true; sawEos = true; break; }
        outTokens.push(tok);
        nextTok = tok;
      }
      if (!hitEos && nextTok !== EOS_TOKEN) {
        await runGreedyTail(nextTok, false);
      }
    }
    const decMS = performance.now() - tDec0;
    const text = this.detokenize(outTokens);
    return {
      text,
      finishReason: sawEos ? SPEECH_FINISH.STOP : SPEECH_FINISH.LENGTH,
      tokens: outTokens,
      encT,
      calls,
      acceptedDrafts,
      melMS,
      encMS,
      decMS,
      totalMS: performance.now() - t0,
    };
  }

  // Opt-in diagnostic helpers (zero cost unless called explicitly).
  async diagReadBytes(gpuBuf, byteOffset, byteLen) {
    const alignedOff = byteOffset & ~3;
    const headPad = byteOffset - alignedOff;
    const alignedLen = (headPad + byteLen + 3) & ~3;
    const rb = this.device.createBuffer({ size: Math.max(16, alignedLen), usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST });
    try {
      const { errors } = withErrorScopes(this.device, "diagReadBytes", () => {
        const enc = this.device.createCommandEncoder();
        enc.copyBufferToBuffer(gpuBuf, alignedOff, rb, 0, alignedLen);
        this.device.queue.submit([enc.finish()]);
      });
      const [mapped, checked] = await Promise.allSettled([rb.mapAsync(GPUMapMode.READ, 0, alignedLen), errors]);
      if (checked.status === "rejected") {
        if (mapped.status === "fulfilled") rb.unmap();
        throw checked.reason;
      }
      if (mapped.status === "rejected") throw mapped.reason;
      const copy = new Int8Array(rb.getMappedRange(0, alignedLen), headPad, byteLen).slice();
      rb.unmap();
      return copy;
    } finally {
      rb.destroy();
    }
  }

  async diagReadFloats(gpuBuf, count) {
    const byteLen = count * 4;
    const rb = this.device.createBuffer({ size: Math.max(16, byteLen), usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST });
    try {
      const { errors } = withErrorScopes(this.device, "diagReadFloats", () => {
        const enc = this.device.createCommandEncoder();
        enc.copyBufferToBuffer(gpuBuf, 0, rb, 0, byteLen);
        this.device.queue.submit([enc.finish()]);
      });
      const [mapped, checked] = await Promise.allSettled([rb.mapAsync(GPUMapMode.READ, 0, byteLen), errors]);
      if (checked.status === "rejected") {
        if (mapped.status === "fulfilled") rb.unmap();
        throw checked.reason;
      }
      if (mapped.status === "rejected") throw mapped.reason;
      const copy = new Float32Array(rb.getMappedRange(0, byteLen)).slice();
      rb.unmap();
      return copy;
    } finally {
      rb.destroy();
    }
  }

  async diagComputeCrossKV(T) {
    const d = this.device;
    const pl = this.pl;
    const bg = this.bg;
    const { errors } = withErrorScopes(d, "diagCrossKV", () => {
      this.uniforms.reset();
      const enc = d.createCommandEncoder();
      const pass = enc.beginComputePass();
      for (let dl = 0; dl < 4; dl++) {
        const DL = this.dec.layers[dl];
        this._decQMM(pass, DL.xkBlk, bg.encHiddenToDecK, T, 1024, 1024);
        this._decQMM(pass, DL.xvBlk, bg.encHiddenToDecV, T, 1024, 1024);
        const kvLayerOff2 = dl * 8 * MAX_T * 64;
        const uOff = this.uniforms.pushMixed(
          [T, 0, 0, 8, 128, 0, DL.xkNorm >> 1, kvLayerOff2, MAX_T, 0, 0, 0],
          [[9, RMS_EPS], [10, ROPE_THETA]]
        );
        pass.setPipeline(pl.dec_qk_rope_kv);
        pass.setBindGroup(0, bg.decCrossKVWrite, [uOff]);
        pass.dispatchWorkgroups(8, T, 1);
      }
      pass.end();
      this.uniforms.flush();
      d.queue.submit([enc.finish()]);
    });
    await Promise.all([d.queue.onSubmittedWorkDone(), errors]);
  }

  async diagEncodeAndRead(melData, validFrames) {
    return this.queue.run(async () => {
      const encT = await this.encode(melData, validFrames);
      const hidden = await this.diagReadFloats(this.encHidden, encT * 1024);
      return { encT, hidden };
    });
  }

  async diagDecodeWithLogits(encT, { nativeEnc = null, prompt = [13764, 7, 4, 5, 221, 21], maxSteps = 250 } = {}) {
    return this.queue.run(async () => {
      if (nativeEnc) {
        this.device.queue.writeBuffer(this.encHidden, 0, nativeEnc);
        await this.diagComputeCrossKV(encT);
      }
      const pieceFor = (id) => this.vocab[id] ?? `?${id}`;
      const top5From = (logits) => {
        const best = [];
        for (let i = 0; i < VOCAB_SIZE; i++) {
          const v = logits[i];
          if (best.length < 5 || v > best[best.length - 1].logit) {
            best.push({ id: i, logit: v, piece: pieceFor(i) });
            best.sort((a, b) => b.logit - a.logit);
            if (best.length > 5) best.length = 5;
          }
        }
        return best;
      };
      const outTokens = [];
      const steps = [];
      // Prompt prefill
      let preds = await this.decodeStep(prompt, 0, encT, prompt.length - 1);
      let logits = await this.diagReadFloats(this.decLogits, VOCAB_SIZE);
      let top5 = top5From(logits);
      let curTok = preds[0];
      steps.push({ step: prompt.length - 1, inputToken: prompt[prompt.length - 1], chosenToken: curTok, argmaxCheck: top5[0].id, margin: top5[0].logit - top5[1].logit, top5, logits });
      if (curTok !== EOS_TOKEN) {
        outTokens.push(curTok);
        let pos = prompt.length;
        while (pos < Math.min(MAX_DEC_SEQ, prompt.length + maxSteps)) {
          preds = await this.decodeStep([curTok], pos, encT, 0);
          logits = await this.diagReadFloats(this.decLogits, VOCAB_SIZE);
          top5 = top5From(logits);
          curTok = preds[0];
          steps.push({ step: pos, inputToken: outTokens[outTokens.length - 1], chosenToken: curTok, argmaxCheck: top5[0].id, margin: top5[0].logit - top5[1].logit, top5, logits });
          if (curTok === EOS_TOKEN) break;
          outTokens.push(curTok);
          pos++;
        }
      }
      return { tokens: outTokens, text: this.detokenize(outTokens), steps };
    });
  }

  // GPU memory the engine holds now, in MB.
  get gpuMB() {
    return this.buffers.megabytes;
  }

  // Waits for the running call, rejects queued and later ones, then frees every GPU buffer.
  destroy() {
    return this.queue.close("destroyed", () => {
      this.loaded = false;
      this.buffers.releaseAll();
    });
  }
}
