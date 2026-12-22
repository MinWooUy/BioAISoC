# ml — huấn luyện và lượng tử hóa mô hình

Hai mô hình CNN1D chạy trên cùng bộ tăng tốc: **ECG** (phân loại nhịp N/S/V/F) và **PPG** (nhịp tim từ PPG và gia tốc).
Mỗi mô hình đi qua cùng các bước, file cùng tên làm cùng một việc:

| Bước | ECG | PPG | Kết quả |
|---|---|---|---|
| Tiền xử lý số nguyên | `ecg/dsp.py` | `ppg/dsp.py` | dùng lại y hệt trên firmware |
| Tạo tập dữ liệu INT8 | `ecg/dataset.py` | `ppg/dataset.py` | `*.npz` trong thư mục dữ liệu |
| Kiểm DSP | `ecg/check_dsp.py` | `ppg/check_dsp.py`, `ppg/dsp_ref.c` | PASS/FAIL |
| Kiến trúc mạng | `ecg/model.py` | `ppg/model.py` | |
| Chỉ số đánh giá | `ecg/metrics.py` | `ppg/metrics.py` | |
| Huấn luyện FP32 | `ecg/train.py` | `ppg/train.py` | checkpoint `.pt`, `results.json` |
| Lượng tử hóa INT8 | `ecg/quantize.py` | `ppg/quantize.py` | tham số nguyên `.npz`, `results.json` |
| Xuất cho C, host, RTL | `ecg/export.py` | `ppg/export.py` | `export/<tên>/weights.h`, `golden/` |

Phần chung nằm trong `common/`:

- `paths.py`: mọi đường dẫn dữ liệu. Không viết đường dẫn máy cá nhân ở nơi khác.
- `int_dsp.py`: bộ lọc biquad Q20 và z-score INT8.
- `hw_ops.py`: phép làm tròn, dịch bit, chọn thang lũy thừa 2, khớp `model/c_ref/include/hw_contract.h`.
- `cnn.py`: bốn khối conv, bản Shift-Only, chọn thang đầu ra, mô phỏng số nguyên cả mạng.
- `export_c.py`: ghi `weights.h` và golden. `train_utils.py`: hàm nhỏ khi huấn luyện.

## Chuẩn bị

Python 3.11, PyTorch 2.4 (GPU đời cũ dùng bản `cu118`), numpy, scipy, scikit-learn, wfdb. Bản PPG kiểm DSP cần thêm `gcc`.

Dữ liệu đặt ngoài repo, trỏ bằng biến môi trường (không đặt thì dùng `ml/data/`, đã gitignore):

```powershell
$env:BIOAISOC_DATA = "<thư mục dữ liệu>"
```

```git bash
source /d/venvs/bioaisoc_ml/Scripts/activate
export BIOAISOC_DATA="D:/Datasets/BioAISoC"
export PATH="/c/msys64/ucrt64/bin:$PATH" # Cần cho gcc khi chạy ml.ppg.check_dsp
```

| Thư mục con | Nguồn |
|---|---|
| `mitbih/` | PhysioNet, MIT-BIH Arrhythmia Database (`mitdb`) |
| `nstdb/` | PhysioNet, MIT-BIH Noise Stress Test Database (`nstdb`) |
| `svdb/` | PhysioNet, MIT-BIH Supraventricular Arrhythmia Database (`dataset.py svdb` tự tải nếu thiếu) |
| `ppg_dalia_zenodo/` | Zenodo, doi:10.5281/zenodo.12793711, tám file `ppg_dalia_*_data.mat` |

## Chạy

Mọi lệnh chạy ở gốc repo. Xem tham số bằng `-h`. Mặc định là cấu hình của bản đã phát hành, và ghi vào thư mục
checkpoint riêng nên không đè lên bản đó.

```powershell
# ECG
python -m ml.ecg.dataset mitbih
python -m ml.ecg.dataset svdb
python -m ml.ecg.check_dsp
python -m ml.ecg.train                       # W1, rồi W2 chưng cất từ W1
python -m ml.ecg.quantize                    # PTQ; thêm --qat-epochs 3 để tinh chỉnh
python -m ml.ecg.export                      # ml/export/ecg_v1

# PPG
python -m ml.ppg.dataset
python -m ml.ppg.check_dsp
python -m ml.ppg.train                       # 15 lượt LOSO
python -m ml.ppg.quantize --qat-epochs 4     # PTQ rồi QAT cả 15 lượt
python -m ml.ppg.export                      # ml/export/ppg_v0, từ lượt để riêng người S07
```

Với mô hình PPG mới, nên thêm `--select last`: mỗi lượt LOSO chỉ có một người làm validation, nên chọn epoch theo
sai số validation rất nhiễu.

Mô hình có dilation (`ppg_v1`, MAE thấp hơn `ppg_v0`):

```powershell
python -m ml.ppg.train --select last --dilations 1 2 4 8 --out-dir <FP32>
python -m ml.ppg.quantize --ckpt-dir <FP32> --out-dir <INT8>
python -m ml.ppg.export --params <INT8>/ppg_v0_ptq_S07.npz --name ppg_v1 --tag ppg_v1_dil1248
```

`ppg_v1` đã khớp từng bit trên Python, C và RTL mô phỏng. Nó **cần bitstream có dilation** (bit 6 của `INFO.features`);
với bitstream cũ, host dừng và báo rõ.

`quantize.py` luôn so mô phỏng số nguyên với PyTorch trên toàn bộ tập kiểm thử và in số phần tử lệch (phải bằng 0).
Sau khi xuất, kiểm tiếp trên C, host và RTL:

```powershell
python model/scripts/gen_c_model.py --model ppg --export ml/export/ppg_v1
python host/ecg_layer_host.py --model ppg --export ml/export/ppg_v1 --all --sim
```

## export/

`weights.h` (trọng số) và `golden/*.bin` + `manifest.json` (vector từng layer). Không commit, sinh lại được bằng `export.py`.

- `ecg_seminar/`: W1 của nhóm môn học, đã khớp trên board; lấy bằng `scripts/fetch_seminar_export.sh`.
- `ecg_v1/`, `ppg_v0/`, `ppg_v1/` (có dilation): mô hình tự huấn luyện trong thư mục này.
