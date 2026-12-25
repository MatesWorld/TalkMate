#!/usr/bin/env python3
"""Builds TalkMate's macOS Fluid Speech Pro package (huggingface.co/TalkMate/fluid-speech-pro-coreml)
from FluidVoice's .nemo, in the parakeet-tdt-0.6b-v3-coreml layout FluidAudio loads:

  Encoder.mlmodelc        int8 per-channel weights (fp16 compute), the extra block included
  Decoder.mlmodelc        fp16, Parakeet Ultra's 2-layer LSTM prediction network
  JointDecision.mlmodelc  fp16, token_id / token_prob / duration (TalkMate saves it as JointDecisionv3)
  Preprocessor.mlmodelc   FluidInference's Parakeet v3 preprocessor, as Fluid Speech Mini ships
  parakeet_vocab.json, config.json, LICENSE, NOTICE

Each converted part is checked against PyTorch. On an M4 the package scored 10.5% WER on accented
English (EdAcc) against 10.1% for the full-precision .nemo.

Python 3.11 with nemo_toolkit[asr], coremltools 9 and huggingface_hub, on macOS with Xcode:
    python convert_coreml.py fluid-speech-pro.nemo out/fluid-speech-pro-coreml
"""
import json
import os
import shutil
import subprocess
import sys

import coremltools as ct
import coremltools.optimize as cto
import numpy as np
import torch
from coremltools.converters.mil import Builder as mb
from coremltools.converters.mil.frontend.torch import ops as torch_ops
from huggingface_hub import hf_hub_download

sys.path.insert(0, os.path.dirname(__file__))
import fluid_speech_pro  # noqa: E402

BLANK = 8192
PREPROCESSOR = ("FluidInference/parakeet-tdt-0.6b-v3-coreml", "7dd20fe6b1797d35f5e3307e8b1732d9a178edfe")
SOURCE = "FluidVoice-Labs/fluid-speech-pro"
_cast = torch_ops._cast


def cast_length_one(context, node, dtype, dtype_name):
    """coremltools 9 calls int() on a folded [1] array, which numpy 2 refuses; take its item."""
    x = torch_ops._get_inputs(context, node, expected=1)[0]
    if x.can_be_folded_to_const() and np.ndim(x.val) > 0:
        context.add(mb.const(val=dtype(np.asarray(x.val).reshape(-1)[0]), name=node.name), node.name)
    else:
        _cast(context, node, dtype, dtype_name)


torch_ops._cast = cast_length_one


class Encoder(torch.nn.Module):
    def __init__(self, encoder):
        super().__init__()
        self.encoder = encoder

    def forward(self, mel, mel_length):
        encoded, length = self.encoder(audio_signal=mel, length=mel_length.long())
        return encoded, length.int()


class Decoder(torch.nn.Module):
    def __init__(self, decoder):
        super().__init__()
        self.embed, self.rnn = decoder.prediction["embed"], decoder.prediction["dec_rnn"].lstm

    def forward(self, targets, target_length, h_in, c_in):
        y, (h, c) = self.rnn(self.embed(targets.long()).transpose(0, 1), (h_in, c_in))
        return y.permute(1, 2, 0), h, c


class Joint(torch.nn.Module):
    def __init__(self, joint):
        super().__init__()
        self.enc, self.pred, self.head = joint.enc, joint.pred, joint.joint_net[-1]

    def forward(self, encoder_step, decoder_step):
        hidden = torch.relu(self.enc(encoder_step.transpose(1, 2)) + self.pred(decoder_step.transpose(1, 2)))
        logits = self.head(hidden)  # 8193 tokens (blank last), then 5 durations
        tokens, durations = logits[..., : BLANK + 1], logits[..., BLANK + 1 :]
        return (torch.argmax(tokens, -1, keepdim=True).int(), torch.softmax(tokens, -1).amax(-1, keepdim=True),
                torch.argmax(durations, -1, keepdim=True).int())


def convert(module, example, inputs, outputs, path, quantize=False):
    with torch.no_grad():
        traced = torch.jit.trace(module.eval(), example, check_trace=False)
    ml = ct.convert(traced, inputs=inputs, outputs=outputs, convert_to="mlprogram",
                    compute_precision=ct.precision.FLOAT16, minimum_deployment_target=ct.target.macOS15)
    if quantize:
        config = cto.coreml.OptimizationConfig(global_config=cto.coreml.OpLinearQuantizerConfig(
            mode="linear_symmetric", dtype="int8", granularity="per_channel", weight_threshold=2048))
        ml = cto.coreml.linear_quantize_weights(ml, config=config)
    package = f"{path}.mlpackage"
    ml.save(package)
    subprocess.run(["xcrun", "coremlcompiler", "compile", package, os.path.dirname(path)], check=True, capture_output=True)
    shutil.rmtree(package)
    return ct.models.CompiledMLModel(f"{path}.mlmodelc", compute_units=ct.ComputeUnit.CPU_ONLY)


def main(nemo, out):
    os.makedirs(out, exist_ok=True)
    model = fluid_speech_pro.load(nemo)
    model.encoder.freeze()
    rng = np.random.default_rng(0)
    tensor = lambda name, shape, dtype: ct.TensorType(name=name, shape=shape, dtype=dtype)

    encoder = Encoder(model.encoder)
    compiled = convert(encoder, (torch.randn(1, 128, 1501), torch.tensor([1501], dtype=torch.int32)),
                       [tensor("mel", (1, 128, 1501), np.float32), tensor("mel_length", (1,), np.int32)],
                       [ct.TensorType(name="encoder", dtype=np.float32), ct.TensorType(name="encoder_length", dtype=np.int32)],
                       f"{out}/Encoder", quantize=True)
    audio = torch.from_numpy(rng.normal(0, 0.05, 16000 * 7).astype(np.float32))[None]
    with torch.no_grad():
        mel, mel_length = model.preprocessor(input_signal=audio, length=torch.tensor([audio.shape[1]]))
        padded = torch.zeros(1, 128, 1501)
        padded[:, :, : mel.shape[2]] = mel
        ref, ref_length = encoder(padded, mel_length.int())
    got = compiled.predict({"mel": padded.numpy(), "mel_length": mel_length.int().numpy()})
    n = int(ref_length[0])
    a, b = got["encoder"][0, :, :n], ref[0, :, :n].numpy()
    print(f"Encoder: cosine to PyTorch {float((a * b).sum() / np.linalg.norm(a) / np.linalg.norm(b)):.4f}")

    decoder = Decoder(model.decoder)
    compiled = convert(decoder, (torch.tensor([[5]], dtype=torch.int32), torch.tensor([1], dtype=torch.int32),
                                 torch.randn(2, 1, 640), torch.randn(2, 1, 640)),
                       [tensor("targets", (1, 1), np.int32), tensor("target_length", (1,), np.int32),
                        tensor("h_in", (2, 1, 640), np.float32), tensor("c_in", (2, 1, 640), np.float32)],
                       [ct.TensorType(name=name, dtype=np.float32) for name in ("decoder", "h_out", "c_out")],
                       f"{out}/Decoder")
    h = rng.normal(0, 0.5, (2, 1, 640)).astype(np.float32)
    got = compiled.predict({"targets": np.array([[17]], np.int32), "target_length": np.array([1], np.int32), "h_in": h, "c_in": h})
    with torch.no_grad():
        g, _ = model.decoder.predict(torch.tensor([[17]]), (torch.from_numpy(h), torch.from_numpy(h)), add_sos=False, batch_size=1)
    print(f"Decoder: largest difference from PyTorch {float(np.abs(got['decoder'][0, :, 0] - g[0, -1].numpy()).max()):.4f}")

    joint = Joint(model.joint)
    compiled = convert(joint, (torch.randn(1, 1024, 1), torch.randn(1, 640, 1)),
                       [tensor("encoder_step", (1, 1024, 1), np.float32), tensor("decoder_step", (1, 640, 1), np.float32)],
                       [ct.TensorType(name=n, dtype=t) for n, t in [("token_id", np.int32), ("token_prob", np.float32), ("duration", np.int32)]],
                       f"{out}/JointDecision")
    same = 0
    for _ in range(200):
        x = {"encoder_step": rng.normal(0, 1, (1, 1024, 1)).astype(np.float32),
             "decoder_step": rng.normal(0, 1, (1, 640, 1)).astype(np.float32)}
        with torch.no_grad():
            want = joint(torch.from_numpy(x["encoder_step"]), torch.from_numpy(x["decoder_step"]))[0]
        same += int(compiled.predict(x)["token_id"].flat[0] == int(want.flatten()[0]))
    print(f"JointDecision: same token as PyTorch on {same}/200 random steps")

    repo, revision = PREPROCESSOR
    for name in ["parakeet_vocab.json"] + [f"Preprocessor.mlmodelc/{f}" for f in
                                           ("analytics/coremldata.bin", "coremldata.bin", "metadata.json", "model.mil", "weights/weight.bin")]:
        os.makedirs(os.path.dirname(f"{out}/{name}") or out, exist_ok=True)
        shutil.copy(hf_hub_download(repo, name, revision=revision), f"{out}/{name}")
    shutil.copy(hf_hub_download(SOURCE, "LICENSE"), f"{out}/LICENSE")
    with open(f"{out}/NOTICE", "w") as notice:
        notice.write("Fluid Speech Pro by FluidVoice (https://huggingface.co/FluidVoice-Labs/fluid-speech-pro), CC BY 4.0.\n"
                     "Built on NVIDIA Parakeet TDT 0.6B v3 and Moondream Parakeet Ultra, both CC BY 4.0.\n"
                     "Converted to Core ML by TalkMate (8-bit encoder weights). The preprocessor is FluidInference's\n"
                     "Parakeet TDT 0.6B v3 Core ML preprocessor (CC BY 4.0).\n")
    json.dump({
        "model_id": "fluid-speech-pro", "name": "Fluid Speech Pro", "source": "https://huggingface.co/FluidVoice-Labs/fluid-speech-pro",
        "license": "CC-BY-4.0", "minimum_os": {"macOS": "15.0"}, "audio": {"sample_rate": 16000, "window_seconds": 15},
        "vocabulary": "parakeet_vocab.json", "vocab_size": 8192,
        "contract": "Same inputs, outputs and tokenizer as parakeet-tdt-0.6b-v3-coreml (Preprocessor, Encoder, Decoder, JointDecision).",
        "components": {"Encoder.mlmodelc": "int8 per-channel weights, extra pre-conformer block included",
                       "Decoder.mlmodelc": "fp16", "JointDecision.mlmodelc": "fp16",
                       "Preprocessor.mlmodelc": f"{repo}@{revision}"},
    }, open(f"{out}/config.json", "w"), indent=2)
    print(f"wrote {out}")


if __name__ == "__main__":
    main(*sys.argv[1:3])
