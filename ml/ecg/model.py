"""Mạng phân loại nhịp ECG: conv0..conv3 (chung với PPG) + GAP ghép 4 đặc trưng RR + FC1 + FC2 (N, S, V, F)."""
from dataclasses import dataclass

import torch
import torch.nn as nn
import torch.nn.functional as F

from ml.common.cnn import ConvBackbone


@dataclass(frozen=True)
class EcgConfig:
    name: str
    channels: tuple
    kernels: tuple = (7, 5, 3, 3)
    fc1_out: int = 32
    rr_dim: int = 4
    num_classes: int = 4
    dropout: float = 0.25
    gap_dropout: float = 0.30


W1 = EcgConfig(name="W1_ecg_rr", channels=(16, 32, 64, 64))
W2 = EcgConfig(name="W2_ecg_tiny", channels=(8, 16, 32, 32), fc1_out=16, dropout=0.15, gap_dropout=0.20)


class EcgNet(ConvBackbone):
    def __init__(self, cfg: EcgConfig = W1):
        super().__init__(1, cfg.channels, cfg.kernels)
        self.cfg = cfg
        self.gap_drop = nn.Dropout(cfg.gap_dropout)   # ép FC1 phải dùng cả nhánh RR
        self.drop = nn.Dropout(cfg.dropout)
        self.fc1 = nn.Linear(cfg.channels[3] + cfg.rr_dim, cfg.fc1_out)
        self.fc2 = nn.Linear(cfg.fc1_out, cfg.num_classes)

    def layer_activations(self, z: torch.Tensor, rr: torch.Tensor) -> list:
        """Đầu ra sau ReLU của conv0..conv3 và fc1."""
        activations = self.conv_activations(z)
        gap = self.gap_drop(activations[-1].mean(dim=-1))
        hidden = F.relu(self.fc1(torch.cat([gap, rr], dim=1)))
        return activations + [hidden]

    def forward(self, z: torch.Tensor, rr: torch.Tensor) -> torch.Tensor:
        """z [N, 1, 360] và rr [N, 4] ở thang thực -> 4 logit."""
        hidden = self.layer_activations(z, rr)[-1]
        return self.fc2(self.drop(hidden))


def load_checkpoint(path) -> EcgNet:
    checkpoint = torch.load(path, map_location="cpu", weights_only=False)
    net = EcgNet(EcgConfig(**checkpoint["config"]))
    net.load_state_dict(checkpoint["state_dict"])
    return net.eval()
