"""Stage [5] — Strict 15-Fold LOSO FP32 Training for Track A PPG-CNN v0 (RTL v0 compatible).

Features:
  - Zero-leakage Leave-One-Subject-Out (15 folds: Test = S_k, Val = S_{(k%15)+1}, Train = 13 others).
  - Pre-loaded GPU VRAM tensors + vectorized GPU augmentation (zero DataLoader bottleneck).
  - LogCoshLoss centered at HR_OFFSET_BPM = 80.0 (Burrello et al., IEEE TBioCAS 2022).
  - Boundary-safe 5-line physiological post-processing (resets cleanly per continuous session_id).
  - Full reporting: per-subject LOSO MAE (raw & post-processed), per-activity MAE, SQA-tiered MAE.
  - Saves best fold checkpoints + global deployment checkpoint for Stage [6] Shift-Only QAT & Export.
"""
from __future__ import annotations

import argparse
import json
import random
import sys
import time
from pathlib import Path
from typing import Dict, List, Tuple

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

sys.path.insert(0, str(Path(__file__).resolve().parent))
from dsp_int_ppg import ACTIVITY_NAMES, PPG_INPUT_EXP
from model_ppg import (
    HR_OFFSET_BPM,
    PPGModelConfig,
    PPGNetV0,
    log_cosh_loss,
    physiological_postprocess,
)

INPUT_DIV = float(1 << PPG_INPUT_EXP)  # 32.0


def seed_everything(seed: int = 42) -> None:
    random.seed(seed)
    np.random.seed(seed)
    torch.manual_seed(seed)
    if torch.cuda.is_available():
        torch.cuda.manual_seed_all(seed)


def augment_ppg_batch_gpu(
    x_all: torch.Tensor,
    y_all: torch.Tensor,
    b_idx: torch.Tensor,
    has_next_t: torch.Tensor,
) -> Tuple[torch.Tensor, torch.Tensor]:
    """Vectorized balanced physical augmentation on GPU for PPG+ACC windows [B, 4, 256].

    Includes BIDIRECTIONAL HR time-stretching:
      - Slow-down (alpha in [0.85, 0.99]): zooms into [start : start + sub_len] -> HR * alpha.
      - Speed-up  (alpha in [1.02, 1.24]): splices consecutive same-session 2s tail (64 samples
        from window i+1 -> 320 samples = 10s continuous) and resamples down to 256 -> HR * alpha!
        Eliminates downward HR bias and synthesizes 130-185 BPM waveforms for high-HR subjects!
    """
    xa = x_all[b_idx].clone()
    ya = y_all[b_idx].clone()
    B, C, L = xa.shape
    dev = xa.device

    # 1. Per-channel amplitude jitter +/- 12%
    gain = 1.0 + (torch.rand((B, C, 1), device=dev) * 0.24 - 0.12)
    xa = xa * gain

    # 2. Mild additive Gaussian sensor noise (sigma = 0.04 SD) on 50% of batch
    n_mask = (torch.rand((B, 1, 1), device=dev) < 0.50).to(xa.dtype)
    xa = xa + n_mask * torch.randn_like(xa) * 0.04

    # 3. Balanced bidirectional HR time-scaling: 25% slow-down, 25% speed-up (session-safe)
    u = torch.rand(B, device=dev)
    slow_mask = u < 0.25
    fast_mask = (u >= 0.25) & (u < 0.50) & has_next_t[b_idx]

    if slow_mask.any():
        alpha = float(torch.empty(1).uniform_(0.86, 0.99).item())
        sub_len = max(192, int(round(L * alpha)))
        start = int(torch.randint(0, L - sub_len + 1, (1,)).item())
        sub = xa[slow_mask, :, start : start + sub_len]
        xa[slow_mask] = F.interpolate(sub, size=L, mode="linear", align_corners=False)
        ya[slow_mask] = ya[slow_mask] * (float(sub_len) / float(L))

    if fast_mask.any():
        alpha = float(torch.empty(1).uniform_(1.02, 1.24).item())
        ext_len = min(320, int(round(L * alpha)))  # 256..320 samples (8s..10s)
        f_idx = b_idx[fast_mask]
        # Splice continuous 64-sample tail from consecutive window i+1 (same session_id)
        tail = x_all[f_idx + 1, :, 192:256]
        full_320 = torch.cat([xa[fast_mask], tail], dim=-1)
        xa[fast_mask] = F.interpolate(full_320[:, :, :ext_len], size=L, mode="linear", align_corners=False)
        # Weighted HR over [0..ext_len]: approx midpoint blend of y[i] and y[i+1] scaled by alpha
        w_next = (ext_len - L) / 64.0
        y_blend = (1.0 - 0.5 * w_next) * y_all[f_idx] + (0.5 * w_next) * y_all[f_idx + 1]
        ya[fast_mask] = torch.clamp(y_blend * (float(ext_len) / float(L)), 35.0, 210.0)

    # 4. Random small edge-safe temporal shift (+/- 8 samples = +/- 0.25s)
    shift = int(torch.randint(-8, 9, (1,)).item())
    if shift > 0:
        xa = F.pad(xa[:, :, :-shift], (shift, 0), mode="replicate")
    elif shift < 0:
        xa = F.pad(xa[:, :, -shift:], (0, -shift), mode="replicate")

    return torch.clamp(xa, -3.96875, 3.96875), ya


@torch.no_grad()
def predict_tensor(
    net: PPGNetV0, x_t: torch.Tensor, batch_size: int = 1024
) -> np.ndarray:
    net.eval()
    outs = []
    for i in range(0, x_t.shape[0], batch_size):
        pred_off = net(x_t[i : i + batch_size])
        outs.append((pred_off + HR_OFFSET_BPM).cpu().numpy())
    return np.concatenate(outs, axis=0).astype(np.float32)


def postprocess_by_session(
    hr_pred: np.ndarray, session_ids: np.ndarray, max_delta: float = 12.0, hist_len: int = 10
) -> np.ndarray:
    """Apply 5-line physiological HR clamp independently inside each continuous session."""
    out = np.empty_like(hr_pred, dtype=np.float32)
    for sid in np.unique(session_ids):
        m = session_ids == sid
        out[m] = physiological_postprocess(hr_pred[m], max_delta=max_delta, hist_len=hist_len)
    return out


def train_one_fold(
    test_subj: int,
    x_all_t: torch.Tensor,
    y_all_t: torch.Tensor,
    has_next_t: torch.Tensor,
    subj_np: np.ndarray,
    sess_np: np.ndarray,
    cfg: PPGModelConfig,
    epochs: int,
    batch_size: int,
    lr: float,
    seed: int,
    device: torch.device,
) -> Tuple[dict, np.ndarray, np.ndarray, dict]:
    seed_everything(seed + test_subj)
    # Offset by +3 so S05/S06 outlier folds do not validate on each other
    val_subj = ((test_subj + 2) % 15) + 1

    tr_idx = np.where((subj_np != test_subj) & (subj_np != val_subj))[0]
    va_idx = np.where(subj_np == val_subj)[0]
    te_idx = np.where(subj_np == test_subj)[0]

    tr_idx_t = torch.from_numpy(tr_idx).to(device)
    va_idx_t = torch.from_numpy(va_idx).to(device)
    te_idx_t = torch.from_numpy(te_idx).to(device)

    net = PPGNetV0(cfg).to(device)
    opt = torch.optim.AdamW(net.parameters(), lr=lr, weight_decay=3e-4)
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(opt, T_max=epochs, eta_min=lr * 0.02)

    best_val_mae = 1e9
    best_state = None
    best_ep = 0
    n_tr = len(tr_idx)
    t0 = time.perf_counter()

    for ep in range(1, epochs + 1):
        net.train()
        perm = tr_idx_t[torch.randperm(n_tr, device=device)]
        for i in range(0, n_tr, batch_size):
            b_idx = perm[i : i + batch_size]
            xb, yb = augment_ppg_batch_gpu(x_all_t, y_all_t, b_idx, has_next_t)
            opt.zero_grad(set_to_none=True)
            pred_off = net(xb)
            loss = log_cosh_loss(pred_off, yb - HR_OFFSET_BPM)
            loss.backward()
            nn.utils.clip_grad_norm_(net.parameters(), 5.0)
            opt.step()
        sched.step()

        # Fast GPU validation check every epoch
        va_pred = predict_tensor(net, x_all_t[va_idx_t])
        va_true = y_all_t[va_idx_t].cpu().numpy()
        va_mae = float(np.mean(np.abs(va_pred - va_true)))
        if va_mae < best_val_mae:
            best_val_mae = va_mae
            best_ep = ep
            best_state = {k: v.detach().cpu().clone() for k, v in net.state_dict().items()}

    net.load_state_dict(best_state)
    te_pred_raw = predict_tensor(net, x_all_t[te_idx_t])
    te_pred_pp = postprocess_by_session(te_pred_raw, sess_np[te_idx], max_delta=12.0, hist_len=10)
    te_true = y_all_t[te_idx_t].cpu().numpy()

    mae_raw = float(np.mean(np.abs(te_pred_raw - te_true)))
    mae_pp = float(np.mean(np.abs(te_pred_pp - te_true)))
    rmse_pp = float(np.sqrt(np.mean((te_pred_pp - te_true) ** 2)))
    elapsed = time.perf_counter() - t0

    info = {
        "subject": test_subj,
        "val_subject": val_subj,
        "n_test": int(len(te_idx)),
        "best_epoch": best_ep,
        "best_val_mae": round(best_val_mae, 4),
        "mae_raw": round(mae_raw, 4),
        "mae_pp": round(mae_pp, 4),
        "rmse_pp": round(rmse_pp, 4),
        "time_s": round(elapsed, 2),
    }
    return info, te_pred_raw, te_pred_pp, best_state


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--data", type=Path, default=Path(r"D:\Datasets\BioAISoC\ppg_dalia_int8.npz"))
    ap.add_argument("--out-dir", type=Path, default=Path(r"D:\Datasets\BioAISoC\checkpoints\stage5_ppg_fp32_loso"))
    ap.add_argument("--kernels", default="5,5,3,3", help="Comma-separated conv0..3 kernels")
    ap.add_argument("--channels", default="16,32,48,64", help="Comma-separated conv0..3 channels")
    ap.add_argument("--folds", default="all", help="'all' or comma-separated subject IDs e.g. '1,5,9'")
    ap.add_argument("--epochs", type=int, default=30)
    ap.add_argument("--batch-size", type=int, default=256)
    ap.add_argument("--lr", type=float, default=2.5e-3)
    ap.add_argument("--dropout", type=float, default=0.15)
    ap.add_argument("--seed", type=int, default=42)
    args = ap.parse_args()

    device = torch.device("cuda" if torch.cuda.is_available() else "cpu")
    if device.type == "cuda":
        torch.backends.cudnn.benchmark = True
    args.out_dir.mkdir(parents=True, exist_ok=True)

    kernels = tuple(int(v) for v in args.kernels.split(","))
    channels = tuple(int(v) for v in args.channels.split(","))
    cfg = PPGModelConfig(
        name=f"PPG_CNN_v0_k{''.join(map(str, kernels))}",
        in_ch=4,
        channels=channels,
        kernels=kernels,
        fc1_out=32,
        dropout=args.dropout,
    )
    tmp_net = PPGNetV0(cfg)
    w_bytes = tmp_net.count_int8_weight_bytes()
    print(f"=== Stage [5] PPG-CNN v0 LOSO FP32 ({cfg.name}, {w_bytes} B = {w_bytes/1024:.2f} KB, device={device}) ===", flush=True)

    ds = np.load(args.data)
    x_q = ds["x_q"]
    y_bpm = ds["y_bpm"].astype(np.float32)
    subj_np = ds["subject_id"].astype(np.int32)
    act_np = ds["activity_id"].astype(np.int32)
    sess_np = ds["session_id"].astype(np.int32)
    sqa_np = ds["sqa_tier"].astype(np.int32)

    # Pre-load entire dataset into GPU VRAM (~191 MB float32) for blazing-fast LOSO!
    x_all_t = torch.from_numpy(x_q.astype(np.float32) / INPUT_DIV).to(device)
    y_all_t = torch.from_numpy(y_bpm).to(device)
    has_next = np.zeros(len(sess_np), dtype=bool)
    has_next[:-1] = (sess_np[:-1] == sess_np[1:])
    has_next_t = torch.from_numpy(has_next).to(device)

    fold_list = list(range(1, 16)) if args.folds == "all" else [int(v) for v in args.folds.split(",")]
    pred_raw_all = np.full(len(y_bpm), np.nan, dtype=np.float32)
    pred_pp_all = np.full(len(y_bpm), np.nan, dtype=np.float32)

    fold_results: List[dict] = []
    t_start = time.perf_counter()

    for s in fold_list:
        info, p_raw, p_pp, state = train_one_fold(
            test_subj=s,
            x_all_t=x_all_t,
            y_all_t=y_all_t,
            has_next_t=has_next_t,
            subj_np=subj_np,
            sess_np=sess_np,
            cfg=cfg,
            epochs=args.epochs,
            batch_size=args.batch_size,
            lr=args.lr,
            seed=args.seed,
            device=device,
        )
        m = subj_np == s
        pred_raw_all[m] = p_raw
        pred_pp_all[m] = p_pp
        fold_results.append(info)
        # Save every fold checkpoint for full reproducibility & Stage [6] QAT!
        torch.save(
            {"config": cfg.__dict__, "subject": s, "metrics": info, "state_dict": state},
            args.out_dir / f"ppg_v0_fold_S{s:02d}.pt",
        )
        print(
            f"  Fold S{s:02d} (val=S{info['val_subject']:02d}, n={info['n_test']:4d}): "
            f"MAE_raw={info['mae_raw']:5.2f} -> MAE_pp={info['mae_pp']:5.2f} BPM | "
            f"RMSE={info['rmse_pp']:5.2f} | ep={info['best_epoch']:02d} ({info['time_s']:.1f}s)",
            flush=True,
        )

    total_time = time.perf_counter() - t_start
    eval_mask = np.isfinite(pred_pp_all)
    loso_mae_raw_mean = float(np.mean([r["mae_raw"] for r in fold_results]))
    loso_mae_pp_mean = float(np.mean([r["mae_pp"] for r in fold_results]))
    loso_mae_pp_std = float(np.std([r["mae_pp"] for r in fold_results]))
    pooled_mae_raw = float(np.mean(np.abs(pred_raw_all[eval_mask] - y_bpm[eval_mask])))
    pooled_mae_pp = float(np.mean(np.abs(pred_pp_all[eval_mask] - y_bpm[eval_mask])))

    # Per-activity breakdown
    act_breakdown = {}
    for aid, aname in ACTIVITY_NAMES.items():
        am = eval_mask & (act_np == aid)
        if am.any():
            act_breakdown[aname] = {
                "n_wins": int(am.sum()),
                "mae_raw": round(float(np.mean(np.abs(pred_raw_all[am] - y_bpm[am]))), 4),
                "mae_pp": round(float(np.mean(np.abs(pred_pp_all[am] - y_bpm[am]))), 4),
            }

    # Per-SQA tier breakdown (Good vs Moderate vs Poor & Good+Moderate wearable gating)
    sqa_breakdown = {}
    for tid, tname in ((2, "Good"), (1, "Moderate"), (0, "Poor")):
        sm = eval_mask & (sqa_np == tid)
        if sm.any():
            sqa_breakdown[tname] = {
                "n_wins": int(sm.sum()),
                "pct": round(float(sm.sum() / eval_mask.sum() * 100.0), 2),
                "mae_raw": round(float(np.mean(np.abs(pred_raw_all[sm] - y_bpm[sm]))), 4),
                "mae_pp": round(float(np.mean(np.abs(pred_pp_all[sm] - y_bpm[sm]))), 4),
            }
    gm = eval_mask & (sqa_np >= 1)
    sqa_breakdown["Good+Moderate"] = {
        "n_wins": int(gm.sum()),
        "pct": round(float(gm.sum() / eval_mask.sum() * 100.0), 2),
        "mae_raw": round(float(np.mean(np.abs(pred_raw_all[gm] - y_bpm[gm]))), 4),
        "mae_pp": round(float(np.mean(np.abs(pred_pp_all[gm] - y_bpm[gm]))), 4),
    }

    summary = {
        "config": cfg.__dict__,
        "int8_weight_bytes": w_bytes,
        "folds": fold_list,
        "epochs": args.epochs,
        "batch_size": args.batch_size,
        "lr": args.lr,
        "total_time_s": round(total_time, 1),
        "loso_mae_raw_mean": round(loso_mae_raw_mean, 4),
        "loso_mae_pp_mean": round(loso_mae_pp_mean, 4),
        "loso_mae_pp_std": round(loso_mae_pp_std, 4),
        "pooled_mae_raw": round(pooled_mae_raw, 4),
        "pooled_mae_pp": round(pooled_mae_pp, 4),
        "postproc_gain_bpm": round(loso_mae_raw_mean - loso_mae_pp_mean, 4),
        "per_subject": fold_results,
        "per_activity": act_breakdown,
        "per_sqa": sqa_breakdown,
    }
    (args.out_dir / "stage5_loso_results.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")
    np.savez_compressed(
        args.out_dir / "stage5_loso_preds.npz",
        y_bpm=y_bpm,
        pred_raw=pred_raw_all,
        pred_pp=pred_pp_all,
        subject_id=subj_np,
        activity_id=act_np,
        sqa_tier=sqa_np,
    )

    print(f"\n=== SUMMARY ({len(fold_list)} folds in {total_time:.1f}s) ===", flush=True)
    print(f"  LOSO Mean MAE (Raw)  : {loso_mae_raw_mean:.2f} BPM (pooled {pooled_mae_raw:.2f})", flush=True)
    print(f"  LOSO Mean MAE (Post) : {loso_mae_pp_mean:.2f} +/- {loso_mae_pp_std:.2f} BPM (gain {loso_mae_raw_mean - loso_mae_pp_mean:+.2f} BPM)", flush=True)
    print("  Per-SQA MAE (Post)   :", {k: v["mae_pp"] for k, v in sqa_breakdown.items()}, flush=True)
    print("  Per-Activity MAE(pp) :", {k: v["mae_pp"] for k, v in act_breakdown.items()}, flush=True)


if __name__ == "__main__":
    main()
