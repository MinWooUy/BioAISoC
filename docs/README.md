# docs

## Tổng quan dự án
- [`origin.md`](origin.md): nguồn gốc các thư mục nhập từ dự án cũ.

## Tầng mô hình phần mềm (`docs/model/`)
- [`model/README.md`](model/README.md): bản đồ tổng quan `model/`, luồng dữ liệu 2 nhánh, lệnh chạy nhanh và hướng dẫn mở rộng.
- [`model/hw_contract.md`](model/hw_contract.md): đặc tả hợp đồng phần cứng (`hw_contract.h`), toán tử bit-exact, `LayerConfig`/`HwParams`, generator và `c_ref`.
- [`model/perf_model.md`](model/perf_model.md): mô hình chia ô (`tile_planner`), 8 pha timing (`timing_model`), kiểm chứng RTL/board, CLI `run_timing`/`run_perf` và giới hạn hiện tại.
- [`model/table_print.md`](model/table_print.md): hướng dẫn sử dụng thư viện in bảng dùng chung (`model/common/include/table_print.h`).

## Sẽ bổ sung
- `rtl/`: vi kiến trúc CNN1D, memory map, bus/DMA.
- `dse/`: báo cáo Pareto, hiệu chuẩn PPA.
- `soc/`: spec toàn chip, quyết định thiết kế (`decisions`), checklist tapeout.
