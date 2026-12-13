"""Đường dẫn dữ liệu, checkpoint và export dùng chung cho mọi script trong ml/.

Đặt biến môi trường BIOAISOC_DATA trỏ tới thư mục dữ liệu trên máy. Không đặt thì dùng ml/data/.
Không viết cứng đường dẫn máy cá nhân vào code.
"""
import os
from pathlib import Path

REPO_DIR = Path(__file__).resolve().parents[2]
DATA_DIR = Path(os.environ.get("BIOAISOC_DATA", REPO_DIR / "ml" / "data"))
CHECKPOINT_DIR = DATA_DIR / "checkpoints"
EXPORT_DIR = REPO_DIR / "ml" / "export"

# Tập dữ liệu đã tiền xử lý về INT8 (sinh bởi dataset.py của từng nhánh)
MITBIH_NPZ = DATA_DIR / "mitbih_ds1_ds2_int8.npz"
NSTDB_NPZ = DATA_DIR / "nstdb_filt_int32.npz"
SVDB_NPZ = DATA_DIR / "svdb_int8.npz"
PPG_NPZ = DATA_DIR / "ppg_dalia_int8.npz"

# Mô hình đã phát hành. Script huấn luyện ghi vào thư mục khác để không ghi đè các bản này.
ECG_RELEASE_FP32 = CHECKPOINT_DIR / "stage2_ecg_fp32_v4_svdb" / "w1_fp32_ds1.pt"
ECG_RELEASE_INT8 = CHECKPOINT_DIR / "stage3_ecg_qat_w1_v2" / "ptq_int_params.npz"
PPG_RELEASE_FP32_DIR = CHECKPOINT_DIR / "stage5_ppg_fp32_loso_k7553"
PPG_RELEASE_INT8_DIR = CHECKPOINT_DIR / "stage6_ppg_int8_loso"
