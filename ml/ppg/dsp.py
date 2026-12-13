"""Tiền xử lý PPG và gia tốc (ACC) bằng số nguyên, khớp từng bit với ml/ppg/dsp_ref.c.

Chuỗi xử lý một phiên đo: BVP 64 Hz -> 32 Hz -> lọc 0.5-4 Hz; độ lớn ACC 32 Hz -> lọc thông cao 0.5 Hz;
lấy thêm sai phân bậc 1 của hai kênh; cắt cửa sổ 8 s, bước 2 s; z-score INT8 từng kênh.
"""
import numpy as np

from ml.common.int_dsp import FILTER_GUARD_BITS, filter_sos_q20, zscore_int8

FS = 32
WIN_LEN = 256             # 8 s; lũy thừa của 2 nên chia trung bình chỉ là dịch bit
STRIDE = 64               # 2 s, cùng nhịp với nhãn nhịp tim của PPG-DaLiA
N_CHANNELS = 4            # PPG, sai phân PPG, ACC, sai phân ACC
INPUT_EXP = 5             # thang đầu vào 2^5
BVP_SCALE = 16            # BVP gốc là số thực: đổi sang Q4
ACC_PER_G = 1000.0        # độ lớn ACC của bộ dữ liệu tính bằng mg

PPG_BP_SOS = (
    (82155, 164309, 82155, 1048576, -1129550, 454282),
    (1048576, -2097152, 1048576, 1048576, -1958424, 921319),
)
ACC_HP_SOS = (
    (978250, -1956501, 978250, 1048576, -1951779, 912646),
)

SQA_GOOD, SQA_MODERATE, SQA_POOR = 2, 1, 0


def decimate_bvp(bvp_64hz: np.ndarray) -> np.ndarray:
    """BVP 64 Hz (số thực) -> Q4, trung bình từng cặp mẫu -> 32 Hz."""
    n_pairs = len(bvp_64hz) // 2
    q4 = np.floor(bvp_64hz[:2 * n_pairs].astype(np.float64) * BVP_SCALE + 0.5).astype(np.int64)
    return ((q4[0::2] + q4[1::2] + 1) >> 1).astype(np.int32)


def first_difference(x: np.ndarray) -> np.ndarray:
    """d[0] = 0, d[n] = x[n] - x[n-1]."""
    return np.diff(x, prepend=x[:1]).astype(np.int32)


def filter_channels(bvp_32hz: np.ndarray, acc_32hz: np.ndarray) -> np.ndarray:
    """Bốn kênh sau lọc [4, N] int32, theo đúng thứ tự đầu vào của mạng."""
    ppg = filter_sos_q20(bvp_32hz, PPG_BP_SOS)
    acc = filter_sos_q20(acc_32hz, ACC_HP_SOS)
    return np.stack([ppg, first_difference(ppg), acc, first_difference(acc)])


def quantize_window(channels: np.ndarray) -> np.ndarray:
    """Một cửa sổ [4, 256] -> INT8, mỗi kênh chuẩn hóa riêng."""
    return np.stack([zscore_int8(channel, INPUT_EXP) for channel in channels])


def signal_quality(ppg_window: np.ndarray, acc_window: np.ndarray) -> tuple:
    """(độ lệch skewness, RMS gia tốc theo g, độ lệch chuẩn PPG, bậc chất lượng 0-2).

    Tốt: gần như đứng yên và dạng sóng bình thường. Kém: chuyển động mạnh, mất tiếp xúc hoặc có gai lớn.
    """
    ppg = ppg_window.astype(np.float64) / float(BVP_SCALE << FILTER_GUARD_BITS)
    centered = ppg - float(np.mean(ppg))
    std = float(np.std(centered))
    skewness = 0.0 if std < 1e-6 else float(np.mean((centered / std) ** 3))
    acc_g = acc_window.astype(np.float64) / float((1 << FILTER_GUARD_BITS) * ACC_PER_G)
    acc_rms = float(np.sqrt(np.mean(acc_g * acc_g)))

    if std < 1.0 or acc_rms > 0.25 or abs(skewness) > 2.5:
        tier = SQA_POOR
    elif acc_rms <= 0.08 and abs(skewness) <= 1.2:
        tier = SQA_GOOD
    else:
        tier = SQA_MODERATE
    return skewness, acc_rms, std, tier
