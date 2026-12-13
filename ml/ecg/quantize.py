"""Đưa W1/W2 về INT8 Shift-Only: PTQ (gấp BatchNorm + chọn thang), tùy chọn tinh chỉnh QAT.

  python -m ml.ecg.quantize                         # chỉ PTQ: bản đã phát hành (ecg_v1)
  python -m ml.ecg.quantize --qat-epochs 3          # thêm QAT

Sau mỗi bản, chạy mô phỏng số nguyên trên toàn bộ DS2 và so từng logit với mô hình PyTorch (phải lệch 0).
"""
import argparse
import time
from pathlib import Path

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

from ml.common import paths
from ml.common.cnn import ShiftOnlyBackbone, calibrate_act_exps, run_integer, shift_ranges, to_numpy
from ml.common.hw_ops import (
    HW_SHIFT_MAX,
    INT8_MAX,
    po2_exp_per_channel,
    quantize,
    quantize_weight,
    rshift_round_ste,
)
from ml.common.train_utils import pick_device, save_json, seed_everything
from ml.ecg.dataset import add_svdb, load_ds
from ml.ecg.dsp import INPUT_EXP, RR_EXP, WIN_LEN
from ml.ecg.metrics import classification_metrics, print_metrics
from ml.ecg.model import EcgConfig, EcgNet, load_checkpoint
from ml.ecg.train import RR_SCALE, Z_SCALE, augment_batch, load_noise, noise_test_set, to_tensors

RR_COMMON_EXP = max(RR_EXP)    # bốn cột RR quy về cùng thang để FC1_SHIFT_R = 0
GAP_LEN = WIN_LEN // 8         # số vị trí vào GAP sau ba lần gộp đôi


class ShiftOnlyEcgNet(ShiftOnlyBackbone):
    """FC1 có hai nhánh: h = rshift(rshift(W_G * gap, shift_g) + W_R * rr + b, shift_out)."""

    def __init__(self, cfg: EcgConfig, act_exps: tuple):
        super().__init__(1, cfg.channels, cfg.kernels, INPUT_EXP, act_exps)
        self.cfg = cfg
        self.fc1_wg = nn.Parameter(torch.empty(cfg.fc1_out, cfg.channels[3]))
        self.fc1_wr = nn.Parameter(torch.empty(cfg.fc1_out, cfg.rr_dim))
        self.fc1_b = nn.Parameter(torch.empty(cfg.fc1_out))
        self.fc2 = nn.Linear(cfg.fc1_out, cfg.num_classes)

    @classmethod
    @torch.no_grad()
    def from_fp32(cls, net: EcgNet, act_exps: tuple) -> "ShiftOnlyEcgNet":
        qnet = cls(net.cfg, act_exps)
        qnet.load_folded_convs(net)
        n_gap = net.cfg.channels[3]
        weight = net.fc1.weight
        # Phần cứng đưa vào tổng GAP (chưa chia), nên chia sẵn trong trọng số
        qnet.fc1_wg.copy_(weight[:, :n_gap] / float(GAP_LEN))
        rr_gain = torch.tensor([2.0 ** (RR_COMMON_EXP - e) for e in RR_EXP], device=weight.device)
        qnet.fc1_wr.copy_(weight[:, n_gap:] * rr_gain)
        qnet.fc1_b.copy_(net.fc1.bias)
        qnet.fc2.weight.copy_(net.fc2.weight)
        qnet.fc2.bias.copy_(net.fc2.bias)
        return qnet

    def fc1_exponents(self) -> tuple:
        """(k_g, k_r, shift_g, shift_out) từng kênh, hai shift luôn nằm trong [0, 31]."""
        a_gap, a_out = self.act_exps[3], self.act_exps[4]
        k_r_min = a_out - RR_COMMON_EXP
        k_r = po2_exp_per_channel(self.fc1_wr, k_r_min, HW_SHIFT_MAX + k_r_min)
        k_g = po2_exp_per_channel(self.fc1_wg)
        # shift_g = (k_g + a_gap) - (k_r + a_rr) âm thì hạ k_r, thay vì cắt bớt trọng số nhánh GAP
        too_small = k_g + a_gap < k_r + RR_COMMON_EXP
        k_r = torch.where(too_small, (k_g + a_gap - RR_COMMON_EXP).clamp(min=k_r_min), k_r)
        k_g_min = k_r + RR_COMMON_EXP - a_gap
        k_g = torch.minimum(torch.maximum(k_g, k_g_min), k_g_min + HW_SHIFT_MAX)
        return k_g, k_r, k_g - k_g_min, k_r - k_r_min

    def quant_fc1(self) -> tuple:
        """(W_G, W_R, b, shift_g, shift_out)."""
        k_g, k_r, shift_g, shift_out = self.fc1_exponents()
        return (quantize_weight(self.fc1_wg, k_g), quantize_weight(self.fc1_wr, k_r),
                quantize(self.fc1_b, k_r + RR_COMMON_EXP), shift_g, shift_out)

    def forward(self, z_q: torch.Tensor, rr_q: torch.Tensor) -> torch.Tensor:
        """Đầu vào là số nguyên dạng float; trả logit ở thang thực để hàm mất mát có nhiệt độ ổn định."""
        gap_sum = self.conv_stack(z_q)
        w_g, w_r, b, shift_g, shift_out = self.quant_fc1()
        # float64: tổng của FC1 có thể vượt 2^24, quá tầm chính xác của float32
        acc_gap = F.linear(gap_sum.double(), w_g.double())
        acc_rr = F.linear(rr_q.double(), w_r.double())
        acc = rshift_round_ste(acc_gap, shift_g.view(1, -1)) + acc_rr + b.double().view(1, -1)
        hidden = torch.clamp(rshift_round_ste(acc, shift_out.view(1, -1)).to(z_q.dtype), 0.0, INT8_MAX)
        w2, b2, k_w2 = self.quant_fc2(self.fc2.weight, self.fc2.bias)
        logits = F.linear(hidden.double(), w2.double(), b2.double()).to(z_q.dtype)
        return logits * 2.0 ** -(k_w2 + self.act_exps[4])

    @torch.no_grad()
    def int_params(self) -> dict:
        """Tham số INT8/INT32 đóng băng, đúng các mảng sẽ ghi vào weights.h."""
        params = self.conv_int_params()
        w_g, w_r, b, shift_g, shift_out = self.quant_fc1()
        w2, b2, k_w2 = self.quant_fc2(self.fc2.weight, self.fc2.bias)
        params["fc1_wg"] = to_numpy(w_g, np.int8)
        params["fc1_wr"] = to_numpy(w_r, np.int8)
        params["fc1_b"] = to_numpy(b, np.int32)
        params["fc1_shift_g"] = to_numpy(shift_g, np.int8)
        params["fc1_shift_r"] = np.zeros(self.cfg.fc1_out, dtype=np.int8)
        params["fc1_shift_out"] = to_numpy(shift_out, np.int8)
        params["fc2_w"] = to_numpy(w2, np.int8)
        params["fc2_b"] = to_numpy(b2, np.int32)
        params["act_exps"] = np.array(self.act_exps, dtype=np.int8)
        params["fc2_k_w2"] = np.array([k_w2], dtype=np.int8)
        return params


# ---------------------------------------------------------------- đánh giá
def predict_integer(params: dict, data: dict, device: torch.device, batch: int = 2048) -> np.ndarray:
    """Logit INT32 [N, 4] từ mô phỏng số nguyên."""
    logits = []
    for start in range(0, len(data["z_q"]), batch):
        z_q = data["z_q"][start:start + batch].reshape(-1, 1, WIN_LEN)
        logits.append(run_integer(params, z_q, data["rr_q"][start:start + batch], device=device)["out"])
    return np.concatenate(logits)


@torch.no_grad()
def predict_torch(qnet: ShiftOnlyEcgNet, params: dict, data: dict, device: torch.device, batch: int = 2048):
    """Logit INT32 [N, 4] từ mô hình PyTorch dùng khi huấn luyện QAT."""
    qnet.eval()
    scale = 2.0 ** (int(params["fc2_k_w2"][0]) + qnet.act_exps[4])
    logits = []
    for start in range(0, len(data["z_q"]), batch):
        z_q = torch.from_numpy(data["z_q"][start:start + batch].astype(np.float32)).unsqueeze(1).to(device)
        rr_q = torch.from_numpy(data["rr_q"][start:start + batch].astype(np.float32)).to(device)
        logits.append(np.rint(qnet(z_q, rr_q).cpu().numpy() * scale).astype(np.int32))
    return np.concatenate(logits)


def evaluate(title: str, qnet: ShiftOnlyEcgNet, test: dict, noise_test: dict, device: torch.device) -> tuple:
    """(tham số INT8, báo cáo) của một bản lượng tử hóa trên DS2 và nhiễu."""
    params = qnet.int_params()
    logits = predict_integer(params, test, device)
    mismatch = int(np.sum(logits != predict_torch(qnet, params, test, device)))
    metrics = classification_metrics(test["y"], logits.argmax(axis=1))
    specificity = float(np.mean(predict_integer(params, noise_test, device).argmax(axis=1) == 0))
    print_metrics(title, metrics, specificity)
    print(f"    PyTorch vs integer simulation: {mismatch}/{logits.size} logits differ", flush=True)
    report = {"ds2": metrics, "noise_specificity": specificity, "shift_ranges": shift_ranges(params),
              "logit_mismatch": mismatch, "n_logits": int(logits.size)}
    return params, report


# ---------------------------------------------------------------- QAT
def finetune(qnet: ShiftOnlyEcgNet, train: dict, noise: torch.Tensor, args, device: torch.device) -> list:
    z, rr, y = to_tensors(train, device)
    rr_scale = torch.tensor(RR_SCALE, device=device).view(1, 4)
    weights = torch.tensor(args.weights, dtype=torch.float32, device=device)
    criterion = nn.CrossEntropyLoss(weight=weights, label_smoothing=0.02)
    optimizer = torch.optim.AdamW(qnet.parameters(), lr=args.lr, weight_decay=2e-4)
    schedule = torch.optim.lr_scheduler.CosineAnnealingLR(
        optimizer, T_max=args.qat_epochs, eta_min=min(args.lr * 0.2, 5e-6))
    history = []
    started = time.perf_counter()
    for epoch in range(1, args.qat_epochs + 1):
        qnet.train()
        order = torch.randperm(len(y), device=device)
        loss_sum = 0.0
        for start in range(0, len(y), args.batch_size):
            idx = order[start:start + args.batch_size]
            z_batch, rr_batch = augment_batch(z[idx], rr[idx], noise)
            # Đầu vào đã tăng cường phải quay về lưới số nguyên như phần cứng sẽ nhận
            z_batch = torch.floor(z_batch * Z_SCALE + 0.5).clamp(-INT8_MAX, INT8_MAX)
            rr_batch = torch.floor(rr_batch * rr_scale + 0.5).clamp(-INT8_MAX, INT8_MAX)
            optimizer.zero_grad(set_to_none=True)
            loss = criterion(qnet(z_batch, rr_batch), y[idx])
            loss.backward()
            nn.utils.clip_grad_norm_(qnet.parameters(), 3.0)
            optimizer.step()
            loss_sum += float(loss.item()) * len(idx)
        schedule.step()
        history.append({"epoch": epoch, "train_loss": loss_sum / len(y)})
        print(f"  [QAT] epoch {epoch}/{args.qat_epochs} loss={loss_sum / len(y):.4f} "
              f"({time.perf_counter() - started:.1f}s)", flush=True)
    return history


def main() -> None:
    ap = argparse.ArgumentParser(description="Lượng tử hóa ECG về INT8 Shift-Only")
    ap.add_argument("--ckpt", type=Path, default=paths.ECG_RELEASE_FP32)
    ap.add_argument("--data", type=Path, default=paths.MITBIH_NPZ)
    ap.add_argument("--svdb", type=Path, default=paths.SVDB_NPZ)
    ap.add_argument("--nstdb", type=Path, default=paths.NSTDB_NPZ)
    ap.add_argument("--svdb-n-frac", type=float, default=0.25)
    ap.add_argument("--out-dir", type=Path, default=paths.CHECKPOINT_DIR / "ecg_int8")
    ap.add_argument("--device", default="auto", choices=("auto", "cuda", "cpu"))
    ap.add_argument("--qat-epochs", type=int, default=0, help="0 = chỉ PTQ (mặc định)")
    ap.add_argument("--batch-size", type=int, default=256)
    ap.add_argument("--lr", type=float, default=3e-5)
    ap.add_argument("--weights", type=float, nargs=4, default=(1.0, 2.0, 1.2, 1.8), help="trọng số lớp N S V F")
    ap.add_argument("--seed", type=int, default=42)
    args = ap.parse_args()

    seed_everything(args.seed)
    device = pick_device(args.device)
    args.out_dir.mkdir(parents=True, exist_ok=True)
    net = load_checkpoint(args.ckpt).to(device)
    test = load_ds(args.data, "ds2")
    train = add_svdb(load_ds(args.data, "ds1"), args.svdb, args.svdb_n_frac, args.seed)
    noise_float, noise_int8 = load_noise(args.nstdb, args.seed)
    noise_test = noise_test_set(noise_int8)

    z, rr, _ = to_tensors(train, device)
    act_exps = calibrate_act_exps(net, (z, rr), device)
    print(f"activation exponents: {act_exps}")
    qnet = ShiftOnlyEcgNet.from_fp32(net, act_exps).to(device)
    params, ptq_report = evaluate("PTQ DS2", qnet, test, noise_test, device)
    np.savez(args.out_dir / "ptq_int_params.npz", **params)
    report = {"ckpt": args.ckpt.name, "act_exps": list(act_exps), "ptq": ptq_report}

    if args.qat_epochs > 0:
        history = finetune(qnet, train, torch.from_numpy(noise_float).to(device), args, device)
        params, qat_report = evaluate("QAT DS2", qnet, test, noise_test, device)
        np.savez(args.out_dir / "qat_int_params.npz", **params)
        report["qat"] = qat_report | {"history": history}
    save_json(report, args.out_dir / "results.json")
    print(f"saved {args.out_dir / 'results.json'}")


if __name__ == "__main__":
    main()
