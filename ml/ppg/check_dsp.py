"""Kiểm DSP số nguyên của PPG: bản Python (ml/ppg/dsp.py) với bản C (ml/ppg/dsp_ref.c) và với scipy.

  python -m ml.ppg.check_dsp

Bản C biên dịch cùng weights.h đã xuất, nên lệch hằng số trong header cũng bị phát hiện. Mã thoát khác 0 nếu lệch.
"""
import argparse
import subprocess
import tempfile
from pathlib import Path

import numpy as np
import scipy.signal

from ml.common import paths
from ml.common.int_dsp import FILTER_GUARD_BITS
from ml.ppg.dsp import FS, N_CHANNELS, STRIDE, WIN_LEN, decimate_bvp, filter_channels, quantize_window

N_SAMPLES = 4096
C_SOURCE = Path(__file__).with_name("dsp_ref.c")


def test_signals() -> tuple:
    """BVP nhịp 87 BPM và ACC dao động 1.9 Hz quanh 1 g, đều có nhiễu; trả tín hiệu 32 Hz số nguyên."""
    rng = np.random.default_rng(2026)
    t_bvp = np.arange(2 * N_SAMPLES) / (2.0 * FS)
    t_acc = np.arange(N_SAMPLES) / float(FS)
    bvp = 150.0 * np.sin(2 * np.pi * 1.45 * t_bvp) + rng.normal(0, 25.0, 2 * N_SAMPLES)
    acc = 1000.0 + 280.0 * np.sin(2 * np.pi * 1.9 * t_acc) + rng.normal(0, 90.0, N_SAMPLES)
    return decimate_bvp(bvp), np.round(acc).astype(np.int32)


def run_c_version(gcc: str, header_dir: Path, bvp: np.ndarray, acc: np.ndarray) -> tuple:
    """Biên dịch và chạy dsp_ref.c -> (4 kênh sau lọc, z-score INT8)."""
    with tempfile.TemporaryDirectory() as folder:
        exe, file_in, file_out = Path(folder) / "dsp_ref.exe", Path(folder) / "in.bin", Path(folder) / "out.bin"
        subprocess.run([gcc, "-O2", "-static", f"-I{header_dir}", str(C_SOURCE), "-o", str(exe)], check=True)
        file_in.write_bytes(np.int32(len(bvp)).tobytes() + bvp.tobytes() + acc.tobytes())
        subprocess.run([str(exe), str(file_in), str(file_out)], check=True)
        raw = file_out.read_bytes()
    n_filtered = N_CHANNELS * len(bvp)
    filtered = np.frombuffer(raw, dtype=np.int32, count=n_filtered).reshape(N_CHANNELS, -1)
    z_q = np.frombuffer(raw, dtype=np.int8, offset=4 * n_filtered).reshape(-1, N_CHANNELS, WIN_LEN)
    return filtered, z_q


def filter_error_percent(signal: np.ndarray, filtered: np.ndarray, cutoff, kind: str) -> float:
    """Sai lệch lớn nhất so với bộ lọc Butterworth float64 của scipy, bỏ 4 s đầu."""
    sos = scipy.signal.butter(2, cutoff, btype=kind, fs=float(FS), output="sos")
    reference = scipy.signal.sosfilt(sos, signal.astype(np.float64))[128:]
    ours = filtered[128:] / float(1 << FILTER_GUARD_BITS)
    return float(np.max(np.abs(ours - reference)) / np.max(np.abs(reference)) * 100.0)


def main() -> None:
    ap = argparse.ArgumentParser(description="So DSP số nguyên của PPG giữa Python, C và scipy")
    ap.add_argument("--gcc", default="gcc")
    ap.add_argument("--export", type=Path, default=paths.EXPORT_DIR / "ppg_v0", help="thư mục có weights.h")
    args = ap.parse_args()

    bvp, acc = test_signals()
    channels = filter_channels(bvp, acc)
    windows = []
    for start in range(0, N_SAMPLES - WIN_LEN + 1, STRIDE):
        windows.append(quantize_window(channels[:, start:start + WIN_LEN]))
    z_q = np.stack(windows)

    c_channels, c_z_q = run_c_version(args.gcc, args.export, bvp, acc)
    filter_diff = int(np.sum(channels != c_channels))
    z_diff = int(np.sum(z_q != c_z_q))
    ppg_error = filter_error_percent(bvp, channels[0], [0.5, 4.0], "bandpass")
    acc_error = filter_error_percent(acc, channels[2], 0.5, "highpass")
    print(f"Python vs C, filtered channels: {filter_diff}/{channels.size} differ")
    print(f"Python vs C, INT8 windows     : {z_diff}/{z_q.size} differ")
    print(f"integer filter vs scipy       : PPG {ppg_error:.4f} %, ACC {acc_error:.4f} % max error")
    passed = filter_diff == 0 and z_diff == 0 and max(ppg_error, acc_error) < 0.1
    print("RESULT: PASS" if passed else "RESULT: FAIL")
    raise SystemExit(0 if passed else 1)


if __name__ == "__main__":
    main()
