// Lean GGUF v3 parser + GPT-2 byte-level BPE tokenizer whose pre-tokenizer follows the GGUF's tokenizer.ggml.pre, as llama.cpp does.
// GGUF layout, quant block sizes and tokenizer rules follow llama.cpp (MIT License, Copyright (c)
// 2023-2026 The ggml authors; see Resources/Notices/llama.cpp-LICENSE.txt).
import { fetchSlice } from "./gpu.js";

export const GGML_TYPE = {
  F32: 0, F16: 1, Q4_0: 2, Q4_1: 3, Q5_0: 6, Q5_1: 7, Q8_0: 8, Q8_1: 9,
  Q2_K: 10, Q3_K: 11, Q4_K: 12, Q5_K: 13, Q6_K: 14, Q8_K: 15, BF16: 30,
};

export function tensorByteSize(type, nelems) {
  switch (type) {
    case GGML_TYPE.F32: return nelems * 4;
    case GGML_TYPE.F16:
    case GGML_TYPE.BF16: return nelems * 2;
    case GGML_TYPE.Q4_K: return (nelems / 256) * 144;
    case GGML_TYPE.Q6_K: return (nelems / 256) * 210;
    case GGML_TYPE.Q8_0: return (nelems / 32) * 34;
    default: throw new Error("Unsupported GGML type: " + type);
  }
}

export async function parseGGUFHeader(url) {
  // Fetch first 8 MB (Emberon-2 header is ~1.1 MB, S1-mini header is ~6.0 MB).
  let headerBytes = 8 * 1024 * 1024;
  let { buf, total } = await fetchSlice(url, 0, Math.min(headerBytes, 16 * 1024 * 1024));
  let u8 = new Uint8Array(buf);
  let dv = new DataView(buf);
  const td = new TextDecoder();

  const magic = td.decode(u8.subarray(0, 4));
  if (magic !== "GGUF") throw new Error("Invalid GGUF magic: " + magic);
  const version = dv.getUint32(4, true);
  const nTensors = Number(dv.getBigUint64(8, true));
  const nKV = Number(dv.getBigUint64(16, true));
  let off = 24;

  const ensure = async (need) => {
    if (off + need <= buf.byteLength) return;
    headerBytes = Math.min(total, Math.max(headerBytes * 2, off + need + 1024 * 1024));
    const res = await fetchSlice(url, 0, headerBytes);
    buf = res.buf;
    u8 = new Uint8Array(buf);
    dv = new DataView(buf);
  };

  const readStr = () => {
    const len = Number(dv.getBigUint64(off, true));
    off += 8;
    const s = td.decode(u8.subarray(off, off + len));
    off += len;
    return s;
  };

  const readScalar = (t) => {
    switch (t) {
      case 0: return u8[off++];
      case 1: { const v = dv.getInt8(off); off += 1; return v; }
      case 2: { const v = dv.getUint16(off, true); off += 2; return v; }
      case 3: { const v = dv.getInt16(off, true); off += 2; return v; }
      case 4: { const v = dv.getUint32(off, true); off += 4; return v; }
      case 5: { const v = dv.getInt32(off, true); off += 4; return v; }
      case 6: { const v = dv.getFloat32(off, true); off += 4; return v; }
      case 7: return u8[off++] !== 0;
      case 8: return readStr();
      case 10: { const v = Number(dv.getBigUint64(off, true)); off += 8; return v; }
      case 11: { const v = Number(dv.getBigInt64(off, true)); off += 8; return v; }
      case 12: { const v = dv.getFloat64(off, true); off += 8; return v; }
      default: throw new Error("Unsupported GGUF val type " + t);
    }
  };

  const meta = {};
  const wantedArrays = new Set([
    "tokenizer.ggml.tokens",
    "tokenizer.ggml.merges",
    "tokenizer.ggml.token_type",
    "lfm2.attention.head_count_kv",
  ]);

  for (let i = 0; i < nKV; i++) {
    await ensure(64);
    const key = readStr();
    const vt = dv.getUint32(off, true);
    off += 4;
    if (vt === 9) {
      await ensure(16);
      const et = dv.getUint32(off, true);
      const count = Number(dv.getBigUint64(off + 4, true));
      off += 12;
      if (et === 8) {
        const keep = wantedArrays.has(key);
        const arr = keep ? new Array(count) : null;
        for (let j = 0; j < count; j++) {
          await ensure(16);
          const slen = Number(dv.getBigUint64(off, true));
          off += 8;
          await ensure(slen);
          if (keep) arr[j] = td.decode(u8.subarray(off, off + slen));
          off += slen;
        }
        if (keep) meta[key] = arr;
      } else {
        const elemSize = (et <= 1 || et === 7) ? 1 : (et <= 3 ? 2 : (et <= 6 ? 4 : 8));
        await ensure(count * elemSize);
        if (wantedArrays.has(key)) {
          const arr = new Array(count);
          for (let j = 0; j < count; j++) arr[j] = readScalar(et);
          meta[key] = arr;
        } else {
          off += count * elemSize;
        }
      }
    } else if (vt === 8) {
      await ensure(16);
      const slen = Number(dv.getBigUint64(off, true));
      await ensure(8 + slen);
      meta[key] = readStr();
    } else {
      await ensure(16);
      meta[key] = readScalar(vt);
    }
  }

  const tensors = new Map();
  for (let i = 0; i < nTensors; i++) {
    await ensure(256);
    const name = readStr();
    const nDims = dv.getUint32(off, true);
    off += 4;
    const dims = [];
    let nelems = 1;
    for (let d = 0; d < nDims; d++) {
      const dim = Number(dv.getBigUint64(off, true));
      off += 8;
      dims.push(dim);
      nelems *= dim;
    }
    const type = dv.getUint32(off, true);
    const relOffset = Number(dv.getBigUint64(off + 4, true));
    off += 12;
    tensors.set(name, {
      name, dims, type, nelems,
      offset: relOffset,
      byteSize: tensorByteSize(type, nelems),
    });
  }

  const alignment = meta["general.alignment"] || 32;
  const dataOffset = Math.ceil(off / alignment) * alignment;
  return { version, meta, tensors, dataOffset, totalBytes: total };
}

// GPT-2 byte-to-unicode mapping
function buildByteMaps() {
  const bs = [];
  for (let i = 33; i <= 126; i++) bs.push(i);
  for (let i = 161; i <= 172; i++) bs.push(i);
  for (let i = 174; i <= 255; i++) bs.push(i);
  const cs = bs.slice();
  let n = 0;
  for (let b = 0; b < 256; b++) {
    if (!bs.includes(b)) {
      bs.push(b);
      cs.push(256 + n++);
    }
  }
  const b2u = new Array(256);
  const u2b = new Map();
  for (let i = 0; i < 256; i++) {
    const ch = String.fromCharCode(cs[i]);
    b2u[bs[i]] = ch;
    u2b.set(ch, bs[i]);
  }
  return { b2u, u2b };
}

const { b2u: BYTE_TO_UNI, u2b: UNI_TO_BYTE } = buildByteMaps();
const UTF8_ENC = new TextEncoder();
const UTF8_DEC = new TextDecoder("utf-8", { fatal: false });

// Pre-tokenizers follow llama.cpp's src/llama-vocab.cpp at the original port's
// revision (fb27a525d28381a16a4bb038858a10e4927381ca, MIT).
// Only the two families TalkMate's cleanup models use are supported; any other value throws.
const PRE_TOKENIZERS = (() => {
  // LLAMA_VOCAB_PRE_TYPE_LLAMA3: numbers split into groups of up to 3 digits; a word found whole in
  // the vocabulary is taken as is, without merges (ignore_merges).
  const llama3 = {
    name: "llama3",
    regex: /(?:'[sS]|'[tT]|'[rR][eE]|'[vV][eE]|'[mM]|'[lL][lL]|'[dD])|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}{1,3}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+/gu,
    ignoreMerges: true,
  };
  // LLAMA_VOCAB_PRE_TYPE_QWEN2: every digit on its own.
  const qwen2 = {
    name: "qwen2",
    regex: /(?:'[sS]|'[tT]|'[rR][eE]|'[vV][eE]|'[mM]|'[lL][lL]|'[dD])|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+/gu,
    ignoreMerges: false,
  };
  const table = new Map();
  for (const pre of ["llama3", "llama-v3", "llama-bpe", "falcon3", "falcon-h1", "pixtral", "midm-2.0", "lfm2", "jina-v5-nano"]) table.set(pre, llama3);
  for (const pre of ["qwen2", "deepseek-r1-qwen", "kormo", "f2llmv2", "megrez"]) table.set(pre, qwen2);
  return table;
})();

// llama.cpp token types: 2 UNKNOWN, 3 CONTROL, 4 USER_DEFINED. These are the tokens
// llama_tokenize(parse_special = true) matches as whole special tokens.
const SPECIAL_TOKEN_TYPES = new Set([2, 3, 4]);
// Names llama.cpp always treats as end of generation (and as CONTROL), whatever their type says.
const EOG_NAMES = new Set(["<|eot_id|>", "<|im_end|>", "<|end|>", "<end_of_turn>", "<|endoftext|>", "<|eom_id|>", "<EOT>", "<|end_of_text|>"]);

export class GGUFBPETokenizer {
  constructor(meta) {
    const model = meta["tokenizer.ggml.model"];
    if (model !== "gpt2") throw new Error(`Unsupported tokenizer.ggml.model "${model}" (only byte-level BPE "gpt2" is supported)`);
    const preName = meta["tokenizer.ggml.pre"];
    const pre = PRE_TOKENIZERS.get(preName);
    if (!pre) throw new Error(`Unsupported tokenizer.ggml.pre "${preName}" (supported: ${[...PRE_TOKENIZERS.keys()].join(", ")})`);
    this.pre = pre.name;
    this.preRegex = pre.regex;
    this.ignoreMerges = pre.ignoreMerges;

    this.tokens = meta["tokenizer.ggml.tokens"];
    if (!Array.isArray(this.tokens) || this.tokens.length === 0) throw new Error("GGUF has no tokenizer.ggml.tokens");
    const merges = meta["tokenizer.ggml.merges"];
    if (!Array.isArray(merges)) throw new Error("GGUF has no tokenizer.ggml.merges");
    const types = meta["tokenizer.ggml.token_type"] || [];
    this.bosId = meta["tokenizer.ggml.bos_token_id"] ?? -1;
    this.eosId = meta["tokenizer.ggml.eos_token_id"] ?? -1;
    this.tokenToId = new Map();
    this.specialIds = new Set();
    this.isEog = new Set();
    if (this.eosId >= 0) this.isEog.add(this.eosId);

    for (let i = 0; i < this.tokens.length; i++) {
      const tok = this.tokens[i];
      this.tokenToId.set(tok, i);
      if (EOG_NAMES.has(tok)) {
        this.isEog.add(i);
        this.specialIds.add(i);
      } else if (SPECIAL_TOKEN_TYPES.has(types[i] ?? 1) && tok.length > 0) {
        this.specialIds.add(i);
      }
    }
    // Longest first, as llama.cpp partitions the text.
    const specials = [...this.specialIds].map((i) => this.tokens[i]).sort((a, b) => b.length - a.length);
    this.specialRegex = specials.length > 0
      ? new RegExp("(" + specials.map((s) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")).join("|") + ")", "g")
      : null;

    this.mergeRanks = new Map();
    for (let i = 0; i < merges.length; i++) {
      this.mergeRanks.set(merges[i], i);
    }
    this.bpeCache = new Map();
  }

  bpeWord(word) {
    let cached = this.bpeCache.get(word);
    if (cached) return cached;
    const bytes = UTF8_ENC.encode(word);
    let syms = new Array(bytes.length);
    for (let i = 0; i < bytes.length; i++) syms[i] = BYTE_TO_UNI[bytes[i]];
    if (this.ignoreMerges) {
      const whole = this.tokenToId.get(syms.join(""));
      if (whole !== undefined) {
        const ids = [whole];
        if (this.bpeCache.size < 8192) this.bpeCache.set(word, ids);
        return ids;
      }
    }
    while (syms.length > 1) {
      let bestRank = 0x7fffffff;
      let bestIdx = -1;
      for (let i = 0; i < syms.length - 1; i++) {
        const rank = this.mergeRanks.get(syms[i] + " " + syms[i + 1]);
        if (rank !== undefined && rank < bestRank) {
          bestRank = rank;
          bestIdx = i;
        }
      }
      if (bestIdx < 0) break;
      const merged = syms[bestIdx] + syms[bestIdx + 1];
      const next = [];
      let i = 0;
      while (i < syms.length) {
        if (i < syms.length - 1 && syms[i] === syms[bestIdx] && syms[i + 1] === syms[bestIdx + 1]) {
          next.push(merged);
          i += 2;
        } else {
          next.push(syms[i]);
          i += 1;
        }
      }
      syms = next;
    }
    const ids = [];
    for (const s of syms) {
      const id = this.tokenToId.get(s);
      if (id !== undefined) {
        ids.push(id);
        continue;
      }
      // As llama.cpp: a merged symbol missing from the vocabulary falls back to its bytes.
      for (const ch of s) {
        const byteId = this.tokenToId.get(ch);
        if (byteId === undefined) throw new Error(`Tokenizer has no token for byte symbol ${JSON.stringify(ch)}`);
        ids.push(byteId);
      }
    }
    if (this.bpeCache.size < 8192) this.bpeCache.set(word, ids);
    return ids;
  }

  encode(text) {
    const out = [];
    const parts = this.specialRegex ? text.split(this.specialRegex) : [text];
    for (const part of parts) {
      if (!part) continue;
      const specialId = this.tokenToId.get(part);
      if (specialId !== undefined && this.specialIds.has(specialId)) {
        out.push(specialId);
        continue;
      }
      const matches = part.match(this.preRegex);
      if (!matches) continue;
      for (const m of matches) {
        const ids = this.bpeWord(m);
        for (let i = 0; i < ids.length; i++) out.push(ids[i]);
      }
    }
    return out;
  }

  // The bytes a token stands for. Special tokens render as their text, as
  // llama_token_to_piece(special = true) does, so callers can see markers like <|im_end|>.
  tokenBytes(id) {
    if (id < 0 || id >= this.tokens.length) throw new Error(`Token id ${id} is outside the vocabulary`);
    const tok = this.tokens[id];
    if (this.specialIds.has(id)) return UTF8_ENC.encode(tok);
    const out = new Uint8Array(tok.length);
    let n = 0;
    for (const ch of tok) {
      const b = UNI_TO_BYTE.get(ch);
      if (b !== undefined) out[n++] = b;
    }
    return out.subarray(0, n);
  }

  decode(ids) {
    const parts = ids.map((id) => this.tokenBytes(id));
    const bytes = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
    let off = 0;
    for (const p of parts) { bytes.set(p, off); off += p.length; }
    return UTF8_DEC.decode(bytes);
  }
}
