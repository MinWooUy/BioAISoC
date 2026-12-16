# model

Hai việc dùng chung một hợp đồng [`hw_contract.h`](c_ref/include/hw_contract.h):

- **Kiểm đúng sai** (`c_ref/`): chạy mạng bằng C, khớp từng bit với golden và RTL.
- **Chọn cấu hình** (`perf/`, `test/`): tính số chu kỳ khớp RTL, tài nguyên, công suất, rồi quét các cỡ mảng PE.

| Đường dẫn | Nội dung |
|---|---|
| `c_ref/` | `hw_contract.h`, `ops_ref.c` (một lớp), `main.c` (cả mạng, so với golden) |
| `scripts/gen_c_model.py` | Đổi `weights.h` thành `ecg/generated/` hoặc `ppg/generated/`; sinh vector cho testbench RTL |
| `perf/tile_planner.*` | Chia lớp thành các ô giống RTL |
| `perf/timing_model.*` | Số chu kỳ của RTL v0, v1, v2; hệ số trong `PROFILE_RTL_V0`, `_V1`, `_V2` |
| `perf/analytical_model.cpp` | Kiểm lớp có vừa phần cứng, tài nguyên, công suất, ASIC sky130 |
| `perf/main_eval.cpp` | Quét cấu hình. Đầu file là các bảng số đo: có số mới thì điền vào đó |
| `test/` | `run_timing.cpp` (so với số đo), `test_tile_planner.cpp` |
| `common/` | Thư viện in bảng; `debug.h` ghi số trung gian để gỡ lỗi |

Đặc tả: [hw_contract.md](../docs/model/hw_contract.md), [perf_model.md](../docs/model/perf_model.md), [table_print.md](../docs/model/table_print.md).

## Chạy (Git Bash, ở gốc repo)

```bash
# Sinh code C từ trọng số. Chạy trước khi thêm MSYS2 vào PATH (python của MSYS2 không có numpy)
python model/scripts/gen_c_model.py --export ml/export/ecg_v1
python model/scripts/gen_c_model.py --model ppg --export ml/export/ppg_v1

export PATH="/c/msys64/ucrt64/bin:$PATH"     # thiếu dòng này g++ dừng mà không báo lỗi

# Bản C. Golden phải cùng bộ với code đã sinh, khác bộ thì báo RESULT: FAIL
g++ -O2 -Imodel/c_ref/include -Imodel/common/include -Imodel/ecg/generated \
    model/c_ref/src/ops_ref.c model/c_ref/src/main.c -o build/sim_ecg.exe
./build/sim_ecg.exe ml/export/ecg_v1/golden                  # mẫu đầu
./build/sim_ecg.exe ml/export/ecg_v1/golden rec101_93600     # mọi mẫu của một đoạn
./build/sim_ecg.exe ml/export/ecg_v1/golden --dump build/dbg # ghi số trung gian, xem common/README.md
# PPG: đổi ecg/generated thành ppg/generated, golden thành ml/export/ppg_v1/golden

# Số chu kỳ, so với số đo trên RTL và board
bash scripts/run_timing.sh --array 7x7 --detail
bash scripts/run_timing.sh --sweep --array 3x3,6x5,6x8,7x7

# Chọn cấu hình
bash scripts/run_perf.sh                     # FPGA MAX 10
bash scripts/run_perf.sh --tech sky130       # ASIC
bash scripts/run_perf.sh --format csv > build/perf_sweep.csv

# Kiểm bộ chia ô
g++ -std=c++17 -Imodel/c_ref/include -Imodel/perf/include -Imodel/ecg/generated \
    model/perf/src/tile_planner.cpp model/test/test_tile_planner.cpp -o build/test_tile_planner.exe
./build/test_tile_planner.exe
```

Tùy chọn của hai script: [perf_model.md, mục 6](../docs/model/perf_model.md).

Lớp nào đó sai so với golden hoặc RTL: làm theo [common/README.md](../common/README.md).

## Mở rộng

- **Thêm mạng mới:** xuất `weights.h` và `golden/` như `ml/`, thêm một dòng vào bảng `MODELS` trong `gen_c_model.py`. Khác cấu trúc 4 conv + 2 FC thì viết thêm hàm đọc lớp.
- **RTL đổi thời gian:** thử nhanh bằng `run_timing.sh --set KEY=VAL`. Khớp số đo thì thêm profile mới trong `timing_model.h`, giữ các profile cũ làm mốc.

## Các mốc

| Ngày | Việc | Kết quả |
|---|---|---|
| 2026-11-25 | Hợp đồng phần cứng, bản C cho ECG | Khớp từng bit |
| 2026-12-09 | Mô hình chu kỳ theo pha của từng ô | Lớp conv lệch 0 chu kỳ |
| 2026-12-11 | Tách pha cho FC, gộp DSE và kiểm chứng vào một đường tính | Tổng 6 lớp lệch 0 so với board ở 3×3, 6×8, 7×7 |
| 2026-12-12 | Hiệu chỉnh tài nguyên, công suất theo Quartus; thêm sky130 | LE lệch ≤ 1,7 %, M9K khớp ở 4 mảng |
| 2026-12-13 | Bản C và mô hình chu kỳ chạy cả PPG; thêm `dilation` | Khớp từng bit; chu kỳ lệch 0 |
| 2026-12-13 | Hiệu chỉnh mô hình theo RTL v1 (`--rtl v1`) | Chu kỳ lệch 0 so với mô phỏng ở 6 mảng và 481 lớp ngẫu nhiên; LE lệch ≤ 1,1 %, M9K khớp ở 6 mảng |
| 2026-12-14 | Hiệu chỉnh mô hình theo RTL v2 (`--rtl v2`, mặc định); thêm năng lượng logic sky130 | Chu kỳ lệch 0 ở 6 mảng và 2 000 lớp ngẫu nhiên; số lần đọc SRAM khớp bộ đếm RTL; LE lệch ≤ 1,1 %, M9K khớp ở 6 mảng |
| 2026-12-14 | Thêm năng lượng lúc rảnh giữa hai lần suy luận (`--period`) | sky130 4×4, ECG: ≥ 11,4 mJ mỗi nhịp nếu xung nhịp vẫn chạy, 0,8 µJ nếu dừng; mảng được chọn không đổi |
| 2026-12-15 | sky130: thêm cây xung nhịp và dây nối, đo từ layout 4×4 | ECG, v2 4×4: 136,5 → 176,0 µJ mỗi nhịp lúc tính; lúc rảnh 11,4 → 24,1 mJ nếu xung nhịp vẫn chạy. Số FPGA và mảng được chọn không đổi |
| 2026-12-16 | RTL v2 đổi đường bias của conv (cộng bằng accumulator): mô hình chu kỳ theo lịch phát ô mới | Chu kỳ lệch 0 ở ECG, PPG trên 6 mảng và 756 lớp ngẫu nhiên; mảng được chọn không đổi. Hệ số LE, công suất, diện tích vẫn từ build trước đó |

## Lỗi đã gặp, nên nhớ

- **Chia nguyên:** `load_cycles / cycles` ra 0; `ceil(k / W)` phải viết `(k + W - 1) / W`.
- **Cộng phần đầu lớp trong vòng lặp nhóm ô:** bị cộng nhiều lần; phải để ngoài vòng lặp.
- **So con trỏ thay vì số lượng:** `lp->shapes > 0` luôn đúng, phải là `lp->n_shapes > 0`.
- **Truyền nhầm mảng golden vào chỗ đầu ra:** logits thành số rác dù các lớp trước đều đúng.
- **Đường dẫn tương đối trong Python:** tính theo thư mục đang đứng; neo theo `__file__`.

## Việc còn lại

- RTL v2 hiện tại (từ commit `0f012c0`): chạy trên board; build lại các cỡ mảng ngoài 4×4 để fit lại hệ số LE, công suất, diện tích.
- Công suất: đo lại theo hoạt động trên bản build hiện tại; đo trên board.
- sky130: năng lượng cây xung nhịp và dây nối mới đo ở layout 4×4, cần thêm một cỡ mảng để biết có dùng chung được không.
- Gom cấu hình mẫu vào `hw_presets.h` (đang trống).
