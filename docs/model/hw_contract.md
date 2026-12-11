# Hợp đồng Phần cứng (`hw_contract`) & Bộ tham chiếu C (`c_ref`)

Tài liệu này mô tả chi tiết hợp đồng toán học, bố trí bộ nhớ, cấu trúc mô tả layer và luồng chạy của nhánh kiểm chứng bit-exact (`model/c_ref/` + `model/scripts/gen_c_model.py`).

**Nguồn chân lý duy nhất (Single Source of Truth):** [`model/c_ref/include/hw_contract.h`](../../model/c_ref/include/hw_contract.h) — được dùng chung bởi cả nhánh `c_ref` và nhánh `perf` (`tile_planner`, `timing_model`, `analytical_model`).

---

## 1. Kiểu dữ liệu & Bố trí bộ nhớ (Memory Layout)

### 1.1. Quy ước kiểu dữ liệu

| Thành phần | Kiểu C | Miền giá trị / Ghi chú |
|---|---|---|
| Input / Output Feature Map (FMap) | `int8_t` | Sau ReLU + clamp nằm trong `[0, 127]` (input ban đầu như `z_q` hoặc `rr_q` là `int8_t` có dấu) |
| Weight | `int8_t` | Trọng số lượng tử hóa 8-bit có dấu |
| Bias | `int32_t` | Đã gộp BatchNorm (BN folded) theo từng kênh `Cout` |
| `shift` / `preshift` | `int8_t` | Theo từng kênh `Cout`, bắt buộc thuộc `[0, 31]` (`HW_SHIFT_MAX = 31`) |
| GAP output | `uint16_t` | Tổng tích lũy trực tiếp trên toàn chiều dài thời gian `out_len`, **chưa chia** cho `out_len` |
| Logits (`F_OUT_INT32`) | `int32_t` | Tích lũy thô không requant / không ReLU |
| ArgMax (`F_ARGMAX`) | `uint8_t` | Chỉ số lớp có logit lớn nhất; khi hòa (tie) chọn chỉ số nhỏ nhất |

### 1.2. Bố trí bộ nhớ (Layout)

- **Activation FMap — Channel-last `X[t][c]`:**
  - Mỗi bước thời gian `t` lưu liên tiếp `Cin` kênh.
  - Đầu ra của mỗi layer Conv1D được **đệm sẵn `pad_next` hàng `0` ở cả hai đầu** (`head` và `tail`) để layer kế tiếp đọc trực tiếp không cần copy lại.
  - Với layer đầu tiên (`conv0`, `Kw = 7`), chương trình gọi (`main.c`) tự đệm `3` số `0` ở đầu và cuối trước khi chạy.
- **Weight — `[Cout][K]` với `K = Kw * Cin`:**
  - Chỉ số phẳng: `w_idx = o * K + (j * Cin + i)` với `0 <= j < Kw`, `0 <= i < Cin`.
  - Lưu ý: `weights.h` của thư mục export (mặc định `ml/export/ecg_seminar/`) lưu trọng số Conv theo thứ tự `[Cout][Cin][Kw]`; script `gen_c_model.py` tự động chuyển vị (`transpose(0, 2, 1)`) sang `[Cout][Kw][Cin]` rồi trải phẳng thành `[Cout * K]`.
- **Ánh xạ Fully Connected (FC) lên mảng PE Conv1D:**
  - FC dùng chung kiến trúc mảng PE với Conv1D bằng cách đặt `Kw = 1` và `k_len = Cin`.

---

## 2. Quy ước toán học Bit-Exact

### 2.1. Requantization bằng dịch phải làm tròn (`hw_rshift_round`)

Phần cứng không dùng hệ số nhân cố định `M`, mà chỉ dùng dịch phải làm tròn kiểu **Round Half Up** theo từng kênh `Cout`:

```c
#define HW_SHIFT_MAX 31

static inline int64_t hw_rshift_round(int64_t acc, int8_t s) {
    if (s <= 0)  return acc;
    if (s >= 32) return 0;
    return (acc + (1LL << (s - 1))) >> s;
}
```

- Miền hợp lệ của hợp đồng: `0 <= s <= 31` (kiểm tra bằng `hw_shift_is_valid(s)`). **Không cho phép shift âm** (không có dịch trái).
- Xử lý biên khớp 100% với RTL (`conv1d_post_process.v` và `rsr40` trong `conv1d_layer_top.v`): `s <= 0` giữ nguyên `acc`, `s >= 32` trả về `0`.

### 2.2. Activation & Bão hòa (`hw_relu_clamp_i8`)

```c
static inline int8_t hw_relu_clamp_i8(int64_t val) {
    if (val < 0)   return 0;
    if (val > 127) return 127;
    return (int8_t)val;
}
```

- Đường chạy layer trong RTL nối cứng `i_post_relu = 1'b1`, nên đầu ra sau requant luôn gộp ReLU và bão hòa trong `[0, 127]`.
- Chế độ tắt ReLU `[-127, 127]` trong `conv1d_post_process.v` chỉ thuộc lệnh `CONFIG_POST` cũ, **không thuộc hợp đồng này**.

### 2.3. Quy trình tính toán cho 3 dạng layer trong `ops_ref.c`

Hàm `run_layer_ref(...)` xử lý chính xác 3 nhánh:

1. **Conv1D chuẩn (`flags == F_NONE`):**
   - Với mỗi vị trí `t ∈ [0, out_len)` và kênh `o ∈ [0, cout)`:
     $$\text{acc} = \text{bias}[o] + \sum_{k=0}^{K-1} W[o, k] \cdot X_{\text{win}}[t, k]$$
     $$y = \text{hw\_relu\_clamp\_i8}(\text{hw\_rshift\_round}(\text{acc}, \text{shift}[o]))$$
   - Tùy chọn hậu xử lý gắn liền:
     - `gap == 1`: cộng dồn `out_gap[o] += y` (dạng `uint16_t`, không chia).
     - `pool == 1`: MaxPool stride 2, ghi `max(y[2m], y[2m+1])` vào vị trí `dst_t = (t / 2) + pad_next`.
     - Mặc định: ghi `y` vào vị trí `dst_t = t + pad_next`.

2. **FC1 kết hợp nhánh phụ (`F_ROW_COMBINE | F_GAP_IN`):**
   - Dùng cho ECG để gộp 64 đặc trưng GAP (`uint16_t`) từ `conv3` với 4 đặc trưng RR (`int8_t`) bên ngoài:
     $$\text{acc}_g = \sum_{i=0}^{N_{\text{gap}}-1} W[o, i] \cdot \text{in\_gap}[i], \qquad \text{acc}_r = \sum_{i=0}^{N_{\text{aux}}-1} W[o, N_{\text{gap}}+i] \cdot \text{in\_aux}[i]$$
     $$\text{out}[o] = \text{hw\_relu\_clamp\_i8}\!\Big(\text{hw\_rshift\_round}\big(\text{hw\_rshift\_round}(\text{acc}_g, \text{preshift}[o]) + \text{acc}_r + \text{bias}[o],\; \text{shift}[o]\big)\Big)$$
   - Trên phần cứng, 16-bit `in_gap` được tách thành 2 hàng byte (`GAP_lo`, `GAP_hi`) và nhánh phụ `RR` nằm ở hàng thứ 3 → vì vậy `out_len = 3` và yêu cầu mảng PE có `pe_rows >= 3`.

3. **FC2 xuất logits & phân lớp (`F_OUT_INT32 | F_ARGMAX`):**
   - Tính tích lũy `int32_t` trực tiếp (không `shift`, không ReLU):
     $$\text{out\_i32}[o] = \text{bias}[o] + \sum_{i=0}^{K-1} W[o, i] \cdot \text{in\_fmap}[i]$$
   - Nếu bật `F_ARGMAX`, chọn chỉ số `o` đầu tiên đạt giá trị lớn nhất (tie-break theo chỉ số nhỏ hơn).

---

## 3. Cấu trúc dữ liệu & Cờ cấu hình

### 3.1. Bitmask `flags`

| Macro | Giá trị | Ý nghĩa |
|---|---:|---|
| `F_NONE` | `0x00` | Layer Conv1D chuẩn: Requant + ReLU + clamp `[0, 127]` |
| `F_OUT_INT32` | `0x01` | Xuất trực tiếp `int32_t` (bỏ qua requant/ReLU, `shift = NULL`) |
| `F_ARGMAX` | `0x02` | Tính thêm chỉ số lớp lớn nhất `uint8_t` (dùng kèm `F_OUT_INT32`) |
| `F_ROW_COMBINE` | `0x04` | Gộp 3 hàng PE (`GAP_lo`, `GAP_hi`, `AUX/RR`), cần `preshift` và `pe_rows >= 3` |
| `F_GAP_IN` | `0x08` | Đọc đầu vào chính từ thanh ghi GAP `uint16_t` on-chip thay vì FMap SRAM |

### 3.2. Struct `LayerConfig`

```c
typedef struct {
    const char *name;
    uint16_t out_len;      // Số vị trí đầu ra trước pool / số hàng vào cho row_combine
    uint16_t cout;         // Số kênh đầu ra
    uint16_t cin;          // Số kênh đầu vào (window_step)
    uint16_t kw;           // Kích thước kernel (FC đặt kw = 1)
    uint16_t k_len;        // kw * cin
    uint8_t  pool;         // 1: MaxPool stride 2; 0: không pool
    uint8_t  gap;          // 1: tích lũy GAP uint16_t; 0: không
    uint8_t  pad_next;     // Số hàng 0 đệm ở mỗi đầu cho layer kế tiếp
    uint8_t  flags;        // Bitmask F_*

    uint16_t gap_channels; // Số kênh GAP (0 nếu không bật F_GAP_IN)
    uint16_t aux_channels; // Số kênh phụ như RR (0 nếu không có)

    const int8_t  *weights;  // [cout * k_len]
    const int32_t *bias;     // [cout]
    const int8_t  *shift;    // [cout] (NULL khi F_OUT_INT32)
    const int8_t  *preshift; // [cout] (chỉ dùng cho F_ROW_COMBINE, còn lại NULL)
} LayerConfig;
```

### 3.3. Struct `HwParams`

```c
typedef struct {
    uint8_t  pe_rows;      // Số hàng mảng PE (R)
    uint8_t  pe_cols;      // Số cột mảng PE (C)
    uint32_t clk_hz;       // Tần số xung nhịp (Hz)
    uint16_t ifmap_depth;  // Dung lượng 1 bank IFMap SRAM (bytes, ping-pong 2 bank)
    uint16_t wgt_depth;    // Dung lượng 1 bank Weight SRAM (bytes, ping-pong 2 bank)
    uint16_t feeder_depth; // Độ sâu FIFO nạp dữ liệu (giới hạn k_len tối đa)
    uint16_t cout_max;     // Số kênh đầu ra tối đa của phần cứng
    uint16_t bias_depth;   // Dung lượng bảng bias (phần tử int32_t, mặc định 256)
} HwParams;
```

---

## 4. Mạng ECG hiện tại (`model/ecg/generated/model_graph.h`)

Được sinh tự động bởi `model/scripts/gen_c_model.py` từ `ml/export/ecg_seminar/weights.h`:

| Layer | `out_len` | `cout` | `cin` | `kw` | `k_len` | `pool` | `gap` | `pad_next` | `flags` |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---|
| `conv0` | 360 | 16 | 1 | 7 | 7 | 1 | 0 | 2 | `F_NONE` |
| `conv1` | 180 | 32 | 16 | 5 | 80 | 1 | 0 | 1 | `F_NONE` |
| `conv2` | 90 | 64 | 32 | 3 | 96 | 1 | 0 | 1 | `F_NONE` |
| `conv3` | 45 | 64 | 64 | 3 | 192 | 0 | 1 | 0 | `F_NONE` |
| `fc1` | 3 | 32 | 68 | 1 | 68 | 0 | 0 | 0 | `F_ROW_COMBINE \| F_GAP_IN` (`gap=64, aux=4`) |
| `fc2` | 1 | 4 | 32 | 1 | 32 | 0 | 0 | 0 | `F_OUT_INT32 \| F_ARGMAX` |

**Cơ chế kiểm tra hợp đồng kép:**
- Lúc sinh code: `gen_c_model.py` báo `ValueError` ngay nếu bất kỳ `shift`/`preshift` nào nằm ngoài `[0, 31]`.
- Lúc chạy `c_ref`: `main.c` gọi `check_shift_contract()` trước khi chạy inference và dừng với mã lỗi `1` nếu vi phạm.

---

## 5. Cách biên dịch, chạy và kiểm chứng `c_ref`

### 5.1. Yêu cầu dữ liệu

`main.c` đọc 4 file nhị phân của nhịp mẫu `rec101_93600` (beat 0) trong thư mục golden (`argv[1]`, mặc định `ml/export/ecg_seminar/golden/`):
- `rec101_93600_beat_z_q.bin` (`360` bytes, `int8_t`)
- `rec101_93600_beat_rr_q.bin` (`4` bytes, `int8_t`)
- `rec101_93600_beat_logits.bin` (`16` bytes, 4 × `int32_t`)
- `rec101_93600_beat_pred.bin` (`1` byte, `uint8_t`)

*(Thư mục `ml/export/*/` không commit; lấy bằng `SEMINAR_ROOT=<repo seminar> bash scripts/fetch_seminar_export.sh`, nguồn gốc xem [`origin.md`](../origin.md).)*

### 5.2. Lệnh biên dịch & chạy

```bash
export PATH="/c/msys64/ucrt64/bin:$PATH"
mkdir -p build

# Chạy chuẩn (tắt macro debug)
g++ -O2 \
    -Imodel/c_ref/include -Imodel/common/include -Imodel/ecg/generated \
    model/c_ref/src/ops_ref.c model/c_ref/src/main.c \
    -o build/sim_ecg.exe && ./build/sim_ecg.exe

# Chạy kèm macro debug trung gian (model/common/include/debug.h)
g++ -O2 -DDBG \
    -Imodel/c_ref/include -Imodel/common/include -Imodel/ecg/generated \
    model/c_ref/src/ops_ref.c model/c_ref/src/main.c \
    -o build/sim_ecg.exe && ./build/sim_ecg.exe
```

> Lưu ý: Từ ngày `2026-12-09`, `debug.h` đã chuyển sang `model/common/include/`, nên lệnh biên dịch **bắt buộc** có `-Imodel/common/include`.

### 5.3. Macro debug trong `model/common/include/debug.h`

Khi bật `-DDBG`, có thể dùng 3 macro sau trong `main.c` (khi tắt `-DDBG`, cả 3 được biên dịch thành `do {} while (0)` không tốn chi phí):

- `DBG_LOG_LAYER(idx, L)` — in thông số hình học và `flags` của layer thứ `idx`.
- `DBG_CHECK_I8(name, got, gold_path, n)` — so từng byte `int8_t` với file golden và in tối đa 5 vị trí sai đầu tiên.
- `DBG_CHECK_GAP(got, gold_path, n)` — so mảng `uint16_t` GAP với file golden `int32_t`.

### 5.4. Kết quả kiểm chứng đã ghi nhận (`[Đo]` từ `model/README.md`)

Trên mẫu ECG `rec101_93600` (beat 0):
- `[DBG] gap : PASS (0/64 errors)`
- `[DBG] fc1 : PASS (0/32 errors)`
- `C_REF logits: [3495, 296, -4674, -4022]  prediction = 0` — khớp **100% bit-exact** với `GOLD`.
