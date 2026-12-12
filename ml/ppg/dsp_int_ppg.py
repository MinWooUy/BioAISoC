"""Integer-only PPG + 3-axis ACC DSP & SQA pipeline for BioAISoC (RISC-V bit-exact).

Mirrors the exact DF1 Q20 arithmetic of ml/ecg/dsp_int.py so a single shared integer
biquad kernel on the RISC-V MCU can preprocess both ECG (360 Hz) and PPG/ACC (32 Hz):
  - BVP (64 Hz -> 32 Hz): scale by 2^4 (Q4), 2-tap integer average decimation.
  - PPG band-pass (0.5-4.0 Hz @ 32 Hz): 4th-order Butterworth (2 DF1 Q20 biquads).
  - ACC high-pass (0.5 Hz @ 32 Hz): 2nd-order Butterworth (1 DF1 Q20 biquad, removes 1g DC).
  - Windowing: 8.0 s (L = 256 samples = 2^8) with 2.0 s stride (64 samples, 75% overlap).
  - Per-channel integer Z-score: PPG_INPUT_EXP = 5 (scale 2^-5, range [-4.0, +3.96875] SD),
    exact integer mean (>> 8), variance (>> 8), math.isqrt + EPS_Q = 1, symmetric [-127, 127].
  - Lightweight SQA: Skewness SQI (SSQI), dynamic ACC RMS (g), PPG std -> 3 quality tiers.
"""
from __future__ import annotations

import math
from typing import Dict, Tuple

import numpy as np

# ---- Exact integer DSP constants (for C header / RISC-V firmware export) ----
FS_BVP_RAW = 64
FS_PPG = 32
WIN_LEN = 256               # 8.0 s @ 32 Hz (exact power of 2 -> >> 8 on RISC-V)
STRIDE = 64                 # 2.0 s @ 32 Hz (matches PPG-DaLiA 0.5 Hz HR labels)
BVP_PRE_SCALE = 16          # Q4 fixed-point pre-scale for raw float BVP
ACC_LSB_PER_G = 64.0        # Empatica E4 native 3-axis ACC resolution = 1/64 g
ACC_MG_PER_G = 1000.0       # Zenodo 12793711 ACC resultant magnitude resolution = 1 mg

FILTER_FRAC_BITS = 20
FILTER_GUARD_BITS = 12
PPG_INPUT_EXP = 5           # scale 2^5 -> [-127, 127] covers [-3.97, +3.97] sigma
EPS_Q = 1

# 4th-order Butterworth Band-Pass 0.5-4.0 Hz @ 32 Hz (2 SOS sections, Q20)
PPG_BP_SOS_Q20 = (
    (82155, 164309, 82155, 1048576, -1129550, 454282),
    (1048576, -2097152, 1048576, 1048576, -1958424, 921319),
)

# 2nd-order Butterworth High-Pass 0.5 Hz @ 32 Hz (1 SOS section, Q20)
ACC_HP_SOS_Q20 = (
    (978250, -1956501, 978250, 1048576, -1951779, 912646),
)

ACTIVITY_NAMES: Dict[int, str] = {
    0: "Transient",
    1: "Sitting",
    2: "Stairs",
    3: "Soccer",
    4: "Cycling",
    5: "Driving",
    6: "Lunch",
    7: "Walking",
    8: "Working",
}


def round_div(a: int, b: int) -> int:
    """Round Half Up integer division for b > 0: floor((2a + b) / (2b))."""
    return (2 * a + b) // (2 * b)


def decimate_bvp_64_to_32_int(bvp_64hz: np.ndarray) -> np.ndarray:
    """Convert raw Empatica BVP (64 Hz) to Q4 int32 and decimate 2:1 to 32 Hz."""
    n32 = int(bvp_64hz.shape[0]) // 2
    bvp_q4 = np.floor(bvp_64hz[: 2 * n32].astype(np.float64) * BVP_PRE_SCALE + 0.5).astype(np.int64)
    # 2-tap integer boxcar average with Round Half Up: (x[2n] + x[2n+1] + 1) >> 1
    dec = (bvp_q4[0::2] + bvp_q4[1::2] + 1) >> 1
    return dec.astype(np.int32)


def filter_sos_df1_int(x_i32: np.ndarray, sos_q20: Tuple[Tuple[int, ...], ...]) -> np.ndarray:
    """Apply cascaded DF1 Q20 biquads with 12-bit guard (identical to ECG dsp_int.py).

    Returns int32 scaled by 2^FILTER_GUARD_BITS (zero initial state).
    """
    n = int(x_i32.shape[0])
    cur = (x_i32.astype(np.int64) << FILTER_GUARD_BITS).tolist()
    half = 1 << (FILTER_FRAC_BITS - 1)

    for b0, b1, b2, _a0, a1, a2 in sos_q20:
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


def filter_ppg_32hz_int(bvp_32hz_i32: np.ndarray) -> np.ndarray:
    """Band-pass filter 32 Hz BVP (0.5-4.0 Hz, 4th-order Butterworth, Q20 DF1)."""
    return filter_sos_df1_int(bvp_32hz_i32, PPG_BP_SOS_Q20)


def filter_acc_32hz_int(acc_32hz_i32: np.ndarray) -> np.ndarray:
    """High-pass filter 3-axis ACC (0.5 Hz, 2nd-order Butterworth, Q20 DF1).

    Input/Output shape: (N, 3) int32 (output scaled by 2^FILTER_GUARD_BITS).
    """
    out = np.empty_like(acc_32hz_i32, dtype=np.int32)
    for axis in range(3):
        out[:, axis] = filter_sos_df1_int(acc_32hz_i32[:, axis], ACC_HP_SOS_Q20)
    return out


def zscore_quant_256_int8(window_i32: np.ndarray) -> Tuple[np.ndarray, int]:
    """Hardware-exact integer Z-score on L=256 window -> INT8 (PPG_INPUT_EXP = 5).

    Uses pure bit-shifts for mean/var (>> 8) and math.isqrt + EPS_Q = 1.
    Returns (z_q_int8[256], std_int).
    """
    w = window_i32.astype(np.int64)
    assert w.shape[0] == WIN_LEN
    mu = (int(w.sum()) + 128) >> 8
    diff = w - mu
    var = int((diff * diff).sum()) >> 8
    std_raw = math.isqrt(var)
    std = std_raw + EPS_Q
    num = diff << PPG_INPUT_EXP
    zq = (2 * num + std) // (2 * std)
    return np.clip(zq, -127, 127).astype(np.int8), std_raw


def diff1_int32(x_i32: np.ndarray) -> np.ndarray:
    """1st-order backward integer temporal difference: d[0]=0, d[n]=x[n]-x[n-1]."""
    out = np.empty_like(x_i32, dtype=np.int32)
    out[0] = 0
    out[1:] = x_i32[1:] - x_i32[:-1]
    return out


def compute_window_sqa_mag(
    ppg_win_i32: np.ndarray,
    acc_mag_win_i32: np.ndarray,
    acc_scale_per_g: float = ACC_MG_PER_G,
) -> Tuple[float, float, float, int]:
    """Compute lightweight SQA metrics for 1D dynamic ACC magnitude (Zenodo mg units).

    Returns (ssqi, acc_rms_g, ppg_std_bvp, sqa_tier) where:
      - sqa_tier = 2 (Good):     low motion (<= 0.08 g) & clean pulsatile skew (|ssqi| <= 1.2)
      - sqa_tier = 1 (Moderate): moderate motion (0.08..0.25 g) -> ACC-assisted CNN regime
      - sqa_tier = 0 (Poor):     severe motion (> 0.25 g) OR flatline (std < 1.0) OR extreme skew (> 2.5)
    """
    p = ppg_win_i32.astype(np.float64) / float(BVP_PRE_SCALE << FILTER_GUARD_BITS)
    p_c = p - float(np.mean(p))
    p_std = float(np.std(p_c))
    ssqi = 0.0 if p_std < 1e-6 else float(np.mean((p_c / p_std) ** 3))

    a_g = acc_mag_win_i32.astype(np.float64) / float((1 << FILTER_GUARD_BITS) * acc_scale_per_g)
    acc_rms_g = float(np.sqrt(np.mean(a_g * a_g)))

    if p_std < 1.0 or acc_rms_g > 0.25 or abs(ssqi) > 2.5:
        tier = 0
    elif acc_rms_g <= 0.08 and abs(ssqi) <= 1.2:
        tier = 2
    else:
        tier = 1
    return ssqi, acc_rms_g, p_std, tier


def compute_window_sqa(
    ppg_win_i32: np.ndarray,
    acc_win_i32: np.ndarray,
) -> Tuple[float, float, float, int]:
    """Compute lightweight Signal Quality Assessment metrics for one 8s (256-sample) window.

    Metrics:
      - ssqi      : Skewness SQI of filtered PPG (Chen et al., 2024).
      - acc_rms_g : 3-axis dynamic acceleration RMS magnitude in physical g.
      - ppg_std   : Filtered PPG amplitude std in native BVP units (detects flatline/detach).
      - sqa_tier  : 2=Good (low motion & valid pulsatile PPG),
                    1=Moderate (moderate motion, ACC-assisted CNN needed),
                    0=Poor (severe motion > 0.30 g OR flatline/extreme skew artifact).
    """
    p = ppg_win_i32.astype(np.float64) / float(BVP_PRE_SCALE << FILTER_GUARD_BITS)
    p_mu = float(np.mean(p))
    p_c = p - p_mu
    p_std = float(np.std(p_c))
    if p_std < 1e-6:
        ssqi = 0.0
    else:
        ssqi = float(np.mean((p_c / p_std) ** 3))

    # Convert Q12-guarded filtered ACC (in 1/64 g) back to physical g
    a_g = acc_win_i32.astype(np.float64) / float((1 << FILTER_GUARD_BITS) * ACC_LSB_PER_G)
    acc_rms_g = float(np.sqrt(np.mean(np.sum(a_g * a_g, axis=1))))

    # 3-tier wearable SQA rule
    if p_std < 1.0 or acc_rms_g > 0.30 or abs(ssqi) > 2.5:
        tier = 0  # Poor (severe motion / contact loss / spike artifact)
    elif acc_rms_g <= 0.10 and abs(ssqi) <= 1.2:
        tier = 2  # Good (clean stationary/low-motion pulsatile PPG)
    else:
        tier = 1  # Moderate (walking/everyday motion -> ACC-compensated CNN)

    return ssqi, acc_rms_g, p_std, tier


def self_test() -> None:
    """Validate Q20 DF1 integer filters against scipy.signal.sosfilt (float64)."""
    from scipy import signal

    t = np.arange(2048) / float(FS_PPG)
    x_ppg = 120.0 * np.sin(2 * np.pi * 1.3 * t) + 200.0 * np.sin(2 * np.pi * 0.05 * t) + 40.0 * np.sin(2 * np.pi * 9.0 * t) + 300.0
    x_ppg_i32 = np.floor(x_ppg * BVP_PRE_SCALE + 0.5).astype(np.int32)
    y_int = filter_ppg_32hz_int(x_ppg_i32).astype(np.float64) / float(1 << FILTER_GUARD_BITS)
    sos_f = signal.butter(2, [0.5, 4.0], btype="bandpass", fs=float(FS_PPG), output="sos")
    y_f64 = signal.sosfilt(sos_f, x_ppg_i32.astype(np.float64))
    rel_ppg = np.max(np.abs(y_int[128:] - y_f64[128:])) / np.max(np.abs(y_f64[128:])) * 100.0

    x_acc = 64.0 + 18.0 * np.sin(2 * np.pi * 2.1 * t)  # 1g static DC + 0.28g dynamic motion
    x_acc_i32 = np.floor(x_acc + 0.5).astype(np.int32)
    ya_int = filter_sos_df1_int(x_acc_i32, ACC_HP_SOS_Q20).astype(np.float64) / float(1 << FILTER_GUARD_BITS)
    sosa_f = signal.butter(2, 0.5, btype="highpass", fs=float(FS_PPG), output="sos")
    ya_f64 = signal.sosfilt(sosa_f, x_acc_i32.astype(np.float64))
    rel_acc = np.max(np.abs(ya_int[128:] - ya_f64[128:])) / np.max(np.abs(ya_f64[128:])) * 100.0

    print(f"[Self-Test] PPG BP Q20 DF1 vs float64 rel_err = {rel_ppg:.5f}% (PASS={rel_ppg < 0.1})")
    print(f"[Self-Test] ACC HP Q20 DF1 vs float64 rel_err = {rel_acc:.5f}% (PASS={rel_acc < 0.1})")
    assert rel_ppg < 0.1 and rel_acc < 0.1


if __name__ == "__main__":
    self_test()
