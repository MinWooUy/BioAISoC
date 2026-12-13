"""Chỉ số đánh giá phân loại nhịp, dùng chung cho FP32 và INT8."""
import numpy as np
from sklearn.metrics import confusion_matrix, precision_recall_fscore_support

from ml.ecg.dataset import CLASS_NAMES

CLASS_IDS = [0, 1, 2, 3]


def classification_metrics(y_true: np.ndarray, y_pred: np.ndarray, records: np.ndarray = None) -> dict:
    """Acc, Macro-F1 (3 lớp N/S/V và 4 lớp), chỉ số từng lớp; có records thì thêm từng bệnh nhân."""
    cm = confusion_matrix(y_true, y_pred, labels=CLASS_IDS)
    precision, recall, f1, support = precision_recall_fscore_support(
        y_true, y_pred, labels=CLASS_IDS, zero_division=0)
    per_class = {}
    for c, name in enumerate(CLASS_NAMES):
        tp = cm[c, c]
        fp = cm[:, c].sum() - tp
        tn = cm.sum() - cm[c, :].sum() - fp
        per_class[name] = {
            "support": int(support[c]),
            "sensitivity": float(recall[c]),
            "precision": float(precision[c]),
            "f1": float(f1[c]),
            "specificity": float(tn / max(tn + fp, 1)),
        }
    metrics = {
        "accuracy": float(np.mean(y_pred == y_true)),
        "macro_f1_4": float(np.mean(f1)),
        "macro_f1_3": float(np.mean(f1[:3])),
        "per_class": per_class,
        "confusion_matrix": cm.tolist(),
    }
    if records is not None:
        metrics["per_record"] = per_record_metrics(y_true, y_pred, records)
    return metrics


def per_record_metrics(y_true: np.ndarray, y_pred: np.ndarray, records: np.ndarray) -> dict:
    result = {}
    for record in np.unique(records):
        mask = records == record
        wrong = y_pred[mask] != y_true[mask]
        result[str(record)] = {
            "n_beats": int(mask.sum()),
            "acc": float(np.mean(~wrong)),
            "n_errors": int(np.sum(wrong)),
            "true_counts": np.bincount(y_true[mask], minlength=4).tolist(),
            "pred_counts": np.bincount(y_pred[mask], minlength=4).tolist(),
        }
    return result


def print_metrics(title: str, metrics: dict, noise_specificity: float = None) -> None:
    line = (f"  [{title}] Acc={metrics['accuracy'] * 100:.2f}%  F1(3c)={metrics['macro_f1_3'] * 100:.2f}%  "
            f"F1(4c)={metrics['macro_f1_4'] * 100:.2f}%")
    if noise_specificity is not None:
        line += f"  NoiseSpec={noise_specificity * 100:.2f}%"
    print(line)
    for name, m in metrics["per_class"].items():
        print(f"    {name}: Sens={m['sensitivity'] * 100:5.2f}%  Prec={m['precision'] * 100:5.2f}%  "
              f"F1={m['f1'] * 100:5.2f}%  Spec={m['specificity'] * 100:5.2f}%  (n={m['support']})", flush=True)
