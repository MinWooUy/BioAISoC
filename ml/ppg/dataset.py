"""Tạo và nạp tập dữ liệu PPG-DaLiA INT8 (15 người, 8 hoạt động).

  python -m ml.ppg.dataset

Nguồn: bản đóng gói MATLAB trên Zenodo (doi:10.5281/zenodo.12793711) của PPG-DaLiA [Reiss2019].
Nhãn nhịp tim: trung bình 60/RR trong cửa sổ 8 s từ đỉnh R của ECG ngực, rồi dò trên chuỗi nhãn chính thức
của cả buổi đo; khớp trong 1.5 BPM thì dùng nhãn chính thức, không thì giữ giá trị tính từ đỉnh R.
"""
import argparse
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import numpy as np
import scipy.io

from ml.common import paths
from ml.common.train_utils import save_json
from ml.ppg.dsp import (
    N_CHANNELS,
    SQA_GOOD,
    SQA_MODERATE,
    SQA_POOR,
    STRIDE,
    WIN_LEN,
    decimate_bvp,
    filter_channels,
    quantize_window,
    signal_quality,
)

SUBJECTS = range(1, 16)
ACTIVITIES = {
    1: ("Sitting", "ppg_dalia_sitting_data.mat"),
    2: ("Stairs", "ppg_dalia_stair_climbing_data.mat"),
    3: ("Soccer", "ppg_dalia_table_soccer_data.mat"),
    4: ("Cycling", "ppg_dalia_cycling_data.mat"),
    5: ("Driving", "ppg_dalia_car_driving_data.mat"),
    6: ("Lunch", "ppg_dalia_lunch_break_data.mat"),
    7: ("Walking", "ppg_dalia_walking_data.mat"),
    8: ("Working", "ppg_dalia_working_data.mat"),
}
HR_MIN, HR_MAX = 30.0, 240.0
MAX_LABEL_MISMATCH = 1.5      # BPM


# ---------------------------------------------------------------- nhãn nhịp tim
def hr_from_r_peaks(r_peaks: np.ndarray, fs_ecg: float, n_windows: int) -> np.ndarray:
    """Nhịp tim từng cửa sổ = trung bình 60/RR; cửa sổ thiếu nhịp được nội suy từ hai bên."""
    seconds = r_peaks / fs_ecg
    hr = np.full(n_windows, np.nan)
    for k in range(n_windows):
        start = k * 2.0
        inside = seconds[(seconds >= start) & (seconds <= start + 8.0)]
        rr = np.diff(inside)
        rr = rr[(rr >= 0.25) & (rr <= 2.2)]
        if len(rr) > 0:
            hr[k] = float(np.mean(60.0 / rr))
    valid = np.isfinite(hr)
    if valid.any() and not valid.all():
        index = np.arange(n_windows)
        hr[~valid] = np.interp(index[~valid], index[valid], hr[valid])
    return hr


def use_official_hr(hr: np.ndarray, official: np.ndarray) -> tuple:
    """(nhãn dùng, sai khác trung bình khi khớp tốt nhất, có dùng nhãn chính thức hay không)."""
    if len(official) < len(hr) or not np.isfinite(hr).all():
        return hr, float("nan"), False
    candidates = np.lib.stride_tricks.sliding_window_view(official, len(hr))
    mismatch = np.mean(np.abs(candidates - hr), axis=1)
    best = int(np.argmin(mismatch))
    if mismatch[best] <= MAX_LABEL_MISMATCH:
        return candidates[best].copy(), float(mismatch[best]), True
    return hr, float(mismatch[best]), False


# ---------------------------------------------------------------- tạo tập dữ liệu
def process_session(entry, activity: int) -> tuple:
    """Một phiên đo (một người, một hoạt động) -> (các mảng theo cửa sổ, sai khác nhãn, có nhãn chính thức)."""
    bvp = decimate_bvp(np.asarray(entry.ppg.v, dtype=np.float64).reshape(-1))
    acc = np.floor(np.asarray(entry.acc_ppg_site.v, dtype=np.float64).reshape(-1) + 0.5).astype(np.int32)
    n_samples = min(len(bvp), len(acc))
    channels = filter_channels(bvp[:n_samples], acc[:n_samples])
    n_windows = (n_samples - WIN_LEN) // STRIDE + 1

    r_peaks = np.asarray(entry.ecg.rpeaks, dtype=np.float64).reshape(-1)
    official = np.asarray(entry.ref.param.hr.v, dtype=np.float64).reshape(-1)
    hr = hr_from_r_peaks(r_peaks, float(entry.ecg.fs), n_windows)
    hr, mismatch, is_official = use_official_hr(hr, official)

    x_q = np.empty((n_windows, N_CHANNELS, WIN_LEN), dtype=np.int8)
    quality = np.empty((n_windows, 4))
    for k in range(n_windows):
        window = channels[:, k * STRIDE:k * STRIDE + WIN_LEN]
        x_q[k] = quantize_window(window)
        quality[k] = signal_quality(window[0], window[2])

    keep = np.isfinite(hr) & (hr >= HR_MIN) & (hr <= HR_MAX)
    n_keep = int(keep.sum())
    subject = int(str(entry.fix.subj_name).strip().lstrip("Ss"))
    arrays = {
        "x_q": x_q[keep],
        "y_bpm": hr[keep].astype(np.float32),
        "subject_id": np.full(n_keep, subject, dtype=np.int8),
        "activity_id": np.full(n_keep, activity, dtype=np.int8),
        "session_id": np.full(n_keep, subject * 10 + activity, dtype=np.int16),
        "ssqi": quality[keep, 0].astype(np.float32),
        "acc_rms_g": quality[keep, 1].astype(np.float32),
        "ppg_std": quality[keep, 2].astype(np.float32),
        "sqa_tier": quality[keep, 3].astype(np.int8),
    }
    return arrays, mismatch, is_official


def join_arrays(parts: list) -> dict:
    """Nối các dict cùng khóa theo chiều thứ nhất."""
    joined = {}
    for key in parts[0]:
        joined[key] = np.concatenate([part[key] for part in parts])
    return joined


def process_activity(mat_path: Path, activity: int) -> tuple:
    """Mọi phiên đo của một hoạt động -> (các mảng, thống kê nhãn)."""
    sessions = scipy.io.loadmat(str(mat_path), squeeze_me=True, struct_as_record=False)["data"]
    parts, mismatches, n_official = [], [], 0
    for entry in sessions:
        arrays, mismatch, is_official = process_session(entry, activity)
        parts.append(arrays)
        mismatches.append(mismatch)
        n_official += int(is_official)
    labels = {"n_sessions": len(parts), "n_official_labels": n_official,
              "label_mismatch_bpm": round(float(np.nanmean(mismatches)), 4)}
    return join_arrays(parts), labels


def group_stats(data: dict, mask: np.ndarray) -> dict:
    """Thống kê một nhóm cửa sổ (một người hoặc một hoạt động)."""
    hr, tier = data["y_bpm"][mask], data["sqa_tier"][mask]
    return {
        "n_windows": int(mask.sum()),
        "hr_mean": float(hr.mean()), "hr_std": float(hr.std()),
        "hr_min": float(hr.min()), "hr_max": float(hr.max()),
        "acc_rms_mean_g": float(data["acc_rms_g"][mask].mean()),
        "sqa_good": int(np.sum(tier == SQA_GOOD)),
        "sqa_moderate": int(np.sum(tier == SQA_MODERATE)),
        "sqa_poor": int(np.sum(tier == SQA_POOR)),
    }


def build(source_dir: Path, out_npz: Path, workers: int) -> None:
    mat_paths = [source_dir / file_name for _, file_name in ACTIVITIES.values()]
    with ProcessPoolExecutor(max_workers=workers) as pool:
        results = list(pool.map(process_activity, mat_paths, ACTIVITIES.keys()))
    data = join_arrays([arrays for arrays, _ in results])
    order = np.argsort(data["session_id"], kind="stable")    # theo người, rồi hoạt động; giữ thứ tự thời gian
    data = {key: value[order] for key, value in data.items()}
    if sorted(np.unique(data["subject_id"])) != list(SUBJECTS):
        raise ValueError("thiếu người đo trong bộ dữ liệu")
    np.savez_compressed(out_npz, **data)

    summary = {"total": group_stats(data, np.ones(len(data["y_bpm"]), dtype=bool)), "activities": {}, "subjects": {}}
    for (activity, (name, _)), (_, labels) in zip(ACTIVITIES.items(), results):
        summary["activities"][name] = group_stats(data, data["activity_id"] == activity) | labels
        print(f"  {name:8s} {summary['activities'][name]}")
    for subject in SUBJECTS:
        summary["subjects"][f"S{subject:02d}"] = group_stats(data, data["subject_id"] == subject)
    save_json(summary, out_npz.with_name("ppg_dalia_summary.json"))
    print(f"total: {summary['total']}")


# ---------------------------------------------------------------- nạp tập dữ liệu
def load_ppg(npz_path: Path) -> dict:
    data = np.load(npz_path)
    return {key: data[key] for key in ("x_q", "y_bpm", "subject_id", "activity_id", "session_id", "sqa_tier")}


def loso_split(subject_id: np.ndarray, test_subject: int) -> tuple:
    """(mặt nạ huấn luyện, người làm validation, mặt nạ kiểm thử) khi để riêng một người ra kiểm thử."""
    val_subject = (test_subject + 2) % len(SUBJECTS) + 1
    train = (subject_id != test_subject) & (subject_id != val_subject)
    return train, val_subject, subject_id == test_subject


def main() -> None:
    ap = argparse.ArgumentParser(description="Tạo tập dữ liệu PPG-DaLiA INT8")
    ap.add_argument("--source-dir", type=Path, default=paths.DATA_DIR / "ppg_dalia_zenodo")
    ap.add_argument("--out", type=Path, default=paths.PPG_NPZ)
    ap.add_argument("--workers", type=int, default=4)
    args = ap.parse_args()
    build(args.source_dir, args.out, args.workers)


if __name__ == "__main__":
    main()
