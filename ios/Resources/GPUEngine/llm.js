// Custom WebGPU LLM engine for TalkMate Cleanup models:
//   - Emberon-2 (LFM2.5-350M, Q4_K / Q6_K / F32)
//   - S1-mini   (Qwen3-0.6B, Q4_K / Q6_K / F32)
//   - MiniDictate 01 (a fine-tune of S1-mini: the same, with its output tied to token_embd)
// Features: single GPU weight buffer, prompt-prefix KV/conv caching,
//           prompt-lookup speculative batch verification (TalkMate CleanupDrafter),
//           on-GPU argmax (36-byte readback), chunked prefill and a context that grows in
//           256-token steps. Calls run one at a time; GPU errors and device loss reject them.

// The Q4_K / Q6_K block formats and the LFM2 / Qwen3 layer maths follow llama.cpp (MIT License,
// Copyright (c) 2023-2026 The ggml authors; see Resources/Notices/llama.cpp-LICENSE.txt).
import {
  GPUBufferSet, GPUCallQueue, GPUExecutionError, GPUUnsupportedError, UniformArena, assertGPUExecution, makeComputePipeline, readNonZeroCheck, streamFileToGPUBuffer, withErrorScopes,
} from "./gpu.js";
import { GGML_TYPE, GGUFBPETokenizer, parseGGUFHeader } from "./gguf.js";

// ============================================================================
// WGSL Compute Shaders
// ============================================================================

const WGSL_COMMON_HELPERS = /* wgsl */ `
fn read_u8(buf: ptr<storage, array<u32>, read>, byte_off: u32) -> u32 {
  return ((*buf)[byte_off >> 2u] >> ((byte_off & 3u) * 8u)) & 0xFFu;
}
fn read_i8(buf: ptr<storage, array<u32>, read>, byte_off: u32) -> f32 {
  let u = read_u8(buf, byte_off);
  return f32(select(i32(u), i32(u) - 256, u >= 128u));
}
fn read_f16_at(buf: ptr<storage, array<u32>, read>, byte_off: u32) -> f32 {
  let w = (*buf)[byte_off >> 2u];
  let h = select(w & 0xFFFFu, w >> 16u, (byte_off & 2u) != 0u);
  return unpack2x16float(h).x;
}
`;

// Q4_K MatMul: Y[M, N] = X[M, K] * W[N, K]^T (+ optional residual add via flags bit 1)
// 4 output rows per workgroup, 32 threads per row (128 threads total).
const WGSL_Q4K_MM = /* wgsl */ `
struct Params {
  M: u32,
  N: u32,
  K: u32,
  w_byte_off: u32,
  x_off: u32,
  y_off: u32,
  flags: u32, // bit 1: add in-place to Y
  pad1: u32,
};
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> W: array<u32>;
@group(0) @binding(2) var<storage, read> X: array<vec4<f32>>;
@group(0) @binding(3) var<storage, read_write> Y: array<f32>;

var<workgroup> smem: array<f32, 128>;
var<workgroup> smem4: array<vec4<f32>, 128>;

fn decode_q4k_scales(s0: u32, s1: u32, s2: u32, chunk: u32, d: f32, dmin: f32) -> vec4<f32> {
  // Returns (d1, m1, d2, m2) for sub-blocks (chunk*2) and (chunk*2 + 1)
  var sc1: u32; var m1: u32; var sc2: u32; var m2: u32;
  if (chunk < 2u) {
    let j1 = chunk * 2u;
    let j2 = j1 + 1u;
    sc1 = (s0 >> (j1 * 8u)) & 63u;
    m1  = (s1 >> (j1 * 8u)) & 63u;
    sc2 = (s0 >> (j2 * 8u)) & 63u;
    m2  = (s1 >> (j2 * 8u)) & 63u;
  } else {
    let k1 = (chunk - 2u) * 2u;
    let k2 = k1 + 1u;
    let b1 = (s2 >> (k1 * 8u)) & 0xFFu;
    let b2 = (s2 >> (k2 * 8u)) & 0xFFu;
    sc1 = (b1 & 0xFu) | (((s0 >> (k1 * 8u + 6u)) & 3u) << 4u);
    m1  = (b1 >> 4u)  | (((s1 >> (k1 * 8u + 6u)) & 3u) << 4u);
    sc2 = (b2 & 0xFu) | (((s0 >> (k2 * 8u + 6u)) & 3u) << 4u);
    m2  = (b2 >> 4u)  | (((s1 >> (k2 * 8u + 6u)) & 3u) << 4u);
  }
  return vec4<f32>(d * f32(sc1), dmin * f32(m1), d * f32(sc2), dmin * f32(m2));
}

@compute @workgroup_size(32, 4, 1)
fn main_mv(
  @builtin(workgroup_id) wgid: vec3<u32>,
  @builtin(local_invocation_id) lid: vec3<u32>
) {
  let lane = lid.x;
  let r_loc = lid.y;
  let row = wgid.x * 4u + r_loc;
  let nb = p.K >> 8u;
  let k4 = p.K >> 2u;
  let x_base4 = p.x_off >> 2u;
  let w_base_u32 = (p.w_byte_off >> 2u) + row * nb * 36u;

  var acc: f32 = 0.0;
  if (row < p.N) {
    let chunk = lane >> 3u;
    let sub4 = lane & 7u;
    for (var b: u32 = 0u; b < nb; b++) {
      let bo = w_base_u32 + b * 36u;
      let dm = unpack2x16float(W[bo]);
      let dm12 = decode_q4k_scales(W[bo + 1u], W[bo + 2u], W[bo + 3u], chunk, dm.x, dm.y);
      let q = W[bo + 4u + lane];
      let qlo = vec4<f32>(f32(q & 15u), f32((q >> 8u) & 15u), f32((q >> 16u) & 15u), f32((q >> 24u) & 15u));
      let qhi = vec4<f32>(f32((q >> 4u) & 15u), f32((q >> 12u) & 15u), f32((q >> 20u) & 15u), f32((q >> 28u) & 15u));
      let w1 = dm12.x * qlo - vec4<f32>(dm12.y);
      let w2 = dm12.z * qhi - vec4<f32>(dm12.w);
      let k_idx4 = b * 64u + chunk * 16u + sub4;
      let x1 = X[x_base4 + k_idx4];
      let x2 = X[x_base4 + k_idx4 + 8u];
      acc += dot(w1, x1) + dot(w2, x2);
    }
  }
  let s_idx = r_loc * 32u + lane;
  smem[s_idx] = acc;
  workgroupBarrier();
  if (lane < 16u) { smem[s_idx] += smem[s_idx + 16u]; } workgroupBarrier();
  if (lane < 8u)  { smem[s_idx] += smem[s_idx + 8u]; }  workgroupBarrier();
  if (lane < 4u)  { smem[s_idx] += smem[s_idx + 4u]; }  workgroupBarrier();
  if (lane < 2u)  { smem[s_idx] += smem[s_idx + 2u]; }  workgroupBarrier();
  if (lane == 0u && row < p.N) {
    let val = smem[s_idx] + smem[s_idx + 1u];
    if ((p.flags & 2u) != 0u) { Y[p.y_off + row] += val; } else { Y[p.y_off + row] = val; }
  }
}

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
  let nb = p.K >> 8u;
  let k4 = p.K >> 2u;
  let x_base4 = (p.x_off >> 2u) + m0 * k4;
  let w_base_u32 = (p.w_byte_off >> 2u) + row * nb * 36u;

  var a0 = vec4<f32>(0.0);
  var a1 = vec4<f32>(0.0);

  if (row < p.N) {
    let chunk = lane >> 3u;
    let sub4 = lane & 7u;
    for (var b: u32 = 0u; b < nb; b++) {
      let bo = w_base_u32 + b * 36u;
      let dm = unpack2x16float(W[bo]);
      let dm12 = decode_q4k_scales(W[bo + 1u], W[bo + 2u], W[bo + 3u], chunk, dm.x, dm.y);
      let q = W[bo + 4u + lane];
      let qlo = vec4<f32>(f32(q & 15u), f32((q >> 8u) & 15u), f32((q >> 16u) & 15u), f32((q >> 24u) & 15u));
      let qhi = vec4<f32>(f32((q >> 4u) & 15u), f32((q >> 12u) & 15u), f32((q >> 20u) & 15u), f32((q >> 28u) & 15u));
      let w1 = dm12.x * qlo - vec4<f32>(dm12.y);
      let w2 = dm12.z * qhi - vec4<f32>(dm12.w);
      let k_idx4 = b * 64u + chunk * 16u + sub4;

      var xb = x_base4 + k_idx4;
      a0.x += dot(w1, X[xb]) + dot(w2, X[xb + 8u]);
      if (m_cnt > 1u) { xb += k4; a0.y += dot(w1, X[xb]) + dot(w2, X[xb + 8u]); }
      if (m_cnt > 2u) { xb += k4; a0.z += dot(w1, X[xb]) + dot(w2, X[xb + 8u]); }
      if (m_cnt > 3u) { xb += k4; a0.w += dot(w1, X[xb]) + dot(w2, X[xb + 8u]); }
      if (m_cnt > 4u) { xb += k4; a1.x += dot(w1, X[xb]) + dot(w2, X[xb + 8u]); }
      if (m_cnt > 5u) { xb += k4; a1.y += dot(w1, X[xb]) + dot(w2, X[xb + 8u]); }
      if (m_cnt > 6u) { xb += k4; a1.z += dot(w1, X[xb]) + dot(w2, X[xb + 8u]); }
      if (m_cnt > 7u) { xb += k4; a1.w += dot(w1, X[xb]) + dot(w2, X[xb + 8u]); }
    }
  }
  let s_idx = r_loc * 32u + lane;
  let add_res = (p.flags & 2u) != 0u;
  smem4[s_idx] = a0;
  workgroupBarrier();
  if (lane < 16u) { smem4[s_idx] += smem4[s_idx + 16u]; } workgroupBarrier();
  if (lane < 8u)  { smem4[s_idx] += smem4[s_idx + 8u]; }  workgroupBarrier();
  if (lane < 4u)  { smem4[s_idx] += smem4[s_idx + 4u]; }  workgroupBarrier();
  if (lane < 2u)  { smem4[s_idx] += smem4[s_idx + 2u]; }  workgroupBarrier();
  if (lane == 0u && row < p.N) {
    let v = smem4[s_idx] + smem4[s_idx + 1u];
    if (add_res) {
      Y[p.y_off + (m0 + 0u) * p.N + row] += v.x;
      if (m_cnt > 1u) { Y[p.y_off + (m0 + 1u) * p.N + row] += v.y; }
      if (m_cnt > 2u) { Y[p.y_off + (m0 + 2u) * p.N + row] += v.z; }
      if (m_cnt > 3u) { Y[p.y_off + (m0 + 3u) * p.N + row] += v.w; }
    } else {
      Y[p.y_off + (m0 + 0u) * p.N + row] = v.x;
      if (m_cnt > 1u) { Y[p.y_off + (m0 + 1u) * p.N + row] = v.y; }
      if (m_cnt > 2u) { Y[p.y_off + (m0 + 2u) * p.N + row] = v.z; }
      if (m_cnt > 3u) { Y[p.y_off + (m0 + 3u) * p.N + row] = v.w; }
    }
  }
  if (m_cnt > 4u) {
    workgroupBarrier();
    smem4[s_idx] = a1;
    workgroupBarrier();
    if (lane < 16u) { smem4[s_idx] += smem4[s_idx + 16u]; } workgroupBarrier();
    if (lane < 8u)  { smem4[s_idx] += smem4[s_idx + 8u]; }  workgroupBarrier();
    if (lane < 4u)  { smem4[s_idx] += smem4[s_idx + 4u]; }  workgroupBarrier();
    if (lane < 2u)  { smem4[s_idx] += smem4[s_idx + 2u]; }  workgroupBarrier();
    if (lane == 0u && row < p.N) {
      let v = smem4[s_idx] + smem4[s_idx + 1u];
      if (add_res) {
        Y[p.y_off + (m0 + 4u) * p.N + row] += v.x;
        if (m_cnt > 5u) { Y[p.y_off + (m0 + 5u) * p.N + row] += v.y; }
        if (m_cnt > 6u) { Y[p.y_off + (m0 + 6u) * p.N + row] += v.z; }
        if (m_cnt > 7u) { Y[p.y_off + (m0 + 7u) * p.N + row] += v.w; }
      } else {
        Y[p.y_off + (m0 + 4u) * p.N + row] = v.x;
        if (m_cnt > 5u) { Y[p.y_off + (m0 + 5u) * p.N + row] = v.y; }
        if (m_cnt > 6u) { Y[p.y_off + (m0 + 6u) * p.N + row] = v.z; }
        if (m_cnt > 7u) { Y[p.y_off + (m0 + 7u) * p.N + row] = v.w; }
      }
    }
  }
}
`;

// Q6_K MatMul: Y[M, N] = X[M, K] * W[N, K]^T (+ optional residual add via flags bit 1)
// Block size = 210 bytes (256 weights). 4 rows x 32 lanes per workgroup.
const WGSL_Q6K_MM = /* wgsl */ `
struct Params {
  M: u32,
  N: u32,
  K: u32,
  w_byte_off: u32,
  x_off: u32,
  y_off: u32,
  flags: u32, // bit 1: add in-place to Y
  pad1: u32,
};
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> W: array<u32>;
@group(0) @binding(2) var<storage, read> X: array<f32>;
@group(0) @binding(3) var<storage, read_write> Y: array<f32>;

var<workgroup> smem: array<f32, 128>;
var<workgroup> smem4: array<vec4<f32>, 128>;
${WGSL_COMMON_HELPERS}

@compute @workgroup_size(32, 4, 1)
fn main_mv(
  @builtin(workgroup_id) wgid: vec3<u32>,
  @builtin(local_invocation_id) lid: vec3<u32>
) {
  let lane = lid.x;
  let r_loc = lid.y;
  let row = wgid.x * 4u + r_loc;
  let nb = p.K >> 8u;
  let is_off = lane >> 4u;
  var acc: f32 = 0.0;

  if (row < p.N) {
    let row_base = p.w_byte_off + row * nb * 210u;
    for (var b: u32 = 0u; b < nb; b++) {
      let base = row_base + b * 210u;
      let d = read_f16_at(&W, base + 208u);
      for (var half_i: u32 = 0u; half_i < 2u; half_i++) {
        let ql_off = base + half_i * 64u;
        let qh_off = base + 128u + half_i * 32u;
        let sc_off = base + 192u + half_i * 8u + is_off;
        let ql0 = read_u8(&W, ql_off + lane);
        let ql1 = read_u8(&W, ql_off + lane + 32u);
        let qh0 = read_u8(&W, qh_off + lane);
        let q1 = f32(i32((ql0 & 15u) | (((qh0 >> 0u) & 3u) << 4u)) - 32);
        let q2 = f32(i32((ql1 & 15u) | (((qh0 >> 2u) & 3u) << 4u)) - 32);
        let q3 = f32(i32((ql0 >> 4u) | (((qh0 >> 4u) & 3u) << 4u)) - 32);
        let q4 = f32(i32((ql1 >> 4u) | (((qh0 >> 6u) & 3u) << 4u)) - 32);
        let s0 = d * read_i8(&W, sc_off + 0u);
        let s2 = d * read_i8(&W, sc_off + 2u);
        let s4 = d * read_i8(&W, sc_off + 4u);
        let s6 = d * read_i8(&W, sc_off + 6u);
        let kb = p.x_off + b * 256u + half_i * 128u + lane;
        acc += (s0 * q1) * X[kb] + (s2 * q2) * X[kb + 32u] + (s4 * q3) * X[kb + 64u] + (s6 * q4) * X[kb + 96u];
      }
    }
  }
  let s_idx = r_loc * 32u + lane;
  smem[s_idx] = acc;
  workgroupBarrier();
  if (lane < 16u) { smem[s_idx] += smem[s_idx + 16u]; } workgroupBarrier();
  if (lane < 8u)  { smem[s_idx] += smem[s_idx + 8u]; }  workgroupBarrier();
  if (lane < 4u)  { smem[s_idx] += smem[s_idx + 4u]; }  workgroupBarrier();
  if (lane < 2u)  { smem[s_idx] += smem[s_idx + 2u]; }  workgroupBarrier();
  if (lane == 0u && row < p.N) {
    let val = smem[s_idx] + smem[s_idx + 1u];
    if ((p.flags & 2u) != 0u) { Y[p.y_off + row] += val; } else { Y[p.y_off + row] = val; }
  }
}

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
  let nb = p.K >> 8u;
  let is_off = lane >> 4u;

  var a0 = vec4<f32>(0.0);
  var a1 = vec4<f32>(0.0);

  if (row < p.N) {
    let row_base = p.w_byte_off + row * nb * 210u;
    for (var b: u32 = 0u; b < nb; b++) {
      let base = row_base + b * 210u;
      let d = read_f16_at(&W, base + 208u);
      for (var half_i: u32 = 0u; half_i < 2u; half_i++) {
        let ql_off = base + half_i * 64u;
        let qh_off = base + 128u + half_i * 32u;
        let sc_off = base + 192u + half_i * 8u + is_off;
        let ql0 = read_u8(&W, ql_off + lane);
        let ql1 = read_u8(&W, ql_off + lane + 32u);
        let qh0 = read_u8(&W, qh_off + lane);
        let w1 = d * read_i8(&W, sc_off + 0u) * f32(i32((ql0 & 15u) | (((qh0 >> 0u) & 3u) << 4u)) - 32);
        let w2 = d * read_i8(&W, sc_off + 2u) * f32(i32((ql1 & 15u) | (((qh0 >> 2u) & 3u) << 4u)) - 32);
        let w3 = d * read_i8(&W, sc_off + 4u) * f32(i32((ql0 >> 4u) | (((qh0 >> 4u) & 3u) << 4u)) - 32);
        let w4 = d * read_i8(&W, sc_off + 6u) * f32(i32((ql1 >> 4u) | (((qh0 >> 6u) & 3u) << 4u)) - 32);

        var kb = p.x_off + m0 * p.K + b * 256u + half_i * 128u + lane;
        a0.x += w1 * X[kb] + w2 * X[kb + 32u] + w3 * X[kb + 64u] + w4 * X[kb + 96u];
        if (m_cnt > 1u) { kb += p.K; a0.y += w1 * X[kb] + w2 * X[kb + 32u] + w3 * X[kb + 64u] + w4 * X[kb + 96u]; }
        if (m_cnt > 2u) { kb += p.K; a0.z += w1 * X[kb] + w2 * X[kb + 32u] + w3 * X[kb + 64u] + w4 * X[kb + 96u]; }
        if (m_cnt > 3u) { kb += p.K; a0.w += w1 * X[kb] + w2 * X[kb + 32u] + w3 * X[kb + 64u] + w4 * X[kb + 96u]; }
        if (m_cnt > 4u) { kb += p.K; a1.x += w1 * X[kb] + w2 * X[kb + 32u] + w3 * X[kb + 64u] + w4 * X[kb + 96u]; }
        if (m_cnt > 5u) { kb += p.K; a1.y += w1 * X[kb] + w2 * X[kb + 32u] + w3 * X[kb + 64u] + w4 * X[kb + 96u]; }
        if (m_cnt > 6u) { kb += p.K; a1.z += w1 * X[kb] + w2 * X[kb + 32u] + w3 * X[kb + 64u] + w4 * X[kb + 96u]; }
        if (m_cnt > 7u) { kb += p.K; a1.w += w1 * X[kb] + w2 * X[kb + 32u] + w3 * X[kb + 64u] + w4 * X[kb + 96u]; }
      }
    }
  }
  let s_idx = r_loc * 32u + lane;
  let add_res = (p.flags & 2u) != 0u;
  smem4[s_idx] = a0;
  workgroupBarrier();
  if (lane < 16u) { smem4[s_idx] += smem4[s_idx + 16u]; } workgroupBarrier();
  if (lane < 8u)  { smem4[s_idx] += smem4[s_idx + 8u]; }  workgroupBarrier();
  if (lane < 4u)  { smem4[s_idx] += smem4[s_idx + 4u]; }  workgroupBarrier();
  if (lane < 2u)  { smem4[s_idx] += smem4[s_idx + 2u]; }  workgroupBarrier();
  if (lane == 0u && row < p.N) {
    let v = smem4[s_idx] + smem4[s_idx + 1u];
    if (add_res) {
      Y[p.y_off + (m0 + 0u) * p.N + row] += v.x;
      if (m_cnt > 1u) { Y[p.y_off + (m0 + 1u) * p.N + row] += v.y; }
      if (m_cnt > 2u) { Y[p.y_off + (m0 + 2u) * p.N + row] += v.z; }
      if (m_cnt > 3u) { Y[p.y_off + (m0 + 3u) * p.N + row] += v.w; }
    } else {
      Y[p.y_off + (m0 + 0u) * p.N + row] = v.x;
      if (m_cnt > 1u) { Y[p.y_off + (m0 + 1u) * p.N + row] = v.y; }
      if (m_cnt > 2u) { Y[p.y_off + (m0 + 2u) * p.N + row] = v.z; }
      if (m_cnt > 3u) { Y[p.y_off + (m0 + 3u) * p.N + row] = v.w; }
    }
  }
  if (m_cnt > 4u) {
    workgroupBarrier();
    smem4[s_idx] = a1;
    workgroupBarrier();
    if (lane < 16u) { smem4[s_idx] += smem4[s_idx + 16u]; } workgroupBarrier();
    if (lane < 8u)  { smem4[s_idx] += smem4[s_idx + 8u]; }  workgroupBarrier();
    if (lane < 4u)  { smem4[s_idx] += smem4[s_idx + 4u]; }  workgroupBarrier();
    if (lane < 2u)  { smem4[s_idx] += smem4[s_idx + 2u]; }  workgroupBarrier();
    if (lane == 0u && row < p.N) {
      let v = smem4[s_idx] + smem4[s_idx + 1u];
      if (add_res) {
        Y[p.y_off + (m0 + 4u) * p.N + row] += v.x;
        if (m_cnt > 5u) { Y[p.y_off + (m0 + 5u) * p.N + row] += v.y; }
        if (m_cnt > 6u) { Y[p.y_off + (m0 + 6u) * p.N + row] += v.z; }
        if (m_cnt > 7u) { Y[p.y_off + (m0 + 7u) * p.N + row] += v.w; }
      } else {
        Y[p.y_off + (m0 + 4u) * p.N + row] = v.x;
        if (m_cnt > 5u) { Y[p.y_off + (m0 + 5u) * p.N + row] = v.y; }
        if (m_cnt > 6u) { Y[p.y_off + (m0 + 6u) * p.N + row] = v.z; }
        if (m_cnt > 7u) { Y[p.y_off + (m0 + 7u) * p.N + row] = v.w; }
      }
    }
  }
}
`;

// Embedding lookup directly from Q4_K or Q6_K token_embd.weight
const WGSL_EMBED = /* wgsl */ `
struct Params {
  M: u32,
  D: u32,
  w_byte_off: u32,
  qtype: u32, // 12 = Q4_K, 14 = Q6_K
};
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> W: array<u32>;
@group(0) @binding(2) var<storage, read> tok_ids: array<u32>;
@group(0) @binding(3) var<storage, read_write> Y: array<f32>;

${WGSL_COMMON_HELPERS}

@compute @workgroup_size(32, 1, 1)
fn main(
  @builtin(workgroup_id) wgid: vec3<u32>,
  @builtin(local_invocation_id) lid: vec3<u32>
) {
  let m = wgid.x;
  let lane = lid.x;
  if (m >= p.M) { return; }
  let tok = tok_ids[m];
  let nb = p.D >> 8u;
  let y_base = m * p.D;

  if (p.qtype == 12u) {
    let chunk = lane >> 3u;
    let sub = (lane & 7u) * 4u;
    let row_u32 = (p.w_byte_off >> 2u) + tok * nb * 36u;
    for (var b: u32 = 0u; b < nb; b++) {
      let bo = row_u32 + b * 36u;
      let dm = unpack2x16float(W[bo]);
      let s0 = W[bo + 1u]; let s1 = W[bo + 2u]; let s2 = W[bo + 3u];
      var sc1: u32; var m1: u32; var sc2: u32; var m2: u32;
      if (chunk < 2u) {
        let j1 = chunk * 2u; let j2 = j1 + 1u;
        sc1 = (s0 >> (j1 * 8u)) & 63u; m1 = (s1 >> (j1 * 8u)) & 63u;
        sc2 = (s0 >> (j2 * 8u)) & 63u; m2 = (s1 >> (j2 * 8u)) & 63u;
      } else {
        let k1 = (chunk - 2u) * 2u; let k2 = k1 + 1u;
        let b1 = (s2 >> (k1 * 8u)) & 0xFFu; let b2 = (s2 >> (k2 * 8u)) & 0xFFu;
        sc1 = (b1 & 0xFu) | (((s0 >> (k1 * 8u + 6u)) & 3u) << 4u);
        m1  = (b1 >> 4u)  | (((s1 >> (k1 * 8u + 6u)) & 3u) << 4u);
        sc2 = (b2 & 0xFu) | (((s0 >> (k2 * 8u + 6u)) & 3u) << 4u);
        m2  = (b2 >> 4u)  | (((s1 >> (k2 * 8u + 6u)) & 3u) << 4u);
      }
      let d1 = dm.x * f32(sc1); let mn1 = dm.y * f32(m1);
      let d2 = dm.x * f32(sc2); let mn2 = dm.y * f32(m2);
      let q = W[bo + 4u + lane];
      let k0 = y_base + b * 256u + chunk * 64u + sub;
      Y[k0 + 0u]  = d1 * f32(q & 15u) - mn1;
      Y[k0 + 1u]  = d1 * f32((q >> 8u) & 15u) - mn1;
      Y[k0 + 2u]  = d1 * f32((q >> 16u) & 15u) - mn1;
      Y[k0 + 3u]  = d1 * f32((q >> 24u) & 15u) - mn1;
      Y[k0 + 32u] = d2 * f32((q >> 4u) & 15u) - mn2;
      Y[k0 + 33u] = d2 * f32((q >> 12u) & 15u) - mn2;
      Y[k0 + 34u] = d2 * f32((q >> 20u) & 15u) - mn2;
      Y[k0 + 35u] = d2 * f32((q >> 28u) & 15u) - mn2;
    }
  } else {
    // Q6_K
    let is_off = lane >> 4u;
    let row_base = p.w_byte_off + tok * nb * 210u;
    for (var b: u32 = 0u; b < nb; b++) {
      let base = row_base + b * 210u;
      let d = read_f16_at(&W, base + 208u);
      for (var half_i: u32 = 0u; half_i < 2u; half_i++) {
        let ql_off = base + half_i * 64u;
        let qh_off = base + 128u + half_i * 32u;
        let sc_off = base + 192u + half_i * 8u + is_off;
        let ql0 = read_u8(&W, ql_off + lane);
        let ql1 = read_u8(&W, ql_off + lane + 32u);
        let qh0 = read_u8(&W, qh_off + lane);
        let q1 = f32(i32((ql0 & 15u) | (((qh0 >> 0u) & 3u) << 4u)) - 32);
        let q2 = f32(i32((ql1 & 15u) | (((qh0 >> 2u) & 3u) << 4u)) - 32);
        let q3 = f32(i32((ql0 >> 4u) | (((qh0 >> 4u) & 3u) << 4u)) - 32);
        let q4 = f32(i32((ql1 >> 4u) | (((qh0 >> 6u) & 3u) << 4u)) - 32);
        let kb = y_base + b * 256u + half_i * 128u + lane;
        Y[kb + 0u]  = d * read_i8(&W, sc_off + 0u) * q1;
        Y[kb + 32u] = d * read_i8(&W, sc_off + 2u) * q2;
        Y[kb + 64u] = d * read_i8(&W, sc_off + 4u) * q3;
        Y[kb + 96u] = d * read_i8(&W, sc_off + 6u) * q4;
      }
    }
  }
}
`;

// RMSNorm: Y[m, d] = X[m, d] * rsqrt(mean(X^2) + eps) * W_f32[d]
const WGSL_RMSNORM = /* wgsl */ `
struct Params {
  M: u32,
  D: u32,
  w_f32_off: u32,
  x_off: u32,
  y_off: u32,
  eps: f32,
  pad0: u32,
  pad1: u32,
};
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> W: array<f32>;
@group(0) @binding(2) var<storage, read> X: array<f32>;
@group(0) @binding(3) var<storage, read_write> Y: array<f32>;

var<workgroup> smem: array<f32, 64>;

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
    Y[yb + i] = X[xb + i] * inv * W[p.w_f32_off + i];
  }
}
`;

// Fused QK-RMSNorm + NEOX RoPE + write K,V to FP16 KV cache (stored as packed u32 half2).
const WGSL_QK_ROPE_KV = /* wgsl */ `
struct Params {
  M: u32,
  pos0: u32,
  n_heads: u32,
  n_kv_heads: u32,
  head_dim: u32,
  q_norm_off: u32,
  k_norm_off: u32,
  kv_layer_off2: u32, // in vec2<f16> (u32) units per cache (K or V)
  max_seq: u32,
  eps: f32,
  rope_theta: f32,
  pad0: u32,
};
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> W: array<f32>;
@group(0) @binding(2) var<storage, read_write> Q: array<f32>;
@group(0) @binding(3) var<storage, read> K_in: array<f32>;
@group(0) @binding(4) var<storage, read> V_in: array<f32>;
@group(0) @binding(5) var<storage, read_write> K_cache: array<u32>;
@group(0) @binding(6) var<storage, read_write> V_cache: array<u32>;

var<workgroup> smem: array<f32, 64>;

@compute @workgroup_size(64, 1, 1)
fn main(
  @builtin(workgroup_id) wgid: vec3<u32>,
  @builtin(local_invocation_id) lid: vec3<u32>
) {
  let tid = lid.x;
  let m = wgid.y;
  let total_heads = p.n_heads + p.n_kv_heads;
  let h_idx = wgid.x;
  if (m >= p.M || h_idx >= total_heads) { return; }

  let hd = p.head_dim;
  let half_d = hd >> 1u;
  let pos = f32(p.pos0 + m);
  let is_q = h_idx < p.n_heads;

  if (is_q) {
    let q_base = (m * p.n_heads + h_idx) * hd;
    var ssq: f32 = 0.0;
    for (var i: u32 = tid; i < hd; i += 64u) {
      let v = Q[q_base + i];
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
    // Apply norm + NEOX RoPE in pairs (i, i + half_d)
    if (tid < half_d) {
      let x0 = Q[q_base + tid] * inv * W[p.q_norm_off + tid];
      let x1 = Q[q_base + tid + half_d] * inv * W[p.q_norm_off + tid + half_d];
      let angle = pos * pow(p.rope_theta, -f32(tid * 2u) / f32(hd));
      let c = cos(angle);
      let s = sin(angle);
      Q[q_base + tid] = x0 * c - x1 * s;
      Q[q_base + tid + half_d] = x0 * s + x1 * c;
    }
  } else {
    let kvh = h_idx - p.n_heads;
    let kv_in_base = (m * p.n_kv_heads + kvh) * hd;
    var ssq: f32 = 0.0;
    for (var i: u32 = tid; i < hd; i += 64u) {
      let v = K_in[kv_in_base + i];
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

    // Cache layout: [layer, kvh, pos, hd/2] in packed f16x2 (u32)
    let dst_base2 = p.kv_layer_off2 + (kvh * p.max_seq + (p.pos0 + m)) * half_d;
    // Compute rotated K in smem (reuse smem or pair up!) — Wait: head_dim <= 128, so half_d <= 64!
    // Each tid < half_d computes BOTH k_rot[tid] and k_rot[tid + half_d]; write via workgroup array!
    var k0: f32 = 0.0;
    var k1: f32 = 0.0;
    if (tid < half_d) {
      let x0 = K_in[kv_in_base + tid] * inv * W[p.k_norm_off + tid];
      let x1 = K_in[kv_in_base + tid + half_d] * inv * W[p.k_norm_off + tid + half_d];
      let angle = pos * pow(p.rope_theta, -f32(tid * 2u) / f32(hd));
      let c = cos(angle);
      let s = sin(angle);
      k0 = x0 * c - x1 * s;
      k1 = x0 * s + x1 * c;
    }
    // Pack K as (k[2j], k[2j+1]) -> need adjacent values. Store k0 in smem[0..half_d-1], then write first half, then k1!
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
    // Pack V straight from V_in
    if (tid < half_d) {
      let v0 = V_in[kv_in_base + tid * 2u];
      let v1 = V_in[kv_in_base + tid * 2u + 1u];
      V_cache[dst_base2 + tid] = pack2x16float(vec2<f32>(v0, v1));
    }
  }
}
`;

// Causal GQA Attention reading FP16 KV cache (packed u32).
// 1 workgroup of 64 threads per (q_head, m). Supports head_dim <= 128 and any context length:
// keys are scored in tiles of 1024 with an online softmax. A context of one tile computes exactly
// what a plain softmax does (weights normalised before the V sum).
const WGSL_GQA_ATTN = /* wgsl */ `
struct Params {
  M: u32,
  pos0: u32,
  n_heads: u32,
  n_kv_heads: u32,
  head_dim: u32,
  kv_layer_off2: u32,
  max_seq: u32,
  scale: f32,
};
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> Q: array<f32>;
@group(0) @binding(2) var<storage, read> K_cache: array<u32>;
@group(0) @binding(3) var<storage, read> V_cache: array<u32>;
@group(0) @binding(4) var<storage, read_write> Out: array<f32>;

var<workgroup> scores: array<f32, 1024>;
var<workgroup> q_shared: array<f32, 128>;
var<workgroup> red: array<f32, 64>;

@compute @workgroup_size(64, 1, 1)
fn main(
  @builtin(workgroup_id) wgid: vec3<u32>,
  @builtin(local_invocation_id) lid: vec3<u32>
) {
  let tid = lid.x;
  let qh = wgid.x;
  let m = wgid.y;
  if (m >= p.M || qh >= p.n_heads) { return; }

  let hd = p.head_dim;
  let half_d = hd >> 1u;
  let gqa = p.n_heads / p.n_kv_heads;
  let kvh = qh / gqa;
  let seq_len = p.pos0 + m + 1u;
  let q_base = (m * p.n_heads + qh) * hd;

  for (var i: u32 = tid; i < hd; i += 64u) {
    q_shared[i] = Q[q_base + i] * p.scale;
  }
  workgroupBarrier();

  let kv_head_base2 = p.kv_layer_off2 + kvh * p.max_seq * half_d;
  let single_tile = seq_len <= 1024u;

  var run_max: f32 = -1e30;
  var run_sum: f32 = 0.0;
  var acc0: f32 = 0.0;
  var acc1: f32 = 0.0;
  for (var t0: u32 = 0u; t0 < seq_len; t0 += 1024u) {
    let n = min(1024u, seq_len - t0);

    // 1. Q . K^T for this tile
    var local_max: f32 = -1e30;
    for (var t: u32 = tid; t < n; t += 64u) {
      let kb2 = kv_head_base2 + (t0 + t) * half_d;
      var dot_v: f32 = 0.0;
      for (var j: u32 = 0u; j < half_d; j++) {
        let kv = unpack2x16float(K_cache[kb2 + j]);
        dot_v += q_shared[j * 2u] * kv.x + q_shared[j * 2u + 1u] * kv.y;
      }
      scores[t] = dot_v;
      local_max = max(local_max, dot_v);
    }
    red[tid] = local_max;
    workgroupBarrier();
    if (tid < 32u) { red[tid] = max(red[tid], red[tid + 32u]); } workgroupBarrier();
    if (tid < 16u) { red[tid] = max(red[tid], red[tid + 16u]); } workgroupBarrier();
    if (tid < 8u)  { red[tid] = max(red[tid], red[tid + 8u]); }  workgroupBarrier();
    if (tid < 4u)  { red[tid] = max(red[tid], red[tid + 4u]); }  workgroupBarrier();
    if (tid < 2u)  { red[tid] = max(red[tid], red[tid + 2u]); }  workgroupBarrier();
    let new_max = max(run_max, max(red[0], red[1]));
    workgroupBarrier();

    // 2. Softmax numerators, rescaling what earlier tiles summed
    var local_sum: f32 = 0.0;
    for (var t: u32 = tid; t < n; t += 64u) {
      let e = exp(scores[t] - new_max);
      scores[t] = e;
      local_sum += e;
    }
    red[tid] = local_sum;
    workgroupBarrier();
    if (tid < 32u) { red[tid] += red[tid + 32u]; } workgroupBarrier();
    if (tid < 16u) { red[tid] += red[tid + 16u]; } workgroupBarrier();
    if (tid < 8u)  { red[tid] += red[tid + 8u]; }  workgroupBarrier();
    if (tid < 4u)  { red[tid] += red[tid + 4u]; }  workgroupBarrier();
    if (tid < 2u)  { red[tid] += red[tid + 2u]; }  workgroupBarrier();
    let tile_sum = red[0] + red[1];
    let corr = exp(run_max - new_max);
    run_sum = run_sum * corr + tile_sum;
    run_max = new_max;
    let w_scale = select(1.0, 1.0 / tile_sum, single_tile);

    // 3. Weighted sum of V (tid handles pair j = tid * 2, tid * 2 + 1)
    if (tid < half_d) {
      acc0 *= corr;
      acc1 *= corr;
      for (var t: u32 = 0u; t < n; t++) {
        let w = scores[t] * w_scale;
        let vv = unpack2x16float(V_cache[kv_head_base2 + (t0 + t) * half_d + tid]);
        acc0 += w * vv.x;
        acc1 += w * vv.y;
      }
    }
    workgroupBarrier();
  }
  if (tid < half_d) {
    let inv = select(1.0 / run_sum, 1.0, single_tile);
    Out[q_base + tid * 2u] = acc0 * inv;
    Out[q_base + tid * 2u + 1u] = acc1 * inv;
  }
}
`;

// LFM2 ShortConv: fused (bcx -> write bx history -> causal conv1d(L=3) -> * c -> Y)
// History stored as [layer, max_seq, D] in FP32 (tiny: 10*512*1024*4 = 20 MB, exact precision).
const WGSL_LFM_SHORTCONV = /* wgsl */ `
struct Params {
  M: u32,
  pos0: u32,
  D: u32,
  conv_w_f32_off: u32,
  hist_layer_off: u32,
  max_seq: u32,
  pad0: u32,
  pad1: u32,
};
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> W: array<f32>;
@group(0) @binding(2) var<storage, read> BCX: array<f32>;
@group(0) @binding(3) var<storage, read_write> Hist: array<f32>;
@group(0) @binding(4) var<storage, read_write> Y: array<f32>;

@compute @workgroup_size(128, 1, 1)
fn main(@builtin(global_invocation_id) gid: vec3<u32>) {
  let d = gid.x;
  if (d >= p.D) { return; }
  let w0 = W[p.conv_w_f32_off + d * 3u + 0u];
  let w1 = W[p.conv_w_f32_off + d * 3u + 1u];
  let w2 = W[p.conv_w_f32_off + d * 3u + 2u];
  let hb = p.hist_layer_off;

  // Read previous 2 bx states for this channel
  var prev2: f32 = 0.0;
  var prev1: f32 = 0.0;
  if (p.pos0 >= 2u) { prev2 = Hist[hb + (p.pos0 - 2u) * p.D + d]; }
  if (p.pos0 >= 1u) { prev1 = Hist[hb + (p.pos0 - 1u) * p.D + d]; }

  for (var m: u32 = 0u; m < p.M; m++) {
    let base = m * 3u * p.D;
    let b = BCX[base + d];
    let c = BCX[base + p.D + d];
    let x = BCX[base + 2u * p.D + d];
    let cur = b * x;
    Hist[hb + (p.pos0 + m) * p.D + d] = cur;
    let conv_out = w0 * prev2 + w1 * prev1 + w2 * cur;
    Y[m * p.D + d] = c * conv_out;
    prev2 = prev1;
    prev1 = cur;
  }
}
`;

// Elementwise SwiGLU + Residual Add
const WGSL_ELEMWISE = /* wgsl */ `
struct Params {
  count: u32,
  pad0: u32,
  pad1: u32,
  pad2: u32,
};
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

@compute @workgroup_size(256, 1, 1)
fn add_inplace(@builtin(global_invocation_id) gid: vec3<u32>) {
  let i = gid.x;
  if (i >= p.count) { return; }
  A[i] = A[i] + B[i];
}
`;

// Two-stage GPU argmax across [M, V] -> M u32 token IDs (zero large readbacks!)
const WGSL_ARGMAX = /* wgsl */ `
struct Params {
  M: u32,
  V: u32,
  pad0: u32,
  pad1: u32,
};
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
  var best_v: f32 = -1e30;
  var best_i: u32 = 0u;
  for (var i: u32 = tid; i < p.V; i += 256u) {
    let v = Logits[base + i];
    if (v > best_v) {
      best_v = v;
      best_i = i;
    }
  }
  s_val[tid] = best_v;
  s_idx[tid] = best_i;
  workgroupBarrier();
  for (var stride: u32 = 128u; stride > 0u; stride >>= 1u) {
    if (tid < stride) {
      if (s_val[tid + stride] > s_val[tid]) {
        s_val[tid] = s_val[tid + stride];
        s_idx[tid] = s_idx[tid + stride];
      }
    }
    workgroupBarrier();
  }
  if (tid == 0u) {
    OutIds[m] = s_idx[0];
  }
}
`;

// ============================================================================
// CleanupDrafter: TalkMateCore's CleanupDrafter (CleanupDrafter.swift), token for token, so the
// page drafts exactly what native TalkMate drafts. Greedy verification keeps only what the model
// would have written one token at a time, so drafts change speed, never the text.
// ============================================================================
const LONGEST_MATCH = 3;
class CleanupDrafter {
  constructor(sourceTokens, promptTokens) {
    this.source = sourceTokens;
    this.recent = promptTokens.slice(-LONGEST_MATCH);
    this.started = false;
    this.cursor = 0;
    this.proposedAt = 0;
  }
  observe(tok) {
    this.recent.push(tok);
    this.started = true;
  }
  get last() {
    return this.recent[this.recent.length - 1];
  }
  propose(limit) {
    if (limit <= 0) return [];
    let start = this.continuation();
    if (start === null) start = this.started ? null : 0;
    if (start === null) return [];
    this.proposedAt = start;
    return this.source.slice(start, Math.min(start + limit, this.source.length));
  }
  accepted(count) {
    if (count > 0) this.cursor = this.proposedAt + count;
  }
  // Where the source continues the longest matching suffix of `recent`.
  continuation() {
    const src = this.source;
    const rec = this.recent;
    for (let len = Math.min(LONGEST_MATCH, rec.length); len >= 1; len--) {
      if (src.length < len) continue;
      let bestEnd = -1;
      let bestBack = 2;
      let bestDist = Infinity;
      for (let start = 0; start <= src.length - len; start++) {
        let ok = true;
        for (let k = 0; k < len; k++) {
          if (src[start + k] !== rec[rec.length - len + k]) { ok = false; break; }
        }
        if (!ok) continue;
        const end = start + len;
        if (end >= src.length) continue;
        const back = end < this.cursor ? 1 : 0;
        const dist = Math.abs(end - this.cursor);
        if (back < bestBack || (back === bestBack && dist < bestDist)) {
          bestBack = back; bestDist = dist; bestEnd = end;
        }
      }
      if (bestEnd >= 0) return bestEnd;
    }
    return null;
  }
}

// How a cleanup turn ended, as the native cleaner reports it (CleanupCompletion):
//   "stop"    the model ended its turn (end-of-generation token or the <|im_end|> marker): `text` is complete.
//   "length"  more than `replyLimit` tokens without a stop (native `.ranOn`): `text` is cut off.
//   "context" the prompt or the reply reached maxContext tokens (native `.contextLimit`): `text` is cut off.
export const FINISH = Object.freeze({ STOP: "stop", LENGTH: "length", CONTEXT: "context" });

// The end marker of a ChatML turn, for callers that pass none; TalkMate passes the one core gives.
const TURN_END_MARKER = "<|im_end|>";
const CONTEXT_STEP = 256; // KV cache grows in steps of this many tokens, as the native cleaner's does.
const MAX_LOGIT_ROWS = 16; // logits are computed for at most this many tokens per pass.
// Tokens drafted per pass, as native TextCleaner fills a decode batch to `draftBatch` (9) with
// the model's latest choice and 8 drafted tokens.
export const DRAFT_TOKENS = 8;

const commonPrefixLength = (a, b) => {
  const n = Math.min(a.length, b.length);
  let i = 0;
  while (i < n && a[i] === b[i]) i++;
  return i;
};

export class WebGPULLM {
  constructor(device) {
    this.device = device;
    this.queue = new GPUCallQueue(device, "Cleanup engine");
    this.buffers = new GPUBufferSet(device);
    const built = withErrorScopes(device, "Cleanup engine shaders", () => this._buildPipelines(device));
    this.pipelines = built.result;
    this.pipelineErrors = built.errors;
    this.pipelineErrors.catch(() => {});
    this.uniforms = new UniformArena(device, 1024, 256, this.buffers);
    this.loaded = false;
  }

  _buildPipelines(device) {
    const bglMat = device.createBindGroupLayout({
      entries: [
        { binding: 0, visibility: GPUShaderStage.COMPUTE, buffer: { type: "uniform", hasDynamicOffset: true } },
        { binding: 1, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
        { binding: 2, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
        { binding: 3, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
      ],
    });
    const bglRope = device.createBindGroupLayout({
      entries: [
        { binding: 0, visibility: GPUShaderStage.COMPUTE, buffer: { type: "uniform", hasDynamicOffset: true } },
        { binding: 1, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
        { binding: 2, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
        { binding: 3, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
        { binding: 4, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
        { binding: 5, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
        { binding: 6, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
      ],
    });
    const bglAttn = device.createBindGroupLayout({
      entries: [
        { binding: 0, visibility: GPUShaderStage.COMPUTE, buffer: { type: "uniform", hasDynamicOffset: true } },
        { binding: 1, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
        { binding: 2, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
        { binding: 3, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
        { binding: 4, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
      ],
    });
    const bglConv = device.createBindGroupLayout({
      entries: [
        { binding: 0, visibility: GPUShaderStage.COMPUTE, buffer: { type: "uniform", hasDynamicOffset: true } },
        { binding: 1, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
        { binding: 2, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
        { binding: 3, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
        { binding: 4, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
      ],
    });
    const bglElem = device.createBindGroupLayout({
      entries: [
        { binding: 0, visibility: GPUShaderStage.COMPUTE, buffer: { type: "uniform", hasDynamicOffset: true } },
        { binding: 1, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
        { binding: 2, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
      ],
    });
    const bglArgmax = device.createBindGroupLayout({
      entries: [
        { binding: 0, visibility: GPUShaderStage.COMPUTE, buffer: { type: "uniform", hasDynamicOffset: true } },
        { binding: 1, visibility: GPUShaderStage.COMPUTE, buffer: { type: "read-only-storage" } },
        { binding: 2, visibility: GPUShaderStage.COMPUTE, buffer: { type: "storage" } },
      ],
    });

    const mQ4K = device.createShaderModule({ code: WGSL_Q4K_MM });
    const mQ6K = device.createShaderModule({ code: WGSL_Q6K_MM });
    const mElem = device.createShaderModule({ code: WGSL_ELEMWISE });
    const plMat = device.createPipelineLayout({ bindGroupLayouts: [bglMat] });
    const plElem = device.createPipelineLayout({ bindGroupLayouts: [bglElem] });

    return {
      bglMat, bglRope, bglAttn, bglConv, bglElem, bglArgmax,
      q4k_mv: device.createComputePipeline({ layout: plMat, compute: { module: mQ4K, entryPoint: "main_mv" } }),
      q4k_mm8: device.createComputePipeline({ layout: plMat, compute: { module: mQ4K, entryPoint: "main_mm8" } }),
      q6k_mv: device.createComputePipeline({ layout: plMat, compute: { module: mQ6K, entryPoint: "main_mv" } }),
      q6k_mm8: device.createComputePipeline({ layout: plMat, compute: { module: mQ6K, entryPoint: "main_mm8" } }),
      embed: makeComputePipeline(device, WGSL_EMBED, "main", bglMat),
      rmsnorm: makeComputePipeline(device, WGSL_RMSNORM, "main", bglMat),
      qk_rope_kv: makeComputePipeline(device, WGSL_QK_ROPE_KV, "main", bglRope),
      gqa_attn: makeComputePipeline(device, WGSL_GQA_ATTN, "main", bglAttn),
      lfm_shortconv: makeComputePipeline(device, WGSL_LFM_SHORTCONV, "main", bglConv),
      swiglu: device.createComputePipeline({ layout: plElem, compute: { module: mElem, entryPoint: "swiglu" } }),
      add_inplace: device.createComputePipeline({ layout: plElem, compute: { module: mElem, entryPoint: "add_inplace" } }),
      argmax: makeComputePipeline(device, WGSL_ARGMAX, "main", bglArgmax),
    };
  }

  // Loads a GGUF. `maxBatch` is the most tokens one GPU pass evaluates (longer prompts are
  // evaluated in several); `initialContext` is the KV cache allocated up front, which grows in
  // 256-token steps up to `maxContext` (also capped by the model's trained context and by the
  // device's buffer limits).
  load(url, { initialContext = 512, maxContext = 4096, maxBatch = 256, chunkBytes = 4 * 1024 * 1024 } = {}) {
    return this.queue.run(() => this._load(url, { initialContext, maxContext, maxBatch, chunkBytes }));
  }

  async _load(url, { initialContext, maxContext, maxBatch, chunkBytes }) {
    if (this.loaded) throw new Error("Cleanup engine is already loaded; make a new one for another model");
    await this.pipelineErrors;
    const t0 = performance.now();
    const hdr = await parseGGUFHeader(url);
    const meta = hdr.meta;
    const arch = meta["general.architecture"];
    if (arch !== "lfm2" && arch !== "qwen3") throw new Error("Unsupported GGUF arch: " + arch);

    const pfx = arch;
    const needMeta = (key) => {
      const v = meta[`${pfx}.${key}`];
      if (v === undefined) throw new Error(`GGUF ${url} has no ${pfx}.${key}`);
      return v;
    };
    const nLayers = needMeta("block_count");
    const D = needMeta("embedding_length");
    const nFF = needMeta("feed_forward_length");
    const nHeads = needMeta("attention.head_count");
    const kvArr = needMeta("attention.head_count_kv");
    const headDim = meta[`${pfx}.attention.key_length`] || (D / nHeads);
    const rmsEps = needMeta("attention.layer_norm_rms_epsilon");
    const ropeTheta = meta[`${pfx}.rope.freq_base`] || 1000000.0;
    const trainContext = needMeta("context_length");
    if (headDim > 128 || headDim % 4 !== 0) throw new Error(`Unsupported head_dim ${headDim} (at most 128, a multiple of 4)`);

    const typeName = (t) => Object.keys(GGML_TYPE).find((k) => GGML_TYPE[k] === t) ?? `type ${t}`;
    const need = (name) => {
      const t = hdr.tensors.get(name);
      if (!t) throw new Error(`GGUF ${url} has no tensor "${name}"`);
      return t;
    };
    // A weight the matmul shaders read: Q4_K or Q6_K, shaped [K, N] (GGUF lists ne0 first).
    const matrix = (t, K, N) => {
      if (t.type !== GGML_TYPE.Q4_K && t.type !== GGML_TYPE.Q6_K) {
        throw new Error(`Tensor "${t.name}" is ${typeName(t.type)}; the cleanup engine runs only Q4_K and Q6_K weights`);
      }
      if (t.dims[0] !== K || t.dims[1] !== N || K % 256 !== 0) {
        throw new Error(`Tensor "${t.name}" has shape [${t.dims}]; expected [${K}, ${N}] with ${K} a multiple of 256`);
      }
      return t;
    };
    const vector = (t, n) => {
      if (t.type !== GGML_TYPE.F32) throw new Error(`Tensor "${t.name}" is ${typeName(t.type)}; expected F32`);
      if (t.nelems !== n) throw new Error(`Tensor "${t.name}" has ${t.nelems} values; expected ${n}`);
      return t;
    };

    const tokEmbd = need("token_embd.weight");
    const vocab = tokEmbd.dims[1];
    matrix(tokEmbd, D, vocab);

    this.tokenizer = new GGUFBPETokenizer(meta);
    if (this.tokenizer.tokens.length !== vocab) throw new Error(`Tokenizer has ${this.tokenizer.tokens.length} tokens; the embedding has ${vocab}`);

    // Map and check every layer before allocating anything.
    this.layers = [];
    let nAttnLayers = 0;
    let nConvLayers = 0;
    let nKVHeadsUniform = 0;
    for (let i = 0; i < nLayers; i++) {
      const kvh = Array.isArray(kvArr) ? kvArr[i] : kvArr;
      const isConv = arch === "lfm2" && kvh === 0;
      const layer = {
        index: i,
        isConv,
        nKVHeads: kvh,
        attn_norm: vector(need(`blk.${i}.attn_norm.weight`), D),
        ffn_norm: vector(need(`blk.${i}.ffn_norm.weight`), D),
        ffn_gate: matrix(need(`blk.${i}.ffn_gate.weight`), D, nFF),
        ffn_up: matrix(need(`blk.${i}.ffn_up.weight`), D, nFF),
        ffn_down: matrix(need(`blk.${i}.ffn_down.weight`), nFF, D),
      };
      if (isConv) {
        layer.convIdx = nConvLayers++;
        layer.in_proj = matrix(need(`blk.${i}.shortconv.in_proj.weight`), D, 3 * D);
        layer.conv_w = vector(need(`blk.${i}.shortconv.conv.weight`), 3 * D);
        if (layer.conv_w.dims[0] !== 3) throw new Error(`Tensor "${layer.conv_w.name}" has shape [${layer.conv_w.dims}]; expected [3, ${D}]`);
        layer.out_proj = matrix(need(`blk.${i}.shortconv.out_proj.weight`), D, D);
      } else {
        if (!(kvh > 0) || nHeads % kvh !== 0) throw new Error(`Layer ${i} has ${kvh} KV heads for ${nHeads} heads`);
        if (nKVHeadsUniform && kvh !== nKVHeadsUniform) throw new Error(`Layers differ in KV heads (${nKVHeadsUniform} and ${kvh})`);
        layer.attnIdx = nAttnLayers++;
        nKVHeadsUniform = kvh;
        layer.q = matrix(need(`blk.${i}.attn_q.weight`), D, nHeads * headDim);
        layer.k = matrix(need(`blk.${i}.attn_k.weight`), D, kvh * headDim);
        layer.v = matrix(need(`blk.${i}.attn_v.weight`), D, kvh * headDim);
        layer.o = matrix(need(`blk.${i}.attn_output.weight`), nHeads * headDim, D);
        layer.q_norm = vector(need(`blk.${i}.attn_q_norm.weight`), headDim);
        layer.k_norm = vector(need(`blk.${i}.attn_k_norm.weight`), headDim);
      }
      this.layers.push(layer);
    }
    this.tokEmbd = tokEmbd;
    this.outNorm = vector(need(arch === "lfm2" ? "token_embd_norm.weight" : "output_norm.weight"), D);
    this.outWeight = hdr.tensors.has("output.weight") ? matrix(need("output.weight"), D, vocab) : tokEmbd;

    // Context: KV cache (FP16 packed as u32) and ShortConv history (FP32) per token.
    const kvBytesPerToken = nAttnLayers * nKVHeadsUniform * (headDim >> 1) * 4; // per cache (K or V)
    const histBytesPerToken = nConvLayers * D * 4;
    const bindLimit = Math.min(this.device.limits.maxStorageBufferBindingSize, this.device.limits.maxBufferSize);
    const perTokenMax = Math.max(kvBytesPerToken, histBytesPerToken, 1);
    const limitContext = Math.floor(bindLimit / perTokenMax / CONTEXT_STEP) * CONTEXT_STEP;
    this.maxContext = Math.min(maxContext, trainContext, limitContext);
    if (this.maxContext < CONTEXT_STEP) throw new GPUUnsupportedError(`Unsupported device: the cleanup context does not fit the GPU's ${bindLimit}-byte binding limit`);
    if (maxBatch > this.maxContext) throw new Error(`maxBatch ${maxBatch} exceeds the context limit ${this.maxContext}`);

    this.cfg = {
      arch, nLayers, D, nFF, nHeads, headDim, rmsEps, ropeTheta, vocab, maxBatch,
      nAttnLayers, nConvLayers, nKVHeads: nKVHeadsUniform, kvBytesPerToken, histBytesPerToken,
    };

    // Stream entire GGUF data region straight into one GPUBuffer in chunks (flat host footprint!)
    const dataBytes = hdr.totalBytes - hdr.dataOffset;
    for (const t of hdr.tensors.values()) {
      if (t.offset + t.byteSize > dataBytes) throw new Error(`Tensor "${t.name}" ends past the end of ${url}`);
    }
    try {
      this.weightsBuf = await streamFileToGPUBuffer(this.device, url, hdr.dataOffset, dataBytes, chunkBytes, undefined, this.buffers);

      const { errors } = withErrorScopes(this.device, "Cleanup engine buffers", () => {
        // Activation scratch buffers
        const maxQ = Math.max(nHeads * headDim, 3 * D);
        const maxKV = Math.max(nKVHeadsUniform * headDim, D);
        const mkBuf = (bytes) => this.buffers.create({ size: Math.max(64, (bytes + 15) & ~15), usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST | GPUBufferUsage.COPY_SRC });
        this.tokIdsBuf = mkBuf(maxBatch * 4);
        this.xBuf = mkBuf(maxBatch * D * 4);
        this.normBuf = mkBuf(maxBatch * D * 4);
        this.qBuf = mkBuf(maxBatch * maxQ * 4); // also used as BCX for shortconv!
        this.kBuf = mkBuf(maxBatch * maxKV * 4);
        this.vBuf = mkBuf(maxBatch * maxKV * 4);
        this.attnOutBuf = mkBuf(maxBatch * Math.max(nHeads * headDim, D) * 4);
        this.projOutBuf = mkBuf(maxBatch * D * 4);
        this.gateBuf = mkBuf(maxBatch * nFF * 4);
        this.upBuf = mkBuf(maxBatch * nFF * 4);
        this.logitsBuf = mkBuf(MAX_LOGIT_ROWS * vocab * 4);
        this.argmaxOutBuf = mkBuf(MAX_LOGIT_ROWS * 4);
        this.readbackBuf = this.buffers.create({ size: MAX_LOGIT_ROWS * 4, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST });
        this.capacity = 0;
        this._allocContext(this._contextFor(initialContext));
      });
      await errors;

      this.cachedTokens = [];
      this.prefixTokens = null;
      this.loaded = true;
      return {
        arch, nLayers, D, nFF, nHeads, nKVHeads: nKVHeadsUniform, headDim, vocab,
        pre: this.tokenizer.pre,
        maxContext: this.maxContext,
        weightsMB: dataBytes / 1048576,
        kvMB: this._contextBytes(this.capacity) / 1048576,
        gpuMB: this.buffers.megabytes,
        loadMS: performance.now() - t0,
      };
    } catch (e) {
      for (const b of [...this.buffers.buffers]) {
        if (b !== this.uniforms.buffer) this.buffers.release(b);
      }
      throw e;
    }
  }

  // Capacity for `tokens` tokens: rounded up to CONTEXT_STEP, at most maxContext.
  _contextFor(tokens) {
    return Math.min(this.maxContext, Math.max(CONTEXT_STEP, Math.ceil(tokens / CONTEXT_STEP) * CONTEXT_STEP));
  }

  _contextBytes(capacity) {
    return capacity * (2 * this.cfg.kvBytesPerToken + this.cfg.histBytesPerToken);
  }

  // Allocates the KV cache and ShortConv history for `capacity` tokens and binds them. Returns the
  // old buffers, which the caller copies from and then releases.
  _allocContext(capacity) {
    const old = { k: this.kCache, v: this.vCache, hist: this.convHist, capacity: this.capacity };
    const usage = GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC | GPUBufferUsage.COPY_DST;
    this.kCache = this.buffers.create({ size: Math.max(64, this.cfg.kvBytesPerToken * capacity), usage });
    this.vCache = this.buffers.create({ size: Math.max(64, this.cfg.kvBytesPerToken * capacity), usage });
    this.convHist = this.buffers.create({ size: Math.max(64, this.cfg.histBytesPerToken * capacity), usage });
    this.capacity = capacity;
    this._createBindGroups();
    return old;
  }

  // Grows the context to hold at least `tokens` tokens (up to maxContext), keeping what it holds.
  async _ensureContext(tokens) {
    const want = this._contextFor(tokens);
    if (want <= this.capacity) return;
    const { nAttnLayers, nKVHeads, headDim, nConvLayers, D } = this.cfg;
    const { result: old, errors } = withErrorScopes(this.device, "Cleanup context growth", () => {
      const old = this._allocContext(want);
      const enc = this.device.createCommandEncoder();
      // Layouts are [layer, kv head, position, head_dim / 2] and [layer, position, D]: copy each
      // (layer, head) run of old positions to its place under the new stride.
      const kvRun = (headDim >> 1) * 4;
      for (let s = 0; s < nAttnLayers * nKVHeads; s++) {
        enc.copyBufferToBuffer(old.k, s * old.capacity * kvRun, this.kCache, s * want * kvRun, old.capacity * kvRun);
        enc.copyBufferToBuffer(old.v, s * old.capacity * kvRun, this.vCache, s * want * kvRun, old.capacity * kvRun);
      }
      for (let c = 0; c < nConvLayers; c++) {
        enc.copyBufferToBuffer(old.hist, c * old.capacity * D * 4, this.convHist, c * want * D * 4, old.capacity * D * 4);
      }
      this.device.queue.submit([enc.finish()]);
      return old;
    });
    try {
      await Promise.all([this.device.queue.onSubmittedWorkDone(), errors]);
      await assertGPUExecution(this.device, "Cleanup context growth");
    } catch (e) {
      this.resetCache();
      throw e;
    } finally {
      this.buffers.release(old.k);
      this.buffers.release(old.v);
      this.buffers.release(old.hist);
    }
  }

  _createBindGroups() {
    const d = this.device;
    const pl = this.pipelines;
    const uEntry = { binding: 0, resource: { buffer: this.uniforms.buffer, offset: 0, size: 64 } };
    const mkMat = (inBuf, outBuf) => d.createBindGroup({
      layout: pl.bglMat,
      entries: [uEntry, { binding: 1, resource: { buffer: this.weightsBuf } }, { binding: 2, resource: { buffer: inBuf } }, { binding: 3, resource: { buffer: outBuf } }],
    });

    this.bg = {
      embed: mkMat(this.tokIdsBuf, this.xBuf),
      normX: mkMat(this.xBuf, this.normBuf),
      normToQ: mkMat(this.normBuf, this.qBuf),
      normToK: mkMat(this.normBuf, this.kBuf),
      normToV: mkMat(this.normBuf, this.vBuf),
      attnToX: mkMat(this.attnOutBuf, this.xBuf),
      normToGate: mkMat(this.normBuf, this.gateBuf),
      normToUp: mkMat(this.normBuf, this.upBuf),
      gateToX: mkMat(this.gateBuf, this.xBuf),
      normToLogits: mkMat(this.normBuf, this.logitsBuf),

      ropeKV: d.createBindGroup({
        layout: pl.bglRope,
        entries: [
          uEntry,
          { binding: 1, resource: { buffer: this.weightsBuf } },
          { binding: 2, resource: { buffer: this.qBuf } },
          { binding: 3, resource: { buffer: this.kBuf } },
          { binding: 4, resource: { buffer: this.vBuf } },
          { binding: 5, resource: { buffer: this.kCache } },
          { binding: 6, resource: { buffer: this.vCache } },
        ],
      }),
      attn: d.createBindGroup({
        layout: pl.bglAttn,
        entries: [
          uEntry,
          { binding: 1, resource: { buffer: this.qBuf } },
          { binding: 2, resource: { buffer: this.kCache } },
          { binding: 3, resource: { buffer: this.vCache } },
          { binding: 4, resource: { buffer: this.attnOutBuf } },
        ],
      }),
      shortconv: d.createBindGroup({
        layout: pl.bglConv,
        entries: [
          uEntry,
          { binding: 1, resource: { buffer: this.weightsBuf } },
          { binding: 2, resource: { buffer: this.qBuf } },
          { binding: 3, resource: { buffer: this.convHist } },
          { binding: 4, resource: { buffer: this.attnOutBuf } },
        ],
      }),
      swiglu: d.createBindGroup({
        layout: pl.bglElem,
        entries: [uEntry, { binding: 1, resource: { buffer: this.gateBuf } }, { binding: 2, resource: { buffer: this.upBuf } }],
      }),
      addRes: d.createBindGroup({
        layout: pl.bglElem,
        entries: [uEntry, { binding: 1, resource: { buffer: this.xBuf } }, { binding: 2, resource: { buffer: this.projOutBuf } }],
      }),
      argmax: d.createBindGroup({
        layout: pl.bglArgmax,
        entries: [uEntry, { binding: 1, resource: { buffer: this.logitsBuf } }, { binding: 2, resource: { buffer: this.argmaxOutBuf } }],
      }),
    };
  }

  _dispatchMM(pass, tensor, bg, M, K, N, addRes = false, xOff = 0, yOff = 0) {
    const pl = this.pipelines;
    let mv;
    let mm8;
    if (tensor.type === GGML_TYPE.Q4_K) {
      mv = pl.q4k_mv; mm8 = pl.q4k_mm8;
    } else if (tensor.type === GGML_TYPE.Q6_K) {
      mv = pl.q6k_mv; mm8 = pl.q6k_mm8;
    } else {
      throw new Error(`Tensor "${tensor.name}" has GGML type ${tensor.type}; only Q4_K and Q6_K run`);
    }
    const flags = addRes ? 2 : 0;
    const uOff = this.uniforms.pushU32([M, N, K, tensor.offset, xOff, yOff, flags, 0]);
    if (M === 1) {
      pass.setPipeline(mv);
      pass.setBindGroup(0, bg, [uOff]);
      pass.dispatchWorkgroups(Math.ceil(N / 4), 1, 1);
    } else {
      pass.setPipeline(mm8);
      pass.setBindGroup(0, bg, [uOff]);
      pass.dispatchWorkgroups(Math.ceil(N / 4), Math.ceil(M / 8), 1);
    }
  }

  // Forward tokens[0..M-1] starting at cache position pos0.
  // logitsFrom: compute argmax for tokens [logitsFrom .. M-1] (0..M-1 for verify, M-1 for prefill, M for no logits).
  async forward(tokens, pos0, logitsFrom) {
    const M = tokens.length;
    const nOut = M - logitsFrom;
    const { D, nFF, nHeads, nKVHeads, headDim, rmsEps, ropeTheta, vocab, maxBatch } = this.cfg;
    if (M < 1 || M > maxBatch) throw new Error(`forward got ${M} tokens; one pass takes 1 to ${maxBatch}`);
    if (pos0 + M > this.capacity) throw new Error(`forward at ${pos0}+${M} overruns the ${this.capacity}-token context`);
    if (logitsFrom < 0 || nOut > MAX_LOGIT_ROWS) throw new Error(`forward asked for ${nOut} logit rows; at most ${MAX_LOGIT_ROWS}`);
    const maxSeq = this.capacity;
    const pl = this.pipelines;
    const bg = this.bg;
    const qDim = nHeads * headDim;
    const kvDim = nKVHeads * headDim;

    const { errors } = withErrorScopes(this.device, "Cleanup forward", () => {
      // Upload token IDs
      this.device.queue.writeBuffer(this.tokIdsBuf, 0, new Uint32Array(tokens));

      this.uniforms.reset();
      const enc = this.device.createCommandEncoder();
      const pass = enc.beginComputePass();

      // 1. Embedding lookup
      {
        const uOff = this.uniforms.pushU32([M, D, this.tokEmbd.offset, this.tokEmbd.type]);
        pass.setPipeline(pl.embed);
        pass.setBindGroup(0, bg.embed, [uOff]);
        pass.dispatchWorkgroups(M, 1, 1);
      }

      // 2. Layers
      for (let il = 0; il < this.layers.length; il++) {
        const L = this.layers[il];
        // Operator norm
        {
          const uOff = this.uniforms.pushMixed([M, D, L.attn_norm.offset >> 2, 0, 0, 0, 0, 0], [[5, rmsEps]]);
          pass.setPipeline(pl.rmsnorm);
          pass.setBindGroup(0, bg.normX, [uOff]);
          pass.dispatchWorkgroups(M, 1, 1);
        }

        if (L.isConv) {
          // ShortConv: in_proj -> fused shortconv -> out_proj (+ fused residual add!)
          this._dispatchMM(pass, L.in_proj, bg.normToQ, M, D, 3 * D);
          {
            const histLayerOff = L.convIdx * maxSeq * D;
            const uOff = this.uniforms.pushU32([M, pos0, D, L.conv_w.offset >> 2, histLayerOff, maxSeq, 0, 0]);
            pass.setPipeline(pl.lfm_shortconv);
            pass.setBindGroup(0, bg.shortconv, [uOff]);
            pass.dispatchWorkgroups(Math.ceil(D / 128), 1, 1);
          }
          this._dispatchMM(pass, L.out_proj, bg.attnToX, M, D, D, true);
        } else {
          // Attention: Q, K, V -> fused QK-norm + RoPE + KV write -> GQA attn -> O proj (+ fused residual add!)
          this._dispatchMM(pass, L.q, bg.normToQ, M, D, qDim);
          this._dispatchMM(pass, L.k, bg.normToK, M, D, kvDim);
          this._dispatchMM(pass, L.v, bg.normToV, M, D, kvDim);
          const kvLayerOff2 = L.attnIdx * nKVHeads * maxSeq * (headDim >> 1);
          {
            const uOff = this.uniforms.pushMixed(
              [M, pos0, nHeads, nKVHeads, headDim, L.q_norm.offset >> 2, L.k_norm.offset >> 2, kvLayerOff2, maxSeq, 0, 0, 0],
              [[9, rmsEps], [10, ropeTheta]]
            );
            pass.setPipeline(pl.qk_rope_kv);
            pass.setBindGroup(0, bg.ropeKV, [uOff]);
            pass.dispatchWorkgroups(nHeads + nKVHeads, M, 1);
          }
          {
            const uOff = this.uniforms.pushMixed(
              [M, pos0, nHeads, nKVHeads, headDim, kvLayerOff2, maxSeq, 0],
              [[7, 1.0 / Math.sqrt(headDim)]]
            );
            pass.setPipeline(pl.gqa_attn);
            pass.setBindGroup(0, bg.attn, [uOff]);
            pass.dispatchWorkgroups(nHeads, M, 1);
          }
          this._dispatchMM(pass, L.o, bg.attnToX, M, qDim, D, true);
        }

        // FFN norm -> gate, up -> SwiGLU -> down (+ fused residual add!)
        {
          const uOff = this.uniforms.pushMixed([M, D, L.ffn_norm.offset >> 2, 0, 0, 0, 0, 0], [[5, rmsEps]]);
          pass.setPipeline(pl.rmsnorm);
          pass.setBindGroup(0, bg.normX, [uOff]);
          pass.dispatchWorkgroups(M, 1, 1);
        }
        this._dispatchMM(pass, L.ffn_gate, bg.normToGate, M, D, nFF);
        this._dispatchMM(pass, L.ffn_up, bg.normToUp, M, D, nFF);
        {
          const cnt = M * nFF;
          const uOff = this.uniforms.pushU32([cnt, 0, 0, 0]);
          pass.setPipeline(pl.swiglu);
          pass.setBindGroup(0, bg.swiglu, [uOff]);
          pass.dispatchWorkgroups(Math.ceil(cnt / 256), 1, 1);
        }
        this._dispatchMM(pass, L.ffn_down, bg.gateToX, M, nFF, D, true);
      }

      // 3. Output norm + LM head + GPU argmax for [logitsFrom .. M-1]
      if (nOut > 0) {
        {
          const uOff = this.uniforms.pushMixed([nOut, D, this.outNorm.offset >> 2, logitsFrom * D, 0, 0, 0, 0], [[5, rmsEps]]);
          pass.setPipeline(pl.rmsnorm);
          pass.setBindGroup(0, bg.normX, [uOff]);
          pass.dispatchWorkgroups(nOut, 1, 1);
        }
        this._dispatchMM(pass, this.outWeight, bg.normToLogits, nOut, D, vocab, false, 0, 0);
        {
          const uOff = this.uniforms.pushU32([nOut, vocab, 0, 0]);
          pass.setPipeline(pl.argmax);
          pass.setBindGroup(0, bg.argmax, [uOff]);
          pass.dispatchWorkgroups(nOut, 1, 1);
        }
      }

      pass.end();
      if (nOut > 0) {
        enc.copyBufferToBuffer(this.argmaxOutBuf, 0, this.readbackBuf, 0, nOut * 4);
      }
      this.uniforms.flush();
      this.device.queue.submit([enc.finish()]);
    });

    if (nOut <= 0) {
      await Promise.all([this.device.queue.onSubmittedWorkDone(), errors]);
      return [];
    }
    const [mapped, checked] = await Promise.allSettled([this.readbackBuf.mapAsync(GPUMapMode.READ, 0, nOut * 4), errors]);
    if (checked.status === "rejected") {
      if (mapped.status === "fulfilled") this.readbackBuf.unmap();
      throw checked.reason;
    }
    if (mapped.status === "rejected") throw mapped.reason;
    const out = Array.from(new Uint32Array(this.readbackBuf.getMappedRange(0, nOut * 4)));
    this.readbackBuf.unmap();
    for (const id of out) {
      if (id >= vocab) throw new Error(`GPU argmax returned token ${id}, outside the ${vocab}-token vocabulary`);
    }
    return out;
  }

  // Evaluates tokens [from .. tokens.length) into the cache without logits, `maxBatch` at a time.
  async _prefill(tokens, from) {
    const { maxBatch } = this.cfg;
    for (let pos = from; pos < tokens.length; pos += maxBatch) {
      const chunk = tokens.slice(pos, Math.min(pos + maxBatch, tokens.length));
      await this.forward(chunk, pos, chunk.length);
    }
  }

  resetCache() {
    this.cachedTokens = [];
    this.prefixTokens = null;
  }

  // A cancelled recording or a switch to cloud cleanup has no final local
  // turn to drop its speculative tokens. Keep at most the fixed instructions.
  discardReadAhead() {
    return this.queue.run(() => {
      const common = commonPrefixLength(this.cachedTokens, this.prefixTokens ?? []);
      this.cachedTokens.length = common;
    });
  }

  // Evaluates the prompt prefix (system turn and control line) ahead of the transcript.
  primePrefix(prefixText, { temporary = false } = {}) {
    return this.queue.run(async () => {
      this._requireLoaded();
      const t0 = performance.now();
      const tokens = this.tokenizer.encode(prefixText);
      // Speculation must never grow the GPU allocation or evict the fixed
      // prefix to make room. The final turn can grow its context as usual.
      if (temporary && tokens.length + 1 > this.capacity) return;
      if (tokens.length + 1 > this.maxContext) throw new Error(`Prompt prefix of ${tokens.length} tokens does not fit the ${this.maxContext}-token context`);
      try {
        await this._ensureContext(tokens.length + 1);
        const common = commonPrefixLength(this.cachedTokens, tokens);
        // Slots from `common` on are overwritten below; until that succeeds the cache claims none of them.
        this.cachedTokens = tokens.slice(0, common);
        // Only the fixed prompt may survive a completed dictation.
        const fixed = this.prefixTokens;
        this.prefixTokens = null;
        await this._prefill(tokens, common);
        await assertGPUExecution(this.device, "Cleanup primePrefix");
        if (tokens.length > common && this.cfg.nAttnLayers > 0) {
          const kvOff = common * (this.cfg.headDim >> 1) * 4;
          const kvChk = await readNonZeroCheck(this.device, this.kCache, kvOff, 16);
          if (!kvChk.nonZero) {
            throw new GPUExecutionError("Cleanup primePrefix", `kCache at pos=${common} stayed zero`);
          }
        }
        this.prefixTokens = temporary ? fixed : tokens.slice();
        this.cachedTokens = tokens.slice();
        return { prefixTokens: tokens.length, reused: common, primeMS: performance.now() - t0 };
      } catch (e) {
        this.resetCache();
        throw e;
      }
    });
  }

  // Runs a cleanup turn as native TextCleaner's `Session.complete` does: `promptText` is the full
  // rendered prompt, `draftSourceText` the text the reply mostly copies (prompt-lookup drafts are
  // taken from it plus the end marker). Greedy: the output is the text one-token-at-a-time decoding
  // would give. With `remaining` = maxContext - prompt tokens and limit = min(remaining, replyLimit),
  // at most limit + 1 tokens are taken; the turn ends at an end-of-generation token or the
  // <|im_end|> marker ("stop"), else "length" when replyLimit < remaining (native `.ranOn`) or
  // "context" (native `.contextLimit`). A prompt over maxContext returns "context" before anything
  // runs. `pieces` holds the bytes of every token taken that is not end-of-generation, so the host
  // can replay them through its own stop rules.
  clean(promptText, draftSourceText, { draftK = DRAFT_TOKENS, replyLimit = 256, reuseCache = true, endMarker = TURN_END_MARKER } = {}) {
    return this.queue.run(() => this._clean(promptText, draftSourceText, { draftK, replyLimit, reuseCache, endMarker }));
  }

  // Tokens `text` holds, as llama_tokenize(parse_special = true) counts them.
  tokenCount(text) {
    this._requireLoaded();
    return this.tokenizer.encode(text).length;
  }

  async _clean(promptText, draftSourceText, { draftK, replyLimit, reuseCache, endMarker }) {
    this._requireLoaded();
    const t0 = performance.now();
    const { maxBatch } = this.cfg;
    const promptTokens = this.tokenizer.encode(promptText);
    if (promptTokens.length === 0) throw new Error("Cleanup prompt is empty");
    const sourceTokens = this.tokenizer.encode(draftSourceText + endMarker);
    const remaining = this.maxContext - promptTokens.length;
    const limit = Math.min(remaining, replyLimit);
    const pieces = [];
    let eog = false;
    const result = (text, finishReason, extra = {}) => ({
      text: text.trim(),
      finishReason,
      pieces,
      eog,
      remaining,
      totalMS: performance.now() - t0,
      promptTokens: promptTokens.length,
      ...extra,
    });
    // As native: a prompt that cannot fit the context falls back whole, before anything runs.
    if (remaining < 0) {
      return result("", FINISH.CONTEXT, { prefillMS: 0, decodeMS: 0, reusedPrefix: 0, outputTokens: 0, steps: 0, totalDrafted: 0, totalAccepted: 0 });
    }

    // Reuse the cached prefix shared with this prompt; the final prompt token is always evaluated
    // again because its logits are needed.
    const common = reuseCache ? Math.min(commonPrefixLength(this.cachedTokens, promptTokens), promptTokens.length - 1) : 0;
    // Slots from `common` on are about to be overwritten: from here the cache claims only the
    // shared part, so a failure or a different next prompt can never reuse stale slots.
    this.cachedTokens = this.cachedTokens.slice(0, common);
    // Sized as the native cleaner sizes its context: the prompt, the expected reply and a quarter more.
    await this._ensureContext(Math.min(promptTokens.length + sourceTokens.length + (sourceTokens.length >> 2), this.maxContext));

    const drafter = new CleanupDrafter(sourceTokens, promptTokens);
    const outIds = [];
    const outBytes = [];
    const marker = new TextEncoder().encode(endMarker);
    let markerAt = -1;
    let taken = 0;
    let finishReason = null;
    let steps = 0;
    let totalDrafted = 0;
    let totalAccepted = 0;

    const ranOut = () => (replyLimit < remaining ? FINISH.LENGTH : FINISH.CONTEXT);
    // Takes the tokens one pass chose, as the native cleaner's loop does: at most limit + 1 are
    // taken, so a stop right after `limit` tokens still counts as finished.
    const take = (emitted) => {
      for (const tok of emitted) {
        if (taken > limit) { finishReason = ranOut(); return; }
        taken++;
        if (this.tokenizer.isEog.has(tok)) { eog = true; finishReason = FINISH.STOP; return; }
        outIds.push(tok);
        const bytes = this.tokenizer.tokenBytes(tok);
        pieces.push(Array.from(bytes));
        const searchFrom = Math.max(0, outBytes.length - marker.length + 1);
        for (const b of bytes) outBytes.push(b);
        drafter.observe(tok);
        for (let i = searchFrom; i + marker.length <= outBytes.length; i++) {
          let hit = true;
          for (let j = 0; j < marker.length && hit; j++) hit = outBytes[i + j] === marker[j];
          if (hit) { markerAt = i; finishReason = FINISH.STOP; return; }
        }
      }
      if (taken > limit) finishReason = ranOut();
    };

    // Runs one pass over `pending` (not yet in the cache) plus a draft, keeps the accepted draft,
    // and returns the position after the accepted tokens and the next lead token.
    const step = async (pending, pos) => {
      const room = Math.max(0, Math.min(draftK, maxBatch - pending.length, MAX_LOGIT_ROWS - 1, this.maxContext - (pos + pending.length)));
      const draft = drafter.propose(room);
      await this._ensureContext(pos + pending.length + draft.length);
      const preds = await this.forward([...pending, ...draft], pos, pending.length - 1);
      steps++;
      totalDrafted += draft.length;
      let accepted = 0;
      const emitted = [preds[0]];
      while (accepted < draft.length && draft[accepted] === emitted[accepted]) {
        accepted++;
        emitted.push(preds[accepted]);
      }
      drafter.accepted(accepted);
      totalAccepted += accepted;
      take(emitted);
      return { pos: pos + pending.length + accepted, lead: emitted[emitted.length - 1] };
    };

    // Prefill everything but the last chunk, which shares a pass with the first draft.
    const tPre0 = performance.now();
    const lastChunk = Math.max(1, Math.min(promptTokens.length - common, maxBatch - Math.min(draftK, MAX_LOGIT_ROWS - 1)));
    const lastStart = promptTokens.length - lastChunk;
    await this._prefill(promptTokens.slice(0, lastStart), common);
    let { pos, lead } = await step(promptTokens.slice(lastStart), lastStart);
    const prefillMS = performance.now() - tPre0;

    const tDec0 = performance.now();
    while (!finishReason) {
      if (pos >= this.maxContext) { finishReason = FINISH.CONTEXT; break; }
      ({ pos, lead } = await step([lead], pos));
    }
    const decodeMS = performance.now() - tDec0;

    // The whole prompt is now in slots [0, prompt length). Claim only its part shared with the
    // primed prefix, so every dictation is measured without reusing an earlier transcript.
    this.cachedTokens = promptTokens.slice(0, commonPrefixLength(promptTokens, this.prefixTokens ?? []));

    const bytes = Uint8Array.from(markerAt >= 0 ? outBytes.slice(0, markerAt) : outBytes);
    return result(new TextDecoder().decode(bytes), finishReason, {
      prefillMS,
      decodeMS,
      reusedPrefix: common,
      outputTokens: outIds.length,
      steps,
      totalDrafted,
      totalAccepted,
    });
  }

  _requireLoaded() {
    if (!this.loaded) throw new Error("Cleanup engine is not loaded");
  }

  // Opt-in diagnostic helper: teacher-forces `tokens` from `pos0=0` and reads raw top-5 logits for the final token.
  diagForwardLogits(tokens, pos0 = 0) {
    return this.queue.run(async () => {
      this._requireLoaded();
      if (!tokens || tokens.length === 0) throw new Error("diagForwardLogits needs at least 1 token");
      const totalLen = pos0 + tokens.length;
      if (totalLen > this.maxContext) throw new Error(`Sequence ${totalLen} exceeds maxContext ${this.maxContext}`);
      await this._ensureContext(totalLen);
      const { maxBatch, vocab } = this.cfg;
      if (tokens.length > 1) {
        for (let i = 0; i < tokens.length - 1; i += maxBatch) {
          const end = Math.min(i + maxBatch, tokens.length - 1);
          await this.forward(tokens.slice(i, end), pos0 + i, end - i);
        }
      }
      await this.forward([tokens[tokens.length - 1]], totalLen - 1, 0);
      this.cachedTokens = [];

      const byteLen = vocab * 4;
      const rb = this.device.createBuffer({ size: byteLen, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST });
      try {
        const { errors } = withErrorScopes(this.device, "diagForwardLogits", () => {
          const enc = this.device.createCommandEncoder();
          enc.copyBufferToBuffer(this.logitsBuf, 0, rb, 0, byteLen);
          this.device.queue.submit([enc.finish()]);
        });
        const [mapped, checked] = await Promise.allSettled([rb.mapAsync(GPUMapMode.READ, 0, byteLen), errors]);
        if (checked.status === "rejected") {
          if (mapped.status === "fulfilled") rb.unmap();
          throw checked.reason;
        }
        if (mapped.status === "rejected") throw mapped.reason;
        const logits = new Float32Array(rb.getMappedRange(0, byteLen));
        const best = [];
        for (let i = 0; i < vocab; i++) {
          const v = logits[i];
          if (best.length < 5 || v > best[best.length - 1].logit) {
            best.push({ id: i, logit: v, piece: this.tokenizer.decode([i]) });
            best.sort((a, b) => b.logit - a.logit);
            if (best.length > 5) best.length = 5;
          }
        }
        rb.unmap();
        return { top5: best, margin: best.length >= 2 ? (best[0].logit - best[1].logit) : 0 };
      } finally {
        rb.destroy();
      }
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
