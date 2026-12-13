"""Huấn luyện PPG FP32 theo LOSO: 15 lượt, mỗi lượt để riêng một người ra kiểm thử và một người làm validation.

  python -m ml.ppg.train                                   # đúng cấu hình của bản v0 đã phát hành
  python -m ml.ppg.train --folds 1 5 --epochs 2            # chạy thử nhanh
  python -m ml.ppg.train --dilations 1 2 4 8 --pool avg    # thí nghiệm kiến trúc
"""
import argparse
import time
from dataclasses import asdict, dataclass
from pathlib import Path

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

from ml.common import paths
from ml.common.train_utils import clone_state, pick_device, save_json, seed_everything
from ml.ppg.dataset import SUBJECTS, load_ppg, loso_split
from ml.ppg.dsp import INPUT_EXP
from ml.ppg.metrics import loso_report, mean_abs_error, postprocess, print_report
from ml.ppg.model import HR_OFFSET, PpgConfig, PpgNet

X_SCALE = float(2 ** INPUT_EXP)
X_MAX = 127.0 / X_SCALE


@dataclass
class PpgTensors:
    """Toàn bộ dữ liệu đặt sẵn trên GPU; has_next[i] = cửa sổ i + 1 thuộc cùng phiên đo."""
    x: torch.Tensor
    y: torch.Tensor
    has_next: torch.Tensor

    @classmethod
    def from_arrays(cls, data: dict, device: torch.device) -> "PpgTensors":
        session = data["session_id"]
        has_next = np.zeros(len(session), dtype=bool)
        has_next[:-1] = session[:-1] == session[1:]
        return cls(x=torch.from_numpy(data["x_q"].astype(np.float32) / X_SCALE).to(device),
                   y=torch.from_numpy(data["y_bpm"]).to(device),
                   has_next=torch.from_numpy(has_next).to(device))


def log_cosh_loss(pred: torch.Tensor, target: torch.Tensor) -> torch.Tensor:
    """log(cosh(e)): giống bình phương khi sai số nhỏ, giống trị tuyệt đối khi sai số lớn."""
    error = torch.abs(pred - target)
    return torch.mean(error + F.softplus(-2.0 * error) - 0.6931471805599453)


def resample(x: torch.Tensor, length: int) -> torch.Tensor:
    return F.interpolate(x, size=length, mode="linear", align_corners=False)


def augment_batch(tensors: PpgTensors, idx: torch.Tensor) -> tuple:
    """Tăng cường trên GPU. Co giãn thời gian đổi luôn nhãn nhịp tim, để mạng gặp đủ dải nhịp tim."""
    x, y = tensors.x[idx].clone(), tensors.y[idx].clone()
    n, n_ch, length = x.shape
    dev = x.device

    # 1. Biên độ từng kênh +-12 %
    x = x * (1.0 + (torch.rand((n, n_ch, 1), device=dev) * 0.24 - 0.12))

    # 2. Nhiễu Gauss nhẹ trên một nửa số mẫu
    noisy = (torch.rand((n, 1, 1), device=dev) < 0.50).to(x.dtype)
    x = x + noisy * torch.randn_like(x) * 0.04

    # 3. 25 % chậm lại, 25 % nhanh lên
    u = torch.rand(n, device=dev)
    slow = u < 0.25
    fast = (u >= 0.25) & (u < 0.50) & tensors.has_next[idx]
    if slow.any():
        ratio = float(torch.empty(1).uniform_(0.86, 0.99))
        part = max(192, int(round(length * ratio)))
        start = int(torch.randint(0, length - part + 1, (1,)))
        x[slow] = resample(x[slow, :, start:start + part], length)
        y[slow] = y[slow] * (part / length)
    if fast.any():
        # Nối thêm 2 s của cửa sổ kế tiếp rồi nén lại
        ratio = float(torch.empty(1).uniform_(1.02, 1.24))
        part = min(320, int(round(length * ratio)))
        current = idx[fast]
        longer = torch.cat([x[fast], tensors.x[current + 1, :, 192:256]], dim=-1)
        x[fast] = resample(longer[:, :, :part], length)
        w_next = 0.5 * (part - length) / 64.0
        blended = (1.0 - w_next) * tensors.y[current] + w_next * tensors.y[current + 1]
        y[fast] = torch.clamp(blended * (part / length), 35.0, 210.0)

    # 4. Dịch thời gian cả lô +-8 mẫu
    shift = int(torch.randint(-8, 9, (1,)))
    if shift > 0:
        x = F.pad(x[:, :, :-shift], (shift, 0), mode="replicate")
    elif shift < 0:
        x = F.pad(x[:, :, -shift:], (0, -shift), mode="replicate")
    return torch.clamp(x, -X_MAX, X_MAX), y


@torch.no_grad()
def predict(net: nn.Module, x: torch.Tensor, batch: int = 1024) -> np.ndarray:
    """Nhịp tim (BPM) từng cửa sổ."""
    net.eval()
    outputs = []
    for start in range(0, len(x), batch):
        outputs.append((net(x[start:start + batch]) + HR_OFFSET).cpu().numpy())
    return np.concatenate(outputs)


def train_epoch(net: nn.Module, tensors: PpgTensors, train_idx: torch.Tensor, optimizer, batch_size: int,
                max_grad: float, to_input=None) -> None:
    """Một epoch. to_input: hàm đưa lô đã tăng cường về dạng đầu vào của mạng (dùng cho QAT)."""
    net.train()
    order = train_idx[torch.randperm(len(train_idx), device=train_idx.device)]
    for start in range(0, len(order), batch_size):
        x, y = augment_batch(tensors, order[start:start + batch_size])
        if to_input is not None:
            x = to_input(x)
        optimizer.zero_grad(set_to_none=True)
        loss = log_cosh_loss(net(x), y - HR_OFFSET)
        loss.backward()
        nn.utils.clip_grad_norm_(net.parameters(), max_grad)
        optimizer.step()


def train_fold(subject: int, data: dict, tensors: PpgTensors, cfg: PpgConfig, args, device: torch.device) -> tuple:
    """Huấn luyện một lượt -> (mô hình, thông tin).

    args.select = "val": giữ epoch có sai số validation nhỏ nhất; "last": giữ epoch cuối.
    """
    seed_everything(args.seed + subject)
    train_mask, val_subject, _ = loso_split(data["subject_id"], subject)
    train_idx = torch.from_numpy(np.where(train_mask)[0]).to(device)
    val_mask = data["subject_id"] == val_subject
    val_x = tensors.x[torch.from_numpy(val_mask).to(device)]

    net = PpgNet(cfg).to(device)
    optimizer = torch.optim.AdamW(net.parameters(), lr=args.lr, weight_decay=3e-4)
    schedule = torch.optim.lr_scheduler.CosineAnnealingLR(optimizer, T_max=args.epochs, eta_min=args.lr * 0.02)
    best_mae, best_epoch, best_state = float("inf"), 0, None
    started = time.perf_counter()
    for epoch in range(1, args.epochs + 1):
        train_epoch(net, tensors, train_idx, optimizer, args.batch_size, max_grad=5.0)
        schedule.step()
        val_mae = float(np.mean(np.abs(predict(net, val_x) - data["y_bpm"][val_mask])))
        if val_mae < best_mae or args.select == "last":
            best_mae, best_epoch, best_state = val_mae, epoch, clone_state(net)
    net.load_state_dict(best_state)
    info = {"val_subject": val_subject, "best_epoch": best_epoch, "best_val_mae": round(best_mae, 4),
            "time_s": round(time.perf_counter() - started, 1)}
    return net, info


def main() -> None:
    ap = argparse.ArgumentParser(description="Huấn luyện PPG FP32 theo LOSO")
    ap.add_argument("--data", type=Path, default=paths.PPG_NPZ)
    ap.add_argument("--out-dir", type=Path, default=paths.CHECKPOINT_DIR / "ppg_fp32")
    ap.add_argument("--folds", type=int, nargs="+", default=list(SUBJECTS), help="người để kiểm thử (mặc định cả 15)")
    ap.add_argument("--kernels", type=int, nargs=4, default=(7, 5, 5, 3))
    ap.add_argument("--channels", type=int, nargs=4, default=(16, 32, 48, 64))
    ap.add_argument("--dilations", type=int, nargs=4, default=(1, 1, 1, 1))
    ap.add_argument("--pool", choices=("max", "avg"), default="max")
    ap.add_argument("--epochs", type=int, default=28)
    ap.add_argument("--batch-size", type=int, default=512)
    ap.add_argument("--lr", type=float, default=3.5e-3)
    ap.add_argument("--select", choices=("val", "last"), default="val", help="epoch được giữ lại của mỗi lượt")
    ap.add_argument("--device", default="auto", choices=("auto", "cuda", "cpu"))
    ap.add_argument("--seed", type=int, default=42)
    args = ap.parse_args()

    device = pick_device(args.device)
    torch.backends.cudnn.benchmark = True
    args.out_dir.mkdir(parents=True, exist_ok=True)
    cfg = PpgConfig(name="PPG_CNN_k" + "".join(map(str, args.kernels)), channels=tuple(args.channels),
                    kernels=tuple(args.kernels), dilations=tuple(args.dilations), pool=args.pool)
    data = load_ppg(args.data)
    tensors = PpgTensors.from_arrays(data, device)
    print(f"PPG FP32 LOSO: {cfg}, {PpgNet(cfg).int8_weight_bytes()} weight bytes, device={device}", flush=True)

    raw = np.full(len(data["y_bpm"]), np.nan, dtype=np.float32)
    post = raw.copy()
    folds = {}
    for subject in args.folds:
        net, info = train_fold(subject, data, tensors, cfg, args, device)
        test = data["subject_id"] == subject
        raw[test] = predict(net, tensors.x[torch.from_numpy(test).to(device)])
        post[test] = postprocess(raw[test], data["session_id"][test])
        info["mae_raw"] = mean_abs_error(raw[test], data["y_bpm"][test])
        info["mae_pp"] = mean_abs_error(post[test], data["y_bpm"][test])
        folds[f"S{subject:02d}"] = info
        torch.save({"config": asdict(cfg), "subject": subject, "metrics": info, "state_dict": clone_state(net)},
                   args.out_dir / f"ppg_v0_fold_S{subject:02d}.pt")
        print(f"  S{subject:02d} (val S{info['val_subject']:02d}): MAE raw {info['mae_raw']:.2f}, "
              f"post {info['mae_pp']:.2f} BPM, best epoch {info['best_epoch']} ({info['time_s']} s)", flush=True)

    report = loso_report(data, raw, post)
    print_report("FP32", report)
    settings = {"epochs": args.epochs, "batch_size": args.batch_size, "lr": args.lr, "seed": args.seed,
                "select": args.select}
    save_json({"config": asdict(cfg), "settings": settings, "folds": folds, "report": report},
              args.out_dir / "results.json")
    np.savez_compressed(args.out_dir / "predictions.npz", raw=raw, post=post)
    print(f"saved {args.out_dir / 'results.json'}")


if __name__ == "__main__":
    main()
