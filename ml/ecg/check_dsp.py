"""Kiểm DSP số nguyên của ECG với golden của bộ ecg_seminar (bản ghi 101, 124 nhịp).

  python -m ml.ecg.check_dsp

So cửa sổ sau lọc, z-score INT8 và 4 đặc trưng RR. Mã thoát khác 0 nếu có phần tử lệch.
"""
import argparse
import json
from pathlib import Path

import numpy as np
import wfdb

from ml.common import paths
from ml.common.int_dsp import zscore_int8
from ml.ecg.dsp import INPUT_EXP, WIN_LEN, filter_bandpass, rr_features
from ml.ecg.export import SEMINAR_GOLDEN

SEGMENT = "rec101_93600"


def read_golden(golden_dir: Path, name: str, dtype, width: int) -> np.ndarray:
    return np.fromfile(golden_dir / f"{SEGMENT}_beat_{name}.bin", dtype=dtype).reshape(-1, width)


def filter_segment(mit_dir: Path, golden_dir: Path) -> np.ndarray:
    """Lọc đúng đoạn tín hiệu mà golden đã dùng (trạng thái bộ lọc bắt đầu từ 0)."""
    manifest = json.loads((golden_dir / "manifest.json").read_text(encoding="utf-8"))
    info = next(segment for segment in manifest["segments"] if segment["name"] == SEGMENT)
    rec = wfdb.rdrecord(str(mit_dir / str(info["record"])), physical=False)
    start, length = int(info["start_sample"]), int(info["n_samples"])
    adc = rec.d_signal[start:start + length, rec.sig_name.index("MLII")].astype(np.int16)
    return filter_bandpass(adc, int(info["adc_zero"]))


def main() -> None:
    ap = argparse.ArgumentParser(description="So DSP số nguyên của ECG với golden")
    ap.add_argument("--mit-dir", type=Path, default=paths.DATA_DIR / "mitbih")
    ap.add_argument("--golden", type=Path, default=SEMINAR_GOLDEN)
    args = ap.parse_args()

    filtered = filter_segment(args.mit_dir, args.golden)
    windows = read_golden(args.golden, "window", np.int32, WIN_LEN)
    z_golden = read_golden(args.golden, "z_q", np.int8, WIN_LEN)
    rr_parts = read_golden(args.golden, "rr_parts", np.int32, 4)
    rr_golden = read_golden(args.golden, "rr_q", np.int8, 4)

    # Golden không lưu vị trí nhịp: cửa sổ golden phải xuất hiện nguyên vẹn đúng một lần trong tín hiệu đã lọc
    all_windows = np.lib.stride_tricks.sliding_window_view(filtered, WIN_LEN)
    missing = 0
    for window in windows:
        candidates = all_windows[all_windows[:, 0] == window[0]]
        missing += int(np.sum(np.all(candidates == window, axis=1)) != 1)

    z_diff = rr_diff = 0
    for window, golden in zip(windows, z_golden):
        z_diff += int(np.sum(zscore_int8(window, INPUT_EXP) != golden))
    for parts, golden in zip(rr_parts.tolist(), rr_golden):
        rr_diff += int(np.sum(rr_features(*parts) != golden))

    print(f"filter windows: {len(windows) - missing}/{len(windows)} exact")
    print(f"z-score       : {z_diff}/{z_golden.size} differ")
    print(f"RR features   : {rr_diff}/{rr_golden.size} differ")
    passed = missing == 0 and z_diff == 0 and rr_diff == 0
    print("RESULT: PASS" if passed else "RESULT: FAIL")
    raise SystemExit(0 if passed else 1)


if __name__ == "__main__":
    main()
