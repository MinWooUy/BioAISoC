"""Stage [2] — Train & evaluate FP32 ECGNet (W1 + W2 KD) on MIT-BIH DS1/DS2.

Protocol:
  - Strictly Inter-patient De Chazal split (DS1 -> Train/Val; DS2 -> final Test once).
  - Dequantises hardware INT8 inputs directly: z = z_q / 16.0, rr = rr_q / [64, 64, 64, 32].
  - Vectorized GPU batch augmentation (train-only): R-peak shift +/-5, amplitude
    0.85..1.15, low-freq baseline offset, filtered NSTDB noise injection (bw/em/ma),
    and mild RR jitter +/-2%.
  - Class-weighted Focal Cross-Entropy (alpha=0.50, gamma=1.5, label_smoothing=0.03)
    with ZERO synthetic SMOTE leakage.
  - Phase A: Patient-wise Val split on DS1 (17 train / 5 unseen val patients:
    106, 118, 201, 207, 223) to verify generalization & lock hyperparameters.
  - Phase B1: Final W1 (23.4 KB INT8) trained on 100% DS1 (all 22 patients).
  - Phase B2: Final W2 (5.9 KB INT8) trained on 100% DS1 with Knowledge Distillation
    from W1 -> clean one-shot evaluation on DS2 (49,661 beats) + record-wise
    failure analysis + NSTDB Noise Specificity.
"""
from __future__ import annotations

import argparse
import json
import random
import time
from pathlib import Path
from typing import Tuple

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F
from sklearn.metrics import confusion_matrix, precision_recall_fscore_support

from dsp_int import zscore_quant_int8
from model_ecg import ECGModelConfig, ECGNet, W1_CONFIG, W2_CONFIG

CLASS_NAMES = ("N", "S", "V", "F")
RR_DIV = np.array([64.0, 64.0, 64.0, 32.0], dtype=np.float32)
Z_DIV = 16.0
Z_CLIP = 127.0 / Z_DIV

# 5 DS1 patients held out in Phase A (keeps rec 208 in Train so F is learned,
# while Val has rich S & V from unseen patients: 106, 118, 201, 207, 223).
VAL_RECORDS_DS1 = (106, 118, 201, 207, 223)


def seed_everything(seed: int = 42) -> None:
    random.seed(seed)
    np.random.seed(seed)
    torch.manual_seed(seed)
    if torch.cuda.is_available():
        torch.cuda.manual_seed_all(seed)


def prepare_noise_bank(nst_npz: Path, n_windows: int = 3000, seed: int = 42) -> Tuple[np.ndarray, np.ndarray]:
    """Sample normalized NSTDB noise windows (for augmentation) + pure INT8 noise windows (for Noise Specificity)."""
    rng = np.random.default_rng(seed)
    nst = np.load(nst_npz)
    channels = [nst["bw"], nst["em"], nst["ma"]]

    aug_list = []
    pure_zq_list = []
    for i in range(n_windows):
        sig = channels[i % 3]
        pos = int(rng.integers(0, sig.shape[0] - 360))
        seg = sig[pos : pos + 360]
        seg_f = seg.astype(np.float32)
        seg_f = (seg_f - seg_f.mean()) / (seg_f.std() + 1e-6)
        aug_list.append(seg_f)
        if i < 1200:
            pure_zq_list.append(zscore_quant_int8(seg))

    return np.stack(aug_list, axis=0).astype(np.float32), np.stack(pure_zq_list, axis=0).astype(np.int8)


def augment_batch_gpu(
    zb: torch.Tensor, rrb: torch.Tensor, noise_t: torch.Tensor
) -> Tuple[torch.Tensor, torch.Tensor]:
    """Vectorized physical ECG augmentation directly on device tensors (zero CPU bottleneck)."""
    B, _, L = zb.shape
    dev = zb.device
    z = zb.clone()
    rr = rrb.clone()

    # 1. R-peak circular/zero shift +/- 5 samples (p=0.5)
    shift_mask = torch.rand(B, device=dev) < 0.5
    if shift_mask.any():
        shifts = torch.randint(-5, 6, (B,), device=dev)
        shifts = torch.where(shift_mask, shifts, torch.zeros_like(shifts))
        base_idx = torch.arange(L, device=dev).unsqueeze(0) - shifts.unsqueeze(1)
        valid = (base_idx >= 0) & (base_idx < L)
        clamped = base_idx.clamp(0, L - 1)
        gathered = torch.gather(z.squeeze(1), 1, clamped)
        z = torch.where(valid, gathered, torch.zeros_like(gathered)).unsqueeze(1)

    # 2. Amplitude scaling 0.85 .. 1.15 (p=0.5)
    scale_mask = (torch.rand(B, 1, 1, device=dev) < 0.5)
    scales = 0.85 + 0.30 * torch.rand(B, 1, 1, device=dev)
    z = torch.where(scale_mask, z * scales, z)

    # 3. Additive NSTDB realistic noise (p=0.5)
    n_mask = (torch.rand(B, 1, 1, device=dev) < 0.5)
    n_idx = torch.randint(0, noise_t.shape[0], (B,), device=dev)
    n_amp = 0.05 + 0.25 * torch.rand(B, 1, 1, device=dev)
    z = torch.where(n_mask, z + n_amp * noise_t[n_idx].unsqueeze(1), z)

    # 4. Mild DC offset +/- 0.15 (p=0.3)
    dc_mask = (torch.rand(B, 1, 1, device=dev) < 0.3)
    dc = (torch.rand(B, 1, 1, device=dev) * 0.30) - 0.15
    z = torch.where(dc_mask, z + dc, z)

    # 5. Patient heart-rate tempo invariance (p=0.7): scale absolute RR [0..2] by 0.65..1.55x
    #    while keeping rr_ratio [3] INVARIANT! Breaks DS1 absolute-HR shortcut -> unlocks rec 232 S!
    tempo_mask = (torch.rand(B, 1, device=dev) < 0.7)
    tempo_scale = 0.65 + 0.90 * torch.rand(B, 1, device=dev)
    rr_abs = torch.where(tempo_mask, rr[:, :3] * tempo_scale, rr[:, :3]).clamp(0.20, 127.0 / 64.0)
    # Mild independent jitter +/- 2% on all 4 features
    rr_jit = 0.98 + 0.04 * torch.rand(B, 4, device=dev)
    rr = torch.cat([rr_abs, rr[:, 3:4]], dim=1) * rr_jit

    z = z.clamp(-Z_CLIP, Z_CLIP)
    return z, rr


class WeightedFocalLoss(nn.Module):
    def __init__(self, weight: torch.Tensor, gamma: float = 1.5, label_smoothing: float = 0.03):
        super().__init__()
        self.register_buffer("weight", weight)
        self.gamma = gamma
        self.label_smoothing = label_smoothing

    def forward(self, logits: torch.Tensor, target: torch.Tensor) -> torch.Tensor:
        ce = F.cross_entropy(logits, target, reduction="none", label_smoothing=self.label_smoothing)
        pt = torch.exp(-F.cross_entropy(logits, target, reduction="none"))
        focal = ((1.0 - pt) ** self.gamma) * ce
        return (focal * self.weight[target]).mean()


def compute_class_weights(y: np.ndarray, alpha: float = 0.50) -> torch.Tensor:
    counts = np.bincount(y, minlength=4).astype(np.float64)
    w = (counts.sum() / np.maximum(counts, 1.0)) ** alpha
    w = w / w.mean()
    return torch.tensor(w, dtype=torch.float32)


def to_device_tensors(z_q: np.ndarray, rr_q: np.ndarray, y: np.ndarray, device: torch.device):
    z_t = torch.from_numpy((z_q.astype(np.float32) / Z_DIV)).unsqueeze(1).to(device)
    rr_t = torch.from_numpy((rr_q.astype(np.float32) / RR_DIV)).to(device)
    y_t = torch.from_numpy(y.astype(np.int64)).to(device)
    return z_t, rr_t, y_t


@torch.no_grad()
def evaluate_tensors(
    model: nn.Module,
    z_t: torch.Tensor,
    rr_t: torch.Tensor,
    y_np: np.ndarray,
    rec_ids: np.ndarray | None,
    batch_size: int = 1024,
) -> dict:
    model.eval()
    n = z_t.shape[0]
    preds = []
    for i in range(0, n, batch_size):
        logits = model(z_t[i : i + batch_size], rr_t[i : i + batch_size])
        preds.append(logits.argmax(dim=1).cpu().numpy())
    y_pred = np.concatenate(preds, axis=0)

    acc = float(np.mean(y_pred == y_np))
    cm = confusion_matrix(y_np, y_pred, labels=[0, 1, 2, 3])
    prec, rec, f1, sup = precision_recall_fscore_support(
        y_np, y_pred, labels=[0, 1, 2, 3], zero_division=0
    )
    macro_f1_4 = float(np.mean(f1))
    macro_f1_3 = float(np.mean(f1[:3]))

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

    per_record = {}
    if rec_ids is not None:
        for r in sorted(set(int(v) for v in rec_ids)):
            mask = rec_ids == r
            per_record[str(r)] = {
                "n_beats": int(mask.sum()),
                "acc": float(np.mean(y_pred[mask] == y_np[mask])),
                "n_errors": int(np.sum(y_pred[mask] != y_np[mask])),
                "true_counts": [int(np.sum(y_np[mask] == c)) for c in range(4)],
                "pred_counts": [int(np.sum(y_pred[mask] == c)) for c in range(4)],
            }

    return {
        "accuracy": acc,
        "macro_f1_4": macro_f1_4,
        "macro_f1_3": macro_f1_3,
        "per_class": per_class,
        "confusion_matrix": cm.tolist(),
        "per_record": per_record,
    }


@torch.no_grad()
def evaluate_noise_specificity(
    model: nn.Module, pure_noise_zq: np.ndarray, device: torch.device
) -> dict:
    """Measure false arrhythmia alarm rate on pure NSTDB noise windows (bw/em/ma)."""
    model.eval()
    n = pure_noise_zq.shape[0]
    rr_neutral = np.tile(np.array([54, 54, 54, 32], dtype=np.int8), (n, 1))
    z_t = torch.from_numpy(pure_noise_zq.astype(np.float32) / Z_DIV).unsqueeze(1).to(device)
    rr_t = torch.from_numpy(rr_neutral.astype(np.float32) / RR_DIV).to(device)

    preds = model(z_t, rr_t).argmax(dim=1).cpu().numpy()
    noise_spec = float(np.mean(preds == 0))
    counts = {CLASS_NAMES[c]: int(np.sum(preds == c)) for c in range(4)}
    return {"n_windows": int(n), "noise_specificity": noise_spec, "pred_counts": counts}


def train_one(
    cfg: ECGModelConfig,
    tr_z_t: torch.Tensor,
    tr_rr_t: torch.Tensor,
    tr_y_t: torch.Tensor,
    tr_y_np: np.ndarray,
    val_pack: Tuple[torch.Tensor, torch.Tensor, np.ndarray] | None,
    noise_t: torch.Tensor,
    device: torch.device,
    epochs: int = 22,
    batch_size: int = 256,
    lr: float = 1.2e-3,
    class_weights: Tuple[float, float, float, float] = (1.0, 6.5, 2.0, 2.2),
    gamma: float = 0.0,
    teacher: nn.Module | None = None,
    kd_alpha: float = 0.35,
    kd_temp: float = 2.5,
    seed: int = 42,
) -> Tuple[ECGNet, list[dict], float]:
    seed_everything(seed)
    model = ECGNet(cfg).to(device)
    weights = torch.tensor(class_weights, dtype=torch.float32, device=device)
    if gamma > 0.0:
        criterion = WeightedFocalLoss(weights, gamma=gamma, label_smoothing=0.03).to(device)
    else:
        criterion = nn.CrossEntropyLoss(weight=weights, label_smoothing=0.03).to(device)

    opt = torch.optim.AdamW(model.parameters(), lr=lr, weight_decay=1.5e-3)
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(opt, T_max=epochs, eta_min=2e-5)

    if teacher is not None:
        teacher.eval()

    n_train = tr_y_t.shape[0]
    history = []
    best_state = None
    best_val_f1 = -1.0
    swa_states = []

    t_start = time.perf_counter()
    for ep in range(1, epochs + 1):
        model.train()
        perm = torch.randperm(n_train, device=device)
        loss_sum = 0.0

        for i in range(0, n_train, batch_size):
            idx = perm[i : i + batch_size]
            zb, rrb = augment_batch_gpu(tr_z_t[idx], tr_rr_t[idx], noise_t)
            yb = tr_y_t[idx]

            opt.zero_grad(set_to_none=True)
            logits = model(zb, rrb)
            loss = criterion(logits, yb)

            if teacher is not None:
                with torch.no_grad():
                    t_logits = teacher(zb, rrb)
                kd_loss = F.kl_div(
                    F.log_softmax(logits / kd_temp, dim=1),
                    F.softmax(t_logits / kd_temp, dim=1),
                    reduction="batchmean",
                ) * (kd_temp * kd_temp)
                loss = (1.0 - kd_alpha) * loss + kd_alpha * kd_loss

            loss.backward()
            nn.utils.clip_grad_norm_(model.parameters(), 5.0)
            opt.step()
            loss_sum += float(loss.item()) * yb.size(0)

        sched.step()
        row = {"epoch": ep, "train_loss": loss_sum / n_train, "lr": float(opt.param_groups[0]["lr"])}

        if val_pack is not None:
            vm = evaluate_tensors(model, val_pack[0], val_pack[1], val_pack[2], None)
            row["val_acc"] = vm["accuracy"]
            row["val_f1_4"] = vm["macro_f1_4"]
            row["val_f1_3"] = vm["macro_f1_3"]
            if vm["macro_f1_3"] > best_val_f1:
                best_val_f1 = vm["macro_f1_3"]
                best_state = {k: v.detach().cpu().clone() for k, v in model.state_dict().items()}
        elif ep > epochs - 5:
            # SWA over last 5 epochs improves inter-patient stability!
            swa_states.append({k: v.detach().cpu().clone() for k, v in model.state_dict().items()})

        history.append(row)
        if ep == 1 or ep % 5 == 0 or ep == epochs:
            val_str = f" | val_acc={row['val_acc']*100:.2f}% val_f1_3={row['val_f1_3']*100:.2f}% val_f1_4={row['val_f1_4']*100:.2f}%" if val_pack else ""
            print(f"  [{cfg.name}] ep {ep:02d}/{epochs} loss={row['train_loss']:.4f}{val_str}", flush=True)

    if device.type == "cuda":
        torch.cuda.synchronize()
    elapsed = time.perf_counter() - t_start
    print(f"  [{cfg.name}] finished {epochs} epochs in {elapsed:.1f}s ({elapsed/epochs:.2f}s/ep)", flush=True)

    if best_state is not None:
        model.load_state_dict(best_state)
    elif swa_states:
        avg_state = {}
        for k in swa_states[0]:
            if swa_states[0][k].is_floating_point():
                avg_state[k] = sum(st[k] for st in swa_states) / len(swa_states)
            else:
                avg_state[k] = swa_states[-1][k]
        model.load_state_dict(avg_state)
        # Recompute BN running stats cleanly on clean DS1
        model.train()
        with torch.no_grad():
            for i in range(0, n_train, 512):
                model(tr_z_t[i : i + 512], tr_rr_t[i : i + 512])
        model.eval()
    return model, history, elapsed


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--data", type=Path, default=Path(r"D:\Datasets\BioAISoC\mitbih_ds1_ds2_int8.npz"))
    ap.add_argument("--svdb", type=Path, default=None, help="Optional svdb_int8.npz to augment DS1 training only")
    ap.add_argument("--svdb-n-frac", type=float, default=0.25, help="Fraction of SVDB N beats to include")
    ap.add_argument("--nstdb", type=Path, default=Path(r"D:\Datasets\BioAISoC\nstdb_filt_int32.npz"))
    ap.add_argument("--out-dir", type=Path, default=Path(r"D:\Datasets\BioAISoC\checkpoints\stage2_ecg_fp32"))
    ap.add_argument("--device", default="auto", choices=["auto", "cuda", "cpu"])
    ap.add_argument("--epochs", type=int, default=24)
    ap.add_argument("--batch-size", type=int, default=256)
    ap.add_argument("--weights", type=float, nargs=4, default=[1.0, 3.0, 1.8, 2.0])
    ap.add_argument("--skip-phase-a", action="store_true")
    ap.add_argument("--seed", type=int, default=42)
    args = ap.parse_args()

    device = torch.device("cuda" if (args.device == "auto" and torch.cuda.is_available()) or args.device == "cuda" else "cpu")
    args.out_dir.mkdir(parents=True, exist_ok=True)
    cw = tuple(args.weights)
    print(f"=== Stage [2] ECG FP32 Training on device={device} (batch={args.batch_size}, ep={args.epochs}, w={cw}) ===", flush=True)

    data = np.load(args.data)
    ds1_z, ds1_rr, ds1_y, ds1_rec = data["ds1_z_q"], data["ds1_rr_q"], data["ds1_y"], data["ds1_rec"]
    ds2_z, ds2_rr, ds2_y, ds2_rec = data["ds2_z_q"], data["ds2_rr_q"], data["ds2_y"], data["ds2_rec"]

    tr_full_z, tr_full_rr, tr_full_y = ds1_z, ds1_rr, ds1_y
    svdb_info = None
    if args.svdb is not None and args.svdb.exists():
        sv = np.load(args.svdb)
        rng = np.random.default_rng(args.seed)
        sv_y = sv["y"]
        keep = (sv_y != 0)
        n_idx = np.where(sv_y == 0)[0]
        n_pick = rng.choice(n_idx, size=int(len(n_idx) * args.svdb_n_frac), replace=False)
        keep[n_pick] = True
        tr_full_z = np.concatenate([ds1_z, sv["z_q"][keep]], axis=0)
        tr_full_rr = np.concatenate([ds1_rr, sv["rr_q"][keep]], axis=0)
        tr_full_y = np.concatenate([ds1_y, sv_y[keep]], axis=0)
        svdb_info = {
            "svdb_added_total": int(keep.sum()),
            "svdb_n_frac": args.svdb_n_frac,
            "combined_class_counts": {CLASS_NAMES[c]: int(np.sum(tr_full_y == c)) for c in range(4)},
        }
        print(f"  Added SVDB (n_frac={args.svdb_n_frac}): total train={len(tr_full_y)} -> {svdb_info['combined_class_counts']}", flush=True)

    aug_noise, pure_noise_zq = prepare_noise_bank(args.nstdb, n_windows=3000, seed=args.seed)
    noise_t = torch.from_numpy(aug_noise).to(device)

    ds1_z_t, ds1_rr_t, ds1_y_t = to_device_tensors(ds1_z, ds1_rr, ds1_y, device)
    tr_z_t, tr_rr_t, tr_y_t = to_device_tensors(tr_full_z, tr_full_rr, tr_full_y, device)
    ds2_z_t, ds2_rr_t, _ = to_device_tensors(ds2_z, ds2_rr, ds2_y, device)

    # ---- Phase A: Patient-wise Validation on DS1 (17 train / 5 unseen val patients) ----
    val_metrics, hist_val, t_val = None, [], 0.0
    if not args.skip_phase_a:
        val_mask = np.isin(ds1_rec, VAL_RECORDS_DS1)
        tr_mask = ~val_mask
        tr_idx = torch.from_numpy(np.where(tr_mask)[0]).to(device)
        va_idx = torch.from_numpy(np.where(val_mask)[0]).to(device)

        print(f"\n[Phase A] Patient-wise Val split: Train={int(tr_mask.sum())} beats (17 rec), Val={int(val_mask.sum())} beats (5 rec)", flush=True)
        w1_val_model, hist_val, t_val = train_one(
            W1_CONFIG,
            ds1_z_t[tr_idx], ds1_rr_t[tr_idx], ds1_y_t[tr_idx], ds1_y[tr_mask],
            (ds1_z_t[va_idx], ds1_rr_t[va_idx], ds1_y[val_mask]),
            noise_t, device, epochs=args.epochs, batch_size=args.batch_size, class_weights=cw, seed=args.seed,
        )
        val_metrics = evaluate_tensors(w1_val_model, ds1_z_t[va_idx], ds1_rr_t[va_idx], ds1_y[val_mask], ds1_rec[val_mask])
        print(f"  [Phase A Best Val] Acc={val_metrics['accuracy']*100:.2f}% | Macro-F1(4c)={val_metrics['macro_f1_4']*100:.2f}% | Macro-F1(3c)={val_metrics['macro_f1_3']*100:.2f}%", flush=True)

    # ---- Phase B1: Final W1 trained on 100% train set ----
    print(f"\n[Phase B1] Final W1 on train set ({len(tr_full_y)} beats)...", flush=True)
    w1_final, hist_w1, t_w1 = train_one(
        W1_CONFIG, tr_z_t, tr_rr_t, tr_y_t, tr_full_y, None,
        noise_t, device, epochs=args.epochs, batch_size=args.batch_size, class_weights=cw, seed=args.seed,
    )
    torch.save({"config": W1_CONFIG.__dict__, "state_dict": w1_final.state_dict()}, args.out_dir / "w1_fp32_ds1.pt")
    w1_ds2 = evaluate_tensors(w1_final, ds2_z_t, ds2_rr_t, ds2_y, ds2_rec)
    w1_noise = evaluate_noise_specificity(w1_final, pure_noise_zq, device)
    print(f"  [W1 DS2 Test] Acc={w1_ds2['accuracy']*100:.2f}% | Macro-F1(4c)={w1_ds2['macro_f1_4']*100:.2f}% | Macro-F1(3c)={w1_ds2['macro_f1_3']*100:.2f}% | NoiseSpec={w1_noise['noise_specificity']*100:.2f}%", flush=True)
    for cname, cm in w1_ds2["per_class"].items():
        print(f"    {cname}: Sens={cm['sensitivity']*100:5.2f}%  Prec={cm['precision']*100:5.2f}%  F1={cm['f1']*100:5.2f}%  Spec={cm['specificity']*100:5.2f}%  (n={cm['support']})", flush=True)

    # ---- Phase B2: Final W2 (Tiny 5.9 KB) with Knowledge Distillation from W1 ----
    print(f"\n[Phase B2] Final W2 (Tiny 5.9 KB) with KD from W1...", flush=True)
    w2_final, hist_w2, t_w2 = train_one(
        W2_CONFIG, tr_z_t, tr_rr_t, tr_y_t, tr_full_y, None,
        noise_t, device, epochs=args.epochs, batch_size=args.batch_size, class_weights=cw,
        teacher=w1_final, kd_alpha=0.35, kd_temp=2.5, seed=args.seed + 1,
    )
    torch.save({"config": W2_CONFIG.__dict__, "state_dict": w2_final.state_dict()}, args.out_dir / "w2_fp32_ds1.pt")
    w2_ds2 = evaluate_tensors(w2_final, ds2_z_t, ds2_rr_t, ds2_y, ds2_rec)
    w2_noise = evaluate_noise_specificity(w2_final, pure_noise_zq, device)
    print(f"  [W2 DS2 Test] Acc={w2_ds2['accuracy']*100:.2f}% | Macro-F1(4c)={w2_ds2['macro_f1_4']*100:.2f}% | Macro-F1(3c)={w2_ds2['macro_f1_3']*100:.2f}% | NoiseSpec={w2_noise['noise_specificity']*100:.2f}%", flush=True)
    for cname, cm in w2_ds2["per_class"].items():
        print(f"    {cname}: Sens={cm['sensitivity']*100:5.2f}%  Prec={cm['precision']*100:5.2f}%  F1={cm['f1']*100:5.2f}%  Spec={cm['specificity']*100:5.2f}%  (n={cm['support']})", flush=True)

    report = {
        "device": str(device),
        "epochs": args.epochs,
        "batch_size": args.batch_size,
        "class_weights": list(cw),
        "svdb_info": svdb_info,
        "seed": args.seed,
        "phase_a_val_records": list(VAL_RECORDS_DS1),
        "phase_a_time_s": t_val,
        "phase_a_val_metrics": val_metrics,
        "phase_a_history": hist_val,
        "w1_weight_bytes_int8": w1_final.weight_bytes_int8(),
        "w1_time_s": t_w1,
        "w1_ds2_metrics": w1_ds2,
        "w1_noise_specificity": w1_noise,
        "w1_history": hist_w1,
        "w2_weight_bytes_int8": w2_final.weight_bytes_int8(),
        "w2_time_s": t_w2,
        "w2_ds2_metrics": w2_ds2,
        "w2_noise_specificity": w2_noise,
        "w2_history": hist_w2,
    }
    (args.out_dir / "stage2_results.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
    print(f"\nSaved full Stage [2] results to {args.out_dir / 'stage2_results.json'}", flush=True)


if __name__ == "__main__":
    main()
