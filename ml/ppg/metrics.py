"""Hậu xử lý nhịp tim và bảng sai số LOSO, dùng chung cho FP32 và INT8."""
import numpy as np

from ml.ppg.dataset import ACTIVITIES
from ml.ppg.dsp import SQA_GOOD, SQA_MODERATE, SQA_POOR

MAX_STEP_BPM = 12.0       # nhịp tim không đổi quá mức này so với trung bình gần đây
HISTORY = 10              # số ước lượng gần nhất (20 s)
SQA_NAMES = {"Good": SQA_GOOD, "Moderate": SQA_MODERATE, "Poor": SQA_POOR}


def limit_hr_steps(hr: np.ndarray) -> np.ndarray:
    """Kẹp từng ước lượng quanh trung bình của HISTORY giá trị đã nhận trước đó."""
    out = np.empty(len(hr), dtype=np.float64)
    out[0] = hr[0]
    for i in range(1, len(hr)):
        recent = np.mean(out[max(0, i - HISTORY):i])
        out[i] = np.clip(float(hr[i]), recent - MAX_STEP_BPM, recent + MAX_STEP_BPM)
    return out.astype(np.float32)


def postprocess(hr: np.ndarray, session_id: np.ndarray) -> np.ndarray:
    """limit_hr_steps cho từng phiên đo riêng, không nối lịch sử giữa hai phiên."""
    out = np.empty_like(hr)
    for session in np.unique(session_id):
        mask = session_id == session
        out[mask] = limit_hr_steps(hr[mask])
    return out


def mean_abs_error(pred: np.ndarray, truth: np.ndarray) -> float:
    return round(float(np.mean(np.abs(pred - truth))), 4)


def error_row(data: dict, raw: np.ndarray, post: np.ndarray, mask: np.ndarray) -> dict:
    truth = data["y_bpm"][mask]
    return {
        "n_windows": int(mask.sum()),
        "mae_raw": mean_abs_error(raw[mask], truth),
        "mae_post": mean_abs_error(post[mask], truth),
        "rmse_post": round(float(np.sqrt(np.mean((post[mask] - truth) ** 2))), 4),
    }


def loso_report(data: dict, raw: np.ndarray, post: np.ndarray) -> dict:
    """Sai số theo người, hoạt động và chất lượng tín hiệu. Cửa sổ chưa dự đoán phải là NaN.

    raw: đầu ra của mạng; post: sau postprocess(). Con số chính là mae_post_mean (trung bình theo người).
    """
    done = np.isfinite(post)
    per_subject, per_activity, per_sqa = {}, {}, {}
    for subject in np.unique(data["subject_id"][done]):
        per_subject[f"S{subject:02d}"] = error_row(data, raw, post, data["subject_id"] == subject)
    for activity, (name, _) in ACTIVITIES.items():
        mask = done & (data["activity_id"] == activity)
        if mask.any():
            per_activity[name] = error_row(data, raw, post, mask)
    for name, tier in SQA_NAMES.items():
        mask = done & (data["sqa_tier"] == tier)
        if mask.any():
            per_sqa[name] = error_row(data, raw, post, mask)
    usable = done & (data["sqa_tier"] >= SQA_MODERATE)
    per_sqa["Good+Moderate"] = error_row(data, raw, post, usable)

    raw_by_subject = [row["mae_raw"] for row in per_subject.values()]
    post_by_subject = [row["mae_post"] for row in per_subject.values()]
    return {
        "mae_raw_mean": round(float(np.mean(raw_by_subject)), 4),
        "mae_post_mean": round(float(np.mean(post_by_subject)), 4),
        "mae_post_std": round(float(np.std(post_by_subject)), 4),
        "pooled": error_row(data, raw, post, done),
        "per_subject": per_subject,
        "per_activity": per_activity,
        "per_sqa": per_sqa,
    }


def print_report(title: str, report: dict) -> None:
    print(f"  [{title}] LOSO MAE raw {report['mae_raw_mean']:.3f}, post {report['mae_post_mean']:.3f} "
          f"+/- {report['mae_post_std']:.3f} BPM (pooled {report['pooled']['mae_post']:.3f})")
    for group in ("per_sqa", "per_activity"):
        cells = [f"{name} {row['mae_post']:.2f}" for name, row in report[group].items()]
        print(f"    {group[4:]:8s}: " + ", ".join(cells), flush=True)
