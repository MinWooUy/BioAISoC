"""Số học của bộ tăng tốc, khớp model/c_ref/include/hw_contract.h.

  - Trọng số INT8 đối xứng [-127, 127]; đầu ra sau ReLU [0, 127].
  - Đưa về INT8 bằng dịch phải làm tròn nửa lên: y = (acc + 2^(s-1)) >> s, s trong [0, 31]; s = 0 giữ nguyên.

Mỗi phép có bản cho huấn luyện (float, lan truyền ngược được) và bản số nguyên int64 cho mô phỏng.
"""
import math

import numpy as np
import torch
import torch.nn as nn

HW_SHIFT_MAX = 31
INT8_MAX = 127.0


# ---------------------------------------------------------------- bản cho huấn luyện (STE)
def round_half_up_ste(x: torch.Tensor) -> torch.Tensor:
    """floor(x + 0.5), đạo hàm coi như bằng 1 (Straight-Through Estimator).

    Không dùng torch.round(): hàm đó làm tròn nửa về số chẵn, lệch 1 LSB so với phần cứng.
    Viết y + (x - x.detach()) vì phần trong ngoặc đúng bằng 0.0; viết x + (y - x).detach()
    sẽ để lại sai số dấu phẩy động và làm tròn sai ở biên 0.5.
    """
    y = torch.floor(x + 0.5)
    if not torch.is_grad_enabled():
        return y
    return y + (x - x.detach())


def rshift_round_ste(acc: torch.Tensor, shift: torch.Tensor) -> torch.Tensor:
    return round_half_up_ste(acc / torch.pow(2.0, shift.to(acc.dtype)))


def quantize(x: torch.Tensor, exponent: torch.Tensor) -> torch.Tensor:
    """x * 2^exponent làm tròn nửa lên; exponent theo từng kênh (chiều 0) hoặc một số."""
    scale = torch.pow(2.0, exponent.to(x.dtype))
    if scale.dim() == 1:
        shape = [-1] + [1] * (x.dim() - 1)
        scale = scale.view(shape)
    return round_half_up_ste(x * scale)


def quantize_weight(w: torch.Tensor, exponent: torch.Tensor) -> torch.Tensor:
    return torch.clamp(quantize(w, exponent), -INT8_MAX, INT8_MAX)


# ---------------------------------------------------------------- bản số nguyên (mô phỏng phần cứng)
def rshift_round_np(acc: np.ndarray, shift: np.ndarray) -> np.ndarray:
    acc = acc.astype(np.int64)
    s = shift.astype(np.int64)
    s_safe = np.where(s == 0, 1, s)          # tránh dịch với số bit âm ở nhánh không dùng
    shifted = (acc + (np.int64(1) << (s_safe - 1))) >> s_safe
    return np.where(s == 0, acc, shifted)


def rshift_round_i64(acc: torch.Tensor, shift: torch.Tensor) -> torch.Tensor:
    """Như rshift_round_np nhưng trên tensor int64 (chạy được trên GPU)."""
    s_safe = torch.where(shift == 0, torch.ones_like(shift), shift)
    half = torch.bitwise_left_shift(torch.ones_like(s_safe), s_safe - 1)
    shifted = torch.bitwise_right_shift(acc + half, s_safe)
    return torch.where(shift == 0, acc, shifted)


# ---------------------------------------------------------------- chọn thang lũy thừa 2
def po2_exponent(abs_max: torch.Tensor, min_exp, max_exp) -> torch.Tensor:
    """Số mũ k lớn nhất sao cho abs_max * 2^k <= 127, kẹp trong [min_exp, max_exp]."""
    k = torch.floor(torch.log2(INT8_MAX / abs_max.clamp(min=1e-12))).to(torch.int64)
    return k.clamp(min=min_exp, max=max_exp)


def po2_exp_per_channel(w: torch.Tensor, min_exp: int = -16, max_exp: int = 31) -> torch.Tensor:
    """Mỗi kênh đầu ra (chiều 0) một số mũ."""
    abs_max = w.detach().abs().reshape(w.shape[0], -1).max(dim=1).values
    return po2_exponent(abs_max, min_exp, max_exp)


def po2_exp_per_tensor(w: torch.Tensor, min_exp: int = -16, max_exp: int = 31) -> int:
    """Một số mũ chung cho cả tensor (FC2: các đầu ra phải cùng thang để so sánh được)."""
    abs_max = max(float(w.detach().abs().max()), 1e-12)
    k = math.floor(math.log2(INT8_MAX / abs_max))
    return max(min_exp, min(max_exp, k))


# ---------------------------------------------------------------- gấp BatchNorm
@torch.no_grad()
def fold_conv_bn(conv: nn.Conv1d, bn: nn.BatchNorm1d):
    """Nhập BatchNorm vào trọng số và bias của Conv1d (chính xác về đại số)."""
    gain = bn.weight / torch.sqrt(bn.running_var + bn.eps)
    weight = conv.weight * gain.view(-1, 1, 1)
    bias = bn.bias + (conv.bias - bn.running_mean) * gain
    return weight.clone(), bias.clone()
