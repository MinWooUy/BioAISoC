"""Bit-exact Shift-Only QAT primitives matching BioAISoC hw_contract.h.

Hardware arithmetic rules (single source of truth = model/c_ref/include/hw_contract.h):
  - Symmetric INT8 weights:  W_q in [-127, 127]
  - Unsigned-like post-ReLU: y_q in [0, 127] (signed int8_t)
  - Requantisation: Round Half Up arithmetic right shift
        y = floor((acc + 2^(s - 1)) / 2^s)   for s in [1, 31]
        y = acc                              for s == 0
    NO negative shift (left shift is forbidden by contract!).
"""
from __future__ import annotations

import math
from typing import Tuple

import numpy as np
import torch
import torch.nn as nn

HW_SHIFT_MAX = 31


def round_half_up_ste(x: torch.Tensor) -> torch.Tensor:
    """Round Half Up: floor(x + 0.5) with Straight-Through Estimator (STE).

    NEVER use torch.round() — PyTorch uses Round-Half-to-Even which causes +/-1 LSB
    mismatches against C/RTL hw_rshift_round() at exact 0.5 boundaries!
    Uses `y + (x - x.detach())` instead of `x + (y - x).detach()` because
    `x - x.detach()` is bit-exact 0.0 in IEEE-754, preventing float dust at .5 boundaries.
    """
    y = torch.floor(x + 0.5)
    if not torch.is_grad_enabled():
        return y
    return y + (x - x.detach())


def rshift_round_ste(acc: torch.Tensor, shift: torch.Tensor) -> torch.Tensor:
    """Exact bit-for-bit float-domain mirror of hw_rshift_round(acc, s) with STE.

    For integer-valued acc and integer shift s in [0, 31]:
      (acc + 2^(s-1)) >> s == floor(acc / 2^s + 0.5) for both + and - acc!
    """
    div = torch.pow(2.0, shift.to(acc.dtype))
    return round_half_up_ste(acc / div)


def hw_rshift_round_np(acc: np.ndarray, shift: np.ndarray) -> np.ndarray:
    """Pure int64 NumPy implementation of hw_rshift_round(acc, s) for s in [0, 31]."""
    acc_i64 = acc.astype(np.int64)
    s_i64 = shift.astype(np.int64)
    out = np.empty_like(acc_i64)
    zero_mask = (s_i64 == 0)
    if np.any(zero_mask):
        out = np.where(zero_mask, acc_i64, 0)
    pos_s = np.where(zero_mask, 1, s_i64)
    shifted = (acc_i64 + (np.int64(1) << (pos_s - 1))) >> pos_s
    return np.where(zero_mask, acc_i64, shifted)


def hw_relu_clamp_i8_np(x: np.ndarray) -> np.ndarray:
    return np.clip(x, 0, 127).astype(np.int8)


def fold_conv1d_bn(conv: nn.Conv1d, bn: nn.BatchNorm1d) -> Tuple[torch.Tensor, torch.Tensor]:
    """Algebraically fold BatchNorm1d into Conv1d weights and bias (exact)."""
    with torch.no_grad():
        gamma = bn.weight.detach()
        beta = bn.bias.detach()
        mean = bn.running_mean.detach()
        var = bn.running_var.detach()
        inv_std = gamma / torch.sqrt(var + bn.eps)

        w_fold = conv.weight.detach() * inv_std.view(-1, 1, 1)
        b_orig = conv.bias.detach() if conv.bias is not None else torch.zeros_like(mean)
        b_fold = beta + (b_orig - mean) * inv_std
    return w_fold.clone(), b_fold.clone()


def po2_exp_per_channel(w: torch.Tensor, min_exp: int = -16, max_exp: int = 31) -> torch.Tensor:
    """Compute per-channel power-of-2 integer exponent k_w[c] so max|w[c]| * 2^k_w[c] <= 127."""
    with torch.no_grad():
        flat = w.detach().abs().reshape(w.shape[0], -1)
        amax = flat.max(dim=1).values.clamp(min=1e-12)
        k = torch.floor(torch.log2(127.0 / amax)).to(torch.int64)
        return k.clamp(min=min_exp, max=max_exp)


def po2_exp_per_tensor(w: torch.Tensor, min_exp: int = -16, max_exp: int = 31) -> int:
    """Compute single common power-of-2 exponent k_w across the entire tensor (used for FC2)."""
    with torch.no_grad():
        amax = float(w.detach().abs().max().item())
        amax = max(amax, 1e-12)
        k = int(math.floor(math.log2(127.0 / amax)))
        return max(min_exp, min(max_exp, k))
