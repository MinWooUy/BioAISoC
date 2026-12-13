"""Tiền xử lý ECG bằng số nguyên, khớp từng bit với hằng số trong ml/export/<ecg>/weights.h.

Chuỗi xử lý một bản ghi: lọc 0.5-40 Hz -> dời đỉnh R về cực đại |tín hiệu đã lọc| -> cắt 360 mẫu quanh đỉnh
-> z-score INT8 -> 4 đặc trưng khoảng RR INT8.
"""
import numpy as np

from ml.common.int_dsp import clip_i8, filter_sos_q20, round_div, zscore_int8

FS = 360
BANDPASS_SOS = (
    (82588, 165177, 82588, 1048576, -1118928, 402899),
    (1048576, -2097152, 1048576, 1048576, -2084217, 1035722),
)
FILTER_DELAY = 2          # độ trễ bộ lọc, tính bằng mẫu
REALIGN_HALF = 18         # tìm đỉnh R trong +-18 mẫu
WIN_HALF = 180
WIN_LEN = 2 * WIN_HALF    # 1 giây
INPUT_EXP = 4             # thang đầu vào 2^4

RR_CLIP_LO = 72           # 0.2 s
RR_CLIP_HI = 1080         # 3.0 s
RR_AVG_N = 8
RR_EXP = (6, 6, 6, 5)     # thang của rr_prev, rr_next, rr_avg8, rr_prev/rr_avg8


def filter_bandpass(adc: np.ndarray, adc_zero: int) -> np.ndarray:
    return filter_sos_q20(adc.astype(np.int64) - int(adc_zero), BANDPASS_SOS)


def rr_features(rr_prev: int, rr_next: int, rr_sum: int, rr_count: int) -> np.ndarray:
    """Bốn đặc trưng RR INT8; rr_sum là tổng của rr_count khoảng RR gần nhất."""
    features = (
        round_div(rr_prev << RR_EXP[0], FS),
        round_div(rr_next << RR_EXP[1], FS),
        round_div(rr_sum << RR_EXP[2], FS * rr_count),
        round_div((rr_prev * rr_count) << RR_EXP[3], rr_sum),
    )
    return np.array([clip_i8(v) for v in features], dtype=np.int8)


def refine_r_peaks(filtered: np.ndarray, r_peaks: np.ndarray) -> np.ndarray:
    """Dời từng đỉnh R tới vị trí |tín hiệu đã lọc| lớn nhất trong cửa sổ +-REALIGN_HALF."""
    magnitude = np.abs(filtered.astype(np.int64))
    refined = np.empty_like(r_peaks, dtype=np.int32)
    for i, r in enumerate(r_peaks):
        center = int(r) + FILTER_DELAY
        low = max(0, center - REALIGN_HALF)
        high = min(len(filtered), center + REALIGN_HALF + 1)
        if high <= low:
            refined[i] = int(r)
        else:
            refined[i] = low + int(np.argmax(magnitude[low:high])) - FILTER_DELAY
    return refined


def extract_beats(adc: np.ndarray, r_peaks: np.ndarray, labels: np.ndarray, adc_zero: int) -> tuple:
    """Cắt mọi nhịp của một bản ghi -> (z_q [N, 360], rr_q [N, 4], nhãn, vị trí đỉnh R).

    Bỏ nhịp đầu và nhịp cuối (thiếu RR), nhịp sát mép, và nhịp có nhãn âm (lớp Q). Nhịp lớp Q vẫn
    được tính vào chuỗi RR để khoảng RR của các nhịp bên cạnh đúng.
    """
    filtered = filter_bandpass(adc, adc_zero)
    r_pos = refine_r_peaks(filtered, r_peaks)
    z_list, rr_list, label_list, pos_list = [], [], [], []
    recent_rr = []

    for i in range(1, len(r_pos) - 1):
        r = int(r_pos[i])
        rr_prev = int(np.clip(r - int(r_pos[i - 1]), RR_CLIP_LO, RR_CLIP_HI))
        rr_next = int(np.clip(int(r_pos[i + 1]) - r, RR_CLIP_LO, RR_CLIP_HI))
        recent_rr = (recent_rr + [rr_prev])[-RR_AVG_N:]

        start = r + FILTER_DELAY - WIN_HALF
        if labels[i] < 0 or start < 0 or start + WIN_LEN > len(filtered):
            continue
        z_list.append(zscore_int8(filtered[start:start + WIN_LEN], INPUT_EXP))
        rr_list.append(rr_features(rr_prev, rr_next, sum(recent_rr), len(recent_rr)))
        label_list.append(int(labels[i]))
        pos_list.append(r)

    return (
        np.array(z_list, dtype=np.int8).reshape(-1, WIN_LEN),
        np.array(rr_list, dtype=np.int8).reshape(-1, 4),
        np.array(label_list, dtype=np.int8),
        np.array(pos_list, dtype=np.int32),
    )
