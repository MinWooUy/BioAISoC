# Nguồn gốc mã nguồn

Repo được dựng ngày 01/12/2026 từ dự án môn học Điện tử y sinh
(`Serminal---Biodimedical-Electronics`, nhánh `main`, commit `771f101`) và `DESLAB/AISoC`.

| Đích trong repo | Nguồn | Cách nhập | Lịch sử |
|---|---|---|---|
| `rtl/accel/cnn1d/` | `rtl/cnn1d/` | `git subtree split` + `subtree add` | Giữ (36 commit) |
| `host/` | `host/` | `git subtree split` + `subtree add` | Giữ (13 commit) |
| `scripts/rtl/` | `scripts/rtl/` | `git subtree split` + `subtree add` | Giữ (2 commit) |
| `scripts/tile_timing_report.py` | `scripts/tile_timing_report.py` | Chép | Không (1 file) |
| `model/` (`eval_sc/` đổi thành `perf/`) | `model/` | Chép | Không: `model/` bị gitignore ở repo cũ |
| `rtl/cpu/rv32i_5st/` | `DESLAB/AISoC/CPU_RISCV_32/CPU core/` | Chép | Không: repo gốc chưa có commit |

Lịch sử nhập vào vẫn giữ tên tác giả gốc (gồm commit của các thành viên khác trong `rtl/cnn1d`, `host`).

## Phụ thuộc còn treo vào repo cũ

- `host/board_classifier.py`, `host/ecg_layer_host_pc.py` import `python.link.*` (package của nhóm, không mang sang).
  `host/ecg_host.py`, `host/ecg_layer_host.py` chạy độc lập.
- `model/c_ref/src/main.c` đọc vector golden và `model/scripts/gen_c_model.py` đọc `weights.h` trong
  `ml/export/ecg_seminar/` (mặc định; không commit). Đây là bộ W1 của nhóm môn học, sinh bằng `scripts/export_c.py`
  của repo seminar (model `2026-10-15_581b4c74_final_A5_svdb_n25_lite_e3`, khớp bit trên board).
  Lấy về bằng `SEMINAR_ROOT=<repo seminar> bash scripts/fetch_seminar_export.sh` (kiểm SHA-256 theo manifest).
  Khi có model tự train: xuất cùng định dạng (`weights.h`, `golden/*.bin`, `golden/manifest.json`) vào
  `ml/export/<tên>/`, rồi chạy `gen_c_model.py --export ml/export/<tên>` và `sim_ecg.exe ml/export/<tên>/golden`.
- `host/ecg_host.py`, `host/ecg_layer_host*.py` vẫn tìm `export/` dưới `--root` (chưa đổi).
- `model/ecg/generated/` là trọng số model của nhóm môn học, chỉ dùng làm tham chiếu ban đầu.
- Một số README/script trong `rtl/accel/cnn1d/` còn nhắc đường dẫn `rtl/cnn1d/...` của repo cũ.
