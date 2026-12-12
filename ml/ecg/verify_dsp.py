"""Stage [1] Verification: Bit-exact integer DSP check vs ecg_seminar golden + DS1/DS2 build."""
from __future__ import annotations

import json
from pathlib import Path

import numpy as np
import wfdb

from dsp_int import (
    FILTER_DELAY,
    WIN_HALF,
    WIN_LEN,
    filter_bandpass_int,
    rr_features_int8,
    zscore_quant_int8,
)
from dataset_mitbih import build_and_save_dataset


def verify_against_golden(
    mit_dir: Path = Path(r"D:\Datasets\BioAISoC\mitbih"),
    golden_dir: Path = Path(r"D:\KHTN\DESLAB\BioAISoC\ml\export\ecg_seminar\golden"),
) -> dict:
    """Verify bandpass filter, z-score, and RR quantisation 0-error vs rec101_93600 golden."""
    manifest = json.loads((golden_dir / "manifest.json").read_text(encoding="utf-8"))
    seg = next(s for s in manifest["segments"] if s["name"] == "rec101_93600")

    rec = wfdb.rdrecord(str(mit_dir / str(seg["record"])), physical=False)
    ch = list(rec.sig_name).index("MLII")
    start = int(seg["start_sample"])
    n_samp = int(seg["n_samples"])
    adc_seg = rec.d_signal[start : start + n_samp, ch].astype(np.int16)
    adc_zero = int(seg["adc_zero"])

    # 1. Verify integer 2-stage DF1 Q20 bandpass filter on segment (zero initial state)
    filt_seg = filter_bandpass_int(adc_seg, adc_zero=adc_zero)

    g_win = np.fromfile(golden_dir / "rec101_93600_beat_window.bin", dtype=np.int32).reshape(-1, WIN_LEN)
    g_zq = np.fromfile(golden_dir / "rec101_93600_beat_z_q.bin", dtype=np.int8).reshape(-1, WIN_LEN)
    g_rrp = np.fromfile(golden_dir / "rec101_93600_beat_rr_parts.bin", dtype=np.int32).reshape(-1, 4)
    g_rrq = np.fromfile(golden_dir / "rec101_93600_beat_rr_q.bin", dtype=np.int8).reshape(-1, 4)

    # Check if every golden beat_window appears EXACTLY (0 diff) in filt_seg!
    # Find each window's starting position via exact match of first 8 samples
    win_err = 0
    win_tot = int(g_win.size)
    matched_windows = 0
    for b in range(g_win.shape[0]):
        target = g_win[b]
        # Locate match by first 4 samples (unique in int32 Q12 filtered waveform)
        hits = np.where(
            (filt_seg[:-WIN_LEN + 1] == target[0])
            & (filt_seg[1 : -WIN_LEN + 2] == target[1])
            & (filt_seg[2 : -WIN_LEN + 3] == target[2])
        )[0]
        if len(hits) == 1:
            pos = int(hits[0])
            diff = int(np.sum(filt_seg[pos : pos + WIN_LEN] != target))
            win_err += diff
            if diff == 0:
                matched_windows += 1
        else:
            win_err += WIN_LEN

    # 2. Verify zscore_quant_int8 bit-exact vs beat_z_q.bin
    zq_err = 0
    for b in range(g_win.shape[0]):
        pred_zq = zscore_quant_int8(g_win[b])
        zq_err += int(np.sum(pred_zq != g_zq[b]))

    # 3. Verify rr_features_int8 bit-exact vs beat_rr_q.bin
    rr_err = 0
    for b in range(g_rrp.shape[0]):
        rp, rn, s, c = [int(v) for v in g_rrp[b]]
        pred_rr = rr_features_int8(rp, rn, s, c)
        rr_err += int(np.sum(pred_rr != g_rrq[b]))

    res = {
        "segment": seg["name"],
        "n_beats": int(g_win.shape[0]),
        "filter_window_mismatches": win_err,
        "filter_window_total": win_tot,
        "filter_windows_exact": f"{matched_windows}/{g_win.shape[0]}",
        "zscore_mismatches": zq_err,
        "zscore_total": int(g_zq.size),
        "rr_mismatches": rr_err,
        "rr_total": int(g_rrq.size),
    }
    return res


if __name__ == "__main__":
    print("=== [1/2] Bit-Exact DSP Verification vs ecg_seminar golden ===")
    v = verify_against_golden()
    for k, val in v.items():
        print(f"  {k:26s}: {val}")
    assert v["filter_window_mismatches"] == 0, "Bandpass filter mismatch!"
    assert v["zscore_mismatches"] == 0, "Z-score mismatch!"
    assert v["rr_mismatches"] == 0, "RR feature mismatch!"
    print("  >> ALL INTEGER DSP CHECKS: 0 MISMATCH (100% BIT-EXACT PASS)!\n")

    print("=== [2/2] Building MIT-BIH DS1/DS2 + NSTDB Integer Datasets ===")
    summary = build_and_save_dataset()
    print(f"  DS1 (22 records): {summary['ds1_total']} beats -> {summary['ds1_class_counts']}")
    print(f"  DS2 (22 records): {summary['ds2_total']} beats -> {summary['ds2_class_counts']}")
    print(f"  Patient overlap : {summary['patient_overlap']}")
    print(f"  NSTDB filtered  : {summary['nstdb_samples']}")
