"""Hardware-aligned 1D-CNN architectures for BioAISoC ECG classification (W1 & W2).

Both models strictly satisfy BioAISoC RTL v0 hw_contract.h limits:
  - Conv0..2: padding='same' (odd Kw = 7, 5, 3) + BN + ReLU + MaxPool1d(2)
  - Conv3:    padding='same' (Kw = 3) + BN + ReLU + GAP (1/45 absorbed into FC1 at QAT)
  - FC1:      concat(GAP, 4 RR features) -> Linear + ReLU (no BN, matches F_ROW_COMBINE)
  - FC2:      Linear -> 4 raw logits (N, S, V, F; matches F_OUT_INT32 | F_ARGMAX)
"""
from __future__ import annotations

from dataclasses import dataclass
from typing import Tuple

import torch
import torch.nn as nn
import torch.nn.functional as F


@dataclass(frozen=True)
class ECGModelConfig:
    name: str
    channels: Tuple[int, int, int, int]
    kernels: Tuple[int, int, int, int] = (7, 5, 3, 3)
    fc1_out: int = 32
    rr_dim: int = 4
    num_classes: int = 4
    dropout: float = 0.25
    gap_dropout: float = 0.30


W1_CONFIG = ECGModelConfig(
    name="W1_ecg_rr",
    channels=(16, 32, 64, 64),
    kernels=(7, 5, 3, 3),
    fc1_out=32,
    dropout=0.25,
    gap_dropout=0.30,
)

W2_CONFIG = ECGModelConfig(
    name="W2_ecg_tiny",
    channels=(8, 16, 32, 32),
    kernels=(7, 5, 3, 3),
    fc1_out=16,
    dropout=0.15,
    gap_dropout=0.20,
)


class ECGNet(nn.Module):
    def __init__(self, cfg: ECGModelConfig = W1_CONFIG):
        super().__init__()
        self.cfg = cfg
        c0, c1, c2, c3 = cfg.channels
        k0, k1, k2, k3 = cfg.kernels

        self.conv0 = nn.Conv1d(1, c0, k0, padding=k0 // 2, bias=True)
        self.bn0 = nn.BatchNorm1d(c0)

        self.conv1 = nn.Conv1d(c0, c1, k1, padding=k1 // 2, bias=True)
        self.bn1 = nn.BatchNorm1d(c1)

        self.conv2 = nn.Conv1d(c1, c2, k2, padding=k2 // 2, bias=True)
        self.bn2 = nn.BatchNorm1d(c2)

        self.conv3 = nn.Conv1d(c2, c3, k3, padding=k3 // 2, bias=True)
        self.bn3 = nn.BatchNorm1d(c3)

        self.gap_drop = nn.Dropout(cfg.gap_dropout)
        self.drop = nn.Dropout(cfg.dropout)
        self.fc1 = nn.Linear(c3 + cfg.rr_dim, cfg.fc1_out, bias=True)
        self.fc2 = nn.Linear(cfg.fc1_out, cfg.num_classes, bias=True)

    def forward(self, z: torch.Tensor, rr: torch.Tensor) -> torch.Tensor:
        # z: [B, 1, 360] (dequantised z_q / 16.0), rr: [B, 4] (dequantised rr_q / 2^RR_EXP)
        x = F.max_pool1d(F.relu(self.bn0(self.conv0(z))), kernel_size=2, stride=2)
        x = F.max_pool1d(F.relu(self.bn1(self.conv1(x))), kernel_size=2, stride=2)
        x = F.max_pool1d(F.relu(self.bn2(self.conv2(x))), kernel_size=2, stride=2)
        x = F.relu(self.bn3(self.conv3(x)))
        gap = self.gap_drop(x.mean(dim=-1))  # Dropout on GAP forces FC1 to utilize RR features!
        h = torch.cat([gap, rr], dim=1)
        h = self.drop(F.relu(self.fc1(h)))
        return self.fc2(h)

    def weight_bytes_int8(self) -> int:
        """Exact INT8 weight bytes after BN folding (Conv + FC weights only)."""
        total = 0
        for m in (self.conv0, self.conv1, self.conv2, self.conv3, self.fc1, self.fc2):
            total += m.weight.numel()
        return total


if __name__ == "__main__":
    for cfg in (W1_CONFIG, W2_CONFIG):
        net = ECGNet(cfg)
        n_params = sum(p.numel() for p in net.parameters())
        print(f"{cfg.name:12s}: params={n_params:6d} | INT8 weights={net.weight_bytes_int8():6d} B")
