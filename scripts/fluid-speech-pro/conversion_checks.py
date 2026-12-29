"""Smoke checks against PyTorch before assembling the Core ML package."""
import numpy as np


def check_encoder(actual, length, reference, n):
    # Allow some drift from int8 weights, but compare exactly the unpadded frames.
    if length != n or not 0 < n <= reference.shape[-1] or actual.shape != reference.shape:
        raise ValueError("Encoder shape or length differs from PyTorch")
    a, b = actual[..., :n], reference[..., :n]
    with np.errstate(divide="ignore", invalid="ignore"):
        cosine = (a * b).sum() / np.linalg.norm(a) / np.linalg.norm(b)
    print(f"Encoder: cosine to PyTorch {cosine:.4f}")
    if not np.isfinite(cosine) or cosine < 0.95:
        raise ValueError("Encoder cosine must be at least 0.95")


def check_decoder(actual, reference):
    # The fp16 decoder's bounded LSTM output should stay within 1% of unit scale.
    if actual.shape != reference.shape:
        raise ValueError("Decoder shape differs from PyTorch")
    error = np.abs(actual - reference).max()
    print(f"Decoder: largest difference from PyTorch {error:.4f}")
    if not np.isfinite(error) or error > 0.01:
        raise ValueError("Decoder absolute error must be at most 0.01")


def check_tokens(same, steps):
    if type(same) is not int or type(steps) is not int or not 0 <= same <= steps or steps == 0:
        raise ValueError("Expected integer token counts with 0 <= matches <= positive steps")
    # Near-tied logits can swap at fp16 precision. Allow at most 1 in 100.
    print(f"JointDecision: same token as PyTorch on {same}/{steps} random steps")
    if same / steps < 0.99:
        raise ValueError("JointDecision must match at least 99% of tokens")
