# `docs/rtl/` — Tài liệu Vi kiến trúc & Luồng Phần cứng RTL

Thư mục này chứa tài liệu mô tả chi tiết luồng hoạt động từ phần mềm xuống RTL của bộ tăng tốc CNN1D và hệ thống SoC trong **BioAISoC**.

## Tài liệu hiện có
- [`BioAISoC_Luong_Chay_Layer_FC.pdf`](BioAISoC_Luong_Chay_Layer_FC.pdf) *(v2.1, 14 trang, 10 sơ đồ TikZ)* — Dẫn dắt từ bối cảnh bài toán ECG (sóng ECG + khoảng RR, GAP, tái sử dụng mảng PE 1D-CNN, bản đồ cờ 4 bit `i_flags` với 3 bài toán phần cứng) đến phân tích chi tiết luồng chạy `FC1` (`F_ROW_COMBINE | F_GAP_IN`) và `FC2` (`F_OUT_INT32 | F_ARGMAX`) xuyên suốt 5 tầng (`model_graph.h` / `gen_c_model.py` / `ops_ref.c` → `ecg_layer_host.py` → `layer_cmd_controller.v` → `conv1d_layer_top.v` → `tb_fc_layers.v` & `model/perf`), kèm truy vết số liệu thực tế Beat 0, dòng thời gian đảo bank Ping-Pong SRAM, 2 sơ đồ FSM toàn khổ giấy và hướng khép sai số timing FC cho mốc M1.

## Biên dịch lại PDF

```powershell
powershell -ExecutionPolicy Bypass -File docs/rtl/src/build_fc.ps1
```
