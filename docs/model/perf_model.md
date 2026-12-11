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
- **Diện tích ước lượng (`[Suy ra]` theo `CostTable`):**
  - `est_lut = base_ctrl_lut + pes * lut_per_pe`
  - `est_dsp = pes * dsp_per_pe`
  - `est_bram_blocks = ceil((2 * ifmap_depth + 2 * wgt_depth + 4 * bias_depth) * 8 / 1024 / bram_kb_per_block)`
- **Năng lượng & Công suất (`[Suy ra]` theo `CostTable`):**
  - `e_dyn_pj = total_macs * e_mac_pj + tot_rd * e_sram_rd_pj_per_b + tot_wr * e_sram_wr_pj_per_b`
  - `e_stat_uj = p_static_mw * latency_ms`
  - `energy_uj = e_stat_uj + e_dyn_pj * 1e-6`
  - `avg_power_mw = energy_uj / latency_ms`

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
| `--format text\|md\|csv` | `text` | Định dạng xuất bảng. Ở `text`/`md` in bảng chi tiết mảng `4×8 @ 50 MHz` + bảng sweep `1×1..9×9`; ở `csv` chỉ xuất bảng sweep `1×1..9×9`. |

---

## 7. Giới hạn hiện tại & Các điểm cần hoàn thiện tiếp

Người dùng cần nắm rõ 4 giới hạn kỹ thuật sau khi dùng số liệu từ `model/perf/` cho báo cáo hoặc quyết định thiết kế:

1. **`--bpc` / `--overlap` và FC có `pad_next` chưa được đối chiếu RTL:**
   - FC giờ dùng chung công thức pha với conv nên `--bpc`, `--overlap` cũng tác động lên FC, nhưng cả hai chế độ đều là giả định cải tiến, chưa có RTL để đo.
   - `layer_cycles` không cộng phần đệm `2 · pad_next · cout` cho FC. RTL có đường `L_GSWAP → L_PAD`, nhưng W1 có `pad_next = 0` ở cả fc1 và fc2 nên chưa đo được trường hợp này.
2. **Kiểm tra an toàn khi `lp->n_shapes == 0` (`timing_model.cpp:42-43`):**
   - Hiện `layer_cycles` đọc `lp->shapes[0].kind` trước khi kiểm tra `lp->n_shapes > 0`; dù `shapes[4]` đã zero-init trong `plan_layer`, nên đảo thứ tự kiểm tra để chặt chẽ hơn.
3. **Ước lượng truy cập SRAM & kiểm tra fit IFMap còn giản lược (`analytical_model.cpp:11-41, 74-79`):**
   - `sram_rd_bytes` hiện dùng `in_bytes = out_len * cin` (chưa phản ánh việc loader đọc lặp cửa sổ trượt theo `Kw`).
   - `check_layer_fit` chưa kiểm tra tràn dung lượng `ifmap_depth` (cần bổ sung cho các mạng có `out_len * cin` lớn).
4. **Hệ số diện tích & công suất trong `main_eval.cpp` mới là ước lượng tạm (`[Suy ra]`):**
   - Các hằng số trong `CostTable` (`1800 LUT`, `120 LUT/PE`, `80 mW` tĩnh, `1.5 pJ/MAC`, `5/6 pJ/B` SRAM) hiện là giá trị placeholder mức FPGA, **chưa** được hiệu chuẩn từ Quartus synthesis / Power Analyzer hay ASIC synthesis. Khi báo cáo, chỉ dùng số **chu kỳ / latency** làm số đã kiểm chứng; số LUT/Energy/Power cần ghi rõ là ước lượng mô hình cho tới khi hoàn thành hiệu chuẩn ở các mốc tiếp theo.
