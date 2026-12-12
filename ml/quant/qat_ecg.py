"""Stage [3] — BN Folding, Calibration, Shift-Only QAT & Pure-Integer Verification for ECGNet.

Guarantees 100% bit-exact compliance with BioAISoC hw_contract.h:
  - All Conv0..3 shifts in [0, 31], Round Half Up, ReLU clamp [0, 127].
  - Conv3 ends in raw integer GAP sum over 45 samples (1/45 absorbed into FC1_WG).
  - FC1 enforces FC1_SHIFT_R[c] == 0 on all channels, FC1_SHIFT_G[c] & FC1_SHIFT_OUT[c] in [0, 31].
  - FC2 uses a single common weight scale across all 4 classes -> raw INT32 logits + argmax.
"""
from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path
from typing import Dict, Tuple

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F
from sklearn.metrics import confusion_matrix, precision_recall_fscore_support

# Allow importing sibling ml/ecg modules cleanly
ML_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ML_ROOT / "ecg"))
sys.path.insert(0, str(ML_ROOT / "quant"))

from model_ecg import ECGModelConfig, ECGNet, W1_CONFIG, W2_CONFIG
from train_fp32 import (
    CLASS_NAMES,
    RR_DIV,
    Z_DIV,
    augment_batch_gpu,
    evaluate_noise_specificity,
    prepare_noise_bank,
    seed_everything,
    to_device_tensors,
)
from qat_ops import (
    HW_SHIFT_MAX,
    fold_conv1d_bn,
    hw_relu_clamp_i8_np,
    hw_rshift_round_np,
    po2_exp_per_channel,
    po2_exp_per_tensor,
    round_half_up_ste,
    rshift_round_ste,
)

INPUT_EXP = 4
RR_EXP = (6, 6, 6, 5)
RR_COMMON_EXP = 6          # Multiply column 3 (rr_ratio, exp=5) by 2^(6-5)=2 so all 4 RR share exp=6
GAP_LEN = 45               # 360 / 8 = 45 positions entering GAP at end of conv3


class FoldedShiftOnlyECGNet(nn.Module):
    """BN-folded, Shift-Only QAT ECGNet operating directly on hardware INT8 inputs (z_q, rr_q)."""

    def __init__(
        self,
        cfg: ECGModelConfig,
        act_exps: Tuple[int, int, int, int, int],
    ):
        super().__init__()
        self.cfg = cfg
        c0, c1, c2, c3 = cfg.channels
        k0, k1, k2, k3 = cfg.kernels

        # Activation output exponents: (a0, a1, a2, a3, a_fc1)
        self.a0, self.a1, self.a2, self.a3, self.a_fc1 = [int(v) for v in act_exps]

        self.conv0 = nn.Conv1d(1, c0, k0, padding=k0 // 2, bias=True)
        self.conv1 = nn.Conv1d(c0, c1, k1, padding=k1 // 2, bias=True)
        self.conv2 = nn.Conv1d(c1, c2, k2, padding=k2 // 2, bias=True)
        self.conv3 = nn.Conv1d(c2, c3, k3, padding=k3 // 2, bias=True)

        # FC1 split into GAP branch (absorbs 1/45) and RR branch (absorbs 2^(6-RR_EXP))
        self.fc1_wg = nn.Parameter(torch.empty(cfg.fc1_out, c3))
        self.fc1_wr = nn.Parameter(torch.empty(cfg.fc1_out, cfg.rr_dim))
        self.fc1_b = nn.Parameter(torch.empty(cfg.fc1_out))

        self.fc2 = nn.Linear(cfg.fc1_out, cfg.num_classes, bias=True)

    @classmethod
    def from_fp32(
        cls, fp32_net: ECGNet, act_exps: Tuple[int, int, int, int, int]
    ) -> "FoldedShiftOnlyECGNet":
        fp32_net.eval()
        qnet = cls(fp32_net.cfg, act_exps)
        with torch.no_grad():
            for name, conv_fp, bn_fp in (
                ("conv0", fp32_net.conv0, fp32_net.bn0),
                ("conv1", fp32_net.conv1, fp32_net.bn1),
                ("conv2", fp32_net.conv2, fp32_net.bn2),
                ("conv3", fp32_net.conv3, fp32_net.bn3),
            ):
                wf, bf = fold_conv1d_bn(conv_fp, bn_fp)
                dst: nn.Conv1d = getattr(qnet, name)
                dst.weight.copy_(wf)
                dst.bias.copy_(bf)

            c3 = fp32_net.cfg.channels[3]
            w_fc1 = fp32_net.fc1.weight.detach()
            b_fc1 = fp32_net.fc1.bias.detach()
            # Absorb 1/45 (GAP sum -> mean) into fc1_wg
            qnet.fc1_wg.copy_(w_fc1[:, :c3] / float(GAP_LEN))
            # Absorb 2^(RR_COMMON_EXP - RR_EXP[r]) into fc1_wr so all 4 RR columns share a_rr = 6
            rr_mul = torch.tensor(
                [float(1 << (RR_COMMON_EXP - e)) for e in RR_EXP],
                dtype=w_fc1.dtype,
                device=w_fc1.device,
            )
            qnet.fc1_wr.copy_(w_fc1[:, c3:] * rr_mul.view(1, -1))
            qnet.fc1_b.copy_(b_fc1)

            qnet.fc2.weight.copy_(fp32_net.fc2.weight.detach())
            qnet.fc2.bias.copy_(fp32_net.fc2.bias.detach())
        return qnet

    def _quant_conv_layer(
        self, conv: nn.Conv1d, x_q: torch.Tensor, a_in: int, a_out: int
    ) -> torch.Tensor:
        # Enforce shift[c] = k_w[c] + a_in - a_out in [0, 31] -> k_w[c] in [a_out - a_in, 31 + a_out - a_in]
        k_min = a_out - a_in
        k_max = HW_SHIFT_MAX + a_out - a_in
        k_w = po2_exp_per_channel(conv.weight, min_exp=k_min, max_exp=k_max)
        shift = k_w + a_in - a_out  # Guaranteed in [0, 31]

        w_scale = torch.pow(2.0, k_w.to(conv.weight.dtype)).view(-1, 1, 1)
        b_scale = torch.pow(2.0, (k_w + a_in).to(conv.bias.dtype))

        w_q = torch.clamp(round_half_up_ste(conv.weight * w_scale), -127.0, 127.0)
        b_q = round_half_up_ste(conv.bias * b_scale)

        # Exact int8*int8 conv sum (max |sum| <= 192*127*127 = 3.097M < 2^24).
        # Snap cuDNN FFT/Winograd ~1e-3 float dust back to exact integer before rshift_round!
        acc = round_half_up_ste(F.conv1d(x_q, w_q, b_q, padding=conv.padding))
        y_q = torch.clamp(rshift_round_ste(acc, shift.view(1, -1, 1)), 0.0, 127.0)
        return y_q

    def _compute_fc1_exps(self) -> Tuple[torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor]:
        """Compute per-channel (k_wG, k_wR, shift_g, shift_out) enforcing SHIFT_R == 0 and [0, 31]."""
        # Requirement 1: shift_out = k_wR + RR_COMMON_EXP - a_fc1 in [0, 31]
        kr_min = self.a_fc1 - RR_COMMON_EXP
        kr_max = HW_SHIFT_MAX + self.a_fc1 - RR_COMMON_EXP
        k_wr = po2_exp_per_channel(self.fc1_wr, min_exp=kr_min, max_exp=kr_max)

        # Requirement 2: shift_g = (k_wG + a3) - (k_wR + RR_COMMON_EXP) in [0, 31]
        k_wg_nat = po2_exp_per_channel(self.fc1_wg, min_exp=-16, max_exp=31)
        # First clamp k_wG to valid range relative to k_wR; if k_wG_nat + a3 < k_wR + RR_COMMON_EXP,
        # lower k_wR (down to kr_min) so shift_g >= 0 without clipping W_G!
        diff = (k_wg_nat + self.a3) - (k_wr + RR_COMMON_EXP)
        need_lower = diff < 0
        if need_lower.any():
            k_wr = torch.where(need_lower, (k_wg_nat + self.a3 - RR_COMMON_EXP).clamp(min=kr_min), k_wr)

        kg_min = k_wr + RR_COMMON_EXP - self.a3
        kg_max = kg_min + HW_SHIFT_MAX
        k_wg = torch.minimum(torch.maximum(k_wg_nat, kg_min), kg_max)

        shift_g = (k_wg + self.a3) - (k_wr + RR_COMMON_EXP)
        shift_out = (k_wr + RR_COMMON_EXP) - self.a_fc1
        return k_wg, k_wr, shift_g, shift_out

    def forward(self, z_q_f: torch.Tensor, rr_q_f: torch.Tensor) -> torch.Tensor:
        """Forward pass on integer-valued float tensors z_q_f [B,1,360], rr_q_f [B,4]."""
        x = F.max_pool1d(self._quant_conv_layer(self.conv0, z_q_f, INPUT_EXP, self.a0), 2, 2)
        x = F.max_pool1d(self._quant_conv_layer(self.conv1, x, self.a0, self.a1), 2, 2)
        x = F.max_pool1d(self._quant_conv_layer(self.conv2, x, self.a1, self.a2), 2, 2)
        x = self._quant_conv_layer(self.conv3, x, self.a2, self.a3)
        gap_sum = x.sum(dim=-1)  # Raw integer sum over 45 positions (matches hardware uint16 GAP!)

        # FC1 two-branch with SHIFT_R == 0
        k_wg, k_wr, shift_g, shift_out = self._compute_fc1_exps()
        wg_q = torch.clamp(round_half_up_ste(self.fc1_wg * torch.pow(2.0, k_wg.to(self.fc1_wg.dtype)).view(-1, 1)), -127.0, 127.0)
        wr_q = torch.clamp(round_half_up_ste(self.fc1_wr * torch.pow(2.0, k_wr.to(self.fc1_wr.dtype)).view(-1, 1)), -127.0, 127.0)
        b1_q = round_half_up_ste(self.fc1_b * torch.pow(2.0, (k_wr + RR_COMMON_EXP).to(self.fc1_b.dtype)))

        # Use float64 for FC1 because |gap_sum * wg| can reach 64*5715*127 = 46.4M > 2^24
        acc_g = F.linear(gap_sum.double(), wg_q.double())
        acc_r = F.linear(rr_q_f.double(), wr_q.double())
        acc1 = rshift_round_ste(acc_g, shift_g.view(1, -1)) + acc_r + b1_q.double().view(1, -1)
        h1 = torch.clamp(rshift_round_ste(acc1, shift_out.view(1, -1)).to(z_q_f.dtype), 0.0, 127.0)

        # FC2 common scale (no shift, no ReLU) -> raw INT32 logits (exact in float64)
        k_w2 = po2_exp_per_tensor(self.fc2.weight)
        w2_q = torch.clamp(round_half_up_ste(self.fc2.weight * float(2.0 ** k_w2)), -127.0, 127.0)
        b2_q = round_half_up_ste(self.fc2.bias * float(2.0 ** (k_w2 + self.a_fc1)))
        logits_int = F.linear(h1.double(), w2_q.double(), b2_q.double()).to(z_q_f.dtype)

        # Scale logits back to real float magnitude for stable Cross-Entropy temperature during QAT!
        return logits_int * float(2.0 ** (-(k_w2 + self.a_fc1)))

    @torch.no_grad()
    def extract_int_params(self) -> Dict[str, np.ndarray]:
        """Extract frozen hardware integer arrays (int8 W, int32 B, int8 SHIFT)."""
        params: Dict[str, np.ndarray] = {}
        convs = [
            ("conv0", self.conv0, INPUT_EXP, self.a0),
            ("conv1", self.conv1, self.a0, self.a1),
            ("conv2", self.conv2, self.a1, self.a2),
            ("conv3", self.conv3, self.a2, self.a3),
        ]
        for name, conv, a_in, a_out in convs:
            k_min = a_out - a_in
            k_max = HW_SHIFT_MAX + a_out - a_in
            k_w = po2_exp_per_channel(conv.weight, min_exp=k_min, max_exp=k_max)
            shift = (k_w + a_in - a_out).cpu().numpy().astype(np.int8)
            assert int(shift.min()) >= 0 and int(shift.max()) <= HW_SHIFT_MAX

            w_scale = torch.pow(2.0, k_w.to(conv.weight.dtype)).view(-1, 1, 1)
            b_scale = torch.pow(2.0, (k_w + a_in).to(conv.bias.dtype))
            w_q = torch.floor(conv.weight * w_scale + 0.5).clamp(-127, 127).cpu().numpy().astype(np.int8)
            b_q = torch.floor(conv.bias * b_scale + 0.5).cpu().numpy().astype(np.int32)
            params[f"{name}_w"] = w_q
            params[f"{name}_b"] = b_q
            params[f"{name}_shift"] = shift

        k_wg, k_wr, shift_g, shift_out = self._compute_fc1_exps()
        wg_q = torch.floor(self.fc1_wg * torch.pow(2.0, k_wg.to(self.fc1_wg.dtype)).view(-1, 1) + 0.5).clamp(-127, 127).cpu().numpy().astype(np.int8)
        wr_q = torch.floor(self.fc1_wr * torch.pow(2.0, k_wr.to(self.fc1_wr.dtype)).view(-1, 1) + 0.5).clamp(-127, 127).cpu().numpy().astype(np.int8)
        b1_q = torch.floor(self.fc1_b * torch.pow(2.0, (k_wr + RR_COMMON_EXP).to(self.fc1_b.dtype)) + 0.5).cpu().numpy().astype(np.int32)
        sg = shift_g.cpu().numpy().astype(np.int8)
        sr = np.zeros_like(sg, dtype=np.int8)
        so = shift_out.cpu().numpy().astype(np.int8)
        assert int(sg.min()) >= 0 and int(sg.max()) <= HW_SHIFT_MAX
        assert int(so.min()) >= 0 and int(so.max()) <= HW_SHIFT_MAX
        params["fc1_wg"] = wg_q
        params["fc1_wr"] = wr_q
        params["fc1_b"] = b1_q
        params["fc1_shift_g"] = sg
        params["fc1_shift_r"] = sr
        params["fc1_shift_out"] = so

        k_w2 = po2_exp_per_tensor(self.fc2.weight)
        w2_q = torch.floor(self.fc2.weight * float(2.0 ** k_w2) + 0.5).clamp(-127, 127).cpu().numpy().astype(np.int8)
        b2_q = torch.floor(self.fc2.bias * float(2.0 ** (k_w2 + self.a_fc1)) + 0.5).cpu().numpy().astype(np.int32)
        params["fc2_w"] = w2_q
        params["fc2_b"] = b2_q
        params["act_exps"] = np.array([self.a0, self.a1, self.a2, self.a3, self.a_fc1], dtype=np.int8)
        params["fc2_k_w2"] = np.array([k_w2], dtype=np.int8)
        return params


@torch.no_grad()
def calibrate_activation_exponents(
    fp32_net: ECGNet, z_q: np.ndarray, rr_q: np.ndarray, device: torch.device, n_samples: int = 2048
) -> Tuple[int, int, int, int, int]:
    """Calibrate per-layer post-ReLU power-of-2 exponents using 99.9th percentile."""
    fp32_net.eval()
    rng = np.random.default_rng(42)
    idx = rng.choice(len(z_q), size=min(n_samples, len(z_q)), replace=False)
    z_t = torch.from_numpy(z_q[idx].astype(np.float32) / Z_DIV).unsqueeze(1).to(device)
    rr_t = torch.from_numpy(rr_q[idx].astype(np.float32) / RR_DIV).to(device)

    acts = [[], [], [], [], []]
    for i in range(0, len(idx), 512):
        zb, rrb = z_t[i : i + 512], rr_t[i : i + 512]
        a0 = F.relu(fp32_net.bn0(fp32_net.conv0(zb)))
        p0 = F.max_pool1d(a0, 2, 2)
        a1 = F.relu(fp32_net.bn1(fp32_net.conv1(p0)))
        p1 = F.max_pool1d(a1, 2, 2)
        a2 = F.relu(fp32_net.bn2(fp32_net.conv2(p1)))
        p2 = F.max_pool1d(a2, 2, 2)
        a3 = F.relu(fp32_net.bn3(fp32_net.conv3(p2)))
        gap = a3.mean(dim=-1)
        h1 = F.relu(fp32_net.fc1(torch.cat([gap, rrb], dim=1)))
        for k, t in enumerate((a0, a1, a2, a3, h1)):
            acts[k].append(t.detach().cpu().numpy().reshape(-1))

    exps = []
    for k, chunks in enumerate(acts):
        vals = np.concatenate(chunks)
        p999 = float(np.percentile(vals, 99.9))
        a = int(np.floor(np.log2(127.0 / max(p999, 1e-6))))
        a = max(0, min(12, a))
        exps.append(a)
        print(f"  Calib layer {k}: p99.9={p999:.4f} -> a={a} (max representable={127.0/(2**a):.3f})", flush=True)
    return tuple(exps)


def _hw_rshift_round_torch_i64(acc_i64: torch.Tensor, shift_i64: torch.Tensor) -> torch.Tensor:
    """Bit-exact torch.int64 implementation of hw_rshift_round(acc, s) for s in [0, 31]."""
    zero_mask = (shift_i64 == 0)
    pos_s = torch.where(zero_mask, torch.ones_like(shift_i64), shift_i64)
    rnd = torch.bitwise_left_shift(torch.ones_like(pos_s), pos_s - 1)
    shifted = torch.bitwise_right_shift(acc_i64 + rnd, pos_s)
    return torch.where(zero_mask, acc_i64, shifted)


def run_integer_only_batch(
    params: Dict[str, np.ndarray],
    z_q: np.ndarray,
    rr_q: np.ndarray,
    return_all: bool = False,
    device: torch.device | None = None,
):
    """Pure integer-arithmetic hardware simulator (int64 acc, exact hw_rshift_round).

    Conv1d MAC sums (int8*int8 over K<=192, |sum|<=3,096,768 < 2^24) are exact in IEEE-754
    float32; we immediately cast to torch.int64 on-device BEFORE adding int32 bias and
    applying exact bitwise arithmetic right shift (zero CPU roundtrips).
    """
    dev = device if device is not None else torch.device("cuda" if torch.cuda.is_available() else "cpu")
    with torch.no_grad():
        x = torch.from_numpy(z_q.astype(np.float32)).unsqueeze(1).to(dev)
        outs = {}
        for idx in range(4):
            w = torch.from_numpy(params[f"conv{idx}_w"].astype(np.float32)).to(dev)
            b_i64 = torch.from_numpy(params[f"conv{idx}_b"].astype(np.int64)).to(dev).view(1, -1, 1)
            s_i64 = torch.from_numpy(params[f"conv{idx}_shift"].astype(np.int64)).to(dev).view(1, -1, 1)
            kw = w.shape[2]
            # torch.round() eliminates cuDNN FFT/Winograd ~1e-3 float noise before int64 cast!
            acc_i64 = torch.round(F.conv1d(x, w, None, padding=kw // 2)).to(torch.int64) + b_i64
            y_i64 = _hw_rshift_round_torch_i64(acc_i64, s_i64).clamp_(0, 127)
            if return_all:
                outs[f"conv{idx}"] = y_i64.cpu().numpy().astype(np.int8)
            if idx < 3:
                B, C, L = y_i64.shape
                p_i64 = y_i64.view(B, C, L // 2, 2).max(dim=-1).values
                if return_all:
                    outs[f"pool{idx}"] = p_i64.cpu().numpy().astype(np.int8)
                x = p_i64.to(torch.float32)
            else:
                gap_i32 = y_i64.sum(dim=-1).cpu().numpy().astype(np.int32)
                if return_all:
                    outs["gap"] = gap_i32

        wg = params["fc1_wg"].astype(np.int64)
        wr = params["fc1_wr"].astype(np.int64)
        b1 = params["fc1_b"].astype(np.int64)
        sg = params["fc1_shift_g"].reshape(1, -1)
        so = params["fc1_shift_out"].reshape(1, -1)
        acc_g = gap_i32.astype(np.int64) @ wg.T
        acc_r = rr_q.astype(np.int64) @ wr.T
        acc1 = hw_rshift_round_np(acc_g, sg) + acc_r + b1.reshape(1, -1)
        fc1_i8 = hw_relu_clamp_i8_np(hw_rshift_round_np(acc1, so))
        if return_all:
            outs["fc1"] = fc1_i8

        w2 = params["fc2_w"].astype(np.int64)
        b2 = params["fc2_b"].astype(np.int64)
        logits_i32 = (fc1_i8.astype(np.int64) @ w2.T + b2.reshape(1, -1)).astype(np.int32)
        pred_i8 = np.argmax(logits_i32, axis=1).astype(np.int8)
        if return_all:
            outs["logits"] = logits_i32
            outs["pred"] = pred_i8
            return outs
        return logits_i32, pred_i8


def evaluate_int_params(
    params: Dict[str, np.ndarray],
    z_q: np.ndarray,
    rr_q: np.ndarray,
    y: np.ndarray,
    device: torch.device | None = None,
) -> Tuple[dict, np.ndarray, np.ndarray]:
    logits_list, pred_list = [], []
    for i in range(0, len(y), 2048):
        lg, pr = run_integer_only_batch(params, z_q[i : i + 2048], rr_q[i : i + 2048], device=device)
        logits_list.append(lg)
        pred_list.append(pr)
    y_pred = np.concatenate(pred_list, axis=0)
    logits = np.concatenate(logits_list, axis=0)

    acc = float(np.mean(y_pred == y))
    cm = confusion_matrix(y, y_pred, labels=[0, 1, 2, 3])
    prec, rec, f1, sup = precision_recall_fscore_support(y, y_pred, labels=[0, 1, 2, 3], zero_division=0)
    total = cm.sum()
    per_class = {}
    for c, name in enumerate(CLASS_NAMES):
        tp = cm[c, c]
        fp = cm[:, c].sum() - tp
        fn = cm[c, :].sum() - tp
        tn = total - tp - fp - fn
        per_class[name] = {
            "support": int(sup[c]),
            "sensitivity": float(rec[c]),
            "precision": float(prec[c]),
            "f1": float(f1[c]),
            "specificity": float(tn / max(tn + fp, 1)),
        }
    metrics = {
        "accuracy": acc,
        "macro_f1_4": float(np.mean(f1)),
        "macro_f1_3": float(np.mean(f1[:3])),
        "per_class": per_class,
        "confusion_matrix": cm.tolist(),
        "logits_min_max": [int(logits.min()), int(logits.max())],
    }
    return metrics, logits, y_pred


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ckpt", type=Path, default=Path(r"D:\Datasets\BioAISoC\checkpoints\stage2_ecg_fp32_v4_svdb\w1_fp32_ds1.pt"))
    ap.add_argument("--data", type=Path, default=Path(r"D:\Datasets\BioAISoC\mitbih_ds1_ds2_int8.npz"))
    ap.add_argument("--svdb", type=Path, default=Path(r"D:\Datasets\BioAISoC\svdb_int8.npz"))
    ap.add_argument("--nstdb", type=Path, default=Path(r"D:\Datasets\BioAISoC\nstdb_filt_int32.npz"))
    ap.add_argument("--out-dir", type=Path, default=Path(r"D:\Datasets\BioAISoC\checkpoints\stage3_ecg_qat_w1"))
    ap.add_argument("--device", default="auto", choices=["auto", "cuda", "cpu"])
    ap.add_argument("--epochs", type=int, default=4)
    ap.add_argument("--batch-size", type=int, default=256)
    ap.add_argument("--lr", type=float, default=3e-5)
    ap.add_argument("--cw", default="1.0,2.0,1.2,1.8", help="Comma-separated class weights [N,S,V,F]")
    ap.add_argument("--seed", type=int, default=42)
    args = ap.parse_args()

    seed_everything(args.seed)
    device = torch.device("cuda" if (args.device == "auto" and torch.cuda.is_available()) or args.device == "cuda" else "cpu")
    args.out_dir.mkdir(parents=True, exist_ok=True)
    print(f"=== Stage [3] Shift-Only QAT on device={device} ===", flush=True)

    # 1. Load FP32 checkpoint
    ckpt = torch.load(args.ckpt, map_location="cpu", weights_only=False)
    cfg = ECGModelConfig(**ckpt["config"])
    fp32_net = ECGNet(cfg).to(device)
    fp32_net.load_state_dict(ckpt["state_dict"])
    fp32_net.eval()

    # 2. Load DS1 + SVDB_n25 (same train distribution as v4) and DS2 (Test)
    data = np.load(args.data)
    ds1_z, ds1_rr, ds1_y = data["ds1_z_q"], data["ds1_rr_q"], data["ds1_y"]
    ds2_z, ds2_rr, ds2_y = data["ds2_z_q"], data["ds2_rr_q"], data["ds2_y"]

    sv = np.load(args.svdb)
    rng = np.random.default_rng(args.seed)
    sv_y = sv["y"]
    keep = (sv_y != 0)
    n_idx = np.where(sv_y == 0)[0]
    keep[rng.choice(n_idx, size=int(len(n_idx) * 0.25), replace=False)] = True
    tr_z = np.concatenate([ds1_z, sv["z_q"][keep]], axis=0)
    tr_rr = np.concatenate([ds1_rr, sv["rr_q"][keep]], axis=0)
    tr_y = np.concatenate([ds1_y, sv_y[keep]], axis=0)

    aug_noise, pure_noise_zq = prepare_noise_bank(args.nstdb, n_windows=3000, seed=args.seed)
    noise_t = torch.from_numpy(aug_noise).to(device)

    # 3. Calibrate activation exponents + evaluate PTQ baseline (before QAT fine-tuning)
    print("\n[Step 1] BN Folding & Activation Exponent Calibration...", flush=True)
    act_exps = calibrate_activation_exponents(fp32_net, tr_z, tr_rr, device)
    qnet = FoldedShiftOnlyECGNet.from_fp32(fp32_net, act_exps).to(device)

    ptq_params = qnet.extract_int_params()
    np.savez(args.out_dir / "ptq_int_params.npz", **ptq_params)
    ptq_ds2, _, _ = evaluate_int_params(ptq_params, ds2_z, ds2_rr, ds2_y, device=device)
    rr_neut = np.tile(np.array([54, 54, 54, 32], dtype=np.int8), (pure_noise_zq.shape[0], 1))
    _, ptq_noise_preds = run_integer_only_batch(ptq_params, pure_noise_zq, rr_neut, device=device)
    ptq_noise_spec = float(np.mean(ptq_noise_preds == 0))
    print(f"  [PTQ INT8 Shift-Only on DS2] Acc={ptq_ds2['accuracy']*100:.2f}% | F1(3c)={ptq_ds2['macro_f1_3']*100:.2f}% | S-F1={ptq_ds2['per_class']['S']['f1']*100:.2f}% | V-F1={ptq_ds2['per_class']['V']['f1']*100:.2f}% | NoiseSpec={ptq_noise_spec*100:.2f}%", flush=True)

    # 4. Shift-Only QAT Fine-tuning on GPU
    cw_vals = [float(v) for v in args.cw.split(",")]
    print(f"\n[Step 2] Shift-Only QAT Fine-Tuning ({args.epochs} epochs, lr={args.lr}, cw={cw_vals})...", flush=True)
    tr_z_t, tr_rr_t, tr_y_t = to_device_tensors(tr_z, tr_rr, tr_y, device)
    cw = torch.tensor(cw_vals, dtype=torch.float32, device=device)
    criterion = nn.CrossEntropyLoss(weight=cw, label_smoothing=0.02)
    opt = torch.optim.AdamW(qnet.parameters(), lr=args.lr, weight_decay=2e-4)
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(opt, T_max=max(args.epochs, 1), eta_min=min(args.lr * 0.2, 5e-6))

    n_train = tr_y_t.shape[0]
    history = []
    t0 = time.perf_counter()
    for ep in range(1, args.epochs + 1):
        qnet.train()
        perm = torch.randperm(n_train, device=device)
        loss_sum = 0.0
        for i in range(0, n_train, args.batch_size):
            idx = perm[i : i + args.batch_size]
            zb_f, rrb_f = augment_batch_gpu(tr_z_t[idx], tr_rr_t[idx], noise_t)
            # Re-quantise augmented inputs back to exact integer grid for hardware-exact QAT!
            zb_q = torch.floor(zb_f * Z_DIV + 0.5).clamp(-127.0, 127.0)
            rr_mul = torch.tensor(RR_DIV, device=device).view(1, 4)
            rrb_q = torch.floor(rrb_f * rr_mul + 0.5).clamp(-127.0, 127.0)
            yb = tr_y_t[idx]

            opt.zero_grad(set_to_none=True)
            logits = qnet(zb_q, rrb_q)
            loss = criterion(logits, yb)
            loss.backward()
            nn.utils.clip_grad_norm_(qnet.parameters(), 3.0)
            opt.step()
            loss_sum += float(loss.item()) * yb.size(0)
        sched.step()
        avg_loss = loss_sum / n_train
        history.append({"epoch": ep, "train_loss": avg_loss, "lr": float(opt.param_groups[0]["lr"])})
        print(f"  [QAT] ep {ep:02d}/{args.epochs} loss={avg_loss:.4f} ({time.perf_counter()-t0:.1f}s)", flush=True)

    if device.type == "cuda":
        torch.cuda.synchronize()
    qat_time = time.perf_counter() - t0
    print(f"  [QAT] finished {args.epochs} epochs in {qat_time:.1f}s", flush=True)

    # 5. Extract frozen integer params & run Tier-1 Bit-Exact verification (QAT PyTorch vs Pure Integer Sim)
    qnet.eval()
    qat_params = qnet.extract_int_params()
    np.savez(args.out_dir / "qat_int_params.npz", **qat_params)
    torch.save({"config": cfg.__dict__, "act_exps": act_exps, "state_dict": qnet.state_dict()}, args.out_dir / "w1_qat_int8.pt")

    # Compare QAT PyTorch predictions AND int32 logits vs pure-integer simulator across ALL 49,661 DS2 beats!
    k_w2 = int(qat_params["fc2_k_w2"][0])
    logit_scale = float(2.0 ** (k_w2 + qnet.a_fc1))
    py_preds, py_logits_i32 = [], []
    with torch.no_grad():
        for i in range(0, len(ds2_y), 2048):
            zb = torch.from_numpy(ds2_z[i : i + 2048].astype(np.float32)).unsqueeze(1).to(device)
            rrb = torch.from_numpy(ds2_rr[i : i + 2048].astype(np.float32)).to(device)
            out_f = qnet(zb, rrb)
            py_preds.append(out_f.argmax(dim=1).cpu().numpy().astype(np.int8))
            py_logits_i32.append(np.rint(out_f.cpu().numpy() * logit_scale).astype(np.int32))
    py_preds = np.concatenate(py_preds, axis=0)
    py_logits_i32 = np.concatenate(py_logits_i32, axis=0)

    qat_ds2, int_logits, int_preds = evaluate_int_params(qat_params, ds2_z, ds2_rr, ds2_y, device=device)
    tier1_pred_mismatch = int(np.sum(py_preds != int_preds))
    tier1_logit_mismatch = int(np.sum(py_logits_i32 != int_logits))
    tier1_mismatch = tier1_pred_mismatch

    # Noise specificity in pure integer mode
    _, noise_preds = run_integer_only_batch(qat_params, pure_noise_zq, rr_neut, device=device)
    noise_spec_int = float(np.mean(noise_preds == 0))

    print(f"\n=== [Tier-1 Verification] PyTorch QAT vs Pure-Integer Sim: pred_mismatch={tier1_pred_mismatch}/{len(ds2_y)}, logit_mismatch={tier1_logit_mismatch}/{int_logits.size} ===", flush=True)
    print(f"  [QAT INT8 Shift-Only on DS2] Acc={qat_ds2['accuracy']*100:.2f}% | F1(3c)={qat_ds2['macro_f1_3']*100:.2f}% | F1(4c)={qat_ds2['macro_f1_4']*100:.2f}% | NoiseSpec={noise_spec_int*100:.2f}%", flush=True)
    for cname, cm in qat_ds2["per_class"].items():
        print(f"    {cname}: Sens={cm['sensitivity']*100:5.2f}%  Prec={cm['precision']*100:5.2f}%  F1={cm['f1']*100:5.2f}%  Spec={cm['specificity']*100:5.2f}%", flush=True)

    shift_ranges = {
        k: [int(qat_params[k].min()), int(qat_params[k].max())]
        for k in ("conv0_shift", "conv1_shift", "conv2_shift", "conv3_shift", "fc1_shift_g", "fc1_shift_r", "fc1_shift_out")
    }
    print("  Shift ranges [min, max]:", shift_ranges, flush=True)

    summary = {
        "ckpt": str(args.ckpt),
        "device": str(device),
        "epochs": args.epochs,
        "qat_time_s": qat_time,
        "act_exps": list(act_exps),
        "shift_ranges": shift_ranges,
        "tier1_mismatch_count": tier1_mismatch,
        "tier1_logit_mismatch_count": tier1_logit_mismatch,
        "tier1_total_beats": int(len(ds2_y)),
        "ptq_ds2": ptq_ds2,
        "ptq_noise_specificity": ptq_noise_spec,
        "qat_ds2": qat_ds2,
        "qat_noise_specificity": noise_spec_int,
        "history": history,
    }
    (args.out_dir / "stage3_qat_results.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")
    print(f"Saved Stage [3] QAT results to {args.out_dir / 'stage3_qat_results.json'}", flush=True)


if __name__ == "__main__":
    main()
