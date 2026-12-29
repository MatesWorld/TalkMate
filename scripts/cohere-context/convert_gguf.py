"""Build an importable Cohere Transcribe 2 Q8_0 with a second English decoder.

With Python 3.11+, numpy, torch and gguf==0.19.0, run
python convert_gguf.py cohere-transcribe-2.0-Q8_0.gguf weights.pt cohere-context.gguf

Inputs (Apache 2.0), checked by SHA-256 before loading:
https://huggingface.co/handy-computer/cohere-transcribe-2.0-gguf
https://huggingface.co/diarize-io/cohere-transcribe-2.0-context-lora (v2.3)
The base tensors stay byte-identical for dictations without hints and retries.
Import the output with ServeMate's Add a model and select English in TalkMate.
"""

import argparse
import hashlib
from pathlib import Path

import gguf
import numpy as np
import torch


def check(path, expected):
    with path.open("rb") as source:
        if hashlib.file_digest(source, "sha256").hexdigest() != expected:
            raise ValueError(f"Unexpected model version: {path}")


def context_weights(reader, adapter):
    tensors = {t.name: t for t in reader.tensors}
    embed = tensors["dec.embed.token.weight"]
    context_id = reader.fields["stt.cohere_v2.prompt.prefix_token_ids"].contents()[1]
    row = adapter.pop("model.decoder.embed_tokens.parametrizations.weight.0.row")
    data = embed.data.copy()
    data[context_id] = gguf.quantize(row.numpy().reshape(1, -1), embed.tensor_type)[0]
    yield embed, data

    # Diarize trains rank 32 with alpha 64 on the 11 projections in each layer.
    for layer in range(8):
        for group, block, projections in (
            ("self_attn", "self_attn", ("q", "k", "v", "o")),
            ("encoder_attn", "cross_attn", ("q", "k", "v", "o")),
            ("mlp", "ffn", ("gate", "up", "down")),
        ):
            for proj in projections:
                key = f"model.decoder.layers.{layer}.{group}.{proj}_proj"
                a, b = (adapter.pop(f"{key}.lora_{part}.default.weight").numpy() for part in "AB")
                name = f"{proj}_proj" if group == "mlp" else proj
                if name == "o":
                    name = "out"
                t = tensors[f"dec.blocks.{layer}.{block}.{name}.weight"]
                base = gguf.dequantize(t.data, t.tensor_type)
                yield t, gguf.quantize(base + 2 * (b @ a), t.tensor_type)
    if adapter:
        raise ValueError("Unexpected adapter tensors")


def convert(base, adapter, output):
    if output.exists():
        raise FileExistsError(output)
    check(base, "5541edf296d1c2eac72aa299d653ad750dc1161c8986e1a3df560c3f1507d9ca")
    check(adapter, "e1b22e6c2bd59a56515c4ed2a7914f0416cbcd418d463e7bb98824c4ac22116a")
    model = gguf.GGUFReader(base)
    weights = torch.load(adapter, weights_only=True, map_location="cpu")["weights"]
    writer = gguf.GGUFWriter(output, arch="cohere_v2")
    for key, field in model.fields.items():
        if key.startswith("GGUF.") or key in ("general.architecture", "general.name"):
            continue
        writer.add_key_value(key, field.contents(), field.types[0], sub_type=field.types[-1])
    writer.add_name("Cohere Transcribe 2 with Diarize Context v2.3")
    for t in model.tensors:
        writer.add_tensor(t.name, t.data, raw_dtype=t.tensor_type)
    for t, data in context_weights(model, weights):
        writer.add_tensor("context." + t.name, data, raw_dtype=t.tensor_type)
    writer.write_header_to_file()
    writer.write_kv_data_to_file()
    writer.write_tensors_to_file()
    writer.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("base", "adapter", "output"):
        parser.add_argument(arg, type=Path)
    args = parser.parse_args()
    convert(args.base, args.adapter, args.output)
