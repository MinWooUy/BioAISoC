"""Huấn luyện ECG FP32: W1 (23.4 KB khi về INT8), rồi W2 (5.9 KB) chưng cất từ W1.

  python -m ml.ecg.train                    # đúng cấu hình của bản v4 đã phát hành
  python -m ml.ecg.train --validate         # thêm lượt chia bệnh nhân trong DS1 để chọn siêu tham số

Đầu vào là dữ liệu INT8 đổi về thang thực, nên mạng học đúng thứ phần cứng sẽ nhận. DS2 chỉ dùng để đánh giá.
"""
import argparse
import time
from pathlib import Path

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

from ml.common import paths
from ml.common.int_dsp import zscore_int8
from ml.common.train_utils import average_states, clone_state, pick_device, save_json, seed_everything
from ml.ecg.dataset import CLASS_NAMES, add_svdb, load_ds
from ml.ecg.dsp import INPUT_EXP, RR_EXP, WIN_LEN
from ml.ecg.metrics import classification_metrics, print_metrics
from ml.ecg.model import W1, W2, EcgConfig, EcgNet

Z_SCALE = float(2 ** INPUT_EXP)
RR_SCALE = tuple(float(2 ** e) for e in RR_EXP)
Z_MAX = 127.0 / Z_SCALE

# Năm bệnh nhân DS1 giữ lại khi --validate (208 ở lại tập huấn luyện vì chiếm 90 % lớp F)
VAL_RECORDS = (106, 118, 201, 207, 223)
NEUTRAL_RR = (54, 54, 54, 32)      # RR đều 0.84 s, dùng khi đo trên nhiễu thuần
N_NOISE_TEST = 1200


# ---------------------------------------------------------------- dữ liệu
def to_tensors(data: dict, device: torch.device) -> tuple:
    """(z [N, 1, 360], rr [N, 4], y) ở thang thực."""
    rr_scale = np.array(RR_SCALE, dtype=np.float32)
    z = torch.from_numpy(data["z_q"].astype(np.float32) / Z_SCALE).unsqueeze(1).to(device)
    rr = torch.from_numpy(data["rr_q"].astype(np.float32) / rr_scale).to(device)
    y = torch.from_numpy(data["y"].astype(np.int64)).to(device)
    return z, rr, y


def load_noise(nstdb_npz: Path, seed: int, n_windows: int = 3000) -> tuple:
    """(cửa sổ nhiễu chuẩn hóa để tăng cường, cửa sổ nhiễu INT8 để đo báo động giả)."""
    nstdb = np.load(nstdb_npz)
    signals = [nstdb["bw"], nstdb["em"], nstdb["ma"]]
    rng = np.random.default_rng(seed)
    augment, test = [], []
    for i in range(n_windows):
        signal = signals[i % 3]
        start = int(rng.integers(0, len(signal) - WIN_LEN))
        window = signal[start:start + WIN_LEN]
        real = window.astype(np.float32)
        augment.append((real - real.mean()) / (real.std() + 1e-6))
        if i < N_NOISE_TEST:
            test.append(zscore_int8(window, INPUT_EXP))
    return np.array(augment, dtype=np.float32), np.array(test, dtype=np.int8)


def noise_test_set(noise_int8: np.ndarray) -> dict:
    """Nhiễu thuần coi như nhịp bình thường: dự đoán khác N là báo động giả."""
    n = len(noise_int8)
    return {"z_q": noise_int8, "rr_q": np.tile(np.array(NEUTRAL_RR, dtype=np.int8), (n, 1)),
            "y": np.zeros(n, dtype=np.int8)}


def augment_batch(z: torch.Tensor, rr: torch.Tensor, noise: torch.Tensor) -> tuple:
    """Tăng cường trên GPU; mỗi phép áp dụng độc lập theo từng mẫu."""
    n, _, length = z.shape
    dev = z.device

    # 1. Lệch đỉnh R +-5 mẫu, phần trống điền 0
    shifted = torch.rand(n, device=dev) < 0.5
    if shifted.any():
        offsets = torch.randint(-5, 6, (n,), device=dev)
        offsets = torch.where(shifted, offsets, torch.zeros_like(offsets))
        source = torch.arange(length, device=dev).unsqueeze(0) - offsets.unsqueeze(1)
        inside = (source >= 0) & (source < length)
        moved = torch.gather(z.squeeze(1), 1, source.clamp(0, length - 1))
        z = torch.where(inside, moved, torch.zeros_like(moved)).unsqueeze(1)

    # 2. Biên độ x0.85 .. x1.15
    use = torch.rand(n, 1, 1, device=dev) < 0.5
    gain = 0.85 + 0.30 * torch.rand(n, 1, 1, device=dev)
    z = torch.where(use, z * gain, z)

    # 3. Cộng nhiễu NSTDB thật
    use = torch.rand(n, 1, 1, device=dev) < 0.5
    picked = torch.randint(0, noise.shape[0], (n,), device=dev)
    level = 0.05 + 0.25 * torch.rand(n, 1, 1, device=dev)
    z = torch.where(use, z + level * noise[picked].unsqueeze(1), z)

    # 4. Lệch nền +-0.15
    use = torch.rand(n, 1, 1, device=dev) < 0.3
    offset = torch.rand(n, 1, 1, device=dev) * 0.30 - 0.15
    z = torch.where(use, z + offset, z)

    # 5. Đổi nhịp tim: nhân ba RR tuyệt đối với cùng một hệ số, giữ nguyên tỉ số RR, để mạng không học
    #    thuộc nhịp tim của bệnh nhân DS1; sau đó rung +-2 %
    use = torch.rand(n, 1, device=dev) < 0.7
    tempo = 0.65 + 0.90 * torch.rand(n, 1, device=dev)
    rr_abs = torch.where(use, rr[:, :3] * tempo, rr[:, :3]).clamp(0.20, 127.0 / 64.0)
    jitter = 0.98 + 0.04 * torch.rand(n, 4, device=dev)
    rr = torch.cat([rr_abs, rr[:, 3:4]], dim=1) * jitter
    return z.clamp(-Z_MAX, Z_MAX), rr


# ---------------------------------------------------------------- đánh giá
@torch.no_grad()
def predict(model: nn.Module, data: dict, device: torch.device, batch: int = 1024) -> np.ndarray:
    model.eval()
    z, rr, _ = to_tensors(data, device)
    labels = []
    for start in range(0, len(z), batch):
        logits = model(z[start:start + batch], rr[start:start + batch])
        labels.append(logits.argmax(dim=1).cpu().numpy())
    return np.concatenate(labels)


def noise_specificity(predicted: np.ndarray) -> dict:
    counts = {}
    for c, name in enumerate(CLASS_NAMES):
        counts[name] = int(np.sum(predicted == c))
    return {"n_windows": len(predicted), "noise_specificity": float(np.mean(predicted == 0)), "pred_counts": counts}


# ---------------------------------------------------------------- huấn luyện
def distillation_loss(student: torch.Tensor, teacher: torch.Tensor, temperature: float) -> torch.Tensor:
    log_p = F.log_softmax(student / temperature, dim=1)
    target = F.softmax(teacher / temperature, dim=1)
    return F.kl_div(log_p, target, reduction="batchmean") * temperature * temperature


def train_model(cfg: EcgConfig, train: dict, noise: torch.Tensor, args, device: torch.device, seed: int,
                val: dict = None, teacher: nn.Module = None) -> tuple:
    """Trả (mô hình, lịch sử, giây). Có val: giữ epoch tốt nhất; không có: trung bình 5 epoch cuối (SWA)."""
    seed_everything(seed)
    model = EcgNet(cfg).to(device)
    z, rr, y = to_tensors(train, device)
    weights = torch.tensor(args.weights, dtype=torch.float32, device=device)
    criterion = nn.CrossEntropyLoss(weight=weights, label_smoothing=0.03)
    optimizer = torch.optim.AdamW(model.parameters(), lr=args.lr, weight_decay=1.5e-3)
    schedule = torch.optim.lr_scheduler.CosineAnnealingLR(optimizer, T_max=args.epochs, eta_min=2e-5)
    if teacher is not None:
        teacher.eval()

    history, last_states = [], []
    best_state, best_f1 = None, -1.0
    started = time.perf_counter()
    for epoch in range(1, args.epochs + 1):
        model.train()
        order = torch.randperm(len(y), device=device)
        loss_sum = 0.0
        for start in range(0, len(y), args.batch_size):
            idx = order[start:start + args.batch_size]
            z_batch, rr_batch = augment_batch(z[idx], rr[idx], noise)
            optimizer.zero_grad(set_to_none=True)
            logits = model(z_batch, rr_batch)
            loss = criterion(logits, y[idx])
            if teacher is not None:
                with torch.no_grad():
                    teacher_logits = teacher(z_batch, rr_batch)
                soft = distillation_loss(logits, teacher_logits, args.kd_temperature)
                loss = (1.0 - args.kd_alpha) * loss + args.kd_alpha * soft
            loss.backward()
            nn.utils.clip_grad_norm_(model.parameters(), 5.0)
            optimizer.step()
            loss_sum += float(loss.item()) * len(idx)
        schedule.step()

        row = {"epoch": epoch, "train_loss": loss_sum / len(y), "lr": float(optimizer.param_groups[0]["lr"])}
        text = f"  [{cfg.name}] epoch {epoch:02d}/{args.epochs} loss={row['train_loss']:.4f}"
        if val is not None:
            metrics = classification_metrics(val["y"], predict(model, val, device))
            row["val_f1_3"] = metrics["macro_f1_3"]
            text += f"  val F1(3c)={metrics['macro_f1_3'] * 100:.2f}%"
            if metrics["macro_f1_3"] > best_f1:
                best_f1, best_state = metrics["macro_f1_3"], clone_state(model)
        elif epoch > args.epochs - 5:
            last_states.append(clone_state(model))
        history.append(row)
        print(text, flush=True)
    seconds = time.perf_counter() - started

    if val is not None:
        model.load_state_dict(best_state)
    else:
        model.load_state_dict(average_states(last_states))
        refresh_batchnorm(model, z, rr)
    return model.eval(), history, seconds


@torch.no_grad()
def refresh_batchnorm(model: nn.Module, z: torch.Tensor, rr: torch.Tensor, batch: int = 512) -> None:
    """Tính lại thống kê BatchNorm trên dữ liệu sạch sau khi trung bình trọng số."""
    model.train()
    for start in range(0, len(z), batch):
        model(z[start:start + batch], rr[start:start + batch])
    model.eval()


def run_and_report(cfg: EcgConfig, train: dict, test: dict, noise: torch.Tensor, noise_test: dict, args,
                   device: torch.device, seed: int, out_name: str, teacher: nn.Module = None) -> tuple:
    """Huấn luyện trên toàn bộ tập huấn luyện, lưu checkpoint, đánh giá một lần trên DS2 và trên nhiễu."""
    model, history, seconds = train_model(cfg, train, noise, args, device, seed, teacher=teacher)
    torch.save({"config": cfg.__dict__, "state_dict": model.state_dict()}, args.out_dir / out_name)
    metrics = classification_metrics(test["y"], predict(model, test, device), test["rec"])
    on_noise = noise_specificity(predict(model, noise_test, device))
    print_metrics(f"{cfg.name} DS2", metrics, on_noise["noise_specificity"])
    report = {"weight_bytes_int8": model.int8_weight_bytes(), "time_s": seconds, "ds2_metrics": metrics,
              "noise_specificity": on_noise, "history": history}
    return model, report


def main() -> None:
    ap = argparse.ArgumentParser(description="Huấn luyện ECG FP32 (W1, rồi W2 chưng cất từ W1)")
    ap.add_argument("--data", type=Path, default=paths.MITBIH_NPZ)
    ap.add_argument("--svdb", type=Path, default=paths.SVDB_NPZ)
    ap.add_argument("--nstdb", type=Path, default=paths.NSTDB_NPZ)
    ap.add_argument("--svdb-n-frac", type=float, default=0.25, help="phần nhịp N của SVDB thêm vào; 0 nhịp SVDB: -1")
    ap.add_argument("--out-dir", type=Path, default=paths.CHECKPOINT_DIR / "ecg_fp32")
    ap.add_argument("--device", default="auto", choices=("auto", "cuda", "cpu"))
    ap.add_argument("--epochs", type=int, default=24)
    ap.add_argument("--batch-size", type=int, default=256)
    ap.add_argument("--lr", type=float, default=1.2e-3)
    ap.add_argument("--weights", type=float, nargs=4, default=(1.0, 2.5, 1.5, 2.0), help="trọng số lớp N S V F")
    ap.add_argument("--kd-alpha", type=float, default=0.35)
    ap.add_argument("--kd-temperature", type=float, default=2.5)
    ap.add_argument("--validate", action="store_true", help="chạy thêm lượt giữ 5 bệnh nhân DS1 làm validation")
    ap.add_argument("--seed", type=int, default=42)
    args = ap.parse_args()

    device = pick_device(args.device)
    args.out_dir.mkdir(parents=True, exist_ok=True)
    ds1, ds2 = load_ds(args.data, "ds1"), load_ds(args.data, "ds2")
    train = ds1 if args.svdb_n_frac < 0 else add_svdb(ds1, args.svdb, args.svdb_n_frac, args.seed)
    noise_float, noise_int8 = load_noise(args.nstdb, args.seed)
    noise, noise_test = torch.from_numpy(noise_float).to(device), noise_test_set(noise_int8)
    report = {"device": str(device), "epochs": args.epochs, "batch_size": args.batch_size,
              "class_weights": list(args.weights), "svdb_n_frac": args.svdb_n_frac, "seed": args.seed,
              "n_train": len(train["y"])}
    print(f"ECG FP32 training: {len(train['y'])} train beats, {len(ds2['y'])} DS2 beats, device={device}", flush=True)

    if args.validate:
        held_out = np.isin(ds1["rec"], VAL_RECORDS)
        fit = {key: value[~held_out] for key, value in ds1.items()}
        val = {key: value[held_out] for key, value in ds1.items()}
        model, history, _ = train_model(W1, fit, noise, args, device, args.seed, val=val)
        metrics = classification_metrics(val["y"], predict(model, val, device), val["rec"])
        print_metrics("validation", metrics)
        report["validation"] = {"records": list(VAL_RECORDS), "metrics": metrics, "history": history}

    w1, report["w1"] = run_and_report(W1, train, ds2, noise, noise_test, args, device, args.seed, "w1_fp32_ds1.pt")
    _, report["w2"] = run_and_report(W2, train, ds2, noise, noise_test, args, device, args.seed + 1,
                                     "w2_fp32_ds1.pt", teacher=w1)
    save_json(report, args.out_dir / "results.json")
    print(f"saved {args.out_dir / 'results.json'}")


if __name__ == "__main__":
    main()
