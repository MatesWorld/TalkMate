#!/usr/bin/env python3
"""Builds TalkMate's Windows and Linux Fluid Speech Pro GGUF (huggingface.co/TalkMate/fluid-speech-pro-gguf)
for transcribe.cpp, Q8_0 linears like Handy's Parakeet GGUFs.

Handy's Parakeet Ultra Q8_0 GGUF is the template: Pro is Parakeet TDT 0.6B v3 with Ultra's decoder and
joint, so tensor names, shapes, types, tokenizer and frontend settings carry over, and every weight is
replaced by Pro's own. Pro's extra block becomes `enc.pre_block.*`, announced by
`stt.parakeet.encoder.pre_block_kernel`; only TalkMate's patched transcribe.cpp
(src-tauri/vendor/transcribe-cpp-sys) runs it, and an unpatched one would silently skip it. Ultra-only
parts are left out (VAD head, long-form segmenter, kestrel length masking, global symbol budget), so
Pro decodes as NeMo decodes it. On an M4 it scored 10.2% WER on accented English (EdAcc), CPU, against
10.1% for the full-precision .nemo.

Python 3.11 with nemo_toolkit[asr] and gguf:
    hf download handy-computer/parakeet-ultra-gguf parakeet-ultra-Q8_0.gguf \
        --revision a1539be1b849ea7463b88343e5277b373d0c4ea9 --local-dir .
    python convert_gguf.py fluid-speech-pro.nemo parakeet-ultra-Q8_0.gguf fluid-speech-pro-Q8_0.gguf
"""
import os, sys

import numpy as np
from gguf import GGMLQuantizationType, GGUFReader, GGUFValueType, GGUFWriter, quants

sys.path.insert(0, os.path.dirname(__file__))
from fluid_speech_pro import state_dict as state_dict_of  # noqa: E402

nemo, template_path, out = sys.argv[1:4]
state = {k: v.float().numpy() for k, v in state_dict_of(nemo).items()}
template = GGUFReader(template_path)
DROP_KEYS = ("stt.parakeet.vad.", "stt.parakeet.segmenter.", "stt.parakeet.encoder.length_masking",
             "stt.parakeet.tdt.symbol_budget")
GENERAL = {"general.name": "Fluid Speech Pro", "general.author": "FluidVoice", "general.organization": "FluidVoice-Labs",
           "general.repo_url": "https://huggingface.co/FluidVoice-Labs/fluid-speech-pro", "stt.variant": "tdt-0.6b-fluid-speech-pro"}
LAYER = {"norm_ff1": "norm_feed_forward1", "ff1.linear1": "feed_forward1.linear1", "ff1.linear2": "feed_forward1.linear2",
         "norm_attn": "norm_self_att", "attn.linear_q": "self_attn.linear_q", "attn.linear_k": "self_attn.linear_k",
         "attn.linear_v": "self_attn.linear_v", "attn.linear_out": "self_attn.linear_out", "attn.linear_pos": "self_attn.linear_pos",
         "attn.pos_bias_u": "self_attn.pos_bias_u", "attn.pos_bias_v": "self_attn.pos_bias_v", "norm_conv": "norm_conv",
         "conv.pointwise1": "conv.pointwise_conv1", "conv.depthwise": "conv.depthwise_conv", "conv.pointwise2": "conv.pointwise_conv2",
         "conv.bn": "conv.batch_norm", "norm_ff2": "norm_feed_forward2", "ff2.linear1": "feed_forward2.linear1",
         "ff2.linear2": "feed_forward2.linear2", "norm_out": "norm_out"}


def nemo_value(name):
    """Pro's weight for a template tensor name, in PyTorch layout (which is ggml's ne order reversed)."""
    if name.startswith("enc.pre_encode."):
        return state["encoder." + name[4:]]
    if name.startswith("enc.blocks."):
        _, _, i, rest = name.split(".", 3)
        part, leaf = rest.rsplit(".", 1)
        if part == "attn" and leaf.startswith("pos_bias"):
            return state[f"encoder.layers.{i}.self_attn.{leaf}"]
        return state[f"encoder.layers.{i}.{LAYER[part]}.{leaf}"]
    if name == "pred.embed.weight":
        return state["decoder.prediction.embed.weight"]
    if name.startswith("pred.lstm."):
        _, _, layer, leaf = name.split(".")
        p = f"decoder.prediction.dec_rnn.lstm."
        if leaf == "Wx":
            return state[f"{p}weight_ih_l{layer}"]
        if leaf == "Wh":
            return state[f"{p}weight_hh_l{layer}"]
        return state[f"{p}bias_ih_l{layer}"] + state[f"{p}bias_hh_l{layer}"]  # transcribe.cpp sums the two
    joint = {"joint.enc.weight": "joint.enc.weight", "joint.enc.bias": "joint.enc.bias", "joint.pred.weight": "joint.pred.weight",
             "joint.pred.bias": "joint.pred.bias", "joint.out.weight": "joint.joint_net.2.weight", "joint.out.bias": "joint.joint_net.2.bias"}
    return state[joint[name]]


def encode(values, kind):
    values = np.ascontiguousarray(values, dtype=np.float32)
    if kind == GGMLQuantizationType.Q8_0:
        return quants.quantize(values, kind)
    return values.astype(np.float16 if kind == GGMLQuantizationType.F16 else np.float32)


writer = GGUFWriter(out, arch="parakeet")
for key, field in template.fields.items():
    if key.startswith("GGUF.") or key == "general.architecture" or key.startswith(DROP_KEYS):
        continue
    vtype = field.types[0]
    if key in GENERAL:
        writer.add_key_value(key, GENERAL[key], GGUFValueType.STRING)
    elif vtype == GGUFValueType.ARRAY:
        writer.add_key_value(key, field.contents(), vtype, sub_type=field.types[-1])
    else:
        writer.add_key_value(key, field.contents(), vtype)
writer.add_key_value("stt.parakeet.encoder.pre_block_kernel", 15, GGUFValueType.INT32)
writer.add_key_value("stt.parakeet.encoder.pre_block_dim", 1024, GGUFValueType.INT32)

worst = 0.0
for t in template.tensors:
    if t.name.startswith("vad."):
        continue
    kind = t.tensor_type
    shape = [int(x) for x in t.shape][::-1]  # ggml ne -> PyTorch
    values = nemo_value(t.name).reshape(shape)
    writer.add_tensor(t.name, encode(values, kind), raw_dtype=kind)
    if t.name.startswith("pred.") or t.name.startswith("joint."):
        ultra = np.asarray(t.data)
        if kind == GGMLQuantizationType.Q8_0:
            ultra = quants.dequantize(ultra, kind)
        worst = max(worst, float(np.linalg.norm(ultra.reshape(shape) - values) / np.linalg.norm(values)))
for leaf, nemo_name, kind in [("norm.weight", "ln.weight", GGMLQuantizationType.F32), ("norm.bias", "ln.bias", GGMLQuantizationType.F32),
                              ("down.weight", "down.weight", GGMLQuantizationType.Q8_0), ("down.bias", "down.bias", GGMLQuantizationType.F32),
                              ("mix.weight", "mix.weight", GGMLQuantizationType.F32), ("mix.bias", "mix.bias", GGMLQuantizationType.F32),
                              ("up.weight", "up.weight", GGMLQuantizationType.Q8_0), ("up.bias", "up.bias", GGMLQuantizationType.F32)]:
    writer.add_tensor(f"enc.pre_block.{leaf}", encode(state[f"encoder.fv_insert.{nemo_name}"], kind), raw_dtype=kind)
writer.write_header_to_file()
writer.write_kv_data_to_file()
writer.write_tensors_to_file()
writer.close()
print(f"wrote {out}; Pro's decoder/joint differ from Ultra's by at most {100 * worst:.2f}% (Q8_0 rounding is ~0.5%)")
