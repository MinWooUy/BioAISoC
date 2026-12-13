"""Đưa 15 mô hình LOSO của PPG về INT8 Shift-Only: PTQ, tùy chọn tinh chỉnh QAT.

  python -m ml.ppg.quantize                         # PTQ cả 15 lượt
  python -m ml.ppg.quantize --qat-epochs 4          # thêm QAT: cấu hình của bản đã phát hành (ppg_v0)

Thang đầu ra từng layer chọn trên dữ liệu huấn luyện của chính lượt đó. Mỗi bản được chạy mô phỏng số nguyên
trên toàn bộ dữ liệu kiểm thử và so từng giá trị INT32 với mô hình PyTorch (phải lệch 0).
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
from ml.common.hw_ops import HW_SHIFT_MAX, INT8_MAX, po2_exp_per_channel, quantize, quantize_weight, rshift_round_ste
from ml.common.train_utils import pick_device, save_json, seed_everything
from ml.ppg.dataset import SUBJECTS, load_ppg, loso_split
from ml.ppg.dsp import INPUT_EXP, WIN_LEN
from ml.ppg.metrics import loso_report, mean_abs_error, postprocess, print_report
from ml.ppg.model import HR_OFFSET, PpgConfig, PpgNet, load_checkpoint
from ml.ppg.train import X_SCALE, PpgTensors, train_epoch

GAP_LEN = WIN_LEN // 8         # số vị trí vào GAP sau ba lần gộp đôi
N_AUX = 4                      # RTL v0 luôn ghép 4 cột RR vào FC1; PPG để trọng số bằng 0
FC2_EXP_RANGE = (-8, 20)


class ShiftOnlyPpgNet(ShiftOnlyBackbone):
    """FC1: h = rshift(W * gap + b, shift_out). FC2: một giá trị INT32, đổi về BPM bằng 2^-fc2_total_exp."""

    def __init__(self, cfg: PpgConfig, act_exps: tuple):
        super().__init__(cfg.in_ch, cfg.channels, cfg.kernels, INPUT_EXP, act_exps, cfg.dilations)
        self.cfg = cfg
        self.fc1 = nn.Linear(cfg.channels[3], cfg.fc1_out)
        self.fc2 = nn.Linear(cfg.fc1_out, 1)

    @classmethod
    @torch.no_grad()
    def from_fp32(cls, net: PpgNet, act_exps: tuple) -> "ShiftOnlyPpgNet":
        qnet = cls(net.cfg, act_exps)
        qnet.load_folded_convs(net)
        # Phần cứng đưa vào tổng GAP (chưa chia), nên chia sẵn trong trọng số
        qnet.fc1.weight.copy_(net.fc1.weight / float(GAP_LEN))
        qnet.fc1.bias.copy_(net.fc1.bias)
        qnet.fc2.load_state_dict(net.fc2.state_dict())
        return qnet

    def quant_fc1(self) -> tuple:
        """(W int8, b int32, shift_out), shift luôn nằm trong [0, 31]."""
        a_gap, a_out = self.act_exps[3], self.act_exps[4]
        k_w = po2_exp_per_channel(self.fc1.weight, a_out - a_gap, HW_SHIFT_MAX + a_out - a_gap)
        return quantize_weight(self.fc1.weight, k_w), quantize(self.fc1.bias, k_w + a_gap), k_w + a_gap - a_out

    def forward(self, x_q: torch.Tensor) -> torch.Tensor:
        """x_q là số nguyên dạng float -> nhịp tim trừ HR_OFFSET, [N]."""
        gap_sum = self.conv_stack(x_q)
        w1, b1, shift_out = self.quant_fc1()
        # float64: tổng của FC1 có thể vượt 2^24, quá tầm chính xác của float32
        acc = F.linear(gap_sum.double(), w1.double(), b1.double())
        hidden = torch.clamp(rshift_round_ste(acc, shift_out.view(1, -1)).to(x_q.dtype), 0.0, INT8_MAX)
        w2, b2, k_w2 = self.quant_fc2(self.fc2.weight, self.fc2.bias, *FC2_EXP_RANGE)
        out = F.linear(hidden.double(), w2.double(), b2.double()).squeeze(-1)
        return (out * 2.0 ** -(k_w2 + self.act_exps[4])).to(x_q.dtype)

    @torch.no_grad()
    def int_params(self) -> dict:
        """Tham số INT8/INT32 đóng băng, đúng các mảng sẽ ghi vào weights.h."""
        params = self.conv_int_params()
        n_out = self.cfg.fc1_out
        w1, b1, shift_out = self.quant_fc1()
        w2, b2, k_w2 = self.quant_fc2(self.fc2.weight, self.fc2.bias, *FC2_EXP_RANGE)
        params["fc1_wg"] = to_numpy(w1, np.int8)
        params["fc1_wr"] = np.zeros((n_out, N_AUX), dtype=np.int8)
        params["fc1_b"] = to_numpy(b1, np.int32)
        params["fc1_shift_g"] = np.zeros(n_out, dtype=np.int8)
        params["fc1_shift_r"] = np.zeros(n_out, dtype=np.int8)
        params["fc1_shift_out"] = to_numpy(shift_out, np.int8)
        params["fc2_w"] = to_numpy(w2, np.int8)
        params["fc2_b"] = to_numpy(b2, np.int32)
        params["act_exps"] = np.array(self.act_exps, dtype=np.int8)
        params["fc2_k_w2"] = np.array([k_w2], dtype=np.int8)
        params["fc2_total_exp"] = np.array([k_w2 + self.act_exps[4]], dtype=np.int8)
        return params


# ---------------------------------------------------------------- đánh giá
def hr_from_int32(out: np.ndarray, params: dict) -> np.ndarray:
    """INT32 của FC2 -> BPM, phép tính mà CPU làm sau khi đọc kết quả."""
    scale = 2.0 ** -int(params["fc2_total_exp"][0])
    return (out.astype(np.float64) * scale + HR_OFFSET).astype(np.float32)


def predict_integer(params: dict, x_q: np.ndarray, device: torch.device, batch: int = 1024) -> np.ndarray:
    """INT32 [N] từ mô phỏng số nguyên."""
    outputs = []
    for start in range(0, len(x_q), batch):
        outputs.append(run_integer(params, x_q[start:start + batch], device=device)["out"][:, 0])
    return np.concatenate(outputs)


@torch.no_grad()
def predict_torch(qnet: ShiftOnlyPpgNet, params: dict, x_q: np.ndarray, device: torch.device,
                  batch: int = 1024) -> np.ndarray:
    """INT32 [N] từ mô hình PyTorch dùng khi huấn luyện QAT."""
    qnet.eval()
    scale = 2.0 ** int(params["fc2_total_exp"][0])
    outputs = []
    for start in range(0, len(x_q), batch):
        x = torch.from_numpy(x_q[start:start + batch].astype(np.float32)).to(device)
        outputs.append(np.rint(qnet(x).cpu().numpy() * scale).astype(np.int32))
    return np.concatenate(outputs)


class LosoResult:
    """Gom dự đoán INT8 của các lượt (bản "ptq" hoặc "qat") rồi lập báo cáo chung."""

    def __init__(self, name: str, data: dict, out_dir: Path):
        self.name, self.data, self.out_dir = name, data, out_dir
        self.raw = np.full(len(data["y_bpm"]), np.nan, dtype=np.float32)
        self.post = self.raw.copy()
        self.folds = {}

    def add_fold(self, subject: int, qnet: ShiftOnlyPpgNet, fp32_mae: float, device: torch.device) -> None:
        """Lưu tham số, chạy mô phỏng số nguyên trên người kiểm thử và so với PyTorch."""
        params = qnet.int_params()
        np.savez(self.out_dir / f"ppg_v0_{self.name}_S{subject:02d}.npz", **params)
        test = self.data["subject_id"] == subject
        x_q, truth = self.data["x_q"][test], self.data["y_bpm"][test]
        out = predict_integer(params, x_q, device)
        mismatch = int(np.sum(out != predict_torch(qnet, params, x_q, device)))
        self.raw[test] = hr_from_int32(out, params)
        self.post[test] = postprocess(self.raw[test], self.data["session_id"][test])
        mae = mean_abs_error(self.post[test], truth)
        self.folds[f"S{subject:02d}"] = {
            "act_exps": params["act_exps"].tolist(), "shift_ranges": shift_ranges(params),
            "fp32_mae_post": fp32_mae, "int8_mae_post": mae, "int32_mismatch": mismatch,
        }
        print(f"  S{subject:02d} {self.name}: FP32 {fp32_mae:.2f} -> INT8 {mae:.2f} BPM, "
              f"{mismatch}/{len(out)} outputs differ from PyTorch", flush=True)

    def report(self) -> dict:
        report = loso_report(self.data, self.raw, self.post)
        print_report(f"INT8 {self.name}", report)
        mismatch = sum(fold["int32_mismatch"] for fold in self.folds.values())
        print(f"    {mismatch} of {int(np.isfinite(self.raw).sum())} INT32 outputs differ from PyTorch", flush=True)
        return {"int32_mismatch": mismatch, "folds": self.folds, "report": report}


# ---------------------------------------------------------------- một lượt LOSO
def quantize_fold(subject: int, data: dict, ckpt_dir: Path, device: torch.device) -> tuple:
    """(mô hình INT8 sau PTQ, sai số FP32 của lượt đó)."""
    net, fp32_metrics = load_checkpoint(ckpt_dir / f"ppg_v0_fold_S{subject:02d}.pt")
    net = net.to(device)
    train_mask, _, _ = loso_split(data["subject_id"], subject)
    x_train = torch.from_numpy(data["x_q"][train_mask].astype(np.float32) / X_SCALE)
    act_exps = calibrate_act_exps(net, (x_train,), device=device)
    return ShiftOnlyPpgNet.from_fp32(net, act_exps).to(device), fp32_metrics["mae_pp"]


def to_int8_grid(x: torch.Tensor) -> torch.Tensor:
    """Đầu vào đã tăng cường quay về lưới số nguyên như phần cứng sẽ nhận."""
    return torch.floor(x * X_SCALE + 0.5).clamp(-INT8_MAX, INT8_MAX)


def finetune(qnet: ShiftOnlyPpgNet, subject: int, data: dict, tensors: PpgTensors, args) -> None:
    train_mask, _, _ = loso_split(data["subject_id"], subject)
    train_idx = torch.from_numpy(np.where(train_mask)[0]).to(tensors.x.device)
    optimizer = torch.optim.AdamW(qnet.parameters(), lr=args.lr, weight_decay=2e-4)
    schedule = torch.optim.lr_scheduler.CosineAnnealingLR(optimizer, T_max=args.qat_epochs, eta_min=args.lr * 0.2)
    for _ in range(args.qat_epochs):
        train_epoch(qnet, tensors, train_idx, optimizer, args.batch_size, max_grad=3.0, to_input=to_int8_grid)
        schedule.step()


def main() -> None:
    ap = argparse.ArgumentParser(description="Lượng tử hóa PPG về INT8 Shift-Only")
    ap.add_argument("--ckpt-dir", type=Path, default=paths.PPG_RELEASE_FP32_DIR)
    ap.add_argument("--data", type=Path, default=paths.PPG_NPZ)
    ap.add_argument("--out-dir", type=Path, default=paths.CHECKPOINT_DIR / "ppg_int8")
    ap.add_argument("--folds", type=int, nargs="+", default=list(SUBJECTS))
    ap.add_argument("--qat-epochs", type=int, default=0, help="0 = chỉ PTQ (mặc định)")
    ap.add_argument("--batch-size", type=int, default=512)
    ap.add_argument("--lr", type=float, default=1.5e-4)
    ap.add_argument("--device", default="auto", choices=("auto", "cuda", "cpu"))
    ap.add_argument("--seed", type=int, default=42)
    args = ap.parse_args()

    seed_everything(args.seed)
    device = pick_device(args.device)
    args.out_dir.mkdir(parents=True, exist_ok=True)
    data = load_ppg(args.data)
    started = time.perf_counter()

    # Hai vòng riêng để giữ đúng chuỗi ngẫu nhiên của bản đã phát hành: QAT chỉ bắt đầu sau khi PTQ xong cả 15 lượt
    ptq = LosoResult("ptq", data, args.out_dir)
    for subject in args.folds:
        qnet, fp32_mae = quantize_fold(subject, data, args.ckpt_dir, device)
        ptq.add_fold(subject, qnet, fp32_mae, device)
    summary = {"ptq": ptq.report()}

    if args.qat_epochs > 0:
        tensors = PpgTensors.from_arrays(data, device)
        qat = LosoResult("qat", data, args.out_dir)
        for subject in args.folds:
            qnet, fp32_mae = quantize_fold(subject, data, args.ckpt_dir, device)
            finetune(qnet, subject, data, tensors, args)
            qat.add_fold(subject, qnet, fp32_mae, device)
        summary["qat"] = qat.report()
    save_json(summary, args.out_dir / "results.json")
    print(f"saved {args.out_dir / 'results.json'} ({time.perf_counter() - started:.0f} s)")


if __name__ == "__main__":
    main()
