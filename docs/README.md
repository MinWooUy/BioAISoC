# docs

## Tổng quan dự án
- [`origin.md`](origin.md): nguồn gốc các thư mục nhập từ dự án cũ.
- [`rules/README.md`](rules/README.md): sổ tay quy trình & bài học dự án ([PDF](rules/BioAISoC_Quy_Trinh_va_Bai_Hoc_Du_An.pdf)) và bài giảng CNN/1D-CNN cơ bản ([PDF](rules/BioAISoC_Bai_Giang_CNN1D_Co_Ban.pdf)).

## Tầng mô hình phần mềm (`docs/model/`)
- [`model/README.md`](model/README.md): bản đồ tổng quan `model/`, luồng dữ liệu 2 nhánh, lệnh chạy nhanh và hướng dẫn mở rộng.
- [`model/hw_contract.md`](model/hw_contract.md): đặc tả hợp đồng phần cứng (`hw_contract.h`), toán tử bit-exact, `LayerConfig`/`HwParams`, generator và `c_ref`.
- [`model/perf_model.md`](model/perf_model.md): mô hình chia ô (`tile_planner`), timing theo pha (`timing_model`), kiểm chứng RTL/board, CLI `run_timing`/`run_perf` và giới hạn hiện tại.
- [`model/table_print.md`](model/table_print.md): hướng dẫn sử dụng thư viện in bảng dùng chung (`model/common/include/table_print.h`).

## Tầng Vi kiến trúc & RTL (`docs/rtl/`)
- [`rtl/README.md`](rtl/README.md): tài liệu luồng phần mềm -- phần cứng RTL.
- [`rtl/BioAISoC_Luong_Chay_Layer_FC.pdf`](rtl/BioAISoC_Luong_Chay_Layer_FC.pdf): luồng chạy chi tiết `FC1` (`row_combine | gap_in`) & `FC2` (`out_int32 | argmax`) từ Python/C tới `conv1d_layer_top.v` (kèm code trích dẫn, 5 sơ đồ và phân tích tách pha M1).

## Sẽ bổ sung
- `rtl/`: memory map tổng thể, SRAM 32-bit, feeder streaming, bus/DMA.
- `dse/`: báo cáo Pareto, hiệu chuẩn PPA.
- `soc/`: spec toàn chip, quyết định thiết kế (`decisions`), checklist tapeout.
