"""Loads FluidVoice's Fluid Speech Pro (.nemo) for conversion: NVIDIA NeMo's Parakeet TDT 0.6B v3
plus the residual block FluidVoice adds after the subsampling (`encoder.fv_insert`), which a plain
`ASRModel.restore_from` rejects as an unexpected key.

    hf download FluidVoice-Labs/fluid-speech-pro fluid-speech-pro.nemo --local-dir .
"""
import os
import tarfile
import tempfile

import torch
from nemo.collections.asr.models import ASRModel


class PreBlock(torch.nn.Module):
    """x + up(GELU(depthwise(down(LayerNorm(x))))) on the subsampled frames, x: [batch, time, width]."""

    def __init__(self, width, dim, kernel):
        super().__init__()
        self.ln = torch.nn.LayerNorm(width)
        self.down = torch.nn.Linear(width, dim)
        self.mix = torch.nn.Conv1d(dim, dim, kernel, padding=kernel // 2, groups=dim)
        self.up = torch.nn.Linear(dim, width)

    def forward(self, x):
        h = self.down(self.ln(x)).transpose(1, 2)
        return x + self.up(torch.nn.functional.gelu(self.mix(h)).transpose(1, 2))


def state_dict(nemo_path):
    """Every tensor in the .nemo, the block's included."""
    with tarfile.open(nemo_path) as tar, tempfile.TemporaryDirectory() as tmp:
        member = next(m for m in tar.getmembers() if os.path.basename(m.name) == "model_weights.ckpt")
        tar.extract(member, tmp, filter="data")
        return torch.load(os.path.join(tmp, member.name), map_location="cpu", weights_only=True)


def load(nemo_path):
    """The model in eval mode on the CPU, with the block running on pre_encode's output."""
    model = ASRModel.restore_from(nemo_path, map_location="cpu", strict=False)
    spec = model.cfg.fluid_speech
    encoder = model.encoder
    encoder.fv_insert = PreBlock(encoder.d_model, spec.insert_dim, spec.insert_kernel)

    def after_pre_encode(module, args, out):
        if isinstance(out, tuple):
            return (encoder.fv_insert(out[0]),) + tuple(out[1:])
        return encoder.fv_insert(out)

    encoder.pre_encode.register_forward_hook(after_pre_encode)
    model.load_state_dict(state_dict(nemo_path), strict=True)
    return model.eval()
