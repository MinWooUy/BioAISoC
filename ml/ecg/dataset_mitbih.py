"""MIT-BIH Arrhythmia (De Chazal Inter-Patient DS1/DS2) & NSTDB dataset builder.

Strict clinical protocol:
  - Excludes 4 paced records: 102, 104, 107, 217 (44 records remain).
  - DS1 (22 records): Train + patient-wise GroupKFold Validation.
  - DS2 (22 records): Held-out Test set (zero patient overlap with DS1).
  - AAMI 4-class mapping: 0=N, 1=S, 2=V, 3=F (Q mapped to -1 and excluded).
  - Always selects Lead MLII (handling record 114 where MLII is channel 1).
"""
from __future__ import annotations

import json
from pathlib import Path
from typing import Dict, List, Tuple

import numpy as np
import wfdb

from dsp_int import extract_beats_from_annotations, filter_bandpass_int

# ---- De Chazal (2004) standard Inter-patient split ----
DS1_RECORDS: Tuple[int, ...] = (
    101, 106, 108, 109, 112, 114, 115, 116, 118, 119, 122,
    124, 201, 203, 205, 207, 208, 209, 215, 220, 223, 230,
)
DS2_RECORDS: Tuple[int, ...] = (
    100, 103, 105, 111, 113, 117, 121, 123, 200, 202, 210,
    212, 213, 214, 219, 221, 222, 228, 231, 232, 233, 234,
)
PACED_RECORDS: Tuple[int, ...] = (102, 104, 107, 217)

CLASS_NAMES = ("N", "S", "V", "F")

# AAMI EC57 beat annotation mapping (non-beat annotations omitted)
AAMI_MAP: Dict[str, int] = {
    # Class 0: N (Normal, Bundle Branch Block, Escape)
    "N": 0, "L": 0, "R": 0, "e": 0, "j": 0,
    # Class 1: S (Supraventricular ectopic beat - SVEB)
    "A": 1, "a": 1, "J": 1, "S": 1,
    # Class 2: V (Ventricular ectopic beat - VEB)
    "V": 2, "E": 2,
    # Class 3: F (Fusion of ventricular and normal beat)
    "F": 3,
    # Class -1: Q (Paced / Fusion of paced & normal / Unclassifiable -> excluded)
    "/": -1, "f": -1, "Q": -1,
}


def load_mitbih_record(mit_dir: Path, rec_id: int) -> Tuple[np.ndarray, int, np.ndarray, np.ndarray]:
    """Load raw digital ADC counts (Lead MLII) and beat annotations for a record."""
    rec_path = str(mit_dir / str(rec_id))
    rec = wfdb.rdrecord(rec_path, physical=False)
    ann = wfdb.rdann(rec_path, "atr")

    # Select Lead MLII explicitly (note: record 114 has MLII on channel 1!)
    sig_names = list(rec.sig_name)
    if "MLII" in sig_names:
        ch = sig_names.index("MLII")
    else:
        ch = 0

    adc = rec.d_signal[:, ch].astype(np.int16)
    adc_zero = int(rec.adc_zero[ch])

    # Keep only valid beat annotations (ignore rhythm/comment markers like '+', '~', '|')
    r_list: List[int] = []
    y_list: List[int] = []
    for sample, sym in zip(ann.sample, ann.symbol):
        if sym in AAMI_MAP:
            r_list.append(int(sample))
            y_list.append(AAMI_MAP[sym])

    return adc, adc_zero, np.array(r_list, dtype=np.int32), np.array(y_list, dtype=np.int8)


def build_split(mit_dir: Path, records: Tuple[int, ...]) -> Dict[str, np.ndarray]:
    """Process a tuple of MIT-BIH records into stacked integer arrays."""
    all_z, all_rr, all_y, all_rec, all_pos = [], [], [], [], []
    per_rec_counts = {}

    for rec_id in records:
        adc, adc_zero, r_peaks, labels = load_mitbih_record(mit_dir, rec_id)
        z_q, rr_q, y, r_used = extract_beats_from_annotations(
            adc, r_peaks, labels, adc_zero=adc_zero, refine=True
        )
        all_z.append(z_q)
        all_rr.append(rr_q)
        all_y.append(y)
        all_rec.append(np.full(y.shape[0], rec_id, dtype=np.int16))
        all_pos.append(r_used)
        per_rec_counts[int(rec_id)] = [int(np.sum(y == c)) for c in range(4)]

    return {
        "z_q": np.concatenate(all_z, axis=0),
        "rr_q": np.concatenate(all_rr, axis=0),
        "y": np.concatenate(all_y, axis=0),
        "rec_id": np.concatenate(all_rec, axis=0),
        "r_pos": np.concatenate(all_pos, axis=0),
        "per_rec_counts": per_rec_counts,
    }


def build_nstdb_noise_bank(nst_dir: Path) -> Dict[str, np.ndarray]:
    """Load and integer-bandpass filter NSTDB noise recordings (bw, em, ma)."""
    bank: Dict[str, np.ndarray] = {}
    for name in ("bw", "em", "ma"):
        rec = wfdb.rdrecord(str(nst_dir / name), physical=False)
        adc = rec.d_signal[:, 0].astype(np.int16)
        adc_zero = int(rec.adc_zero[0])
        bank[name] = filter_bandpass_int(adc, adc_zero=adc_zero)
    return bank


def build_and_save_dataset(
    mit_dir: Path = Path(r"D:\Datasets\BioAISoC\mitbih"),
    nst_dir: Path = Path(r"D:\Datasets\BioAISoC\nstdb"),
    out_path: Path = Path(r"D:\Datasets\BioAISoC\mitbih_ds1_ds2_int8.npz"),
    summary_path: Path = Path(r"D:\Datasets\BioAISoC\mitbih_ds1_ds2_summary.json"),
) -> dict:
    """Build full DS1/DS2 integer-quantised dataset and save cached .npz + JSON stats."""
    assert set(DS1_RECORDS).isdisjoint(set(DS2_RECORDS)), "DS1/DS2 overlap!"
    assert set(DS1_RECORDS).isdisjoint(set(PACED_RECORDS)), "Paced record in DS1!"
    assert set(DS2_RECORDS).isdisjoint(set(PACED_RECORDS)), "Paced record in DS2!"

    ds1 = build_split(mit_dir, DS1_RECORDS)
    ds2 = build_split(mit_dir, DS2_RECORDS)

    np.savez_compressed(
        out_path,
        ds1_z_q=ds1["z_q"],
        ds1_rr_q=ds1["rr_q"],
        ds1_y=ds1["y"],
        ds1_rec=ds1["rec_id"],
        ds1_rpos=ds1["r_pos"],
        ds2_z_q=ds2["z_q"],
        ds2_rr_q=ds2["rr_q"],
        ds2_y=ds2["y"],
        ds2_rec=ds2["rec_id"],
        ds2_rpos=ds2["r_pos"],
    )

    # Save filtered NSTDB noise bank separately for Stage [2] augmentation & Noise Specificity
    nst_bank = build_nstdb_noise_bank(nst_dir)
    np.savez_compressed(
        out_path.parent / "nstdb_filt_int32.npz",
        bw=nst_bank["bw"],
        em=nst_bank["em"],
        ma=nst_bank["ma"],
    )

    summary = {
        "ds1_records": list(DS1_RECORDS),
        "ds2_records": list(DS2_RECORDS),
        "paced_excluded": list(PACED_RECORDS),
        "ds1_total": int(ds1["y"].shape[0]),
        "ds2_total": int(ds2["y"].shape[0]),
        "ds1_class_counts": {CLASS_NAMES[c]: int(np.sum(ds1["y"] == c)) for c in range(4)},
        "ds2_class_counts": {CLASS_NAMES[c]: int(np.sum(ds2["y"] == c)) for c in range(4)},
        "ds1_per_record": ds1["per_rec_counts"],
        "ds2_per_record": ds2["per_rec_counts"],
        "nstdb_samples": {k: int(v.shape[0]) for k, v in nst_bank.items()},
        "patient_overlap": 0,
    }
    summary_path.write_text(json.dumps(summary, indent=2), encoding="utf-8")
    return summary


if __name__ == "__main__":
    info = build_and_save_dataset()
    print("DS1 total:", info["ds1_total"], info["ds1_class_counts"])
    print("DS2 total:", info["ds2_total"], info["ds2_class_counts"])
    print("NSTDB    :", info["nstdb_samples"])
