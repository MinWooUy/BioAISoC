# Nguồn gốc mã nguồn

Repo dựng ngày 2026-12-01 từ dự án môn học Điện tử y sinh (`Serminal---Biodimedical-Electronics`,
nhánh `main`, commit `771f101`) và `DESLAB/AISoC`.

| Trong repo | Nguồn | Lịch sử commit |
|---|---|---|
| `rtl/accel/cnn1d/` | `rtl/cnn1d/` | Giữ (36 commit) |
| `host/` | `host/` | Giữ (13 commit) |
| `scripts/rtl/` | `scripts/rtl/` | Giữ (2 commit) |
| `scripts/tile_timing_report.py` | cùng tên | Không |
| `model/` | `model/` (`eval_sc/` đổi thành `perf/`) | Không |
| `rtl/cpu/rv32i_5st/` | `AISoC/CPU_RISCV_32/CPU core/` | Không |

Phần giữ lịch sử vẫn ghi tên tác giả gốc, gồm các thành viên khác của nhóm.

## Còn phụ thuộc repo cũ

- `host/board_classifier.py`, `host/ecg_layer_host_pc.py` cần package `python.link` của nhóm, không có trong repo này.
  `host/ecg_host.py`, `host/ecg_layer_host.py` chạy độc lập.
- `ml/export/ecg_seminar/` là mô hình W1 của nhóm môn học, không commit. Lấy về bằng
  `SEMINAR_ROOT=<repo seminar> bash scripts/fetch_seminar_export.sh`.
- Một số chú thích trong `rtl/accel/cnn1d/` còn nhắc đường dẫn và tài liệu của repo cũ.
