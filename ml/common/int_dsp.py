"""DSP số nguyên dùng chung cho ECG và PPG, khớp từng bit với firmware C.

Chỉ dùng phép cộng, nhân, dịch phải và chia nguyên, nên chuyển thẳng được sang RISC-V:
  - Lọc biquad Direct Form I, hệ số Q20, 12 bit bảo vệ, bộ tích lũy 64 bit.
  - Chuẩn hóa z-score bằng căn bậc hai nguyên, đầu ra INT8 đối xứng [-127, 127].
"""
import math

import numpy as np

FILTER_FRAC_BITS = 20
FILTER_GUARD_BITS = 12
EPS_Q = 1            # cộng vào độ lệch chuẩn để không chia cho 0
INT8_MAX = 127


def round_div(a: int, b: int) -> int:
    """Chia làm tròn nửa lên, b > 0: floor((2a + b) / (2b))."""
    return (2 * a + b) // (2 * b)


def clip_i8(value: int) -> int:
    return max(-INT8_MAX, min(INT8_MAX, value))


def filter_sos_q20(x: np.ndarray, sos: tuple) -> np.ndarray:
    """Lọc nối tiếp các biquad (b0, b1, b2, a0, a1, a2) dạng Q20, trạng thái đầu bằng 0.

    Vào: số nguyên. Ra: int32, thang 2^FILTER_GUARD_BITS.
    """
    samples = (x.astype(np.int64) << FILTER_GUARD_BITS).tolist()
    half = 1 << (FILTER_FRAC_BITS - 1)
    for b0, b1, b2, _a0, a1, a2 in sos:
        filtered = []
        x1 = x2 = y1 = y2 = 0
        for x0 in samples:
            acc = b0 * x0 + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            y0 = (acc + half) >> FILTER_FRAC_BITS
            filtered.append(y0)
            x2, x1 = x1, x0
            y2, y1 = y1, y0
        samples = filtered
    return np.array(samples, dtype=np.int32)


def zscore_int8(window: np.ndarray, input_exp: int) -> np.ndarray:
    """Z-score số nguyên của một cửa sổ -> INT8, thang 2^input_exp."""
    w = window.astype(np.int64)
    n = int(w.shape[0])
    diff = w - round_div(int(w.sum()), n)
    variance = int((diff * diff).sum()) // n
    std = math.isqrt(variance) + EPS_Q
    z = (2 * (diff << input_exp) + std) // (2 * std)
    return np.clip(z, -INT8_MAX, INT8_MAX).astype(np.int8)
