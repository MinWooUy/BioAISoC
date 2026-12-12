# Tổng quan thư mục `model/`

Tài liệu này là bản đồ vào nhanh cho toàn bộ tầng mô hình phần mềm trong `BioAISoC/model/`. Mục tiêu là giúp người mới hoặc chính tác giả khi quay lại sau một thời gian có thể hiểu ngay cấu trúc, luồng dữ liệu giữa các file và cách chạy từng công cụ.

---

## 1. Kiến trúc tổng thể & Luồng dữ liệu

Toàn bộ `model/` dùng chung **một hợp đồng phần cứng duy nhất** ([`hw_contract.h`](../../model/c_ref/include/hw_contract.h)) để nuôi song song hai nhánh:

1. **Nhánh 1 — Kiểm chứng chức năng (`c_ref/`)**: chạy inference bit-exact bằng C để đối chiếu với golden vector và RTL/FPGA.
2. **Nhánh 2 — Đánh giá hiệu năng & DSE (`perf/` + `test/`)**: chia ô (tiling) và ước lượng chu kỳ khớp RTL, sau đó quét kích thước mảng PE để khảo sát không gian thiết kế (DSE).

Dữ liệu đầu vào của cả hai nhánh: `model/scripts/gen_c_model.py` đọc `ml/export/ecg_seminar/weights.h` (hoặc `--export <thư mục>`) và sinh `model/ecg/generated/` (`model_graph.h` + `model_weights.h`) theo kiểu dữ liệu của `hw_contract.h`. Nhánh 1 (`c_ref`) dùng cả trọng số; nhánh 2 chỉ đọc các trường kích thước trong `MODEL_LAYERS[]` (`LayerConfig`), trọng số vẫn được include qua `model_graph.h` nhưng không dùng. `model/common/` (`debug.h`, `table_print.*`) dùng chung cho cả hai.

Luồng dữ liệu của nhánh 2:

![Hình 1. Luồng dữ liệu của mô hình hiệu năng](figures/perf_flow.png)

*Hình 1. `LayerConfig`, `HwParams`, `CostTable` → `eval_layer` (lặp cho từng layer) → `eval_model` → `main_eval` / `run_timing`. Chi tiết và 3 hình còn lại: [`perf_model.md`](perf_model.md).*

---

## 2. Bản đồ thư mục & Trách nhiệm từng file

| Đường dẫn | Vai trò chính | Ghi chú / phụ thuộc |
|---|---|---|
| `model/common/include/debug.h` | Macro kiểm chứng kết quả trung gian (`DBG_LOG_LAYER`, `DBG_CHECK_I8`, `DBG_CHECK_GAP`) | Bật bằng `-DDBG`; khi tắt biên dịch thành rỗng. Phụ thuộc `hw_contract.h`. |
| `model/common/include/table_print.h`<br>`model/common/src/table_print.cpp` | Thư viện in bảng thống nhất ra 3 định dạng `TEXT`, `MD`, `CSV` | Xem hướng dẫn chi tiết tại [`table_print.md`](table_print.md). |
| `model/c_ref/include/hw_contract.h` | **Single Source of Truth**: kiểu dữ liệu, layout bộ nhớ, toán tử bit-exact, `LayerConfig`, `HwParams`, cờ `F_*` | Xem đặc tả đầy đủ tại [`hw_contract.md`](hw_contract.md). |
| `model/c_ref/src/ops_ref.c` | Hàm `run_layer_ref(...)` thực thi 1 layer Conv1D / Pool / GAP / FC1 (`row_combine`) / FC2 (`int32 + argmax`) | Bit-exact với RTL `conv1d_layer_top`. |
| `model/c_ref/src/main.c` | Chương trình kiểm chứng toàn mạng ECG trên vector golden (`argv[1]`, mặc định `ml/export/ecg_seminar/golden/`) | Tự kiểm tra hợp đồng `shift/preshift ∈ [0, 31]` trước khi chạy. |
| `model/scripts/gen_c_model.py` | Chuyển đổi `<export>/weights.h` (mặc định `ml/export/ecg_seminar/`) sang `model_weights.h` và `model_graph.h` | Tự động transpose weight `[Cout][Cin][Kw]` → `[Cout][Kw][Cin]` và kiểm tra miền shift. |
| `model/ecg/generated/` | File sinh tự động: `model_graph.h` (6 layer ECG) và `model_weights.h` | **Không sửa tay**; sửa ở `gen_c_model.py` rồi chạy lại generator. |
| `model/ppg/` | Thư mục chờ cho workload PPG | Hiện mới là placeholder, sẽ theo cùng cấu trúc `generated/` như `model/ecg/`. |
| `model/perf/include/tile_planner.h`<br>`model/perf/src/tile_planner.cpp` | Chia ô (`plan_layer`) khớp đúng logic RTL `conv1d_layer_top` / `fmap_writer` | Gom các ô của 1 layer thành tối đa 4 nhóm `TileShape`. |
| `model/perf/include/timing_model.h`<br>`model/perf/src/timing_model.cpp` | Tính chu kỳ theo pha (8 pha, thêm `xs` cho FC; `tile_phase`, `layer_cycles`) theo `TimingProfile` | Profile mặc định: `PROFILE_RTL_V1`. Xem [`perf_model.md`](perf_model.md). |
| `model/perf/include/ppa_types.h`<br>`model/perf/include/estimator.h` | Khai báo `CostTable`, `LayerMetrics`, `TotalPPA` và API `eval_layer` / `eval_model` | Cầu nối chung cho cả `run_timing` và `main_eval`. |
| `model/perf/src/analytical_model.cpp` | Cài đặt `check_layer_fit`, `eval_layer`, `eval_model` (dùng `tile_planner` + `timing_model`) | Ước lượng thêm băng thông SRAM, LUT/DSP/BRAM, năng lượng và công suất. |
| `model/perf/src/main_eval.cpp` | CLI chọn cấu hình: quét mảng `1×1..9×9` × tần số theo ràng buộc, chọn WINNER theo mục tiêu, in dashboard, chi tiết từng layer của WINNER và phần SUMMARY | Gọi qua `scripts/run_perf.sh`. |
| `model/perf/include/hw_presets.h` | File trống dự trữ cho các cấu hình phần cứng mẫu | Chưa dùng. |
| `model/test/run_timing.cpp` | Công cụ CLI kiểm định timing, tách 9 pha, thử giả định RTL (`--bpc`, `--overlap`, `--set`) | Gọi qua `scripts/run_timing.sh`. |
| `model/test/test_tile_planner.cpp` | Unit test kiểm tra số lượng ô của 6 layer ECG trên 5 mảng PE (`7×7`, `6×8`, `3×3`, `4×4`, `8×4`) | Biên dịch trực tiếp bằng `g++`. |
| `model/README.md` | Nhật ký phát triển (`Development Log`), ghi lịch sử thay đổi và bug đã xử lý | Tài liệu tham khảo ổn định đặt trong `docs/`, changelog giữ ở `model/README.md`. |

---

## 3. Lệnh chạy nhanh (Git Bash trên Windows, đứng tại gốc repo)

> **Lưu ý môi trường Windows / MSYS2:** Khi gọi trực tiếp `/c/msys64/ucrt64/bin/g++.exe` từ Git Bash, **phải** thêm `/c/msys64/ucrt64/bin` vào `PATH` (và nên dùng `-static`), nếu không `g++` hoặc file `.exe` có thể thoát mã lỗi do thiếu DLL mà không in thông báo. Các script trong `scripts/` đã tự thiết lập sẵn `export PATH`.

### 3.1. Chạy kiểm định timing & phân tích pha (`run_timing`)

```bash
# Chạy mặc định 7x7 @ 50 MHz, tự so sánh với số đo RTL/board
bash scripts/run_timing.sh

# In chi tiết 9 pha cho từng nhóm ô của nhiều mảng
bash scripts/run_timing.sh --array 7x7,4x4,8x4 --detail

# Quét nhanh nhiều cấu hình PE để so sánh
bash scripts/run_timing.sh --sweep --array 3x3,4x4,6x8,7x7,8x4,4x8,8x8

# Thử giả định cải tiến RTL: SRAM 32-bit (4 byte/chu kỳ) + nạp chồng tính
bash scripts/run_timing.sh --sweep --bpc 4 --overlap --array 7x7,4x4,8x4

# Xuất bảng Markdown để dán báo cáo hoặc CSV để vẽ biểu đồ
bash scripts/run_timing.sh --array 7x7 --detail --format md > build/timing_7x7.md
bash scripts/run_timing.sh --sweep --array 3x3,7x7 --format csv > build/sweep.csv
```

### 3.2. Chạy quét DSE toàn diện (`run_perf`)

```bash
# [1] quyết định cấu hình, [2] dashboard, [3] chi tiết layer của WINNER, [4] SUMMARY (TEXT)
# Mặc định: 50 MHz, latency <= 10 ms, mục tiêu minpe (ít PE nhất)
bash scripts/run_perf.sh

# Đổi ràng buộc / tần số / mục tiêu (xem --help)
bash scripts/run_perf.sh --lat-max 8 --freqs 25,50,100 --objective lat

# Xuất dạng Markdown hoặc CSV (CSV chỉ xuất bảng quét đủ ứng viên để đưa vào Python/Excel)
bash scripts/run_perf.sh --format md  > build/perf_sweep.md
bash scripts/run_perf.sh --format csv > build/perf_sweep.csv
```

### 3.3. Chạy Unit Test cho `tile_planner`

```bash
export PATH="/c/msys64/ucrt64/bin:$PATH"
mkdir -p build
g++ -std=c++17 -Wall -Wextra -static \
    -Imodel/c_ref/include -Imodel/perf/include -Imodel/ecg/generated \
    model/perf/src/tile_planner.cpp model/test/test_tile_planner.cpp \
    -o build/test_tile_planner.exe && ./build/test_tile_planner.exe
```

### 3.4. Chạy Golden C Reference (`c_ref`)

Yêu cầu đã có vector golden tại `ml/export/ecg_seminar/golden/` (không commit). Lấy bằng:

```bash
SEMINAR_ROOT=<repo seminar> bash scripts/fetch_seminar_export.sh   # ~3,9 MB, kiểm SHA-256 theo manifest
```

Nguồn gốc dữ liệu: xem [`origin.md`](../origin.md). Dùng bộ golden khác: `./build/sim_ecg.exe <thư mục golden>`.

```bash
export PATH="/c/msys64/ucrt64/bin:$PATH"
mkdir -p build
g++ -O2 -DDBG \
    -Imodel/c_ref/include -Imodel/common/include -Imodel/ecg/generated \
    model/c_ref/src/ops_ref.c model/c_ref/src/main.c \
    -o build/sim_ecg.exe && ./build/sim_ecg.exe          # in RESULT: PASS
```

### 3.5. Sinh lại header trọng số & đồ thị mạng từ `weights.h`

```bash
python model/scripts/gen_c_model.py                                 # mặc định ml/export/ecg_seminar/weights.h
python model/scripts/gen_c_model.py --export ml/export/<model mới>  # model tự train, cùng định dạng
```

Chạy `python` này trước khi thêm MSYS2 vào `PATH` (python của MSYS2 không có numpy).

---

## 4. Hướng dẫn mở rộng (How-to)

### 4.1. Thêm một workload mới (ví dụ PPG hoặc MiniInception)

1. Chuẩn bị file trọng số lượng tử hóa tuân thủ hợp đồng `hw_contract.h` (`int8_t` weight, `int32_t` bias, `shift ∈ [0, 31]`).
2. Thêm hàm loader tương ứng trong `model/scripts/gen_c_model.py` và gọi `emit_c_files(layers, ROOT / "model" / "<ten_workload>" / "generated", "<tag>")`.
3. Khi biên dịch `c_ref`, `run_timing` hoặc `run_perf`, chỉ cần đổi cờ include `-Imodel/ecg/generated` thành `-Imodel/<ten_workload>/generated` (cùng định nghĩa `MODEL_NUM_LAYERS` và `MODEL_LAYERS[]`).

### 4.2. Cập nhật mô hình thời gian khi cải tiến RTL

1. **Thử nhanh trên CLI (không cần sửa code):** dùng `--bpc`, `--overlap`, hoặc `--set KEY=VAL` trên `scripts/run_timing.sh`. Chạy `bash scripts/run_timing.sh --keys` để xem toàn bộ khóa hỗ trợ.
2. **Chốt cấu hình mới trong code:** mở `model/perf/include/timing_model.h`, giữ nguyên `PROFILE_RTL_V1` làm mốc baseline và khai báo thêm profile mới (ví dụ `PROFILE_RTL_V2`) với các hệ số đã đo từ testbench `tb_tile_timing`.

---

## 5. Đọc tiếp ở đâu?

- **[`hw_contract.md`](hw_contract.md)** — Chi tiết toán học bit-exact, layout bộ nhớ, `LayerConfig`, cờ `F_*`, generator và `c_ref`.
- **[`perf_model.md`](perf_model.md)** — Thuật toán `tile_planner`, công thức pha `timing_model` (8 pha + `xs` cho FC), kết quả kiểm chứng so với RTL/board, tùy chọn CLI và giới hạn hiện tại.
- **[`table_print.md`](table_print.md)** — Hướng dẫn dùng thư viện in bảng `TEXT` / `MD` / `CSV` trong `model/common/`.
- **[`origin.md`](../origin.md)** — Nguồn gốc các thư mục kế thừa từ dự án trước.
