"""Download & integer-preprocess MIT-BIH Supraventricular Arrhythmia Database (SVDB).

SVDB contains 78 independent 30-min recordings (128 Hz, completely disjoint from
MIT-BIH Arrhythmia DS2) with >12,000 SVEB (S) and >9,900 VEB (V) beats.
Each record is resampled cleanly 128 Hz -> 360 Hz (exact ratio 45/16), scaled to
MIT-BIH ADC units (200 adu/mV, baseline 1024), and processed through the exact
integer DSP pipeline (dsp_int.py) so z_q and rr_q match MIT-BIH bit-for-bit.
"""
from __future__ import annotations

from concurrent.futures import ProcessPoolExecutor
import json
from pathlib import Path

import numpy as np
import wfdb
from scipy.signal import resample_poly

from dataset_mitbih import AAMI_MAP, CLASS_NAMES
from dsp_int import extract_beats_from_annotations


def _process_one_svdb(args):
    svdb_dir_str, stem = args
    rec_path = str(Path(svdb_dir_str) / stem)
    rec = wfdb.rdrecord(rec_path, physical=True)
    ann = wfdb.rdann(rec_path, "atr")

    sig_mv = np.nan_to_num(rec.p_signal[:, 0].astype(np.float64), nan=0.0)
    sig_360 = resample_poly(sig_mv, up=45, down=16)
    adc = np.clip(np.round(sig_360 * 200.0 + 1024.0), -32768, 32767).astype(np.int16)

    r_list, y_list = [], []
    for s_pos, sym in zip(ann.sample, ann.symbol):
        if sym in AAMI_MAP:
            r_list.append(int(round(int(s_pos) * 45.0 / 16.0)))
            y_list.append(AAMI_MAP[sym])

    if len(r_list) < 3:
        return None
    z_q, rr_q, y, _ = extract_beats_from_annotations(
        adc,
        np.array(r_list, dtype=np.int32),
        np.array(y_list, dtype=np.int8),
        adc_zero=1024,
        refine=True,
    )
    if y.shape[0] == 0:
        return None
    rec_arr = np.full(y.shape[0], int(stem), dtype=np.int16)
    return z_q, rr_q, y, rec_arr


def build_svdb(
    svdb_dir: Path = Path(r"D:\Datasets\BioAISoC\svdb"),
    out_npz: Path = Path(r"D:\Datasets\BioAISoC\svdb_int8.npz"),
    workers: int = 6,
) -> dict:
    svdb_dir.mkdir(parents=True, exist_ok=True)
    existing = sorted(svdb_dir.glob("*.hea"))
    if len(existing) < 78:
        print(f"Downloading SVDB (78 records, ~35 MB) to {svdb_dir}...", flush=True)
        wfdb.dl_database("svdb", dl_dir=str(svdb_dir), overwrite=False)
        existing = sorted(svdb_dir.glob("*.hea"))
    print(f"SVDB records found: {len(existing)} (processing with {workers} workers)", flush=True)

    tasks = [(str(svdb_dir), hea.stem) for hea in existing]
    all_z, all_rr, all_y, all_rec = [], [], [], []
    with ProcessPoolExecutor(max_workers=workers) as ex:
        for idx, res in enumerate(ex.map(_process_one_svdb, tasks), 1):
            if res is not None:
                z_q, rr_q, y, rec_arr = res
                all_z.append(z_q)
                all_rr.append(rr_q)
                all_y.append(y)
                all_rec.append(rec_arr)
            if idx % 20 == 0 or idx == len(tasks):
                print(f"  Processed SVDB {idx}/{len(tasks)} records", flush=True)

    z_all = np.concatenate(all_z, axis=0)
    rr_all = np.concatenate(all_rr, axis=0)
    y_all = np.concatenate(all_y, axis=0)
    rec_all = np.concatenate(all_rec, axis=0)

    np.savez_compressed(out_npz, z_q=z_all, rr_q=rr_all, y=y_all, rec_id=rec_all)
    counts = {CLASS_NAMES[c]: int(np.sum(y_all == c)) for c in range(4)}
    summary = {"n_records": len(existing), "total_beats": int(y_all.shape[0]), "class_counts": counts}
    (out_npz.parent / "svdb_summary.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")
    print(f"SVDB saved: {out_npz} ({out_npz.stat().st_size/1e6:.2f} MB) -> {summary}", flush=True)
    return summary


if __name__ == "__main__":
    build_svdb()
