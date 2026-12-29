# /// script
# requires-python = ">=3.11"
# dependencies = ["numpy", "torch>=2.6", "gguf==0.19.0"]
# ///
"""Build an importable Cohere Transcribe 2 Q8_0 with a second English decoder.

Run `uv run scripts/cohere-context/convert_gguf.py` from the TalkMate checkout.
Allow 6 GB of free space. Use --base and --adapter to reuse local files.

Inputs (Apache 2.0), checked by SHA-256 before loading:
https://huggingface.co/handy-computer/cohere-transcribe-2.0-gguf
https://huggingface.co/diarize-io/cohere-transcribe-2.0-context-lora (v2.3)
The base tensors stay byte-identical for dictations without hints and retries.
Import the output with ServeMate's Add a model. Select that speech model
and English in TalkMate. No changes are needed to Personal Vocabulary.
"""

import argparse
import hashlib
import json
import tempfile
import traceback
import urllib.request
from pathlib import Path

import gguf
import torch


def verify(path, expected):
    with path.open("rb") as source:
        if hashlib.file_digest(source, "sha256").hexdigest() != expected:
            raise ValueError(f"Unexpected model version: {path}")


def inputs(base, adapter, folder):
    catalogue = Path(__file__).resolve().parents[2] / "server/src/catalogue.json"
    models = json.loads(catalogue.read_text(encoding="utf-8"))["models"]
    full = next(model for model in models if model["id"] == "cohere_transcribe_2")
    files = {
        "base": (base, full["url"], full["sha256"]),
        "adapter": (
            adapter,
            "https://huggingface.co/diarize-io/cohere-transcribe-2.0-context-lora/"
            "resolve/6fe5dcfca1769f6be9ade84d7d0577d6f46d083e/weights.pt",
            "e1b22e6c2bd59a56515c4ed2a7914f0416cbcd418d463e7bb98824c4ac22116a",
        ),
    }
    # Check local inputs before starting either download.
    paths = {}
    for name, (path, url, expected) in sorted(files.items(), key=lambda item: item[1][0] is None):
        if path is None:
            path = folder / url.rsplit("/", 1)[1]
            print(f"Downloading {path.name}...", flush=True)
            urllib.request.urlretrieve(url, path)
        verify(path, expected)
        paths[name] = path
    return paths["base"], paths["adapter"]


def context_weights(reader, adapter):
    tensors = {t.name: t for t in reader.tensors}
    embed = tensors["dec.embed.token.weight"]
    context_id = reader.fields["stt.cohere_v2.prompt.prefix_token_ids"].contents()[1]
    row = adapter.pop("model.decoder.embed_tokens.parametrizations.weight.0.row")
    data = embed.data.copy()
    data[context_id] = gguf.quantize(row.float().numpy().reshape(1, -1), embed.tensor_type)[0]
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
                a, b = (adapter.pop(f"{key}.lora_{part}.default.weight").float().numpy() for part in "AB")
                name = f"{proj}_proj" if group == "mlp" else proj
                if name == "o":
                    name = "out"
                t = tensors[f"dec.blocks.{layer}.{block}.{name}.weight"]
                base = gguf.dequantize(t.data, t.tensor_type)
                yield t, gguf.quantize(base + 2 * (b @ a), t.tensor_type)
    if adapter:
        raise ValueError("Unexpected adapter tensors")


def convert(base, adapter, output):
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
    try:
        writer.write_header_to_file()
        writer.write_kv_data_to_file()
        writer.write_tensors_to_file()
    finally:
        writer.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--base", type=Path)
    parser.add_argument("--adapter", type=Path)
    parser.add_argument("--output", type=Path, default=Path("Cohere-Context.gguf"))
    args = parser.parse_args()
    if args.output.exists():
        parser.error(f"{args.output} already exists")
    with tempfile.TemporaryDirectory(dir=args.output.parent) as tmp:
        folder = Path(tmp)
        base, adapter = inputs(args.base, args.adapter, folder)
        result = folder / "context.gguf"
        try:
            convert(base, adapter, result)
        except Exception as error:
            # Release references to the memory-mapped input before Windows
            # removes temporary downloads, preserving the conversion error.
            traceback.clear_frames(error.__traceback__)
            raise
        result.rename(args.output)
    print(f"Ready to import in ServeMate: {args.output.resolve()}")
