# Hợp đồng phần cứng

[`model/c_ref/include/hw_contract.h`](../../model/c_ref/include/hw_contract.h) là nguồn duy nhất cho quy ước giữa phần mềm và RTL.
Bản C (`model/c_ref`), mô hình hiệu năng (`model/perf`) và bộ sinh code (`model/scripts/gen_c_model.py`) đều theo file này.

## 1. Kiểu dữ liệu

| Thành phần | Kiểu | Ghi chú |
|---|---|---|
| Feature map | `int8_t` | Sau ReLU nằm trong `[0, 127]`; đầu vào của lớp đầu có dấu |
| Trọng số | `int8_t` | |
| Bias | `int32_t` | Theo kênh ra, đã gộp BatchNorm |
| `shift`, `preshift` | `int8_t` | Theo kênh ra, trong `[0, 31]`, không có dịch trái |
| GAP | `uint16_t` | Tổng theo thời gian, chưa chia |
| Đầu ra cuối (`F_OUT_INT32`) | `int32_t` | Không qua ReLU và dịch bit |
| Argmax (`F_ARGMAX`) | `uint8_t` | Bằng nhau thì chọn chỉ số nhỏ |

## 2. Bố trí bộ nhớ

- **Feature map `X[t][c]`:** các kênh của một vị trí thời gian nằm liền nhau.
- **Đệm 0:** mỗi lớp ghi sẵn `pad_next` hàng 0 ở hai đầu cho lớp sau. Đệm `same` là `dilation * (Kw - 1) / 2` **của lớp sau**. Lớp đầu do phần mềm đệm.
- **Trọng số `[Cout][K]`:** `K = Kw * Cin`, chỉ số `o*K + j*Cin + i`. `weights.h` lưu `[Cout][Cin][Kw]`; `gen_c_model.py` tự chuyển.
- **Lớp FC:** là conv có `Kw = 1`.

## 3. Phép tính

**Dịch phải làm tròn** thay cho nhân hệ số, theo từng kênh:

```c
y = acc;                                  // s <= 0
y = (acc + (1LL << (s - 1))) >> s;        // 0 < s < 32
y = 0;                                    // s >= 32
```

**Conv** (`flags = F_NONE`), với $d$ là `dilation`:

$$\text{acc} = \text{bias}[o] + \sum_{j=0}^{K_w-1} \sum_{i=0}^{C_{in}-1} W[o,\, j C_{in} + i] \cdot X[t + j d,\, i], \qquad y = \text{clamp}(\text{rsr}(\text{acc}, \text{shift}[o]),\, 0,\, 127)$$

Sau đó: `pool = 1` lấy max từng cặp vị trí; `gap = 1` cộng dồn `y` theo thời gian.

**FC1** (`F_ROW_COMBINE | F_GAP_IN`), ghép GAP với nhánh phụ (4 đặc trưng RR của ECG; PPG để 0):

$$\text{out}[o] = \text{clamp}\big(\text{rsr}(\text{rsr}(\text{acc}_{gap}, \text{preshift}[o]) + \text{acc}_{aux} + \text{bias}[o],\ \text{shift}[o]),\, 0,\, 127\big)$$

RTL tách GAP 16 bit thành hai hàng byte, nhánh phụ là hàng thứ ba. Vì vậy `out_len = 3` và mảng PE phải có từ 3 hàng.

**FC2** (`F_OUT_INT32`, thêm `F_ARGMAX` khi phân lớp): xuất thẳng `bias + Σ W·x`.

## 4. Mô tả một lớp (`LayerConfig`)

| Trường | Nghĩa |
|---|---|
| `out_len` | Số vị trí ra trước pool (FC1: 3, FC2: 1) |
| `cout`, `cin`, `kw`, `k_len` | Số kênh ra, kênh vào, kernel, `kw * cin` |
| `dilation` | Khoảng cách giữa hai hàng của kernel, 1 = liền |
| `pool`, `gap`, `pad_next` | MaxPool 2, cộng dồn GAP, số hàng đệm cho lớp sau |
| `flags` | `F_OUT_INT32` 1, `F_ARGMAX` 2, `F_ROW_COMBINE` 4, `F_GAP_IN` 8 |
| `gap_channels`, `aux_channels` | Số kênh GAP và nhánh phụ của FC1 |
| `weights`, `bias`, `shift`, `preshift` | Con trỏ dữ liệu; `NULL` khi lớp không dùng |

Hai mạng hiện có:

| Lớp | ECG: `out_len, cout, cin, kw` | PPG: `out_len, cout, cin, kw` | Dilation của PPG v1 |
|---|---|---|---|
| `conv0` (pool) | 360, 16, 1, 7 | 256, 16, 4, 7 | 1 |
| `conv1` (pool) | 180, 32, 16, 5 | 128, 32, 16, 5 | 2 |
| `conv2` (pool) | 90, 64, 32, 3 | 64, 48, 32, 5 | 4 |
| `conv3` (GAP) | 45, 64, 64, 3 | 32, 64, 48, 3 | 8 |
| `fc1` | 3, 32, 68, 1 | 3, 32, 68, 1 | – |
| `fc2` | 1, 4, 32, 1 (argmax) | 1, 1, 32, 1 | – |

`HwParams` mô tả phần cứng: kích thước mảng, clock, dung lượng một bank ifmap và trọng số, `k_len` và `cout` tối đa, số ô bias.

**Dilation trên RTL:** host gửi `row_len = cin` và `row_skip = (dilation - 1) * cin` trong lệnh CONFIG 20 byte; bộ sinh địa chỉ nhảy thêm `row_skip` sau mỗi hàng.
RTL trong `rtl/` đã có phần này (`INFO` bit 6). Gặp bitstream cũ, host dừng và báo rõ.

## 5. Kiểm chứng

Bản C so `pool0..2`, `gap`, `fc1` và đầu ra với golden, in vị trí lệch đầu tiên của từng mảng. Lớp sai đầu tiên là lớp cần xem; cách tìm nguyên nhân ở [`common/README.md`](../../common/README.md).
Lệnh chạy ở [`model/README.md`](../../model/README.md).

| Bộ | Mẫu đã so | Kết quả |
|---|---|---|
| `ecg_v1` | 380 nhịp | 0 phần tử lệch |
| `ppg_v0` | 384 cửa sổ | 0 phần tử lệch |
| `ppg_v1` (dilation) | 384 cửa sổ | 0 phần tử lệch |
