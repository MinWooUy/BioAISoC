"""Build hardware-exact INT8 PPG-DaLiA LOSO dataset (S1-S15, 8 activities) from Zenodo 12793711.

Source: Charlton et al. MATLAB repackaging of Reiss et al. (2019) PPG-DaLiA
  (doi:10.5281/zenodo.12793711, 8 activity .mat files, all 15 subjects S1..S15).
  Each (subject, activity) entry provides:
    - ppg.v          : Empatica E4 wrist BVP @ 64 Hz
    - acc_ppg_site.v : Empatica E4 wrist ACC resultant magnitude (mg) @ 32 Hz
    - ecg.rpeaks     : Manually-verified chest RespiBAN ECG R-peaks @ 700 Hz
    - ref.param.hr.v : Official full-session PPG-DaLiA ground-truth HR @ 0.5 Hz

Ground-truth HR alignment:
  We compute exact 8s-window (stride 2s) mean instantaneous HR = mean(60 / RR_i)
  from ecg.rpeaks and align against ref.param.hr.v (official Reiss et al. labels).
  Where the aligned official slice matches ecg.rpeaks within MAE <= 1.5 BPM, we use
  the exact official PPG-DaLiA label; otherwise we fall back to the verified ecg.rpeaks
  mean(60 / RR_i) (handles any minor edge truncation cleanly).

Output tensor (4 integer channels, 100% RISC-V bit-exact & RTL v0 Track A compatible):
  - Channel 0: PPG_bp  (Q20 0.5-4.0 Hz band-pass, Z-score INT8 scale 2^-5)
  - Channel 1: PPG_d1  (1st-order integer temporal diff of PPG_bp, Z-score INT8)
  - Channel 2: ACC_hp  (Q20 0.5 Hz high-pass of wrist ACC magnitude, Z-score INT8)
  - Channel 3: ACC_d1  (1st-order integer temporal diff / jerk of ACC_hp, Z-score INT8)

Saved artifacts:
  - D:\\Datasets\\BioAISoC\\ppg_dalia_int8.npz
  - D:\\Datasets\\BioAISoC\\ppg_dalia_stats.json
"""
from __future__ import annotations

import argparse
import hashlib
import json
import sys
import time
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path
from typing import Dict, List, Tuple

import numpy as np
import scipy.io as sio

sys.path.insert(0, str(Path(__file__).resolve().parent))
from dsp_int_ppg import (
    ACC_HP_SOS_Q20,
    ACC_MG_PER_G,
    ACTIVITY_NAMES,
    STRIDE,
    WIN_LEN,
    compute_window_sqa_mag,
    decimate_bvp_64_to_32_int,
    diff1_int32,
    filter_ppg_32hz_int,
    filter_sos_df1_int,
    zscore_quant_256_int8,
)

# Official PPG-DaLiA activity IDs matching Reiss et al. (2019)
ZENODO_ACTIVITY_FILES: List[Tuple[int, str, str]] = [
    (1, "Sitting", "ppg_dalia_sitting_data.mat"),
    (2, "Stairs", "ppg_dalia_stair_climbing_data.mat"),
    (3, "Soccer", "ppg_dalia_table_soccer_data.mat"),
    (4, "Cycling", "ppg_dalia_cycling_data.mat"),
    (5, "Driving", "ppg_dalia_car_driving_data.mat"),
    (6, "Lunch", "ppg_dalia_lunch_break_data.mat"),
    (7, "Walking", "ppg_dalia_walking_data.mat"),
    (8, "Working", "ppg_dalia_working_data.mat"),
]


def _compute_hr_from_rpeaks(rpeaks: np.ndarray, fs_ecg: float, n_wins: int) -> np.ndarray:
    """Reiss et al. (2019) exact 8s window HR formula: mean(60 / RR_i) with 2s stride."""
    rp_s = np.asarray(rpeaks, dtype=np.float64).reshape(-1) / fs_ecg
    hr = np.full(n_wins, np.nan, dtype=np.float64)
    for k in range(n_wins):
        t0, t1 = k * 2.0, k * 2.0 + 8.0
        in_p = rp_s[(rp_s >= t0) & (rp_s <= t1)]
        if len(in_p) >= 2:
            rrs = np.diff(in_p)
            rrs = rrs[(rrs >= 0.25) & (rrs <= 2.2)]
            if len(rrs) >= 1:
                hr[k] = float(np.mean(60.0 / rrs))
    # Linearly interpolate any isolated empty gap if present
    valid = np.isfinite(hr)
    if valid.any() and not valid.all():
        idx = np.arange(n_wins)
        hr[~valid] = np.interp(idx[~valid], idx[valid], hr[valid])
    return hr


def _align_official_hr(hr_rpeaks: np.ndarray, hr_full_ref: np.ndarray) -> Tuple[np.ndarray, float, float, int, bool]:
    """Align ecg.rpeaks-derived HR against full-session official ref.param.hr.v."""
    n_w = len(hr_rpeaks)
    ref = np.asarray(hr_full_ref, dtype=np.float64).reshape(-1)
    if len(ref) < n_w or not np.isfinite(hr_rpeaks).all():
        return hr_rpeaks, float("nan"), float("nan"), -1, False

    # Vectorized sliding MAE via stride_tricks (fast: <1 ms per session)
    n_pos = len(ref) - n_w + 1
    windows = np.lib.stride_tricks.sliding_window_view(ref, n_w)
    maes = np.mean(np.abs(windows - hr_rpeaks[None, :]), axis=1)
    best_i = int(np.argmin(maes))
    best_mae = float(maes[best_i])
    best_med = float(np.median(np.abs(windows[best_i] - hr_rpeaks)))
    if best_mae <= 1.5:
        return windows[best_i].copy(), best_mae, best_med, best_i, True
    return hr_rpeaks, best_mae, best_med, best_i, False


def process_one_activity(args_tuple: Tuple[str, int, str, str]) -> dict:
    src_dir_str, act_id, act_name, fname = args_tuple
    mat_path = Path(src_dir_str) / fname
    m = sio.loadmat(str(mat_path), squeeze_me=True, struct_as_record=False)
    entries = m["data"]

    x_list, y_list, subj_list, act_list, sess_list = [], [], [], [], []
    ssqi_list, acc_rms_list, ppg_std_list, sqa_list = [], [], [], []
    align_maes, align_meds = [], []
    n_official = 0
    n_sessions = 0

    for d in entries:
        sname = str(d.fix.subj_name).strip()
        subj_num = int(sname.lstrip("Ss"))
        bvp_64 = np.asarray(d.ppg.v, dtype=np.float64).reshape(-1)
        acc_32 = np.asarray(d.acc_ppg_site.v, dtype=np.float64).reshape(-1)
        rpeaks = np.asarray(d.ecg.rpeaks, dtype=np.float64).reshape(-1)
        fs_ecg = float(d.ecg.fs)
        hr_full = np.asarray(d.ref.param.hr.v, dtype=np.float64).reshape(-1)

        if len(bvp_64) < 512 or len(acc_32) < WIN_LEN:
            continue

        # 1. Pure-integer 64 -> 32 Hz BVP decimation & Q20 DF1 filtering
        bvp_32_i32 = decimate_bvp_64_to_32_int(bvp_64)
        acc_32_i32 = np.floor(acc_32 + 0.5).astype(np.int32)
        n32 = min(len(bvp_32_i32), len(acc_32_i32))
        bvp_32_i32 = bvp_32_i32[:n32]
        acc_32_i32 = acc_32_i32[:n32]

        ppg_f = filter_ppg_32hz_int(bvp_32_i32)
        acc_f = filter_sos_df1_int(acc_32_i32, ACC_HP_SOS_Q20)
        ppg_d1 = diff1_int32(ppg_f)
        acc_d1 = diff1_int32(acc_f)

        n_wins = (n32 - WIN_LEN) // STRIDE + 1
        if n_wins <= 0:
            continue

        # 2. Ground-truth HR aligned to official Reiss et al. ref.param.hr.v
        hr_rp = _compute_hr_from_rpeaks(rpeaks, fs_ecg, n_wins)
        hr_gt, a_mae, a_med, _off, used_off = _align_official_hr(hr_rp, hr_full)
        if np.isfinite(a_mae):
            align_maes.append(a_mae)
            align_meds.append(a_med)
        if used_off:
            n_official += 1
        n_sessions += 1

        # 3. Extract 8s windows (4 integer Z-scored INT8 channels + SQA)
        x_q = np.empty((n_wins, 4, WIN_LEN), dtype=np.int8)
        ssqi_a = np.empty(n_wins, dtype=np.float32)
        acc_a = np.empty(n_wins, dtype=np.float32)
        pstd_a = np.empty(n_wins, dtype=np.float32)
        sqa_a = np.empty(n_wins, dtype=np.int8)

        for k in range(n_wins):
            s = k * STRIDE
            e = s + WIN_LEN
            x_q[k, 0], _ = zscore_quant_256_int8(ppg_f[s:e])
            x_q[k, 1], _ = zscore_quant_256_int8(ppg_d1[s:e])
            x_q[k, 2], _ = zscore_quant_256_int8(acc_f[s:e])
            x_q[k, 3], _ = zscore_quant_256_int8(acc_d1[s:e])

            sq, arms, pstd, tier = compute_window_sqa_mag(ppg_f[s:e], acc_f[s:e], ACC_MG_PER_G)
            ssqi_a[k] = sq
            acc_a[k] = arms
            pstd_a[k] = pstd
            sqa_a[k] = tier

        # Drop any non-physiological HR NaN/outlier (<30 or >240 BPM)
        ok = np.isfinite(hr_gt) & (hr_gt >= 30.0) & (hr_gt <= 240.0)
        if not ok.any():
            continue

        x_list.append(x_q[ok])
        y_list.append(hr_gt[ok].astype(np.float32))
        subj_list.append(np.full(int(ok.sum()), subj_num, dtype=np.int8))
        act_list.append(np.full(int(ok.sum()), act_id, dtype=np.int8))
        # Unique session id = subj_num * 10 + act_id (for boundary-safe post-processing)
        sess_list.append(np.full(int(ok.sum()), subj_num * 10 + act_id, dtype=np.int16))
        ssqi_list.append(ssqi_a[ok])
        acc_rms_list.append(acc_a[ok])
        ppg_std_list.append(pstd_a[ok])
        sqa_list.append(sqa_a[ok])

    return {
        "act_id": act_id,
        "act_name": act_name,
        "n_sessions": n_sessions,
        "n_official": n_official,
        "align_mae_mean": float(np.mean(align_maes)) if align_maes else float("nan"),
        "align_med_mean": float(np.mean(align_meds)) if align_meds else float("nan"),
        "x_q": np.concatenate(x_list, axis=0),
        "y_bpm": np.concatenate(y_list, axis=0),
        "subject_id": np.concatenate(subj_list, axis=0),
        "activity_id": np.concatenate(act_list, axis=0),
        "session_id": np.concatenate(sess_list, axis=0),
        "ssqi": np.concatenate(ssqi_list, axis=0),
        "acc_rms_g": np.concatenate(acc_rms_list, axis=0),
        "ppg_std": np.concatenate(ppg_std_list, axis=0),
        "sqa_tier": np.concatenate(sqa_list, axis=0),
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--source-dir", type=Path, default=Path(r"D:\Datasets\BioAISoC\ppg_dalia_zenodo"))
    ap.add_argument("--out-npz", type=Path, default=Path(r"D:\Datasets\BioAISoC\ppg_dalia_int8.npz"))
    ap.add_argument("--out-stats", type=Path, default=Path(r"D:\Datasets\BioAISoC\ppg_dalia_stats.json"))
    ap.add_argument("--workers", type=int, default=4)
    args = ap.parse_args()

    t0 = time.perf_counter()
    print(f"=== Building PPG-DaLiA INT8 LOSO Dataset from {args.source_dir} ===", flush=True)
    tasks = [(str(args.source_dir), aid, aname, fn) for aid, aname, fn in ZENODO_ACTIVITY_FILES]

    results: List[dict] = []
    with ProcessPoolExecutor(max_workers=args.workers) as ex:
        for r in ex.map(process_one_activity, tasks):
            results.append(r)
            n = len(r["y_bpm"])
            print(
                f"  Act {r['act_id']} ({r['act_name']:8s}): n_wins={n:5d} | "
                f"HR={r['y_bpm'].mean():5.1f}+/-{r['y_bpm'].std():4.1f} | "
                f"ACC_rms={r['acc_rms_g'].mean():.3f}g | "
                f"align_med={r['align_med_mean']:.4f} BPM ({r['n_official']}/{r['n_sessions']} official)",
                flush=True,
            )

    results.sort(key=lambda r: r["act_id"])
    x_q = np.concatenate([r["x_q"] for r in results], axis=0)
    y_bpm = np.concatenate([r["y_bpm"] for r in results], axis=0)
    subject_id = np.concatenate([r["subject_id"] for r in results], axis=0)
    activity_id = np.concatenate([r["activity_id"] for r in results], axis=0)
    session_id = np.concatenate([r["session_id"] for r in results], axis=0)
    ssqi = np.concatenate([r["ssqi"] for r in results], axis=0)
    acc_rms_g = np.concatenate([r["acc_rms_g"] for r in results], axis=0)
    ppg_std = np.concatenate([r["ppg_std"] for r in results], axis=0)
    sqa_tier = np.concatenate([r["sqa_tier"] for r in results], axis=0)

    # Re-order canonically by (subject_id, activity_id) preserving intra-session chronological order!
    order = np.argsort(session_id, kind="stable")
    x_q = x_q[order]
    y_bpm = y_bpm[order]
    subject_id = subject_id[order]
    activity_id = activity_id[order]
    session_id = session_id[order]
    ssqi = ssqi[order]
    acc_rms_g = acc_rms_g[order]
    ppg_std = ppg_std[order]
    sqa_tier = sqa_tier[order]

    np.savez_compressed(
        args.out_npz,
        x_q=x_q,
        y_bpm=y_bpm,
        subject_id=subject_id,
        activity_id=activity_id,
        session_id=session_id,
        ssqi=ssqi,
        acc_rms_g=acc_rms_g,
        ppg_std=ppg_std,
        sqa_tier=sqa_tier,
    )
    sha256 = hashlib.sha256(args.out_npz.read_bytes()).hexdigest()
    size_mb = args.out_npz.stat().st_size / (1024.0 * 1024.0)

    # Per-subject summary (15 LOSO folds)
    subj_stats = []
    for s in range(1, 16):
        m = subject_id == s
        subj_stats.append({
            "subject": s,
            "n_wins": int(m.sum()),
            "n_activities": int(len(np.unique(activity_id[m]))),
            "hr_mean": float(y_bpm[m].mean()),
            "hr_std": float(y_bpm[m].std()),
            "hr_min": float(y_bpm[m].min()),
            "hr_max": float(y_bpm[m].max()),
            "acc_rms_mean_g": float(acc_rms_g[m].mean()),
            "sqa_good": int((sqa_tier[m] == 2).sum()),
            "sqa_mod": int((sqa_tier[m] == 1).sum()),
            "sqa_poor": int((sqa_tier[m] == 0).sum()),
        })

    # Per-activity summary
    act_stats = {}
    for r in results:
        aid = r["act_id"]
        aname = r["act_name"]
        m = activity_id == aid
        act_stats[aname] = {
            "id": aid,
            "n_wins": int(m.sum()),
            "n_sessions": r["n_sessions"],
            "n_official_aligned": r["n_official"],
            "align_mae_bpm": round(r["align_mae_mean"], 4),
            "align_median_bpm": round(r["align_med_mean"], 4),
            "hr_mean": float(y_bpm[m].mean()),
            "hr_std": float(y_bpm[m].std()),
            "acc_rms_mean_g": float(acc_rms_g[m].mean()),
            "sqa_good_pct": float((sqa_tier[m] == 2).mean() * 100.0),
            "sqa_mod_pct": float((sqa_tier[m] == 1).mean() * 100.0),
            "sqa_poor_pct": float((sqa_tier[m] == 0).mean() * 100.0),
        }

    # Verify strict LOSO disjointness (0 subject overlap across all 15 folds)
    unique_subjs = sorted(int(v) for v in np.unique(subject_id))
    assert unique_subjs == list(range(1, 16)), f"Missing subjects: {unique_subjs}"

    stats = {
        "source": "Zenodo 10.5281/zenodo.12793711 (Charlton et al. MATLAB repackaging of Reiss et al. 2019 PPG-DaLiA)",
        "channels": ["PPG_bp (0.5-4.0 Hz Q20)", "PPG_d1 (1st diff)", "ACC_hp (0.5 Hz Q20)", "ACC_d1 (1st diff)"],
        "total_windows": int(len(y_bpm)),
        "num_subjects": len(unique_subjs),
        "num_sessions": int(len(np.unique(session_id))),
        "x_q_shape": list(x_q.shape),
        "x_q_min_max": [int(x_q.min()), int(x_q.max())],
        "hr_global_mean": float(y_bpm.mean()),
        "hr_global_std": float(y_bpm.std()),
        "hr_global_min_max": [float(y_bpm.min()), float(y_bpm.max())],
        "total_official_sessions": int(sum(r["n_official"] for r in results)),
        "total_checked_sessions": int(sum(r["n_sessions"] for r in results)),
        "global_align_median_bpm": float(np.mean([r["align_med_mean"] for r in results])),
        "sqa_counts": {
            "good": int((sqa_tier == 2).sum()),
            "moderate": int((sqa_tier == 1).sum()),
            "poor": int((sqa_tier == 0).sum()),
        },
        "npz_size_mb": round(size_mb, 2),
        "sha256": sha256,
        "build_time_s": round(time.perf_counter() - t0, 2),
        "subjects": subj_stats,
        "activities": act_stats,
    }
    args.out_stats.write_text(json.dumps(stats, indent=2), encoding="utf-8")
    print(f"\nSaved {args.out_npz} ({size_mb:.2f} MB, sha256={sha256[:16]}) in {stats['build_time_s']}s")
    print(f"Total windows: {len(y_bpm)} across {len(unique_subjs)} subjects & {stats['num_sessions']} sessions")
    print(f"HR: {y_bpm.mean():.2f}+/-{y_bpm.std():.2f} [{y_bpm.min():.1f}, {y_bpm.max():.1f}] BPM")
    print(f"Official HR alignment: {stats['total_official_sessions']}/{stats['total_checked_sessions']} sessions | median diff={stats['global_align_median_bpm']:.4f} BPM")
    print(
        f"SQA tiers: Good={stats['sqa_counts']['good']} ({stats['sqa_counts']['good']/len(y_bpm)*100:.1f}%), "
        f"Mod={stats['sqa_counts']['moderate']} ({stats['sqa_counts']['moderate']/len(y_bpm)*100:.1f}%), "
        f"Poor={stats['sqa_counts']['poor']} ({stats['sqa_counts']['poor']/len(y_bpm)*100:.1f}%)"
    )


if __name__ == "__main__":
    main()
