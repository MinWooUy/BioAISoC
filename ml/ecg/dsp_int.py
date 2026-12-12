"""Integer-only ECG DSP pipeline matching BioAISoC weights.h bit-for-bit.

Every constant and rounding rule mirrors ml/export/ecg_seminar/weights.h:
  - 0.5-40 Hz band-pass: 2 DF1 biquads, Q20 coefficients, GUARD = 12, int64 acc.
  - R-peak refinement: max |filt| within +/-18 samples (after FILTER_DELAY = 2).
  - Beat window: 360 samples [R + 2 - 180 : R + 2 + 180].
  - Z-score quantisation: integer mean/std (isqrt + EPS_Q=1), scale 2^4, [-127, 127].
  - RR features: 4 features (rr_prev, rr_next, rr_avg8, rr_prev/rr_avg8) with
    RR_EXP = (6, 6, 6, 5), clipped to [72, 1080] samples.
"""
from __future__ import annotations

import math
from typing import Tuple

import numpy as np

# ---- Exact integer DSP constants (synchronized with weights.h) ----
FS = 360
FILTER_FRAC_BITS = 20
FILTER_GUARD_BITS = 12
FILTER_DELAY = 2
FILTER_SOS = (
    (82588, 165177, 82588, 1048576, -1118928, 402899),
    (1048576, -2097152, 1048576, 1048576, -2084217, 1035722),
)

REALIGN_HALF = 18
WIN_HALF = 180
WIN_LEN = 2 * WIN_HALF  # 360 samples = 1.0 s @ 360 Hz
INPUT_EXP = 4           # scale 2^4
EPS_Q = 1

RR_CLIP_LO = 72         # 0.2 s (300 BPM)
RR_CLIP_HI = 1080       # 3.0 s (20 BPM)
RR_AVG_N = 8
RR_EXP = (6, 6, 6, 5)


def rshift_round(acc: int, s: int) -> int:
    """Round Half Up arithmetic right shift: floor((acc + 2^(s-1)) / 2^s)."""
    if s > 0:
        return (acc + (1 << (s - 1))) >> s
    if s == 0:
        return acc
    return acc << (-s)


def round_div(a: int, b: int) -> int:
    """Round Half Up integer division for b > 0: floor((2a + b) / (2b))."""
    return (2 * a + b) // (2 * b)


def clip_i8(v: int) -> int:
    """Symmetric INT8 saturation [-127, 127]."""
    if v > 127:
        return 127
    if v < -127:
        return -127
    return v


def filter_bandpass_int(adc: np.ndarray, adc_zero: int = 1024) -> np.ndarray:
    """Apply 2-stage DF1 Q20 0.5-40 Hz band-pass filter (zero initial state).

    Input:
      adc      : 1D int16/int32 raw ADC counts
      adc_zero : ADC baseline offset (MIT-BIH standard = 1024)
    Output:
      filt     : 1D int32 array scaled by 2^FILTER_GUARD_BITS
    """
    n = int(adc.shape[0])
    x_arr = (adc.astype(np.int64) - int(adc_zero)) << FILTER_GUARD_BITS
    half = 1 << (FILTER_FRAC_BITS - 1)

    cur = x_arr.tolist()
    for b0, b1, b2, _a0, a1, a2 in FILTER_SOS:
        out = [0] * n
        x1 = x2 = y1 = y2 = 0
        for i in range(n):
            x0 = cur[i]
            acc = b0 * x0 + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            y0 = (acc + half) >> FILTER_FRAC_BITS
            out[i] = y0
            x2, x1 = x1, x0
            y2, y1 = y1, y0
        cur = out

    return np.array(cur, dtype=np.int32)


def zscore_quant_int8(window_i32: np.ndarray) -> np.ndarray:
    """Integer z-score matching rec101_93600_beat_z_q.bin bit-for-bit."""
    w = window_i32.astype(np.int64)
    n = int(w.shape[0])
    mu = round_div(int(w.sum()), n)
    diff = w - mu
    var = int((diff * diff).sum()) // n
    std = math.isqrt(var) + EPS_Q
    num = diff << INPUT_EXP
    zq = (2 * num + std) // (2 * std)
    return np.clip(zq, -127, 127).astype(np.int8)


def rr_features_int8(rr_prev: int, rr_next: int, rr_sum: int, rr_cnt: int) -> np.ndarray:
    """Quantise 4 RR features using RR_EXP = (6, 6, 6, 5) bit-for-bit."""
    f0 = clip_i8(round_div(rr_prev << RR_EXP[0], FS))
    f1 = clip_i8(round_div(rr_next << RR_EXP[1], FS))
    f2 = clip_i8(round_div(rr_sum << RR_EXP[2], FS * rr_cnt))
    f3 = clip_i8(round_div((rr_prev * rr_cnt) << RR_EXP[3], rr_sum))
    return np.array([f0, f1, f2, f3], dtype=np.int8)


def refine_r_peaks(filt: np.ndarray, r_peaks: np.ndarray) -> np.ndarray:
    """Refine R-peak indices by max |filt| in [r + delay - 18, r + delay + 18]."""
    n = int(filt.shape[0])
    refined = np.empty_like(r_peaks, dtype=np.int32)
    abs_f = np.abs(filt.astype(np.int64))
    for idx, r in enumerate(r_peaks):
        center = int(r) + FILTER_DELAY
        lo = max(0, center - REALIGN_HALF)
        hi = min(n, center + REALIGN_HALF + 1)
        if hi <= lo:
            refined[idx] = int(r)
        else:
            best = lo + int(np.argmax(abs_f[lo:hi]))
            refined[idx] = best - FILTER_DELAY
    return refined


def extract_beats_from_annotations(
    adc: np.ndarray,
    r_peaks: np.ndarray,
    labels: np.ndarray,
    adc_zero: int = 1024,
    refine: bool = True,
) -> Tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray]:
    """Extract bit-exact (z_q, rr_q, y, r_used) from a full ECG record.

    Only beats with valid window [R + 2 - 180, R + 2 + 180) and valid previous
    & next beat intervals (indices 1 .. M-2) are emitted, keeping a running
    buffer of up to RR_AVG_N = 8 past clipped RR intervals.
    Labels < 0 (e.g. class Q = -1) still contribute to the RR timeline so RR
    intervals remain physiologically continuous, but are excluded from output.
    """
    filt = filter_bandpass_int(adc, adc_zero=adc_zero)
    r_pos = refine_r_peaks(filt, r_peaks) if refine else r_peaks.astype(np.int32)

    n_sig = int(filt.shape[0])
    m = int(r_pos.shape[0])

    z_list = []
    rr_list = []
    y_list = []
    pos_list = []
    past_rr: list[int] = []

    for i in range(1, m - 1):
        rr_prev = int(np.clip(int(r_pos[i]) - int(r_pos[i - 1]), RR_CLIP_LO, RR_CLIP_HI))
        rr_next = int(np.clip(int(r_pos[i + 1]) - int(r_pos[i]), RR_CLIP_LO, RR_CLIP_HI))

        past_rr.append(rr_prev)
        if len(past_rr) > RR_AVG_N:
            past_rr.pop(0)

        lbl = int(labels[i])
        if lbl < 0:
            continue

        start = int(r_pos[i]) + FILTER_DELAY - WIN_HALF
        end = start + WIN_LEN
        if start < 0 or end > n_sig:
            continue

        win = filt[start:end]
        z_q = zscore_quant_int8(win)
        rr_q = rr_features_int8(rr_prev, rr_next, sum(past_rr), len(past_rr))

        z_list.append(z_q)
        rr_list.append(rr_q)
        y_list.append(lbl)
        pos_list.append(int(r_pos[i]))

    if not z_list:
        return (
            np.zeros((0, WIN_LEN), dtype=np.int8),
            np.zeros((0, 4), dtype=np.int8),
            np.zeros((0,), dtype=np.int8),
            np.zeros((0,), dtype=np.int32),
        )

    return (
        np.stack(z_list, axis=0),
        np.stack(rr_list, axis=0),
        np.array(y_list, dtype=np.int8),
        np.array(pos_list, dtype=np.int32),
    )
