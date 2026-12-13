# Development Log (Nhật ký tiến độ & Lỗi đã xử lý)

Ghi nhận các mốc hoàn thành, kết quả kiểm chứng và các lỗi kỹ thuật đã gặp trong quá trình phát triển hệ thống 2 nhánh (RTL/FPGA & PPA/SystemC). Tài liệu tham khảo ổn định cho `model/` xem tại [`docs/model/README.md`](../docs/model/README.md).

## Cấu trúc `model/`

```
model/
  common/            dùng chung, không phụ thuộc model cụ thể
    include/debug.h        macro kiểm chứng trung gian (main.c không còn dùng từ 2026-12-13)
    include/table_print.h  in bảng TEXT / Markdown / CSV từ một khai báo cột
    src/table_print.cpp
  c_ref/             golden C bit-exact: hw_contract.h, ops_ref.c, main.c
  ecg/generated/, ppg/generated/   model_weights.h, model_graph.h (sinh bởi scripts/gen_c_model.py)
  perf/              mô hình hiệu năng
    tile_planner.*         chia ô giống RTL (conv1d_layer_top/controller, fmap_writer)
    timing_model.*         chu kỳ theo pha của ô (8 pha + xs cho FC), hệ số trong TimingProfile (PROFILE_RTL_V1)
    ppa_types.h, estimator.h   CostTable (chứa TimingProfile), AsicCost, LayerMetrics, TotalPPA, AsicPPA; API eval_layer / eval_model / eval_asic
    analytical_model.cpp   check_layer_fit + eval_layer / eval_model (dùng tile_planner + timing_model) + eval_asic (sky130)
    main_eval.cpp          bảng số đo (FPGA_BUILDS, FPGA_COST, ASIC_FF, ASIC_COST); quét mảng x tần số theo ràng buộc, chọn WINNER, dashboard + chi tiết layer + SUMMARY; scripts/run_perf.sh
    hw_presets.h           đang trống (dự kiến gom HwParams mẫu)
  test/              run_timing.cpp (kiểm chứng với số đo, dùng chung eval_layer), test_tile_planner.cpp
  scripts/           gen_c_model.py
```

Tài liệu và hình: [`docs/model/perf_model.md`](../docs/model/perf_model.md) (4 hình PNG trong `docs/model/figures/`).

## Cách chạy (Git Bash, ở gốc repo)

```bash
export PATH="/c/msys64/ucrt64/bin:$PATH"   # thiếu dòng này g++ thoát mã 1 mà không in lỗi

# Golden C: lấy W1 về ml/export/ecg_seminar/ (một lần, không commit), build, chạy -> RESULT: PASS
# SEMINAR_ROOT=<repo seminar> bash scripts/fetch_seminar_export.sh
# Golden phải cùng bộ với model/ecg/generated/; khác bộ thì RESULT: FAIL
g++ -O2 -Imodel/c_ref/include -Imodel/ecg/generated \
    model/c_ref/src/ops_ref.c model/c_ref/src/main.c -o build/sim_ecg.exe && ./build/sim_ecg.exe ml/export/<tên>/golden
# ./build/sim_ecg.exe ml/export/<tên>/golden <đoạn> ...            # mọi mẫu của các đoạn được liệt kê
# python model/scripts/gen_c_model.py [--model ppg] [--export ml/export/<tên>]   # sinh lại model/<ecg|ppg>/generated/ (chạy trước khi thêm MSYS2 vào PATH)
# Với PPG: đổi -Imodel/ecg/generated thành -Imodel/ppg/generated

# Mô hình thời gian mới
bash scripts/run_timing.sh                                         # 7x7, so với số đo
bash scripts/run_timing.sh --array 7x7,4x4,8x4 --detail            # in 9 pha từng nhóm ô
bash scripts/run_timing.sh --sweep --array 3x3,4x4,6x8,7x7,8x4,4x8,8x8
bash scripts/run_timing.sh --sweep --bpc 4 --overlap --array 7x7   # thử RTL cải tiến
bash scripts/run_timing.sh --set post_c=2                          # đổi hệ số (xem --keys)
bash scripts/run_timing.sh --array 7x7 --detail --format md > build/timing_7x7.md
bash scripts/run_timing.sh --sweep --array 3x3,7x7 --format csv > build/sweep.csv

# Đánh giá PPA và quét DSE (mảng 1x1..9x9, chi tiết của WINNER)
bash scripts/run_perf.sh
bash scripts/run_perf.sh --tech sky130                             # diện tích, năng lượng theo ASIC sky130
bash scripts/run_perf.sh --format md  > build/perf_sweep.md
bash scripts/run_perf.sh --format csv > build/perf_sweep.csv      # CSV: đủ ứng viên, cột check

# Unit test tile planner
g++ -std=c++17 -Wall -Wextra -Imodel/c_ref/include -Imodel/perf/include -Imodel/ecg/generated \
    model/perf/src/tile_planner.cpp model/test/test_tile_planner.cpp -o build/test_tile_planner.exe \
    && ./build/test_tile_planner.exe
```

Công cụ mới cần thư viện in bảng thì thêm vào lệnh g++:
`-Imodel/common/include model/common/src/table_print.cpp` (mẫu: `scripts/run_timing.sh`).

---

## 2026-12-12 (lần 2) — Hiệu chỉnh thêm cho DSE: mảng 6×5, M9K, Fmax theo mảng, `--tech sky130`

### [Done] Những việc đã làm
*   **Ô chưa có số đo in `chua do`:** `NOT_MEASURED` (NAN) và `has_value()` trong `ppa_types.h`. NAN lan qua mọi phép tính nên kết quả phụ thuộc ô trống cũng in `chua do`. `run_perf` liệt kê các ô này ở cuối SUMMARY, kèm việc đang chờ.
*   **M9K:** thay `R − 2` bằng `skew_blocks(R, C)` và `shift_port`, theo cách Quartus gộp ống trễ của hai feeder (`docs/model/perf_model.md` mục 5.3). Bỏ hệ số `bram_skew_per_row`.
*   **Fmax theo từng mảng** (bảng `FPGA_BUILDS`, build từ RTL trong repo): 7×7 49.80 (**không đạt 50 MHz**, thiếu 0.081 ns), 6×8 55.39, 6×5 54.85, 3×3 54.65 MHz. Mảng chưa build chỉ cho tới 50 MHz, cao hơn thì trượt `fmax?`. `--fmax` vẫn đặt được một giới hạn chung.
*   **`--tech sky130`:** hàm `eval_asic`, hệ số `AsicCost` `[Y]`. Đã có năng lượng SRAM và diện tích (logic fit từ 3×3, 6×5, 7×7; kiểm ở 6×8 lệch −0.41 %, 8×4 lệch +1.23 %); Fmax và năng lượng của logic `chua do`.
*   **Fit lại LE và P_dyn vectorless** từ 4 bản build của RTL trong repo (3×3, 6×5, 6×8, 7×7): LE = 13 855.8 + 484.374·PE (lệch ≤ 1.7 %), P_dyn = 90.8 + 2.511·PE mW (≤ 3.2 %). Cũ: 13 347 + 596.4·PE và 80.7 + 3.41·PE. P_dyn theo hoạt động chỉ ghi bên cạnh.
*   **`REFS[]` của `run_timing`** thêm 6×5 (conv0..conv2, fc1, fc2).

### [Verified] Kết quả kiểm chứng
*   **6×5 so với RTL:** 684 ô conv khác nhau, từng pha và số byte ghi đều lệch 0; fc1 3 396, fc2 221 trùng. Phủ 80 % số chu kỳ; chưa phủ 65 ô cuối và `layer_close` của conv3.
*   **M9K so với Quartus:** 3×3 50, 6×5 58, 6×8 62, 7×7 63, đều khớp.
*   **`run_perf` mặc định sau khi fit lại:** 16/81 mảng đạt (thêm 6×9, 7×8, 8×7, 9×6 do LE giảm; đều trên 49 PE nên là ngoại suy). WINNER vẫn 6×5: 29 127 LE (58.5 %), 268.1 mW, 2 396.5 µJ. Min latency 8×7 6.653 ms (chưa đo); trong các mảng đã đo vẫn là 6×8.
*   **`run_perf` trước và sau khi đổi công thức M9K, chưa fit lại:** mọi cột giữ nguyên trừ M9K (66/81 mảng đổi, từ −2 đến +6 block; tăng nhiều nhất ở mảng ít hàng nhiều cột vì công thức cũ bỏ sót feeder trọng số). WINNER vẫn 6×5 @ 50 MHz, 8.940 ms, 31 239 LE, 282.7 mW; 12/81 đạt.
*   **sky130:** số macro, số lần đọc/ghi và năng lượng SRAM trùng tính tay độc lập ở 3×3, 6×5, 6×8, 7×7. 6×5: 15 macro, SRAM 1.765 mm² + logic 0.506 mm² = 2.271 mm²; SRAM 96.95 µJ, FIFO 120.20 µJ.
*   `run_timing` và `test_tile_planner`: kết quả như cũ (6×5 có thêm cột số đo). Build không cảnh báo với `-Wall -Wextra`.

### [Next] Việc tiếp theo
*   [ ] Đo lại P_dyn theo hoạt động (VCD) trên 4 bản build từ RTL trong repo; số đang có thuộc bản build trước đó.
*   [ ] Đưa 7×7 về đạt 50 MHz (đang thiếu 0.081 ns ở Slow 85 °C).
*   [ ] sky130: Fmax, năng lượng MAC, xung nhịp, rò của logic.
*   [ ] Công suất UART + bộ lệnh với ngõ vào rảnh; công suất trên board bằng USB power meter.
*   [ ] Kiểm ngưỡng gộp ống trễ (đang chọn 32 bit, đo được giữa 24 và 42) khi có bản build 5×5 hoặc 6×6.

## 2026-12-12 — `run_perf` theo mẫu chọn cấu hình, hiệu chuẩn diện tích & công suất từ Quartus

### [Done] Những việc đã làm
*   **`main_eval.cpp` in 4 phần (tiếng Anh):** `[1] HARDWARE DECISION` (quét mảng 1×1..9×9 × tần số theo ràng buộc, chỉ in cấu hình đạt, OPTIONS theo 7 mục tiêu, WINNER), `[2] METRIC DASHBOARD` (mỗi chỉ số có nhãn nguồn), `[3] PER-LAYER DETAIL` của WINNER, `[4] SUMMARY` (mức tin cậy, lệnh chạy lại). CSV xuất đủ ứng viên với cột `check`.
*   **Cờ dòng lệnh:** `--freqs`, `--lat-max`, `--fps-min`, `--pwr-max`, `--lut-max`, `--dsp-max`, `--fmax`, `--objective`, `--help`.
*   **Mục tiêu mặc định `minpe`** (đạt latency với ít PE nhất): chỉ dựa trên số đã kiểm chứng.
*   **`TotalPPA`** thêm `load_cycles`, `sram_rd_bytes`, `sram_wr_bytes`.
*   **Hiệu chuẩn `CostTable` từ Quartus 18.1** (3×3, 6×8, 7×7; chi tiết `docs/model/perf_model.md` mục 5.3):
    *   LE = 13 347 + 596.4·PE (cũ 1 800 + 120·PE); bộ nhân 9-bit = 8 cố định (cũ 1 DSP/PE).
    *   Công suất = 90.9 + 8.76 + (80.7 + 3.41·PE)·f/50 MHz mW; năng lượng = công suất × latency. Bỏ `e_mac_pj`, `e_sram_*`.
    *   Số M9K đếm theo cấu trúc bộ nhớ RTL: 2 bank ifmap + 2 bank weight + bias + 3 RAM nhỏ + (R + C) FIFO feeder + (R − 2) trễ skew (số hạng này đã thay ở lần 2). Bỏ `bram_kb_per_block`.
    *   Giới hạn mặc định: LE ≤ 44 784 (90 % chip), M9K ≤ 182, f ≤ 50.21 MHz (fmax nhỏ nhất; từ lần 2 dùng Fmax theo mảng).
*   **Tràn bank IFMAP:** `check_layer_fit` kiểm tra vùng vào `(out_len + Kw − 1)·cin` và vùng ra `(len_post + 2·pad_next)·cout` (fc2: `4·cout + 1`) theo địa chỉ RTL. Mạng ECG cần tối đa 3 008 / 4 096 B. Thêm cờ `--ifmap-depth`, nhãn trượt `ifmap`, dòng dashboard "IFMAP bank peak" `[D]`.
*   **Lưu lượng SRAM** tính theo từng nhóm ô: đọc `K·(ru + cu) + 4·cu`, ghi `n_out` (trừ ô GAP) + đệm + đóng gói GAP / INT32 / argmax. Khớp từng byte với bộ đếm trong mô phỏng RTL; nhãn đổi `[A]` → `[V]`.

### [Verified] Kết quả kiểm chứng
*   LE model so với Quartus: 3×3 +0.2 %, 6×8 −2.9 %, 7×7 +2.9 %. Công suất: +0.4 %, −4.5 %, +4.6 %. M9K: 7×7 63 (khớp), 3×3 51 so với 50.
*   Mặc định (50 MHz, latency ≤ 10 ms): 12/81 cấu hình đạt; WINNER 6×5 (30 PE) 8.940 ms, 31 239 LE (62.8 %), 282.7 mW. Min latency: 6×8 6.940 ms (đã đo trên board).
*   Chu kỳ từng layer của WINNER trùng `run_timing --array 6x5`.
*   Các mảng từ 53 PE trở lên vượt 90 % LE; 8×8, 9×8, 9×9 vượt 100 % chip.

## 2026-12-11 — Gộp mô hình thời gian vào `analytical_model` / `run_perf`, tài liệu và sơ đồ

### [Done] Các hạng mục đã hoàn thành
*   **Một đường tính duy nhất:** `run_perf` (DSE) và `run_timing` (kiểm chứng) cùng gọi `eval_layer`, nên số chu kỳ ở hai công cụ luôn như nhau.
    *   `ppa_types.h`: `CostTable` chứa `TimingProfile timing`; `LayerMetrics` thêm `n_shapes`, `load_cycles`.
    *   `estimator.h`: khai báo `eval_layer(L, hw, cost)` và `eval_model(layers, n, hw, cost, per_layer)`.
    *   `analytical_model.cpp`: `eval_layer` dùng `plan_layer` + `layer_cycles` thay công thức cũ `tiles·(K+12)+20`; MAC của layer row-combine tính `pos = 1`; số hàng ô cho SRAM lấy từ `plan.row_per_tile`. `eval_model` không in gì, trả kết quả từng layer qua `per_layer`.
    *   `check_layer_fit` thêm 2 điều kiện: mảng có `pe_rows` hoặc `pe_cols` bằng 0; pool với R < 2.
*   **`main_eval.cpp`:** in bằng `table_print` (`--format text|md|csv`); quét đủ 1×1..9×9 bằng hai vòng lặp; cột Fit lấy từ `all_fit` của từng cấu hình.
*   **`run_timing.cpp`:** bỏ phần tính riêng, gọi `eval_layer`; dấu `!` lấy từ `fits_hw`.
*   **`scripts/run_perf.sh`:** build thêm `common/` (`table_print.cpp`), `tile_planner.cpp`, `timing_model.cpp`.
*   **Dữ liệu W1 (`export/` cũ) chuyển sang `ml/export/ecg_seminar/`, không commit** (gitignore `ml/export/*/`):
    *   `scripts/fetch_seminar_export.sh` chép `weights.h` + `golden/manifest.json` + 17 file `rec101_93600_beat_*.bin` (~3,9 MB; `--all` lấy đủ 46 MB) từ repo seminar (`SEMINAR_ROOT`), kiểm SHA-256 theo manifest.
    *   `gen_c_model.py --export <thư mục>` (mặc định `ml/export/ecg_seminar`); `sim_ecg.exe [thư mục golden]` (mặc định `ml/export/ecg_seminar/golden`). Model tự train sau này chỉ cần xuất cùng định dạng vào `ml/export/<tên>/`.
    *   Kiểm: `c_ref` in `RESULT: PASS` (logits `[3495, 296, -4674, -4022]`, pred 0, khớp golden); header sinh lại trùng bản trong git; đường dẫn sai thoát mã 1, thừa tham số thoát mã 2. Đóng tiêu chí M0 "`c_ref` in PASS".
*   **Tài liệu:** `docs/model/` (`README.md`, `perf_model.md`, `hw_contract.md`, `table_print.md`); 4 hình PNG trong `docs/model/figures/` (luồng dữ liệu, 8 pha một ô, chia ô, quy trình kiểm chứng).
*   **Tách pha FC, bỏ hằng `fc_oh = 55` (M1):**
    *   Đo bằng monitor gắn vào `tb_fc_layers` (dòng `TILE`, `XS`, `LAYER_FC`) ở 3×3, 4×4, 7×7, 8×4. Sáu pha load…post của FC trùng công thức conv; FC thêm pha `xs = xs_per_col·cu + xs_c` (4·cu + 1, FSM post-PE `xs`); fc2 (`TK_FC_INT32`) có `write = 0`.
    *   `layer_cycles`: layer FC cộng `fc_close` (6), thêm `gpack_rows·k_len` (3·68 = 204, trạng thái `L_GPACK`) khi có `F_GAP_IN`.
    *   `TimingProfile`: bỏ `fc_oh`, thêm `xs_per_col`, `xs_c`, `fc_close`, `gpack_rows`; `TilePhase` thêm `xs`. `run_timing`: khóa `--set` mới, `--detail` in 9 pha (cột `xs`), `REFS` có thêm FC ở 4×4 và 8×4.

### [Verified] Kết quả kiểm chứng
*   **Model cũ so với model mới** (cùng `run_perf`, 50 MHz; model cũ build lại từ `HEAD @ 7457648`):

    | Mảng | Cũ (ms) | Mới (ms) |
    |---|---:|---:|
    | 3×3 | 5.739 | 21.950 |
    | 8×4 | 3.561 | 10.081 |
    | 4×8 | 1.978 | 10.275 |

    Model cũ nhanh hơn thực tế 3–5 lần và cho 4×8 nhanh gần gấp đôi 8×4; model mới cho 8×4 nhanh hơn 4×8 một chút. MAC: 1,613,696 → 1,609,344 (fc1 tính một vị trí).
*   **Hai công cụ khớp nhau:** thời gian 81/81 dòng sweep của `run_perf` trùng `run_timing` (sai số ≤ 1e-4 ms, chỉ do làm tròn khi in).
*   **Fit:** 18/81 cấu hình NO. `0×4`, `4×0`: mọi layer NO; `1×8`: conv0–conv2 (pool cần R ≥ 2) và fc1 NO; `2×8`: chỉ fc1 NO (row-combine cần R ≥ 3).
*   **Một số kết quả DSE** (chỉ cột thời gian đã kiểm chứng):
    *   6×6 (36 PE) 7.664 ms, nhanh hơn 4×8 (32 PE) 10.275 ms rõ rệt dù chỉ hơn 4 PE.
    *   8×9 (72 PE) 5.851 ms, chậm hơn 8×8 (64 PE) 5.440 ms.
*   **Sau khi tách pha FC** (`run_timing`):
    *   Mọi layer có số đo đều lệch **0 chu kỳ**: 6 layer ở 7×7, 4×4, 8×4; fc1, fc2 ở 3×3.
    *   Tổng 6 layer so với board: 7×7 367,091, 6×8 347,003, 3×3 1,097,565, đều **0.000 %** (trước đó −0.082 %, −0.093 %, −0.005 %). 6×8 không dùng để rút hệ số FC.
    *   FC trước khi tách pha lệch từ −9.53 % (fc1 7×7) đến +12.41 % (fc2 3×3).
    *   `run_perf` đổi theo (ms): 3×3 21.951, 8×4 10.085, 4×8 10.282, 6×6 7.669, 8×8 5.447, 8×9 5.858. Thời gian 81/81 dòng sweep vẫn trùng `run_timing`.
*   **`test_tile_planner`:** PASS (0 layer sai).
*   Cột LUT, năng lượng, công suất lúc này còn dùng hệ số `CostTable` giả định; đã hiệu chuẩn từ Quartus ngày 2026-12-12 (`docs/model/perf_model.md` mục 5.3).

### [Bugs & Fixes] Các lỗi đã gặp và cách khắc phục
1.  **Lỗi gọi hàm mơ hồ (ambiguous overload) khi gọi `eval_model(..., NULL)`:** `main_eval.cpp` còn dòng khai báo cũ `eval_model(..., bool print_detail)`. Xoá khai báo cũ, chỉ include `estimator.h`.
2.  **Sweep tự động sai:** mảng `configs[][2]` để trống, gán `configs[i][2] = {i, j}` và vòng lặp cố định 13 lần. Thay bằng hai vòng lặp `r = 1..9`, `c = 1..9`.
3.  **Cột Fit giống nhau ở mọi dòng sweep:** dùng `base.all_fit` (của mảng 4×8) cho mọi dòng. Đổi sang `all_fit` của cấu hình đang quét.
4.  **Tên biến che nhau:** `TotalPPA r` trùng biến vòng lặp `r`. Đổi tên thành `x`.
5.  **Bảng in lệch cột:** dùng `row_s` cho ô số, thêm cột `ms` vào cuối mảng cột nhưng vẫn điền theo chỉ số cũ, độ rộng cột nhỏ hơn tiêu đề. Dùng `row_u`/`row_f` cho số, giữ thứ tự cột khớp chỉ số ô, nới độ rộng.
6.  **`Load%` luôn ra 0:** chia nguyên `load_cycles / cycles`. Ép sang `double` trước khi chia.
7.  **Chuỗi định dạng sai `"$.2f"`:** sửa thành `"%.2f"`.

### [Next] Việc tiếp theo
*   [x] Tách pha FC để bỏ hằng `fc_oh` (FC giờ lệch 0 chu kỳ ở 3×3, 4×4, 7×7, 8×4).
*   [ ] Đo FC khi `pad_next > 0` và khi `overlap`/`load_bpc > 1` (RTL chưa có).
*   [x] Kiểm tra tràn `ifmap_depth` (2026-12-12).
*   [x] Hiệu chuẩn `CostTable` (LE, bộ nhân 9-bit, công suất) từ Quartus 3×3, 6×8, 7×7 (2026-12-12).
*   [x] Hiệu chuẩn số M9K theo bảng RAM của Quartus (2026-12-12).
*   [x] Lưu lượng SRAM khớp mô phỏng RTL (2026-12-12).
*   [~] Công suất có toggle từ mô phỏng (VCD): đã có ở 3×3, 6×8, 7×7; chờ 6×5. Đối chiếu M9K ở 6×8: xong, khớp 62.
*   [ ] Gom `HW_DEFAULT` (`run_timing.cpp`) và `hw_base` (`main_eval.cpp`) vào `hw_presets.h`.
*   [ ] `layer_cycles`: kiểm `n_shapes > 0` trước khi đọc `shapes[0]`.
*   [x] Sửa chú thích đầu `ppa_types.h` ("sai số < 5–10 %" đã lỗi thời) và phần đầu `scripts/run_perf.sh` (cách dùng, file build).
*   [ ] `run_timing` nhận tối đa 64 mảng mỗi lần chạy.

---

## 2026-12-09 — Mô hình thời gian theo pha ô (khớp RTL), thư viện in bảng, gom `common/`

### [Done] Các hạng mục đã hoàn thành
*   **Tile planner (`model/perf/{include,src}/tile_planner.*`):** chia ô giống RTL.
    *   Số hàng mỗi ô: `rpt = pool ? (R>=2 ? R&~1 : 1) : R`. Duyệt hàng ngoài, cột trong.
    *   Số output mỗi ô theo loại: pool `(ru>>1)*cu`, combine `cu`, int32 `0`, conv/gap `ru*cu`.
    *   Mỗi layer có tối đa 4 dạng ô: ô đầy, ô thiếu hàng, ô thiếu cột, ô góc.
*   **Timing model (`model/perf/{include,src}/timing_model.*`):** chu kỳ mỗi ô là tổng 8 pha: load, launch, preload, compute, drain, post, write, handshake.
    *   Hệ số các pha nằm trong `TimingProfile`. RTL đổi thì chỉ sửa profile, hoặc thêm profile mới.
    *   Hai tùy chọn mô phỏng RTL cải tiến: `load_bpc` (số byte nạp mỗi chu kỳ) và `overlap` (nạp chồng tính).
    *   Layer conv cộng thêm `2·pad_next·Cout + layer_close`.
    *   FC tạm dùng hằng `fc_oh = 55`, chưa tách pha (đã thay bằng pha `xs`, `fc_close`, `gpack_rows` ngày 2026-12-11).
*   **Công cụ `run_timing` (`model/test/run_timing.cpp`, `scripts/run_timing.sh`):** chạy và in kết quả, không assert.
    *   Tùy chọn: `--array`, `--sweep`, `--detail`, `--set`, `--bpc`, `--overlap`, `--format`, `--csv`.
    *   Khi profile chưa bị đổi, công cụ tự so với số đo RTL và board.
*   **Thư viện in bảng (`model/common/.../table_print.*`):** khai báo cột một lần, xuất được TEXT, Markdown và CSV.
*   **Gom code dùng chung:** chuyển `debug.h` từ `model/c_ref/include/` sang `model/common/include/`. Lệnh build c_ref phải thêm `-Imodel/common/include`.

### [Verified] Kết quả kiểm chứng
*   **Layer conv0–3:** lệch **0 chu kỳ** so với RTL ở 7×7 (số đo board), 4×4 và 8×4 (`tb_tile_timing`). Hai mảng 4×4 và 8×4 không dùng để fit hệ số.
*   **Tổng 6 layer so với board:**

    | Mảng | Model | Board | Lệch |
    |---|---|---|---|
    | 7×7 | 366,790 | 367,091 | −0.082 % |
    | 6×8 | 346,680 | 347,003 | −0.093 % |
    | 3×3 | 1,097,506 | 1,097,565 | −0.005 % |

*   **FC (phần còn lệch):**

    | Mảng | fc1 | fc2 |
    |---|---|---|
    | 7×7 | −9.5 % | −0.9 % |
    | 3×3 | −2.5 % | +12.4 % |

*   **c_ref sau khi chuyển `debug.h`:** biên dịch được cả khi bật và khi tắt `-DDBG`.

### [Bugs & Fixes] Các lỗi đã gặp và cách khắc phục
1.  **Số ô sai (181 ô, fc2 ra 0 ô):** điều kiện ô góc viết `(lc && fr)`, phải là `(lr && lc)`. Ngoài ra quên gán `count` cho từng dạng ô.
2.  **Pha load sai khi `load_bpc > 1`:** `ceil(k / bpc)` chia nguyên trước nên 7/4 ra 1. Sửa thành `(k + bpc - 1) / bpc`.
3.  **Overhead layer bị cộng nhiều lần (+69 chu kỳ cho mỗi nhóm ô thừa, sai 9/12 layer):** cộng overhead bên trong vòng lặp nhóm ô. Chuyển ra ngoài vòng lặp.
4.  **Điều kiện overhead luôn đúng:** viết `lp->shapes > 0`, tức so con trỏ, thay vì `lp->n_shapes > 0`. Thêm vào đó thiếu ngoặc khi kết hợp `&&` với `||`.
5.  **g++ thoát mã 1 mà không in lỗi trên Git Bash:** PATH thiếu `/c/msys64/ucrt64/bin`. Các script đều đã tự `export PATH`.

### [Next] Việc tiếp theo
*   [x] Tách pha FC (đo các trạng thái `XS_*`) để thay hằng `fc_oh` (xong 2026-12-11).
*   [~] Kiểm tra fit cho cấu hình (xong 2026-12-11, trừ tràn `ifmap_depth`):
    *   [ ] bộ nhớ: `cout`, `feeder_depth`, `wgt_depth` đã có; chưa kiểm `ifmap_depth`;
    *   [x] `pe_rows` / `pe_cols` = 0;
    *   [x] pool với R < 2;
    *   [x] row-combine cần R ≥ 3.
*   [ ] Mô hình năng lượng theo sự kiện.
*   [x] Thay `analytical_model.cpp` cũ bằng tile planner và timing model mới trong `run_perf` (2026-12-11).

---

## 2026-11-25 — Hoàn thành nền tảng Single Source of Truth & Bit-Exact C Reference (ECG)

### [Done] Các hạng mục đã hoàn thành
*   **Chốt Hardware Contract (`model/c_ref/include/hw_contract.h`):** Rút trích đầy đủ kiểu dữ liệu, layout `X[t][c]`, `[Cout][K]`, hàm làm tròn `hw_rshift_round`, `hw_relu_clamp_i8`, struct `LayerConfig`, `HwParams` và các cờ `F_*` từ `ecg_layer_host.py`.
*   **Xây dựng Python Generator (`model/scripts/gen_c_model.py`):** Tự động đọc `export/weights.h`, chuyển vị trọng số và sinh `model/ecg/generated/model_weights.h` + `model_graph.h` cho 6 layer (`conv0..conv3`, `fc1`, `fc2`).
*   **Xây dựng lõi C Reference (`model/c_ref/src/ops_ref.c`, `main.c`) & Debug Header (`model/c_ref/include/debug.h`, từ 2026-12-09 chuyển sang `model/common/include/debug.h`):** Hỗ trợ bật/tắt kiểm chứng trung gian bằng cờ biên dịch `-DDBG`.
*   **Hoàn thiện tài liệu nền tảng:** Tạo `docs/hw_contract.md`, `docs/workflow_2_branches.md`, `docs/log.md`, và `model/README.md`.

### [Verified] Kết quả kiểm chứng trên ECG (`rec101_93600`, beat 0)
Lệnh chạy:
```bash
g++ -O2 -DDBG -Imodel/c_ref/include -Imodel/ecg/generated model/c_ref/src/ops_ref.c model/c_ref/src/main.c -o sim_ecg.exe
./sim_ecg.exe
```
(Lệnh tại thời điểm đó. Từ 2026-12-09 cần thêm `-Imodel/common/include`, xem mục "Cách chạy" ở đầu file.)
Kết quả đạt **PASS 100% bit-exact**:
*   `[DBG] gap   : PASS (0/64 errors)`
*   `[DBG] fc1   : PASS (0/32 errors)`
*   `C_REF logits: [3495, 296, -4674, -4022]  prediction = 0`
*   `GOLD  logits: [3495, 296, -4674, -4022]  prediction = 0`

### [Bugs & Fixes] Các lỗi đã gặp và cách khắc phục
1.  **`FileNotFoundError: ..\..\export\weights.h` khi chạy `gen_c_model.py`:**
    *   *Nguyên nhân:* Dùng đường dẫn tương đối `Path("../../...")` bị tính theo thư mục đứng trên terminal (CWD).
    *   *Khắc phục:* Neo đường dẫn gốc theo vị trí file script: `ROOT = Path(__file__).resolve().parent.parent.parent`.
2.  **Lỗi biên dịch trên MinGW `g++` bản cũ (`-std=c++17` và `INT32_MIN`):**
    *   *Nguyên nhân:* Bản MinGW trên máy không hỗ trợ cờ `-std=c++17` và không tự mở macro `INT32_MIN` khi biên dịch C++.
    *   *Khắc phục:* Bỏ cờ `-std=c++17`; thay `INT32_MIN` trong `ops_ref.c` bằng hằng số `(-2147483647 - 1)`.
3.  **Bật debug không in log và lỗi không tìm thấy `dbg_check_gap`:**
    *   *Nguyên nhân:* Gõ nhầm cờ `-DBG` (định nghĩa macro `BG`) thay vì `-DDBG`, và tên hàm/khối `#ifdef` trong `debug.h` chưa khớp.
    *   *Khắc phục:* Dùng đúng cờ `-DDBG` và đồng bộ định nghĩa `dbg_check_gap` trong cùng khối `#ifdef DBG`.
4.  **`C_REF logits` ra giá trị rác ~7.6 triệu dù `gap` và `fc1` đều PASS:**
    *   *Nguyên nhân:* Trong `main.c`, truyền nhầm `gold_logits` vào tham số thứ 7 của `run_layer_ref(...)` thay vì `logits` (khiến mảng `logits` trên stack không bao giờ được ghi) và thiếu dấu `&` ở `pred`.
    *   *Khắc phục:* Sửa lời gọi thành `run_layer_ref(..., logits, &pred)`.

### [Next] Việc tiếp theo
*   [ ] **Nhánh 2 (Tầng 1):** Viết Analytical Profiler trong C/C++ đọc `MODEL_LAYERS[]` và `HwParams` để tính MACs, Tiling, Cycles ước lượng, Peak/Effective GOPs, PE Utilization (%) và kiểm tra fit SRAM.
*   [ ] **Nhánh 2 (Tầng 2):** Dựng mô hình SystemC/TLM và hiệu chuẩn Area/Power bằng số liệu Synthesis thực tế của phần cứng CNN1D.
*   [x] **Mở rộng bài toán:** `gen_c_model.py --model ppg`, `c_ref` khớp từng bit 384 cửa sổ PPG (2026-12-13).
*   [x] **Dilation (2026-12-13):** thêm trường `dilation` vào `LayerConfig` (ngay sau `kw`), `c_ref` khớp từng bit `ppg_v1` (dilation 1-2-4-8). `model/perf` chưa tính phần đệm rộng hơn của layer có dilation.