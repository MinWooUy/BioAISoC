import argparse
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

import numpy as np
import matplotlib.pyplot as plt
import wfdb
import scipy.io
from ml.ecg.dsp import filter_bandpass

def show_ecg(record="100", start_s=0.0, dur_s=5.0, data_dir="D:/Datasets/BioAISoC"):
    path = f"{data_dir}/mitbih/{record}"
    fs = 360
    s0, s1 = int(start_s * fs), int((start_s + dur_s) * fs)

    rec = wfdb.rdrecord(path, sampfrom=s0, sampto=s1, physical=False)
    ann = wfdb.rdann(path, "atr", sampfrom=s0, sampto=s1)
    ch = rec.sig_name.index("MLII") if "MLII" in rec.sig_name else 0

    raw = rec.d_signal[:, ch].astype(np.int16)
    filt = filter_bandpass(raw, int(rec.adc_zero[ch]))
    t = np.arange(len(raw)) / fs + start_s

    print(f"ECG {record} ({rec.sig_name[ch]}), fs={fs}Hz, adc_zero={rec.adc_zero[ch]}")
    print("16 mau goc dau tien:", raw[:16].tolist())

    fig, (ax1, ax2) = plt.subplots(2, 1, figsize=(11, 5.5), sharex=True)
    ax1.plot(t, raw, lw=1.2, label="Raw 11-bit ADC")
    ax1.axhline(rec.adc_zero[ch], color="orange", ls="--", lw=1, label=f"adc_zero={rec.adc_zero[ch]}")
    for s, sym in zip(ann.sample, ann.symbol):
        if sym in ("N", "L", "R", "A", "S", "V", "F"):
            idx = s - s0
            if 0 <= idx < len(raw):
                ax1.plot(t[idx], raw[idx], "go", ms=5)
                ax1.text(t[idx], raw[idx] + 15, sym, color="green", ha="center", fontsize=9)
    ax1.set_title(f"MIT-BIH Record {record} — Raw ADC vs Sau loc Q20")
    ax1.set_ylabel("ADC")
    ax1.legend(loc="upper right")
    ax1.grid(alpha=0.3)

    ax2.plot(t, filt, lw=1.2, color="green", label="Sau loc Q20 IIR Biquad (0.5-40 Hz)")
    ax2.axhline(0, color="gray", ls="--", lw=0.8)
    ax2.set_xlabel("Thoi gian (s)")
    ax2.set_ylabel("Q20 int32")
    ax2.legend(loc="upper right")
    ax2.grid(alpha=0.3)
    plt.tight_layout()
    plt.show()

def show_ppg(activity="sitting", subj_idx=0, dur_s=8.0, data_dir="D:/Datasets/BioAISoC"):
    mat_path = f"{data_dir}/ppg_dalia_zenodo/ppg_dalia_{activity}_data.mat"
    d = scipy.io.loadmat(mat_path, squeeze_me=True, struct_as_record=False)["data"][subj_idx]

    ppg = np.asarray(d.ppg.v, dtype=float).ravel()[: int(dur_s * 64)]
    acc = np.asarray(d.acc_ppg_site.v, dtype=float).ravel()[: int(dur_s * 32)]
    hr = float(np.asarray(d.ref.param.hr.v, dtype=float).ravel()[0])
    t_ppg = np.arange(len(ppg)) / 64.0
    t_acc = np.arange(len(acc)) / 32.0

    print(f"PPG-DaLiA {d.fix.subj_name} ({activity}), HR={hr:.1f} BPM")
    print("12 mau PPG dau tien:", np.round(ppg[:12], 2).tolist())

    fig, (ax1, ax2) = plt.subplots(2, 1, figsize=(11, 5.5), sharex=True)
    ax1.plot(t_ppg, ppg, lw=1.3, label="PPG BVP tho (64 Hz)")
    ax1.set_title(f"PPG-DaLiA {d.fix.subj_name} ({activity}) — HR tham chieu = {hr:.1f} BPM")
    ax1.set_ylabel("PPG")
    ax1.legend(); ax1.grid(alpha=0.3)

    ax2.plot(t_acc, acc, lw=1.2, color="darkorange", label="Gia toc ACC (32 Hz)")
    ax2.set_xlabel("Thoi gian (s)"); ax2.set_ylabel("ACC (mg)")
    ax2.legend(); ax2.grid(alpha=0.3)
    plt.tight_layout()
    plt.show()

def show_beats(split="ds2", idx=10, data_dir="D:/Datasets/BioAISoC"):
    """Ve nua sau Giai doan 1: 4 lop nhip N/S/V/F da cat 360 mau INT8 + 4 dac trung RR."""
    d = np.load(f"{data_dir}/mitbih_ds1_ds2_int8.npz")
    z_q = d[f"{split}_z_q"]
    rr_q = d[f"{split}_rr_q"]
    y = d[f"{split}_y"]
    rec = d[f"{split}_rec"]

    names = ["N (Binh thuong)", "S (Ngoai tam thu nhi)", "V (Ngoai tam thu that)", "F (Nhip hon hop)"]
    colors = ["#1f77b4", "#ff7f0e", "#d62728", "#9467bd"]

    print(f"=== Phan bo lop {split.upper()} (tong {len(y):,} nhip) ===")
    for c, nm in enumerate(names):
        cnt = int((y == c).sum())
        print(f"  {nm:26s}: {cnt:6,d} ({100.0 * cnt / len(y):5.2f}%)")

    fig, axes = plt.subplots(2, 2, figsize=(12, 6.2), sharex=True, sharey=True)
    x = np.arange(360)
    for c, ax in enumerate(axes.ravel()):
        locs = np.where(y == c)[0]
        k = locs[min(idx, len(locs) - 1)]
        beat = z_q[k]
        rr = rr_q[k].tolist()
        ax.plot(x, beat, lw=1.4, color=colors[c])
        ax.axhline(0, color="gray", ls="--", lw=0.8)
        ax.axvline(180, color="green", ls=":", lw=1.0, label="Tam dinh R (180)")
        ax.set_ylim(-132, 132)
        ax.set_title(f"{names[c]} | rec {rec[k]} | RR={rr}", fontsize=10)
        ax.grid(alpha=0.3)
        if c >= 2:
            ax.set_xlabel("Chi so mau trong cua so (0..359)")
        if c % 2 == 0:
            ax.set_ylabel("Z-score INT8 [-127, 127]")
        if c == 0:
            print("16 byte INT8 dau tien (lop N):", beat[:16].tolist())
            ax.legend(loc="upper right", fontsize=8)

    fig.suptitle(f"Nua sau Giai doan 1: Dau vao that cua CNN1D ({split.upper()}, INT8 360 mau + 4 RR)", fontsize=12)
    plt.tight_layout()
    plt.show()

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", choices=["ecg", "ppg", "beats"], default="ecg")
    ap.add_argument("--record", default="100")       # VD: 100, 101, 200, 208
    ap.add_argument("--start", type=float, default=0.0)
    ap.add_argument("--dur", type=float, default=5.0)
    ap.add_argument("--activity", default="sitting") # sitting, walking, stair_climbing, cycling...
    ap.add_argument("--subj", type=int, default=0)   # 0..14 (S1..S15)
    ap.add_argument("--split", choices=["ds1", "ds2"], default="ds2")
    ap.add_argument("--idx", type=int, default=10)   # doi so nay (0, 10, 50, 100...) de xem cac nhip khac
    args = ap.parse_args()

    if args.mode == "ecg":
        show_ecg(args.record, args.start, args.dur)
    elif args.mode == "ppg":
        show_ppg(args.activity, args.subj, args.dur)
    else:
        show_beats(args.split, args.idx)