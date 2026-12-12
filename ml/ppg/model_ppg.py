"""Track A PPG-CNN v0 model for BioAISoC (100% RTL v0 compatible — zero RTL edits!).

Architecture (matches Master Guide Table III & Figure III):
  - Input  : (B, 4, 256) INT8 scaled by 2^-5 [PPG, ACC_x, ACC_y, ACC_z]
  - conv0  : 4  -> 16, Kw=5, pad=2, BN, ReLU, MaxPool(2) -> (B, 16, 128) | ifmap out = (128+4)*16 = 2,112 B <= 4,096 B
  - conv1  : 16 -> 32, Kw=5, pad=2, BN, ReLU, MaxPool(2) -> (B, 32,  64) | ifmap out = ( 64+2)*32 = 2,112 B <= 4,096 B
  - conv2  : 32 -> 48, Kw=3, pad=1, BN, ReLU, MaxPool(2) -> (B, 48,  32) | ifmap out = ( 32+2)*48 = 1,632 B <= 4,096 B
  - conv3  : 48 -> 64, Kw=3, pad=1, BN, ReLU, GAP(32)    -> (B, 64)      | GAP sum over 32 positions <= 4,064 (uint16)
  - fc1    : 64 -> 32, ReLU (on RTL v0: F_ROW_COMBINE|F_GAP_IN with 4 zero RR cols -> 0 RTL edits!)
  - fc2    : 32 -> 1, linear (F_OUT_INT32, F_ARGMAX=0) -> HR_raw = scale * y_i32 + HR_OFFSET (80 BPM)

Total INT8 weights: 18,752 B (18.31 KB) | Total MACs: 1,161,248 (~1.16M)
"""
from __future__ import annotations

from dataclasses import dataclass
from typing import Tuple

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

HR_OFFSET_BPM = 80.0
PPG_GAP_LEN = 32


@dataclass
class PPGModelConfig:
    name: str = "PPG_CNN_v0"
    in_ch: int = 4
    channels: Tuple[int, int, int, int] = (16, 32, 48, 64)
    kernels: Tuple[int, int, int, int] = (5, 5, 3, 3)
    fc1_out: int = 32
    dropout: float = 0.15


PPG_V0_CONFIG = PPGModelConfig()


class PPGNetV0(nn.Module):
    """RTL-v0-compatible 1D-CNN for continuous wearable HR regression (BPM)."""

    def __init__(self, cfg: PPGModelConfig = PPG_V0_CONFIG):
        super().__init__()
        self.cfg = cfg
        c0, c1, c2, c3 = cfg.channels
        k0, k1, k2, k3 = cfg.kernels

        self.conv0 = nn.Conv1d(cfg.in_ch, c0, k0, padding=k0 // 2, bias=True)
        self.bn0 = nn.BatchNorm1d(c0)
        self.conv1 = nn.Conv1d(c0, c1, k1, padding=k1 // 2, bias=True)
        self.bn1 = nn.BatchNorm1d(c1)
        self.conv2 = nn.Conv1d(c1, c2, k2, padding=k2 // 2, bias=True)
        self.bn2 = nn.BatchNorm1d(c2)
        self.conv3 = nn.Conv1d(c2, c3, k3, padding=k3 // 2, bias=True)
        self.bn3 = nn.BatchNorm1d(c3)

        self.drop = nn.Dropout(cfg.dropout)
        self.fc1 = nn.Linear(c3, cfg.fc1_out, bias=True)
        self.fc2 = nn.Linear(cfg.fc1_out, 1, bias=True)

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        """x: [B, 4, 256] float32 -> predicted HR offset (BPM - HR_OFFSET_BPM) [B]."""
        h = F.max_pool1d(F.relu(self.bn0(self.conv0(x))), 2, 2)
        h = F.max_pool1d(F.relu(self.bn1(self.conv1(h))), 2, 2)
        h = F.max_pool1d(F.relu(self.bn2(self.conv2(h))), 2, 2)
        h = F.relu(self.bn3(self.conv3(h)))
        gap = h.mean(dim=-1)
        h1 = F.relu(self.fc1(self.drop(gap)))
        out = self.fc2(h1).squeeze(-1)
        return out

    def count_int8_weight_bytes(self) -> int:
        c0, c1, c2, c3 = self.cfg.channels
        k0, k1, k2, k3 = self.cfg.kernels
        return (
            c0 * self.cfg.in_ch * k0
            + c1 * c0 * k1
            + c2 * c1 * k2
            + c3 * c2 * k3
            + self.cfg.fc1_out * c3
            + 1 * self.cfg.fc1_out
        )


def log_cosh_loss(pred: torch.Tensor, target: torch.Tensor) -> torch.Tensor:
    """Smooth L1-like LogCosh loss (Burrello et al., IEEE TBioCAS 2022)."""
    diff = pred - target
    # Numerically stable log(cosh(x)) = |x| + softplus(-2|x|) - log(2)
    ad = torch.abs(diff)
    return torch.mean(ad + F.softplus(-2.0 * ad) - 0.6931471805599453)


def physiological_postprocess(hr_pred: np.ndarray, max_delta: float = 12.0, hist_len: int = 10) -> np.ndarray:
    """5-line physiological HR rate-of-change clamp on CPU (Burrello et al. 2022).

    Clamps sudden single-step jumps (2 s stride) to +/- max_delta BPM around the
    moving mean of the last `hist_len` accepted HR estimates.
    """
    out = np.empty_like(hr_pred, dtype=np.float64)
    for i in range(len(hr_pred)):
        if i == 0:
            out[i] = float(hr_pred[i])
        else:
            ref = float(np.mean(out[max(0, i - hist_len) : i]))
            out[i] = float(np.clip(hr_pred[i], ref - max_delta, ref + max_delta))
    return out.astype(np.float32)


if __name__ == "__main__":
    net = PPGNetV0()
    x = torch.randn(4, 4, 256)
    y = net(x)
    print(f"{net.cfg.name}: out={tuple(y.shape)}, INT8_weights={net.count_int8_weight_bytes()} B ({net.count_int8_weight_bytes()/1024:.2f} KB)")
