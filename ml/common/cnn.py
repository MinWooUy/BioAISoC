"""Phần mạng CNN1D chung cho ECG và PPG.

  ConvBackbone       conv0..conv3 dạng FP32 (Conv1d + BatchNorm + ReLU, gộp đôi sau conv0..conv2).
  ShiftOnlyBackbone  cùng phần đó sau khi gấp BatchNorm, tính trên số nguyên đúng như phần cứng (PTQ/QAT).
  calibrate_act_exps chọn số mũ thang đầu ra của từng layer từ dữ liệu huấn luyện.
  run_integer        mô phỏng cả mạng bằng số nguyên từ các tham số INT8 đã đóng băng.

Mạng ECG và PPG chỉ khác nhau ở FC1/FC2, viết trong ml/ecg và ml/ppg.
"""
import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

from ml.common.hw_ops import (
    HW_SHIFT_MAX,
    INT8_MAX,
    fold_conv_bn,
    po2_exp_per_channel,
    po2_exp_per_tensor,
    quantize,
    quantize_weight,
    round_half_up_ste,
    rshift_round_i64,
    rshift_round_np,
    rshift_round_ste,
)

N_CONV = 4
NO_DILATION = (1, 1, 1, 1)
SHIFT_NAMES = ("conv0_shift", "conv1_shift", "conv2_shift", "conv3_shift",
               "fc1_shift_g", "fc1_shift_r", "fc1_shift_out")


# ---------------------------------------------------------------- FP32
def pool_half(x: torch.Tensor, kind: str) -> torch.Tensor:
    if kind == "max":
        return F.max_pool1d(x, 2, 2)
    return F.avg_pool1d(x, 2, 2)


class ConvBackbone(nn.Module):
    """Bốn khối Conv1d + BatchNorm + ReLU, đệm 'same', gộp đôi sau ba khối đầu."""

    def __init__(self, in_ch: int, channels: tuple, kernels: tuple,
                 dilations: tuple = NO_DILATION, pool: str = "max"):
        super().__init__()
        self.pool = pool
        c_in = in_ch
        for i in range(N_CONV):
            padding = dilations[i] * (kernels[i] // 2)
            conv = nn.Conv1d(c_in, channels[i], kernels[i], padding=padding, dilation=dilations[i])
            self.add_module(f"conv{i}", conv)
            self.add_module(f"bn{i}", nn.BatchNorm1d(channels[i]))
            c_in = channels[i]

    def conv_activations(self, x: torch.Tensor) -> list:
        """Đầu ra sau ReLU của conv0..conv3 (trước khi gộp đôi)."""
        activations = []
        for i in range(N_CONV):
            conv = self.get_submodule(f"conv{i}")
            bn = self.get_submodule(f"bn{i}")
            x = F.relu(bn(conv(x)))
            activations.append(x)
            if i < N_CONV - 1:
                x = pool_half(x, self.pool)
        return activations

    def int8_weight_bytes(self) -> int:
        """Số byte trọng số INT8 của Conv và FC (không tính bias, shift)."""
        total = 0
        for module in self.modules():
            if isinstance(module, (nn.Conv1d, nn.Linear)):
                total += module.weight.numel()
        return total


# ---------------------------------------------------------------- Shift-Only (PTQ / QAT)
class ShiftOnlyBackbone(nn.Module):
    """conv0..conv3 đã gấp BatchNorm; mọi giá trị trung gian là số nguyên, như trong phần cứng.

    act_exps = (a0, a1, a2, a3, a_fc1): số mũ thang đầu ra của conv0..conv3 và fc1.
    """

    def __init__(self, in_ch: int, channels: tuple, kernels: tuple, input_exp: int, act_exps: tuple,
                 dilations: tuple = NO_DILATION):
        super().__init__()
        self.dilations = tuple(dilations)
        self.input_exp = input_exp
        self.act_exps = tuple(int(a) for a in act_exps)
        c_in = in_ch
        for i in range(N_CONV):
            self.add_module(f"conv{i}", nn.Conv1d(c_in, channels[i], kernels[i], padding=kernels[i] // 2))
            c_in = channels[i]

    @torch.no_grad()
    def load_folded_convs(self, fp32_net: ConvBackbone) -> None:
        if fp32_net.pool != "max":
            raise ValueError("phần cứng chỉ có MaxPool: không lượng tử hóa được mô hình dùng AvgPool")
        for i in range(N_CONV):
            src = fp32_net.get_submodule(f"conv{i}")
            weight, bias = fold_conv_bn(src, fp32_net.get_submodule(f"bn{i}"))
            dst = self.get_submodule(f"conv{i}")
            dst.weight.copy_(weight)
            dst.bias.copy_(bias)

    def quant_conv(self, i: int):
        """(W int8, B int32, shift) của conv i. Số mũ trọng số bị ép để shift luôn nằm trong [0, 31]."""
        conv = self.get_submodule(f"conv{i}")
        a_in = self.input_exp if i == 0 else self.act_exps[i - 1]
        a_out = self.act_exps[i]
        k_w = po2_exp_per_channel(conv.weight, a_out - a_in, HW_SHIFT_MAX + a_out - a_in)
        shift = k_w + a_in - a_out
        return quantize_weight(conv.weight, k_w), quantize(conv.bias, k_w + a_in), shift

    def conv_stack(self, x_q: torch.Tensor) -> torch.Tensor:
        """Đầu vào số nguyên [N, Cin, L] -> tổng GAP thô [N, C3] (không chia cho độ dài)."""
        x = x_q
        for i in range(N_CONV):
            w_q, b_q, shift = self.quant_conv(i)
            # cuDNN có thể trả tổng lệch cỡ 1e-3 (tích chập kiểu FFT): kéo về số nguyên trước khi dịch bit
            d = self.dilations[i]
            acc = round_half_up_ste(F.conv1d(x, w_q, b_q, padding=d * (w_q.shape[2] // 2), dilation=d))
            x = torch.clamp(rshift_round_ste(acc, shift.view(1, -1, 1)), 0.0, INT8_MAX)
            if i < N_CONV - 1:
                x = F.max_pool1d(x, 2, 2)
        return x.sum(dim=-1)

    def quant_fc2(self, weight: torch.Tensor, bias: torch.Tensor, min_exp: int = -16, max_exp: int = 31):
        """(W int8, B int32, k_w) của FC2: một số mũ chung, đầu ra INT32 thang 2^(k_w + a_fc1)."""
        k_w = po2_exp_per_tensor(weight, min_exp, max_exp)
        w_q = quantize_weight(weight, torch.tensor(k_w))
        b_q = quantize(bias, torch.tensor(k_w + self.act_exps[4]))
        return w_q, b_q, k_w

    @torch.no_grad()
    def conv_int_params(self) -> dict:
        params = {}
        for i in range(N_CONV):
            w_q, b_q, shift = self.quant_conv(i)
            params[f"conv{i}_w"] = to_numpy(w_q, np.int8)
            params[f"conv{i}_b"] = to_numpy(b_q, np.int32)
            params[f"conv{i}_shift"] = to_numpy(shift, np.int8)
        if self.dilations != NO_DILATION:
            params["dilations"] = np.array(self.dilations, dtype=np.int8)
        return params


def to_numpy(x: torch.Tensor, dtype) -> np.ndarray:
    return x.detach().cpu().numpy().astype(dtype)


def shift_ranges(params: dict) -> dict:
    """{tên: [min, max]} của mọi shift; báo lỗi nếu có giá trị ngoài hợp đồng phần cứng."""
    ranges = {}
    for name in SHIFT_NAMES:
        low, high = int(params[name].min()), int(params[name].max())
        if low < 0 or high > HW_SHIFT_MAX:
            raise ValueError(f"{name} ngoài [0, {HW_SHIFT_MAX}]: [{low}, {high}]")
        ranges[name] = [low, high]
    return ranges


# ---------------------------------------------------------------- chọn thang đầu ra từng layer
def activation_exponent(values: np.ndarray) -> int:
    """Số mũ để phân vị 99.9 % vừa khít dải [0, 127], kẹp trong [0, 12]."""
    p999 = float(np.percentile(values, 99.9))
    exponent = int(np.floor(np.log2(INT8_MAX / max(p999, 1e-6))))
    return max(0, min(12, exponent))


@torch.no_grad()
def calibrate_act_exps(fp32_net: ConvBackbone, inputs: tuple, device: torch.device, n_samples: int = 2048,
                       batch: int = 512) -> tuple:
    """Chạy FP32 trên n_samples mẫu huấn luyện, trả (a0, a1, a2, a3, a_fc1).

    inputs: các tensor đầu vào của mạng, đã ở thang thực (mỗi tensor một dòng là một mẫu).
    """
    fp32_net.eval()
    n_total = inputs[0].shape[0]
    rng = np.random.default_rng(42)
    picked = rng.choice(n_total, size=min(n_samples, n_total), replace=False)
    per_layer = {}
    for start in range(0, len(picked), batch):
        idx = torch.from_numpy(picked[start:start + batch]).to(inputs[0].device)
        activations = fp32_net.layer_activations(*[t[idx].to(device) for t in inputs])
        for layer, act in enumerate(activations):
            per_layer.setdefault(layer, []).append(act.cpu().numpy().reshape(-1))
    exponents = []
    for layer in sorted(per_layer):
        exponents.append(activation_exponent(np.concatenate(per_layer[layer])))
    return tuple(exponents)


# ---------------------------------------------------------------- mô phỏng số nguyên
@torch.no_grad()
def run_integer(params: dict, x_q: np.ndarray, aux_q: np.ndarray = None, keep_layers: bool = False,
                device: torch.device = None) -> dict:
    """Chạy cả mạng bằng số nguyên, đúng thứ tự phép tính của phần cứng.

    x_q [N, Cin, L] INT8; aux_q [N, 4] INT8 là nhánh phụ của FC1 (RR của ECG), None = không có.
    Trả {"out": int32 [N, số đầu ra]}; keep_layers = True thì thêm conv0..3, pool0..2, gap, fc1.
    """
    if device is None:
        device = torch.device("cuda" if torch.cuda.is_available() else "cpu")
    dilations = [int(d) for d in params.get("dilations", NO_DILATION)]
    result = {}
    x = torch.from_numpy(x_q.astype(np.float32)).to(device)
    for i in range(N_CONV):
        w = torch.from_numpy(params[f"conv{i}_w"].astype(np.float32)).to(device)
        bias = torch.from_numpy(params[f"conv{i}_b"].astype(np.int64)).to(device).view(1, -1, 1)
        shift = torch.from_numpy(params[f"conv{i}_shift"].astype(np.int64)).to(device).view(1, -1, 1)
        # Tổng int8*int8 với K <= 192 nhỏ hơn 2^24 nên float32 chứa chính xác; round() bỏ nhiễu 1e-3 của cuDNN
        d = dilations[i]
        acc = torch.round(F.conv1d(x, w, padding=d * (w.shape[2] // 2), dilation=d)).to(torch.int64) + bias
        y = rshift_round_i64(acc, shift).clamp_(0, 127)
        if keep_layers:
            result[f"conv{i}"] = to_numpy(y, np.int8)
        if i < N_CONV - 1:
            x = F.max_pool1d(y.to(torch.float32), 2, 2)
            if keep_layers:
                result[f"pool{i}"] = to_numpy(x, np.int8)
    gap = to_numpy(y.sum(dim=-1), np.int64)

    acc = rshift_round_np(gap @ params["fc1_wg"].astype(np.int64).T, params["fc1_shift_g"].reshape(1, -1))
    if aux_q is not None:
        acc = acc + aux_q.astype(np.int64) @ params["fc1_wr"].astype(np.int64).T
    acc = acc + params["fc1_b"].astype(np.int64)
    fc1 = np.clip(rshift_round_np(acc, params["fc1_shift_out"].reshape(1, -1)), 0, 127)
    out = fc1 @ params["fc2_w"].astype(np.int64).T + params["fc2_b"].astype(np.int64)

    if keep_layers:
        result["gap"] = gap.astype(np.int32)
        result["fc1"] = fc1.astype(np.int8)
    result["out"] = out.astype(np.int32)
    return result
