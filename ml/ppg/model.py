"""Mạng ước lượng nhịp tim từ PPG và gia tốc: conv0..conv3 (chung với ECG) + GAP + FC1 + FC2 một đầu ra.

Bản v0 (kernel 7, 5, 5, 3) có 21 984 byte trọng số INT8 và chạy được trên RTL v0 không cần sửa phần cứng:
FC1 dùng lại đường ghép RR của ECG với bốn trọng số RR bằng 0, FC2 xuất thẳng INT32.
"""
from dataclasses import dataclass

import torch
import torch.nn as nn
import torch.nn.functional as F

from ml.common.cnn import NO_DILATION, ConvBackbone
from ml.ppg.dsp import N_CHANNELS

HR_OFFSET = 80.0      # mạng học độ lệch so với 80 BPM


@dataclass(frozen=True)
class PpgConfig:
    """dilations khác 1 cần RTL có row_skip (INFO bit 6); pool = "avg" chỉ để thí nghiệm, RTL không có."""
    name: str = "PPG_CNN_v0_k7553"
    in_ch: int = N_CHANNELS
    channels: tuple = (16, 32, 48, 64)
    kernels: tuple = (7, 5, 5, 3)
    fc1_out: int = 32
    dropout: float = 0.15
    dilations: tuple = NO_DILATION
    pool: str = "max"


class PpgNet(ConvBackbone):
    def __init__(self, cfg: PpgConfig = PpgConfig()):
        super().__init__(cfg.in_ch, cfg.channels, cfg.kernels, cfg.dilations, cfg.pool)
        self.cfg = cfg
        self.drop = nn.Dropout(cfg.dropout)
        self.fc1 = nn.Linear(cfg.channels[3], cfg.fc1_out)
        self.fc2 = nn.Linear(cfg.fc1_out, 1)

    def layer_activations(self, x: torch.Tensor) -> list:
        """Đầu ra sau ReLU của conv0..conv3 và fc1."""
        activations = self.conv_activations(x)
        gap = activations[-1].mean(dim=-1)
        return activations + [F.relu(self.fc1(self.drop(gap)))]

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        """x [N, 4, 256] ở thang thực -> nhịp tim trừ HR_OFFSET, [N]."""
        return self.fc2(self.layer_activations(x)[-1]).squeeze(-1)


def load_checkpoint(path) -> tuple:
    """(mô hình, chỉ số đã lưu cùng checkpoint)."""
    checkpoint = torch.load(path, map_location="cpu", weights_only=False)
    net = PpgNet(PpgConfig(**checkpoint["config"]))
    net.load_state_dict(checkpoint["state_dict"])
    return net.eval(), checkpoint["metrics"]
