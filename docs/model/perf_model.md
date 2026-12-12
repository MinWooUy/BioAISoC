# Mô hình Hiệu năng & DSE (`model/perf/` + `model/test/`)

Tài liệu này mô tả cách `BioAISoC` ước lượng số ô (tiling), số chu kỳ theo pha khớp RTL (8 pha cho conv, thêm pha `xs` cho FC), cũng như cách quét PPA / DSE cho các kích thước mảng PE khác nhau.

---

## 1. Kiến trúc đường ống đánh giá

Toàn bộ nhánh hiệu năng đi qua 4 tầng liên tiếp, tách bạch rõ **hình học chia ô**, **mô hình chu kỳ RTL**, **ước lượng PPA** và **công cụ CLI**:

![Hình 1. Luồng dữ liệu của mô hình hiệu năng](figures/perf_flow.png)

*Hình 1. Luồng dữ liệu: `LayerConfig`, `HwParams`, `CostTable` → `eval_layer` (lặp cho từng layer) → `eval_model` → `main_eval` / `run_timing`. Khối tô xanh là lõi mô hình thời gian.*

> Số liệu trong các hình lấy từ `bash scripts/run_timing.sh --array 7x7 --detail` (`PROFILE_RTL_V1`); khi model hoặc profile thay đổi cần cập nhật lại hình.

---

## 2. Bộ chia ô (`tile_planner`)

Nguồn: [`model/perf/include/tile_planner.h`](../../model/perf/include/tile_planner.h), [`model/perf/src/tile_planner.cpp`](../../model/perf/src/tile_planner.cpp).

`plan_layer(const LayerConfig* l, const HwParams* hw)` chia một layer thành các ô khớp đúng cách điều khiển của RTL (`conv1d_layer_top`, `conv1d_layer_controller`, `fmap_writer`):

### 2.1. Quy tắc số hàng mỗi ô (`row_per_tile`)

- Nếu `pool == 1`: cần ghép cặp hàng chẵn cho MaxPool stride 2:
  $$\text{rpt} = \begin{cases} R \mathbin{\&} \sim 1 & \text{nếu } R \ge 2 \\ 1 & \text{nếu } R < 2 \end{cases}$$
- Nếu `pool == 0`: $\text{rpt} = R$ (với $R = \text{pe\_rows}$, $C = \text{pe\_cols}$).

### 2.2. Phân loại ô (`TileKind`) & số output ghi ra mỗi ô (`n_out`)

Thứ tự ưu tiên phân loại trong `kind_of(l)`:

| Thứ tự | Điều kiện | `TileKind` | `n_out` (số phần tử ghi SRAM mỗi ô) |
|---:|---|---|---|
| 1 | `flags & F_OUT_INT32` | `TK_FC_INT32` | `0` (xuất qua đường logits int32) |
| 2 | `flags & F_ROW_COMBINE` | `TK_FC_COMBINE` | `cu` (gộp 3 hàng thành 1 hàng output) |
| 3 | `gap != 0` | `TK_CONV_GAP` | `ru * cu` |
| 4 | `pool != 0` | `TK_CONV_POOL` | `(ru >> 1) * cu` |
| 5 | Mặc định | `TK_CONV` | `ru * cu` |

### 2.3. Gom tối đa 4 nhóm hình dạng ô (`TileShape`)

Đặt $fr = \lfloor \text{out\_len} / \text{rpt} \rfloor$, $lr = \text{out\_len} \bmod \text{rpt}$, $fc = \lfloor \text{cout} / C \rfloor$, $lc = \text{cout} \bmod C$. Thay vì mô phỏng từng ô lẻ, `plan_layer` gom thành tối đa 4 nhóm `TileShape` (bỏ qua nhóm có `count == 0`):

| Nhóm ô | Kích thước `(ru, cu)` | Số lượng `count` |
|---|---|---|
| Ô đầy (Full) | `(rpt, C)` | `fr * fc` |
| Ô thiếu cột (Partial-col) | `(rpt, lc)` | `lc ? fr : 0` |
| Ô thiếu hàng (Partial-row) | `(lr, C)` | `lr ? fc : 0` |
| Ô góc (Corner) | `(lr, lc)` | `(lr && lc) ? 1 : 0` |

Ví dụ `conv3` trên mảng `7×7` có đủ 4 nhóm: `fr = 6, lr = 3, fc = 9, lc = 1` → 54 ô `7×7` + 6 ô `7×1` + 9 ô `3×7` + 1 ô `3×1` = 70 ô (khớp `run_timing --detail`).

![Hình 2. Chia ô conv3 trên mảng 7×7](figures/perf_tiling.png)

*Hình 2. Chia ô `conv3` (45 vị trí × 64 kênh) trên mảng `7×7`; số trong ô là thứ tự duyệt (hàng ngoài, cột trong).*

---

## 3. Mô hình thời gian theo pha (`timing_model`)

Nguồn: [`model/perf/include/timing_model.h`](../../model/perf/include/timing_model.h), [`model/perf/src/timing_model.cpp`](../../model/perf/src/timing_model.cpp).

### 3.1. Công thức pha cho mỗi ô (`tile_phase`)

Với một nhóm ô có kích thước `(ru, cu, k, n_out)`, số hàng mảng PE là `R`, và cấu hình `TimingProfile p`. Ô conv có 8 pha (`xs = 0`); ô FC dùng cùng các pha đó và thêm pha `xs`:

| Pha | Công thức chu kỳ | Ý nghĩa trên RTL |
|---|---|---|
| `load` | $\lceil k / \text{load\_bpc} \rceil \cdot \max(ru, cu) + \text{load\_lat}$ | Nạp IFMap & Weight từ SRAM vào feeder FIFO |
| `launch` | `p->launch` | Trạng thái `S_CORE_START` khởi phát mảng PE |
| `preload` | `cu + p->preload_c` | Nạp trước trọng số/bias vào cột PE |
| `compute` | `k + ru + cu + p->compute_c` | Dòng dữ liệu chạy qua mảng systolic `ru × cu` |
| `drain` | `cu + p->drain_c` | Xả kết quả tích lũy ra khỏi mảng |
| `post` | `R + p->post_c` | Hậu xử lý (requant, ReLU, pool/GAP) |
| `xs` | `p->xs_per_col * cu + p->xs_c` (chỉ FC; conv = 0) | FSM post-PE `xs` của `conv1d_layer_top`: fc1 gộp hàng (`XS_RD → XS_C1 → XS_C2 → XS_COMB`), fc2 xuất int32 (`XS_I32`), 4 chu kỳ mỗi cột |
| `write` | `n_out + p->write_c`; `0` với `TK_FC_INT32` | Ghi FMap đầu ra về SRAM (fc2 tự ghi trong pha `xs`, không qua writer) |
| `handshake` | `p->handshake` | Commit ô hiện tại và phát lệnh cho ô kế tiếp |

*(Lưu ý: $\lceil k / \text{load\_bpc} \rceil$ được cài đặt bằng chia nguyên `(k + load_bpc - 1) / load_bpc`.)*

![Hình 3. Tám pha của một ô conv0 6×7 trên mảng 7×7](figures/perf_tile_phases.png)

*Hình 3. Tám pha của ô đầu tiên `conv0` (`6×7`, `K = 7`, `n_out = 21`) trên mảng `7×7`: tổng 131 chu kỳ, khớp `tb_tile_timing`. Pha `load` chiếm 55/131 chu kỳ.*

### 3.2. Tổng chu kỳ mỗi ô & Tổng chu kỳ mỗi layer (`layer_cycles`)

- **Mọi loại ô (Conv / Pool / GAP / FC)** dùng chung một công thức; với conv thì `xs = 0`:
  - Chế độ tuần tự (`overlap == false`, RTL hiện tại):
    $$\text{total} = \text{load} + \text{launch} + \text{preload} + \text{compute} + \text{drain} + \text{post} + \text{xs} + \text{write} + \text{handshake}$$
  - Chế độ nạp chồng tính (`overlap == true`, giả định cải tiến; chưa đối chiếu RTL):
    $$\text{total} = \max(\text{load}, \text{compute}) + \text{launch} + \text{preload} + \text{drain} + \text{post} + \text{xs} + \text{write} + \text{handshake}$$
- **Tổng chu kỳ toàn layer:**
  $$\text{cycles}_{\text{layer}} = \sum_{j=0}^{n_{\text{shapes}}-1} \text{total}_j \cdot \text{count}_j + \begin{cases} 2 \cdot \text{pad\_next} \cdot \text{cout} + \text{layer\_close} & \text{nếu là Conv / Pool / GAP} \\ \text{fc\_close} + [\text{F\_GAP\_IN}] \cdot \text{gpack\_rows} \cdot \text{k\_len} & \text{nếu là FC} \end{cases}$$
  - Với FC, `gpack_rows · k_len` là trạng thái `L_GPACK` (gói 3 hàng `GAP_lo`, `GAP_hi`, `RR` × `k_len`; fc1 của ECG: 3 × 68 = 204 chu kỳ). `fc_close` là phần điều khiển đầu và cuối layer nằm ngoài các ô (đo được 6 chu kỳ ở cả fc1 và fc2, ở mọi kích thước mảng), đã trừ bước "phát ô kế" mà ô cuối không dùng.
  - Ví dụ fc1 trên mảng `4×4`: 8 ô `3×4`, mỗi ô `278 + 1 + 9 + 78 + 5 + 5 + 17 + 5 + 2 = 400` chu kỳ; layer = `8·400 + 6 + 3·68 = 3,410`, khớp `tb_fc_layers`.

### 3.3. Bộ hệ số mặc định `PROFILE_RTL_V1`

| Khóa (`--set`) | Giá trị `PROFILE_RTL_V1` | Mô tả |
|---|---:|---|
| `load_lat` | `6` | Độ trễ đường nạp loader + FIFO |
| `load_bpc` | `1` | Số byte loader đọc mỗi chu kỳ (`1` = SRAM 8-bit hiện tại; `4` = giả định SRAM 32-bit) |
| `launch` | `1` | Số chu kỳ `S_CORE_START` |
| `preload_c` | `5` | Hằng số cộng thêm của pha `preload` |
| `compute_c` | `3` | Hằng số cộng thêm của pha `compute` |
| `drain_c` | `1` | Hằng số cộng thêm của pha `drain` |
| `post_c` | `1` | Hằng số cộng thêm của pha `post` |
| `write_c` | `1` | Hằng số cộng thêm của pha `write` |
| `handshake` | `2` | Chu kỳ commit + phát ô kế |
| `layer_close` | `5` | Chu kỳ đóng layer Conv |
| `xs_per_col` | `4` | Số chu kỳ FSM `xs` cho mỗi cột (FC) |
| `xs_c` | `1` | Hằng số cộng thêm của pha `xs` (FC) |
| `fc_close` | `6` | Chu kỳ ngoài các ô của layer FC |
| `gpack_rows` | `3` | Số hàng gói ở `L_GPACK` (layer FC có `F_GAP_IN`) |
| `overlap` | `0` (`false`) | `0`: nạp xong mới tính; `1`: nạp chồng tính |

---

## 4. Kết quả kiểm chứng so với RTL & FPGA Board

Toàn bộ số liệu tham chiếu dưới đây là số đo đã xác thực trên RTL `main @ 7457648` (lưu trực tiếp trong `REFS[]` của `model/test/run_timing.cpp` và `model/README.md`). Hai mảng `4×4` và `8×4` là **tập hold-out** cho conv (không dùng để fit hệ số conv). Hệ số FC (`xs_*`, `fc_close`, `gpack_rows`) được rút từ `tb_fc_layers` ở cả 4 mảng `3×3`, `4×4`, `7×7`, `8×4`; với FC, phép kiểm độc lập là tổng board ở `6×8` (mục 4.2).

### 4.1. Layer `conv0..conv3` (so từng layer với RTL / Board)

| Mảng PE | Nguồn đối chiếu | `conv0` | `conv1` | `conv2` | `conv3` | Sai số |
|---|---|---:|---:|---:|---:|---:|
| `7×7` | `[Đo]` Board + `tb_tile_timing` | 21,429 | 104,379 | 124,603 | 113,321 | **0 chu kỳ** |
| `4×4` *(hold-out)* | `[RTL]` `tb_tile_timing` | 29,949 | 161,349 | 194,341 | 194,837 | **0 chu kỳ** |
| `8×4` *(hold-out)* | `[RTL]` `tb_tile_timing` | 22,929 | 141,669 | 171,877 | 164,117 | **0 chu kỳ** |

### 4.2. Tổng 6 layer ECG (so với FPGA Board `[Đo]`)

| Mảng PE | Model (chu kỳ) | Board `[Đo]` (chu kỳ) | Sai lệch |
|---|---:|---:|---:|
| `7×7` | 367,091 | 367,091 | **0.000 %** |
| `6×8` | 347,003 | 347,003 | **0.000 %** |
| `3×3` | 1,097,565 | 1,097,565 | **0.000 %** |

*Trước khi tách pha FC (hằng `fc_oh = 55`), ba sai lệch này là −0.082 %, −0.093 %, −0.005 %.*

### 4.3. Layer `fc1`, `fc2` (so với `tb_fc_layers`)

| Mảng PE | `fc1` `[RTL]` | `fc2` `[RTL]` | Model theo pha | Model cũ (`fc_oh = 55`): `fc1` / `fc2` |
|---|---:|---:|---:|---:|
| `7×7` | 3,137 (board khớp) | 222 (board khớp) | **0 chu kỳ** | −9.53 % / −0.90 % |
| `3×3` | 3,755 | 274 | **0 chu kỳ** | −2.48 % / +12.41 % |
| `4×4` | 3,410 | 219 | **0 chu kỳ** | −5.69 % / +0.46 % |
| `8×4` | 3,442 | 223 | **0 chu kỳ** | −6.57 % / −1.35 % |

Model cũ lệch vì: không có `L_GPACK` (204 chu kỳ ở fc1), không có `R` (pha `post`), coi `xs`/`write` là hằng trong khi chúng tăng theo `cu`, và cộng `fc_oh` cho cả ô `1×1` của fc2 ở `3×3`.

### 4.4. Quy trình kiểm chứng & cập nhật khi RTL thay đổi

![Hình 4. Quy trình kiểm chứng và cập nhật mô hình khi RTL thay đổi](figures/perf_validation.png)

*Hình 4. RTL đổi → đo chu kỳ (`tb_tile_timing` hoặc board) → cập nhật `REFS[]` → `run_timing --detail`. Khớp thì chốt profile mới (`PROFILE_RTL_Vn`) rồi chạy DSE; lệch thì sửa `TimingProfile` (độ trễ pha) hoặc `tile_planner` (cách chia ô) và chạy lại. Mảng hold-out (`4×4`, `8×4`) không dùng để fit hệ số.*

---

## 5. Bộ đánh giá PPA & Kiểm tra vừa phần cứng (`analytical_model`)

Nguồn: [`model/perf/include/ppa_types.h`](../../model/perf/include/ppa_types.h), [`model/perf/include/estimator.h`](../../model/perf/include/estimator.h), [`model/perf/src/analytical_model.cpp`](../../model/perf/src/analytical_model.cpp).

### 5.1. Điều kiện `check_layer_fit(L, hw)`

Một layer bị đánh dấu `fits_hw = false` nếu vi phạm bất kỳ điều kiện nào sau đây:
1. `pe_rows == 0 || pe_cols == 0`
2. `L->pool && hw->pe_rows < 2` (MaxPool stride 2 cần tối thiểu 2 hàng PE)
3. `L->cout > hw->cout_max`
4. `L->k_len > hw->feeder_depth`
5. `L->cout * L->k_len > hw->wgt_depth`
6. `(L->flags & F_ROW_COMBINE) && hw->pe_rows < 3` (`fc1` gộp 3 hàng `GAP_lo`, `GAP_hi`, `RR`)

### 5.2. Các chỉ số tính trong `eval_layer` & `eval_model`

- **MACs:** `pos * cout * k_len` với `pos = (flags & F_ROW_COMBINE) ? 1 : out_len`.
- **Latency (ms):** `(cycles / clk_hz) * 1e3`.
- **Peak GOPs:** `2.0 * (pe_rows * pe_cols) * clk_hz / 1e9`.
- **Effective GOPs:** `2.0 * total_macs / (t_sec * 1e9)`.
- **PE Utilization (%):** `100.0 * macs / (cycles * pe_rows * pe_cols)`.
- **Dung lượng bank IFMAP (`[D]`, theo địa chỉ trong RTL):** mỗi layer đọc tensor vào ở một bank và ghi tensor ra sang bank kia (ping-pong), nên cả hai vùng phải ≤ `ifmap_depth` byte. RTL không báo lỗi khi tràn: địa chỉ ghi bị cắt bit và ghi đè dữ liệu.
  - vào = `(out_len + Kw − 1) · cin`, vì bộ sinh địa chỉ đọc `t·cin + k` với `k < Kw·cin`. fc1 đọc 3 hàng do `L_GPACK` ghi: cùng công thức với `out_len = 3`, `Kw = 1`.
  - ra = `(len_post + 2·pad_next) · cout` với `len_post = out_len/2` khi pool, 1 khi row-combine (`fmap_writer` ghi `(out_pos + pad)·cout + c`, vùng đệm ở hai đầu). fc2 ghi `4·cout + 1` (INT32 + argmax). Layer GAP không ghi.
  - `check_layer_fit` trả `false` khi tràn. `run_perf` gắn thêm nhãn trượt `ifmap` và in dòng "IFMAP overflow".

| Layer | Vào (B) | Ra (B) |
|---|---:|---:|
| conv0 | 366 | 2 944 |
| conv1 | 2 944 | 2 944 |
| conv2 | 2 944 | 3 008 |
| conv3 | 3 008 | 0 |
| fc1 | 204 | 32 |
| fc2 | 32 | 17 |

*Bảng 4a. Vùng cần trong bank IFMAP của mạng ECG. Đỉnh 3 008 / 4 096 B (73.4 %). Vùng ra của conv0..conv2 trùng số byte ghi đo được trong mô phỏng (mục 5.4). Nguồn: `eval_layer`.*

- **Lưu lượng SRAM (`[V]`, khớp mô phỏng RTL, mục 5.4):** cộng theo từng nhóm ô `(count, K, ru, cu, n_out)` của `plan_layer`:
  - đọc = `Σ count · (K·ru + K·cu + 4·cu)`: loader ifmap đọc K byte cho mỗi hàng PE dùng, loader weight đọc K byte cho mỗi cột, bias 32 bit cho mỗi cột.
  - ghi = `Σ count · n_out` (trừ ô GAP: GAP cộng dồn vào thanh ghi, không ghi SRAM) + `2·pad_next·cout` (conv) + đóng gói GAP của fc1 `(gpack_rows − 1)·k_len + min(k_len, gap_channels)` + `4·cout` khi `F_OUT_INT32` + 1 byte khi `F_ARGMAX`.
  - Không tính phần host nạp trọng số / input qua UART (ngoài thời gian suy luận).
- **Diện tích (`[Q]`, fit từ Quartus, mục 5.3):**
  - `est_lut = base_ctrl_lut + pes * lut_per_pe` (đơn vị: logic element của MAX 10)
  - `est_dsp = base_dsp + pes * dsp_per_pe` (đơn vị: bộ nhân 9-bit)
  - `est_bram_blocks` (`[Q]`, số M9K) đếm theo từng bộ nhớ của RTL, mỗi bộ nhớ chiếm số block nguyên (`B` = 1024 byte, tức M9K ở độ rộng 8 bit):
    `2·⌈ifmap_depth/B⌉ + 2·⌈wgt_depth/B⌉ + ⌈4·bias_depth/B⌉ + (R + C)·⌈feeder_depth/B⌉ + bram_misc_blocks + bram_skew_per_row·max(0, R − 2)`
- **Công suất & năng lượng (`[Q]`, fit từ Quartus Power Analyzer, mục 5.3):**
  - `avg_power_mw = p_static_mw + p_io_mw + (p_dyn_base_mw + pes * p_dyn_per_pe_mw) * clk_hz / f_ref_hz`
  - `energy_uj = avg_power_mw * latency_ms` (mW × ms = µJ)
  - Công suất không phụ thuộc số MAC hay byte SRAM: Power Analyzer ở chế độ vectorless cho một con số cố định theo mạch, không theo workload.

### 5.3. Hiệu chuẩn diện tích & công suất từ Quartus

Số liệu lấy từ báo cáo Quartus Prime Lite 18.1 (10M50DAF484C7G) của 3 bản build đã chạy board, lưu trong repo seminar của nhóm (`docs/quartus/3x3/`, `docs/quartus/6x8/`, `rtl/cnn1d/output_files/` cho 7×7). Công suất là kết quả Power Analyzer ở chế độ vectorless (toggle mặc định 12.5 %, Quartus tự đánh giá độ tin cậy "Low").

| Mảng | PE | LE | Bộ nhân 9-bit | Fmax Slow 85°C (MHz) | Core static (mW) | I/O (mW) | Core dynamic @50 MHz (mW) | Nguồn |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| 3×3 | 9 | 18 683 | 8 | 55.42 | 90.45 | 8.76 | 110.97 | `fit/sta.summary`, ảnh Power Analyzer 27/11 |
| 6×8 | 48 | 43 221 | 8 | 54.83 | 91.16 | 8.76 | 260.18 | `fit/sta/pow.summary` |
| 7×7 | 49 | 41 353 | 8 | 50.21 | 91.03 | 8.76 | 232.38 | `fit.rpt`, `sta.rpt`, `pow.rpt` đầy đủ |

*Bảng 5. Tài nguyên, fmax và công suất của 3 bản build. Nguồn: báo cáo Quartus 18.1 Lite.*

Hệ số fit bình phương tối thiểu theo số PE:

| Hệ số `CostTable` | Giá trị | Cách lấy | Sai số trên 3 bản build |
|---|---:|---|---:|
| `base_ctrl_lut` / `lut_per_pe` | 13 347 / 596.4 LE | fit `LE = a + b·PE` | ≤ 2.9 % |
| `base_dsp` / `dsp_per_pe` | 8 / 0 | không đổi ở cả 3 bản; bộ nhân PE (Wallace / Baugh-Wooley) làm bằng logic | 0 |
| `p_static_mw` / `p_io_mw` | 90.9 / 8.76 mW | trung bình 3 bản | ≤ 0.5 % |
| `p_dyn_base_mw` / `p_dyn_per_pe_mw` | 80.7 / 3.41 mW | fit `P_dyn = a + b·PE` tại 50 MHz | ≤ 6.6 % |

*Bảng 6. Hệ số diện tích và công suất trong `main_eval.cpp`. Nguồn: fit từ Bảng 5.*

| Mảng | LE model | LE Quartus | Sai số | Power model (mW) | Power Quartus (mW) | Sai số |
|---|---:|---:|---:|---:|---:|---:|
| 3×3 | 18 715 | 18 683 | +0.2 % | 211.1 | 210.19 | +0.4 % |
| 6×8 | 41 974 | 43 221 | −2.9 % | 344.0 | 360.10 | −4.5 % |
| 7×7 | 42 571 | 41 353 | +2.9 % | 347.5 | 332.17 | +4.6 % |

*Bảng 7. Model sau hiệu chuẩn so với Quartus. Nguồn: `run_perf --format csv` và Bảng 5.*

**Số block M9K.** Bảng *Fitter RAM Summary* của bản 7×7 liệt kê 27 bộ nhớ, tổng 63 M9K:

| Bộ nhớ RTL | Kích thước | Số lượng | M9K | Phụ thuộc |
|---|---|---:|---:|---|
| `u_ifmap_mem` bank 0/1 | 4096 × 8 | 2 | 8 | `ifmap_depth` |
| `u_wgt_mem` bank 0/1 | 16384 × 8 | 2 | 32 | `wgt_depth` |
| `bias_mem` | 256 × 32 | 1 | 1 | `bias_depth` |
| `preshift_mem`, `shift_mem` ×2 | 64 × 8 | 3 | 3 | cố định |
| FIFO lane `ifmap_feeder` | 1024 × 8 | R = 7 | 7 | R, `feeder_depth` |
| FIFO lane `weight_feeder` | 1024 × 8 | C = 7 | 7 | C, `feeder_depth` |
| Trễ skew lane ifmap 2..6 (`altshift_taps`) | 2–5 × 6–22 bit | R − 2 = 5 | 5 | R |
| **Tổng** | | 27 | **63** | |

*Bảng 8. Phân bổ M9K của bản 7×7. Nguồn: `cnn1d.fit.rpt`, mục Fitter RAM Summary.*

- Mỗi bộ nhớ chiếm ít nhất 1 M9K dù rất nhỏ (thanh ghi trễ skew chỉ 6–132 bit vẫn tốn nguyên 1 block).
- Bản 3×3 chỉ có memory bits trong summary: 386 560 bit = 9 728 (bias + RAM nhỏ) + 327 680 (bank) + 6 × 8 192 (FIFO), tức 50 M9K và không có thanh ghi trễ nào bị đưa vào M9K. Model cho 51 (+1), vì luôn tính R − 2 block trễ skew. Việc Quartus có đưa thanh ghi trễ vào M9K hay không là heuristic của bước tổng hợp, nên model chọn trường hợp nhiều hơn.
- Bản 6×8 không còn bảng RAM: model cho 62 M9K, chưa đối chiếu được.
- Trong khoảng 1×1..9×9, số M9K từ 46 đến 69, luôn dưới 182 của 10M50, nên BRAM không phải ràng buộc chặn.

Lưu ý khi dùng:
- Theo bảng phân bổ theo khối của bản 7×7, riêng `pe_array` chiếm 16 197 LE (khoảng 331 LE/PE) và 69 mW. Phần còn lại của hệ số 596.4 LE/PE là logic tăng theo kích thước mảng nằm ngoài PE (partial-sum manager, scan mux, feeder).
- 6×8 (48 PE) tốn nhiều LE hơn 7×7 (49 PE), nên LE còn phụ thuộc riêng vào số hàng/cột. Cần thêm bản build để fit dạng `a + b·PE + c·R + d·C`.
- Công suất vectorless giả định mọi nút đảo 12.5 % suốt thời gian chạy. Mạch đang LOAD-BOUND (PE nghỉ khoảng 80 % chu kỳ) nên phần động nhiều khả năng bị ước lượng cao. Muốn chính xác hơn cần cho Power Analyzer đọc VCD/SAF từ mô phỏng gate-level.
- Fmax 50.21–55.42 MHz, nên các tần số trên khoảng 50 MHz không dùng được; `run_perf` mặc định chặn ở `--fmax 50.21`.

### 5.4. Kiểm chứng lưu lượng SRAM bằng mô phỏng RTL

Bản sao của `tb_tile_timing` (conv0..conv3) và `tb_fc_layers` (fc1, fc2) được thêm bộ đếm chỉ đọc tín hiệu, không sửa RTL: số chu kỳ có `ifmap_ld_rd_en`, `wgt_sram_rd_en`, `o_bias_rd_en` (đọc) và `wr_en_w`, `pad_wr_en`, `pack_wr_en`, `i32_wr_en`, `pred_wr_en` (ghi vào SRAM ifmap). Chạy bằng Icarus Verilog; mọi lần chạy đều `ALL TESTS PASSED` (output khớp golden).

| Layer | Mảng | Đọc (model) | Đọc (mô phỏng) | Ghi (model) | Ghi (mô phỏng) |
|---|---|---:|---:|---:|---:|
| conv0 | 3×3 | 46 800 | 46 800 | 2 944 | 2 944 |
| conv0 | 4×8 | 20 880 | 20 880 | 2 944 | 2 944 |
| conv0 | 7×7 | 18 120 | 18 120 | 2 944 | 2 944 |
| conv1 | 7×7 | 152 640 | 152 640 | 2 944 | 2 944 |
| conv2 | 7×7 | 182 400 | 182 400 | 3 008 | 3 008 |
| conv3 | 7×7 | 174 208 | 174 208 | 0 | 0 |
| fc1 | 3×3 | 4 548 | 4 548 | 232 | 232 |
| fc1 | 4×8 | 3 120 | 3 120 | 232 | 232 |
| fc1 | 7×7 | 3 324 | 3 324 | 232 | 232 |
| fc2 | 3×3 | 208 | 208 | 17 | 17 |
| fc2 | 4×8 | 176 | 176 | 17 | 17 |
| fc2 | 7×7 | 176 | 176 | 17 | 17 |

*Bảng 9. Byte đọc / ghi SRAM mỗi lần suy luận, model so với bộ đếm trong mô phỏng RTL. Nguồn: `run_perf` (`eval_layer`) và log mô phỏng ngày 2026-12-12; fc1, fc2 lặp 4 nhịp cho cùng kết quả.*

- Số byte ghi của conv0..conv2 (2 944 / 2 944 / 3 008) cũng trùng số byte mà testbench gốc so với golden (output đã đệm).
- Công thức cũ (`out_len·cin·col_tiles + cout·k_len·row_tiles`) bỏ sót việc loader đọc lại cả cửa sổ K = Kw·Cin cho mỗi vị trí output, nên thấp hơn thực tế: 6×5 cũ 374.1 KB, mới 621.2 KB mỗi lần suy luận.

---

## 6. Tham chiếu CLI các công cụ

### 6.1. `scripts/run_timing.sh` (`model/test/run_timing.cpp`)

| Tùy chọn | Mặc định | Chức năng |
|---|---|---|
| `--array RxC[,RxC,...]` | `7x7` | Chọn một hoặc nhiều mảng PE (có thể lặp lại cờ nhiều lần) |
| `--clk MHZ` | `50` | Xung nhịp dùng để quy đổi chu kỳ sang `ms` |
| `--bpc W` | `1` | Ghi đè `load_bpc = W` (byte/chu kỳ) |
| `--overlap` | tắt | Bật chế độ nạp chồng tính (`overlap = 1`) |
| `--set KEY=VAL` | — | Đổi trực tiếp một hệ số trong `TimingProfile` |
| `--keys` | — | Liệt kê tất cả `KEY` và giá trị hiện tại rồi thoát |
| `--detail` | tắt | In thêm bảng phân rã 9 pha (8 pha + `xs`) cho từng nhóm `TileShape` |
| `--sweep` | tắt | Chỉ in 1 dòng tổng cho mỗi mảng để so sánh nhanh |
| `--format text\|md\|csv` | `text` | Định dạng xuất màn hình (`table_print.h`) |
| `--csv FILE` | — | Ghi song song bảng layer dạng CSV thô ra file |

*Ghi chú:* Khi `TimingProfile` giữ nguyên `PROFILE_RTL_V1`, `run_timing` tự động đối chiếu với bảng `REFS[]` và hiện thêm cột số đo thực tế (`Do`) cùng sai lệch.

### 6.2. `scripts/run_perf.sh` (`model/perf/src/main_eval.cpp`)

| Tùy chọn | Mặc định | Chức năng |
|---|---|---|
| `--format text\|md\|csv` | `text` | Ở `text`/`md` in 4 phần: `[1] HARDWARE DECISION` (quét mảng `1×1..9×9` × tần số theo ràng buộc, chỉ in cấu hình đạt; bảng OPTIONS theo 7 mục tiêu; WINNER), `[2] METRIC DASHBOARD` và `[3] PER-LAYER DETAIL` của WINNER, `[4] SUMMARY` (kết luận, mức tin cậy, lệnh chạy lại). Ở `csv` chỉ xuất bảng quét đủ ứng viên, cột `check` ghi `PASS` hoặc lý do trượt. |
| `--freqs F1,F2,...` | `50` | Danh sách tần số (MHz) để quét, tối đa 8. Mặc định chỉ 50 MHz vì đó là tần số duy nhất đã chạy trên board. |
| `--lat-max MS` | `10` | Latency tối đa mỗi lần suy luận. |
| `--fps-min N` | `0` | Throughput tối thiểu (inf/s). |
| `--pwr-max MW` | `1000` | Công suất tối đa (mW), dùng số `[Q]`. |
| `--lut-max N` | `44784` | Số logic element tối đa, mặc định 90 % của 49 760 LE (10M50) để chừa chỗ route. Dùng số `[Q]`. |
| `--dsp-max N` | `288` | Số bộ nhân 9-bit tối đa của 10M50. |
| `--bram-max N` | `182` | Số block M9K tối đa của 10M50. |
| `--ifmap-depth N` | `4096` | Byte mỗi bank IFMAP (1..65535). Đổi cả số M9K; nhỏ hơn đỉnh của mạng thì mọi cấu hình trượt `ifmap`. |
| `--fmax MHZ` | `50.21` | Tần số tối đa; mặc định là fmax nhỏ nhất trong 3 bản build (7×7). Ứng viên vượt bị đánh dấu `fmax`. |
| `--objective KEY` | `minpe` | Mục tiêu chọn WINNER: `minpe` (đạt ràng buộc với ít PE nhất), `lat`, `fps`, `pwr`, `eeff`, `aeff`, `smart` (đạt latency, công suất nhỏ nhất). |

Mục tiêu mặc định `minpe` chỉ dựa trên số đã kiểm chứng: số PE là số đếm, latency khớp RTL/board. Các mục tiêu `pwr`, `eeff`, `aeff`, `smart` xếp hạng theo ước lượng `[Q]` (LE, công suất); bảng OPTIONS đánh dấu chúng bằng `(*)` và phần SUMMARY ghi chú khi chọn chúng. SUMMARY cũng báo khi WINNER là mảng chưa đo (ngoại suy công thức) hoặc tần số khác 50 MHz (chưa chạy trên board).

Cột `Src` của dashboard: `[V]` khớp RTL/board từng chu kỳ, `[D]` suy ra từ `[V]`, `[Q]` fit từ báo cáo Quartus của 3 bản build (mục 5.3), `[A]` mô hình phân tích chưa hiệu chuẩn, `[S]` spec.

---

## 7. Giới hạn hiện tại & Các điểm cần hoàn thiện tiếp

Người dùng cần nắm rõ 4 giới hạn kỹ thuật sau khi dùng số liệu từ `model/perf/` cho báo cáo hoặc quyết định thiết kế:

1. **`--bpc` / `--overlap` và FC có `pad_next` chưa được đối chiếu RTL:**
   - FC giờ dùng chung công thức pha với conv nên `--bpc`, `--overlap` cũng tác động lên FC, nhưng cả hai chế độ đều là giả định cải tiến, chưa có RTL để đo.
   - `layer_cycles` không cộng phần đệm `2 · pad_next · cout` cho FC. RTL có đường `L_GSWAP → L_PAD`, nhưng W1 có `pad_next = 0` ở cả fc1 và fc2 nên chưa đo được trường hợp này.
2. **Kiểm tra an toàn khi `lp->n_shapes == 0` (`timing_model.cpp:42-43`):**
   - Hiện `layer_cycles` đọc `lp->shapes[0].kind` trước khi kiểm tra `lp->n_shapes > 0`; dù `shapes[4]` đã zero-init trong `plan_layer`, nên đảo thứ tự kiểm tra để chặt chẽ hơn.
3. **Bộ nhớ:**
   - `check_layer_fit` đã kiểm tra tràn bank IFMAP (mục 5.2). Công thức theo địa chỉ RTL; chưa có testbench cố ý cho tràn để xem RTL ghi đè.
   - Lưu lượng SRAM đã khớp mô phỏng RTL (mục 5.4); chưa tính phần host nạp dữ liệu qua UART.
4. **Diện tích & công suất mới hiệu chuẩn từ 3 bản build (`[Q]`, mục 5.3):**
   - LE lệch tối đa 2.9 %, công suất tối đa 6.6 % so với Quartus. Các mảng khác 3×3, 6×8, 7×7 là ngoại suy tuyến tính theo số PE.
   - Công suất là số vectorless độ tin cậy "Low", chưa phải số đo trên board hay từ toggle mô phỏng.
   - Số M9K khớp 7×7 (63), lệch +1 ở 3×3, chưa đối chiếu được ở 6×8.
   - Lưu lượng SRAM vẫn là ước lượng `[A]`.
