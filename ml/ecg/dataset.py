"""Tạo và nạp tập dữ liệu ECG INT8.

  python -m ml.ecg.dataset mitbih     # MIT-BIH DS1/DS2 (De Chazal) + nhiễu NSTDB
  python -m ml.ecg.dataset svdb       # SVDB, chỉ dùng thêm cho huấn luyện (tải về nếu chưa có)

DS1 (22 bản ghi) để huấn luyện, DS2 (22 bản ghi) để kiểm thử, không chung bệnh nhân; bỏ 4 bản ghi có
máy tạo nhịp. Nhãn AAMI: 0 = N, 1 = S, 2 = V, 3 = F; lớp Q bị loại.
"""
import argparse
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import numpy as np
import wfdb
from scipy.signal import resample_poly

from ml.common import paths
from ml.common.train_utils import save_json
from ml.ecg.dsp import extract_beats, filter_bandpass

DS1_RECORDS = (101, 106, 108, 109, 112, 114, 115, 116, 118, 119, 122,
               124, 201, 203, 205, 207, 208, 209, 215, 220, 223, 230)
DS2_RECORDS = (100, 103, 105, 111, 113, 117, 121, 123, 200, 202, 210,
               212, 213, 214, 219, 221, 222, 228, 231, 232, 233, 234)
PACED_RECORDS = (102, 104, 107, 217)
SVDB_N_RECORDS = 78

CLASS_NAMES = ("N", "S", "V", "F")
AAMI_LABEL = {
    "N": 0, "L": 0, "R": 0, "e": 0, "j": 0,
    "A": 1, "a": 1, "J": 1, "S": 1,
    "V": 2, "E": 2,
    "F": 3,
    "/": -1, "f": -1, "Q": -1,
}


# ---------------------------------------------------------------- tạo tập dữ liệu
def beat_annotations(annotation) -> tuple:
    """(vị trí, nhãn AAMI) của các chú thích là nhịp tim; bỏ chú thích nhịp điệu, ghi chú."""
    positions, labels = [], []
    for sample, symbol in zip(annotation.sample, annotation.symbol):
        if symbol in AAMI_LABEL:
            positions.append(int(sample))
            labels.append(AAMI_LABEL[symbol])
    return positions, labels


def class_counts(labels: np.ndarray) -> dict:
    counts = {}
    for c, name in enumerate(CLASS_NAMES):
        counts[name] = int(np.sum(labels == c))
    return counts


def load_mitbih_record(mit_dir: Path, record: int) -> tuple:
    """(adc, adc_zero, đỉnh R, nhãn) của đạo trình MLII (bản ghi 114 có MLII ở kênh 1)."""
    path = str(mit_dir / str(record))
    rec = wfdb.rdrecord(path, physical=False)
    channel = rec.sig_name.index("MLII") if "MLII" in rec.sig_name else 0
    positions, labels = beat_annotations(wfdb.rdann(path, "atr"))
    return (rec.d_signal[:, channel].astype(np.int16), int(rec.adc_zero[channel]),
            np.array(positions, dtype=np.int32), np.array(labels, dtype=np.int8))


def build_mitbih_split(mit_dir: Path, records: tuple) -> dict:
    z_list, rr_list, y_list, rec_list, pos_list = [], [], [], [], []
    for record in records:
        adc, adc_zero, r_peaks, labels = load_mitbih_record(mit_dir, record)
        z_q, rr_q, y, r_pos = extract_beats(adc, r_peaks, labels, adc_zero)
        z_list.append(z_q)
        rr_list.append(rr_q)
        y_list.append(y)
        rec_list.append(np.full(len(y), record, dtype=np.int16))
        pos_list.append(r_pos)
    return {
        "z_q": np.concatenate(z_list), "rr_q": np.concatenate(rr_list), "y": np.concatenate(y_list),
        "rec": np.concatenate(rec_list), "rpos": np.concatenate(pos_list),
    }


def build_mitbih(mit_dir: Path, out_npz: Path) -> None:
    assert not set(DS1_RECORDS) & set(DS2_RECORDS), "DS1 và DS2 trùng bản ghi"
    assert not set(DS1_RECORDS + DS2_RECORDS) & set(PACED_RECORDS), "còn bản ghi có máy tạo nhịp"
    arrays, summary = {}, {"paced_excluded": list(PACED_RECORDS)}
    for name, records in (("ds1", DS1_RECORDS), ("ds2", DS2_RECORDS)):
        split = build_mitbih_split(mit_dir, records)
        for key, value in split.items():
            arrays[f"{name}_{key}"] = value
        per_record = {}
        for record in records:
            per_record[record] = list(class_counts(split["y"][split["rec"] == record]).values())
        summary[f"{name}_records"] = list(records)
        summary[f"{name}_total"] = len(split["y"])
        summary[f"{name}_class_counts"] = class_counts(split["y"])
        summary[f"{name}_per_record"] = per_record
        print(f"{name}: {len(split['y'])} beats {summary[f'{name}_class_counts']}")
    np.savez_compressed(out_npz, **arrays)
    save_json(summary, out_npz.with_name("mitbih_ds1_ds2_summary.json"))


def build_nstdb(nst_dir: Path, out_npz: Path) -> None:
    """Ba bản ghi nhiễu (trôi nền, điện cực, cơ) đã qua bộ lọc thông dải."""
    noise = {}
    for name in ("bw", "em", "ma"):
        rec = wfdb.rdrecord(str(nst_dir / name), physical=False)
        noise[name] = filter_bandpass(rec.d_signal[:, 0].astype(np.int16), int(rec.adc_zero[0]))
    np.savez_compressed(out_npz, **noise)
    print("nstdb:", {name: len(signal) for name, signal in noise.items()})


def process_svdb_record(path: str) -> tuple:
    """Đổi 128 Hz -> 360 Hz (tỉ lệ 45/16), về thang ADC của MIT-BIH, rồi cắt nhịp như MIT-BIH."""
    rec = wfdb.rdrecord(path, physical=True)
    millivolt = np.nan_to_num(rec.p_signal[:, 0].astype(np.float64), nan=0.0)
    resampled = resample_poly(millivolt, up=45, down=16)
    adc = np.clip(np.round(resampled * 200.0 + 1024.0), -32768, 32767).astype(np.int16)
    positions, labels = beat_annotations(wfdb.rdann(path, "atr"))
    r_peaks = np.array([int(round(p * 45.0 / 16.0)) for p in positions], dtype=np.int32)
    z_q, rr_q, y, _ = extract_beats(adc, r_peaks, np.array(labels, dtype=np.int8), adc_zero=1024)
    return z_q, rr_q, y, np.full(len(y), int(Path(path).name), dtype=np.int16)


def build_svdb(svdb_dir: Path, out_npz: Path, workers: int) -> None:
    svdb_dir.mkdir(parents=True, exist_ok=True)
    if len(list(svdb_dir.glob("*.hea"))) < SVDB_N_RECORDS:
        print(f"downloading SVDB to {svdb_dir}")
        wfdb.dl_database("svdb", dl_dir=str(svdb_dir), overwrite=False)
    record_paths = [str(header.with_suffix("")) for header in sorted(svdb_dir.glob("*.hea"))]
    with ProcessPoolExecutor(max_workers=workers) as pool:
        results = list(pool.map(process_svdb_record, record_paths))
    arrays = {}
    for column, name in enumerate(("z_q", "rr_q", "y", "rec_id")):
        arrays[name] = np.concatenate([result[column] for result in results])
    np.savez_compressed(out_npz, **arrays)
    summary = {"n_records": len(record_paths), "total_beats": len(arrays["y"]),
               "class_counts": class_counts(arrays["y"])}
    save_json(summary, out_npz.with_name("svdb_summary.json"))
    print("svdb:", summary)


# ---------------------------------------------------------------- nạp tập dữ liệu
def load_ds(npz_path: Path, split: str) -> dict:
    """split = 'ds1' hoặc 'ds2' -> {z_q, rr_q, y, rec}."""
    data = np.load(npz_path)
    return {key: data[f"{split}_{key}"] for key in ("z_q", "rr_q", "y", "rec")}


def add_svdb(train: dict, svdb_npz: Path, n_fraction: float, seed: int) -> dict:
    """Thêm mọi nhịp S, V, F của SVDB và một phần nhịp N vào tập huấn luyện."""
    svdb = np.load(svdb_npz)
    keep = svdb["y"] != 0
    normal = np.where(svdb["y"] == 0)[0]
    rng = np.random.default_rng(seed)
    keep[rng.choice(normal, size=int(len(normal) * n_fraction), replace=False)] = True
    return {key: np.concatenate([train[key], svdb[key][keep]]) for key in ("z_q", "rr_q", "y")}


def main() -> None:
    ap = argparse.ArgumentParser(description="Tạo tập dữ liệu ECG INT8")
    ap.add_argument("source", choices=("mitbih", "svdb"))
    ap.add_argument("--data-dir", type=Path, default=paths.DATA_DIR, help="thư mục có mitbih/, nstdb/, svdb/")
    ap.add_argument("--out-dir", type=Path, default=None, help="nơi ghi .npz (mặc định như --data-dir)")
    ap.add_argument("--workers", type=int, default=6)
    args = ap.parse_args()
    out_dir = args.out_dir or args.data_dir
    if args.source == "mitbih":
        build_mitbih(args.data_dir / "mitbih", out_dir / paths.MITBIH_NPZ.name)
        build_nstdb(args.data_dir / "nstdb", out_dir / paths.NSTDB_NPZ.name)
    else:
        build_svdb(args.data_dir / "svdb", out_dir / paths.SVDB_NPZ.name, args.workers)


if __name__ == "__main__":
    main()
