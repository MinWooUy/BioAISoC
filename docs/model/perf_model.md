# Mô hình hiệu năng và chọn cấu hình

`model/perf/` tính số chu kỳ, bộ nhớ, tài nguyên, công suất của một mạng trên mảng PE cỡ R×C, rồi quét các cỡ mảng để chọn cấu hình.
Số chu kỳ khớp RTL; tài nguyên và công suất là ước lượng từ báo cáo tổng hợp. Mỗi số có nhãn nguồn:

| Nhãn | Nghĩa |
|---|---|
| `[V]` | Khớp mô phỏng RTL hoặc board |
| `[D]` | Suy ra từ `[V]` hoặc từ cấu trúc RTL |
| `[Q]` | Fit từ báo cáo Quartus |
| `[Y]` | Yosys + sky130, sau tổng hợp, chưa layout |
| `[S]` | Thông số chọn trước |
| `[M]` | Chờ đo trên board |
| `chua do` | Chưa có số. Mọi kết quả phụ thuộc ô này cũng in `chua do` |

Mô hình giữ hệ số của ba phiên bản RTL, chọn bằng `--rtl`. Bảng dưới là `v0` và `v1`:

| | `v1` | `v0` |
|---|---|---|
| Đọc SRAM | 4, 8 hoặc 16 byte mỗi chu kỳ, theo cạnh lớn của mảng (≤ 4, ≤ 8, > 8) | 1 byte mỗi chu kỳ |
| Các ô conv | Chạy gối nhau: nạp ô sau trong khi tính ô trước | Xong một ô mới tới ô kế |
| Dilation | Có | Không |
| Đã kiểm | Mô phỏng RTL, build Quartus; **chưa chạy trên board** | Mô phỏng, Quartus, board |

**`v2` (mặc định, đang có trong `rtl/`)** khác `v1` ở cách cất dữ liệu trong SRAM và đường đi của bias:

- `v1` chia mỗi bank thành `B` mảnh rộng 1 byte, mỗi mảnh một địa chỉ, nên đọc được `B` byte từ vị trí bất kỳ.
- `v2` gói 4 byte vào một từ 32 bit và đọc theo hàng `B` byte thẳng hàng. Trên sky130, một macro cho đủ 4 byte thay vì 1.
- Đổi lại, cửa sổ bắt đầu giữa hàng phải đọc thêm một hàng. Số kênh vào chia hết cho `B` thì không mất gì.
- Bias của conv được nạp vào PE rồi cộng bằng accumulator; `v1` cộng bias lúc xả bằng bộ cộng riêng. Đổi ngày 2026-12-16.
- Đã kiểm bằng mô phỏng RTL; **chưa chạy trên board**. Bản v2 trước ngày 2026-12-16 đã chạy trên board ở 4×4.

## 1. Luồng tính

![Luồng dữ liệu của mô hình hiệu năng](figures/perf_flow.png)

`run_timing` (so với số đo) và `run_perf` (chọn cấu hình) cùng gọi `eval_layer`, nên luôn ra cùng số chu kỳ.

## 2. Chia lớp thành ô (`tile_planner`)

Mỗi ô tính tối đa R vị trí thời gian × C kênh ra. Duyệt hàng ngoài, cột trong, giống RTL.

- Lớp có pool dùng số hàng chẵn lớn nhất (`R & ~1`) để ghép cặp; lớp khác dùng đủ R hàng.
- Các ô gom thành tối đa 4 nhóm: đầy, thiếu cột, thiếu hàng, góc. Ví dụ `conv3` của ECG ở 7×7: 54 ô 7×7, 6 ô 7×1, 9 ô 3×7, 1 ô 3×1.

| Loại lớp | Số byte ghi ra mỗi ô (`n_out`), với ô `ru × cu` |
|---|---|
| Conv, conv + GAP | `ru * cu` |
| Conv + pool | `(ru / 2) * cu` |
| FC1 (`row_combine`) | `cu` |
| FC2 (`out_int32`) | 0, ghi trong pha `xs` |

![Chia ô conv3 trên mảng 7×7](figures/perf_tiling.png)

## 3. Số chu kỳ (`timing_model`)

Hằng số nằm trong `PROFILE_RTL_V2`, `PROFILE_RTL_V1` và `PROFILE_RTL_V0`, đổi được bằng `--set`.

### 3.1. Một ô chạy riêng

Số chu kỳ là tổng các pha. Cách này dùng cho mọi ô của v0, và cho các ô FC của v1, v2.

| Pha | Chu kỳ | Việc của RTL |
|---|---|---|
| `load` | `max(ru * n_if, cu * n_w) + 6` | Nạp ifmap và trọng số vào FIFO |
| `launch` | `1` | Khởi động mảng PE |
| `preload` | `cu + 5` | Nạp bias |
| `compute` | `K + ru + cu + 3` | Nhân cộng |
| `drain` | `cu + 1` | Xả kết quả |
| `post` | `R + 1` | Làm tròn, ReLU |
| `xs` (chỉ FC) | `4 * cu + 1` | Ghép hàng (FC1), xuất INT32 (FC2) |
| `write` | `n_out + 1` | Ghi SRAM |
| `handshake` | `2` | Chuyển sang ô kế |

`n_if`, `n_w` là số lần đọc để nạp một hàng và một cột PE, với `B` byte mỗi lần: `n_w = ⌈K / B⌉`, `n_if = ⌈K / B⌉`.
Lớp có dilation đọc riêng từng hàng kernel: `n_if = kw * ⌈cin / B⌉`.

Trên v2, số lần đọc tùy vị trí của ô, vì phải tính cả phần lệch hàng. Một đoạn dài `L` byte bắt đầu ở địa chỉ `a` cần `⌊(a + L - 1) / B⌋ - ⌊a / B⌋ + 1` lần đọc; `load` lấy tổng của mọi đoạn trong ô.

### 3.2. Các ô conv chạy gối nhau (v1, v2)

Ô sau vào mảng PE khi cả ba việc dưới đây đều xong. Khoảng cách giữa hai ô liên tiếp là giá trị lớn nhất.

Hai ràng buộc đầu giống nhau ở v1 và v2:

| Ràng buộc | Chu kỳ tính từ lúc ô trước vào mảng |
|---|---|
| Nạp xong dữ liệu của ô sau | `load` |
| Feeder phát xong ô trước | `K + 1` |

Ràng buộc thứ ba khác nhau:

- **v1**: xả, hậu xử lý, ghi của ô trước kịp xong: `max(R + 2C, R + C + 4, R_ghi * C + 4) + (số hàng, số cột mà ô sau thiếu so với ô trước)`, với `R_ghi` là `R / 2` nếu lớp có pool, ngược lại là `R`.
- **v2**: bias của ô sau đã nằm trong PE. Kết quả và bias dùng chung chuỗi shadow, nên việc này đi theo từng bước, tính từ lúc ô `i` vào mảng:

| Bước của v2 | Chu kỳ |
|---|---|
| Mọi PE đã tráo: accumulator lấy bias của ô `i`, shadow nhận kết quả ô `i - 1` | `R + C + 1` |
| Lượt dịch bắt đầu: xả ô `i - 1` và nạp bias ô `i + 1`. Phải chờ thêm nếu khối ghi chưa nhận ô `i - 2` | nhận xong 2 chu kỳ |
| Ô `i + 1` được vào mảng | `max(C - 1, 1)` sau khi lượt dịch bắt đầu |
| Ô `i - 1` sẵn sàng để ghi | `(C + 1) + (R + 1)` sau khi lượt dịch bắt đầu |

Khối ghi không bận thì ràng buộc thứ ba của v2 bằng `R + 2C`. Hết ô, RTL phát một xung rỗng để đẩy ô cuối ra shadow, nên ô cuối bắt đầu xả sau `max(K + 1, R + 2C) + R + C + 1` chu kỳ.
Muốn tính v2 trước ngày 2026-12-16 (bias cộng lúc xả): `run_timing --set shared_shift=0`.

- Ô conv không có `launch`, `preload`, `handshake` riêng.
- Chu kỳ của lớp tính đến khi ô cuối ghi xong. Khối ghi phục vụ từng ô một, theo đúng thứ tự phát.

Khi `K` đủ lớn thì `K + 1` quyết định, mảng PE gần như luôn bận. `run_perf` in `Load share` là phần thời gian mảng PE đứng chờ dữ liệu.

### 3.3. Cộng thêm cho cả lớp

- Conv: `2 * pad_next * cout`, cộng `7` (v1, v2) hoặc `5` (v0).
- FC: `5`; cộng `3 * K + 1` khi đọc GAP (FC1 của ECG: 205); cộng `1` khi có argmax.

Ví dụ trên **v0**: ô đầu của `conv0` ở 7×7 mất 131 chu kỳ, riêng nạp dữ liệu 55:

![Tám pha của một ô conv0](figures/perf_tile_phases.png)


## 4. Kiểm chứng số chu kỳ

Mọi số dưới đây là **số đo**; mô hình lệch **0 chu kỳ** ở tất cả.

### 4.1. RTL v1, mô phỏng `tb_model_layers`

| Mạng | Mảng | conv0 | conv1 | conv2 | conv3 | fc1 | fc2 | Tổng | So với v0 |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| ECG | 3×3 | 13 052 | 80 343 | 96 256 | 63 863 | 2 072 | 178 | 255 764 | nhanh 4.3 lần |
| ECG | 4×4 | 5 148 | 31 141 | 37 791 | 38 238 | 1 778 | 123 | 114 219 | 5.1 |
| ECG | 6×5 | 4 895 | 17 174 | 19 165 | 20 263 | 1 449 | 109 | 63 055 | 7.1 |
| ECG | 6×8 | 3 482 | 10 529 | 12 529 | 12 926 | 1 146 | 109 | 40 721 | 8.5 |
| ECG | 7×7 | 4 897 | 12 335 | 14 798 | 13 711 | 1 249 | 110 | 47 100 | 7.8 |
| ECG | 8×8 | 3 366 | 8 113 | 10 063 | 9 778 | 1 154 | 111 | 32 585 | |
| PPG v0 | 6×5 | 5 275 | 12 694 | 17 966 | 11 460 | 1 449 | 75 | 48 919 | 7.2 |
| PPG v0 | 6×8 | 3 415 | 7 821 | 11 267 | 7 397 | 1 146 | 75 | 31 121 | |
| PPG v0 | 7×7 | 4 338 | 9 147 | 12 686 | 7 411 | 1 249 | 76 | 34 907 | |
| PPG v1 | 3×3 | 22 447 | 57 625 | 83 352 | 35 225 | 2 072 | 76 | 200 797 | |
| PPG v1 | 4×4 | 8 897 | 22 645 | 32 837 | 19 389 | 1 778 | 77 | 85 623 | |
| PPG v1 | 6×5 | 5 339 | 13 078 | 18 638 | 11 460 | 1 449 | 75 | 50 039 | |
| PPG v1 | 6×8 | 3 479 | 8 205 | 11 939 | 7 397 | 1 146 | 75 | 32 241 | |
| PPG v1 | 7×7 | 4 402 | 9 531 | 13 358 | 7 411 | 1 249 | 76 | 36 027 | |
| PPG v1 | 8×8 | 2 665 | 6 173 | 8 973 | 5 053 | 1 154 | 77 | 24 095 | |

- PPG v1 có dilation 1, 2, 4, 8. PPG v0 cũng lệch 0 ở 3×3, 4×4 và 8×8.
- Ngoài bảng trên còn 481 lớp conv tạo ngẫu nhiên (số hàng, số kênh, K, dilation, pool, GAP, hàng đệm bất kỳ) trên 9 cỡ mảng từ 3×3 tới 10×12: lệch 0 ở mọi lớp.
- Hằng số `7` của conv lấy từ mô phỏng 6×5; các mảng khác và các lớp ngẫu nhiên là phép kiểm độc lập.
- Số chu kỳ trên board của v1 chưa có.

**RTL v2**, cùng cách đo:

| Mạng | | 3×3 | 4×4 | 6×5 | 6×8 | 7×7 | 8×8 |
|---|---|---:|---:|---:|---:|---:|---:|
| ECG | conv0 | 14 318 | 5 871 | 4 076 | 3 144 | 3 910 | 3 120 |
| ECG | conv1 | 80 345 | 31 140 | 17 179 | 10 528 | 12 341 | 8 116 |
| ECG | conv2 | 96 260 | 37 792 | 19 166 | 12 528 | 14 810 | 10 068 |
| ECG | conv3 | 63 866 | 38 240 | 20 267 | 12 928 | 13 726 | 9 780 |
| ECG | Tổng | 257 039 | 114 944 | 62 246 | 40 383 | 46 146 | 32 349 |
| ECG | So với v1 | +0.50 % | +0.63 % | −1.28 % | −0.83 % | −2.03 % | −0.72 % |
| PPG v1 | Tổng | 200 807 | 85 619 | 50 067 | 32 249 | 36 066 | 24 095 |

- FC1, FC2 bằng hệt v1.
- `conv0` nhanh hơn ở mảng lớn vì v2 không còn chờ theo số hàng ghi `R_ghi * C`; riêng 3×3 và 4×4 chậm hơn v1 vì K = 7 không chia hết cho `B`, phải đọc thêm hàng SRAM.
- 756 lớp conv ngẫu nhiên (dilation, pool, GAP, hàng đệm bất kỳ) trên 11 cỡ mảng từ 2×5 tới 10×12: lệch 0 ở mọi lớp. 240 lớp đầu dùng để chốt hằng số, 516 lớp sau là phép kiểm độc lập.
- Lớp có số kênh vào không chia hết cho `B` phải đọc SRAM nhiều hơn v1, nên có thể chậm hơn.

### 4.2. RTL v0, mạng ECG

| Mảng | conv0 | conv1 | conv2 | conv3 | fc1 | fc2 | Tổng | Nguồn |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| 3×3 | | | | | 3 755 | 274 | 1 097 565 | Board (tổng), RTL (FC) |
| 4×4 | 29 949 | 161 349 | 194 341 | 194 837 | 3 410 | 219 | 584 105 | RTL |
| 8×4 | 22 929 | 141 669 | 171 877 | 164 117 | 3 442 | 223 | 504 257 | RTL |
| 6×5 | 25 269 | 130 149 | 143 173 | 144 798 | 3 396 | 221 | 447 006 | RTL |
| 6×8 | | | | | | | 347 003 | Board |
| 7×7 | 21 429 | 104 379 | 124 603 | 113 321 | 3 137 | 222 | 367 091 | Board, RTL |

- Hệ số conv không fit từ 4×4, 8×4, 6×5; hệ số FC không fit từ 6×5 và 6×8. Các mảng này là phép kiểm độc lập.
- Mạng PPG cũng là phép kiểm độc lập (6×5: có và không dilation; 7×7: có dilation): mọi lớp lệch 0. Ở 6×5: `ppg_v0` 351 799 chu kỳ. `ppg_v1` đo trên bản RTL thử có dilation: 352 919.

Khi RTL đổi: đo bằng `tb_model_layers`, `tb_tile_timing` hoặc board, điền vào bảng `REFS_*` của `run_timing.cpp`, chạy `run_timing --detail` để thấy pha nào lệch, rồi thêm profile mới.

![Quy trình kiểm chứng khi RTL thay đổi](figures/perf_validation.png)

## 5. Tài nguyên, công suất, năng lượng

### 5.1. Lớp có vừa phần cứng không

Trượt khi vi phạm một trong các điều kiện: mảng có cạnh bằng 0; pool cần R ≥ 2; `row_combine` cần R ≥ 3; `cout ≤ cout_max`; `K ≤ feeder_depth`; `cout * K ≤ wgt_depth`; vùng vào và vùng ra đều nằm gọn trong một bank ifmap.

Dilation chỉ chạy được từ v1 trở đi, và cả cửa sổ phải nằm gọn trong FIFO:

- v1: `kw * ⌈cin / B⌉ ≤ feeder_depth / 4`.
- v2: `kw * ⌈(cin + B - g) / B⌉ ≤ feeder_depth / 4`, với `g` là ước chung lớn nhất của `cin` và `B`, vì hàng kernel có thể bắt đầu giữa từ. Với `B` = 4, chỉ `cin` chia 4 dư 3 là bị chặt hơn v1 (`cin` = 3: `kw` tối đa 128 thay vì 256). Với `B` = 8, chỉ `cin` bằng 3, 5, 6, 7, 11. RTL trả mã lỗi ngay ở lệnh cấu hình, không treo.

- Vùng vào: `(out_len + (Kw - 1) * dilation) * cin` byte.
- Vùng ra: `(số vị trí sau pool + 2 * pad_next) * cout` byte; FC2 là `4 * cout`, thêm 1 khi có argmax.
- ECG cần nhiều nhất 3 008 trong 4 096 byte. RTL không báo lỗi khi tràn mà ghi đè, nên phải kiểm ở đây.

### 5.2. Công thức chung

- MAC: `out_len * cout * K`, riêng FC1 tính một vị trí.
- Hiệu suất PE: `MAC / (chu kỳ * R * C)`. GOPS tính 2 phép cho mỗi MAC.
- Năng lượng FPGA: công suất × thời gian, không theo số MAC.

### 5.3. FPGA MAX 10 `[Q]`

Quartus 18.1 Lite, 10M50, ràng buộc 50 MHz. RTL v2 và v1 có 6 bản build, v0 có 4.

| RTL | Mảng | LE | Flip-flop | M9K | Fmax 85 °C (MHz) | Công suất động (mW) | Theo hoạt động (mW) |
|---|---|---:|---:|---:|---:|---:|---:|
| **v2** | 3×3 | 19 589 | 9 818 | 50 | 54.03 | 118.50 | chưa đo |
| **v2** | 4×3 | 21 285 | 10 406 | 52 | 54.73 | 132.73 | chưa đo |
| **v2** | 4×4 | 23 473 | 11 207 | 52 | 54.88 | 137.55 | chưa đo |
| **v2** | 6×5 | 33 233 | 14 990 | 77 | 54.34 | 202.02 | chưa đo |
| **v2** | 6×8 | 42 003 | 18 606 | 84 | 51.33 | 244.87 | chưa đo |
| **v2** | 7×7 | 42 492 | 18 679 | 85 | 52.39 | 245.10 | chưa đo |
| v1 | 3×3 | 19 875 | 9 801 | 50 | 51.22 | 121.45 | 130.62 |
| v1 | 4×3 | 21 431 | 10 386 | 52 | 52.80 | 129.21 | 148.04 |
| v1 | 4×4 | 23 773 | 11 184 | 52 | 53.20 | 142.98 | 161.25 |
| v1 | 6×5 | 33 670 | 14 943 | 77 | 53.91 | 204.63 | 217.01 |
| v1 | 6×8 | 42 361 | 18 547 | 84 | 52.02 | 247.29 | 311.28 |
| v1 | 7×7 | 43 000 | 18 620 | 85 | 53.85 | 251.67 | 296.76 |
| v0 | 3×3 | 17 982 | 8 944 | 50 | 54.65 | 110.86 | 92.36 |
| v0 | 6×5 | 28 882 | 12 565 | 58 | 54.85 | 171.54 | 125.62 |
| v0 | 6×8 | 37 027 | 15 612 | 62 | 55.39 | 208.50 | 142.30 |
| v0 | 7×7 | 37 407 | 15 697 | 63 | **49.80** | 213.72 | 148.14 |

`B` là số byte đọc mỗi chu kỳ (v0: 1).
Các dòng v2 là bản build trước khi đổi đường bias (2026-12-16). Bản hiện tại mới build ở 4×4: 23 303 LE, 11 202 flip-flop, 52 M9K, Fmax 52.74 MHz; LE ít hơn 0.7 %, nhỏ hơn sai số của công thức nên hệ số chưa fit lại.

| Đại lượng | v2 | Lệch | v1 | Lệch | v0 | Lệch |
|---|---|---|---|---|---|---|
| LE | `12 379 + 493.8 * PE + 744.8 * B` | ≤ 1.1 % | `12 524 + 503.4 * PE + 734.4 * B` | ≤ 1.1 % | `13 856 + 484.4 * PE` | ≤ 1.7 % |
| Bộ nhân 9 bit | `10` | 0 | `10` | 0 | `8` | 0 |
| Công suất động (mW) tại 50 MHz | `70.0 + 2.35 * PE + 7.65 * B` | ≤ 3.0 % | `72.7 + 2.58 * PE + 6.63 * B` | ≤ 1.8 % | `90.8 + 2.51 * PE` | ≤ 3.2 % |
| Tĩnh + I/O (mW) | `90.8 + 8.76` | ≤ 0.4 % | như v2 | ≤ 0.4 % | như v2 | ≤ 0.4 % |
| M9K | đếm từng bộ nhớ, dưới đây | 0 | như v2 | 0 | như v2 | 0 |

**M9K** = 2 bank ifmap + 2 bank trọng số + bias + (R + C) FIFO + 2 RAM nhỏ + cổng đọc `shift_mem` + ống trễ của feeder.
Mỗi bank chia thành `B` mảnh rộng 8 bit. v2 gói 4 byte vào một từ nhưng M9K không giảm, vì Quartus vẫn dựng mỗi byte thành một khối riêng. Mỗi FIFO của v1, v2 rộng `B` byte, sâu 256 từ, nên chiếm `⌈8B / 36⌉` block.
Mỗi bộ nhớ chiếm số block nguyên. Hàm `skew_blocks` tính số ống trễ mà Quartus gộp vào M9K. Cổng đọc `shift_mem` tốn thêm 1 block, trừ khi số cột là lũy thừa của 2 (4×4, 6×8). Mảng chưa build có thể lệch 1 block.

Lưu ý:

- **7×7 của v0 trượt 50 MHz** (thiếu 0.081 ns). Cả 6 mảng của v1 và của v2 đều đạt; sát nhất là 6×8 của v2, dư 0.52 ns.
- Mảng có cạnh trên 8 (`B` = 16) là ngoại suy: chưa có bản build nào đọc 16 byte.
- Kiểm v2 bằng cách bỏ một bản ra rồi đoán lại: LE lệch dưới 1.8 %, riêng bỏ 6×5 thì 3.7 %; công suất động dưới 4.5 %.
- Cùng cách kiểm đó với v1: LE lệch dưới 1.9 %, công suất động dưới 3.0 %. Riêng bỏ 6×5 thì lệch 3.8 % và 5.9 %, vì không còn điểm nào giữa 16 và 48 PE.
- **Fmax trong bảng chỉ để ghi lại, DSE không dùng.** `run_perf` chỉ quét tần số. Mảng có chạy kịp hay không thì biết khi build; không kịp thì thêm pipeline.
- **Công suất trong công thức giả định mọi nút đảo 12.5 %**, độ tin cậy Low. Với v1, số theo hoạt động **cao hơn** công thức: 7 % ở 3×3 và 6×5, 14 % ở 4×3, 15 % ở 4×4, 18 % ở 7×7, 25 % ở 6×8, vì PE bận 70–88 % thời gian. Với v0 thì ngược lại, số theo hoạt động chỉ bằng 67–83 % công thức, vì PE chỉ bận 9–16 %.
- **Theo hoạt động của v1**: mô phỏng RTL mạng ECG, ghi VCD 2 000 chu kỳ của mỗi lớp conv (từ chu kỳ 1 000) và trọn fc1, rồi lấy trung bình theo số chu kỳ từng lớp (fc2 dùng số của fc1). 55 % thanh ghi có số lật từ mô phỏng, phần còn lại (UART, giải mã lệnh, nút tổ hợp) do Quartus suy ra. Một nhịp ECG tốn 1 178, 776, 596, 399, 335, 373 µJ ở 3×3, 4×3, 4×4, 6×5, 6×8, 7×7, tính cả phần tĩnh và I/O.
- **PPG v1 ở 4×4**, đo cùng cách: công suất động 162.10 mW (ECG 161.25 mW), 448 µJ mỗi cửa sổ (ECG 595 µJ mỗi nhịp). Ở 4×4 chỉ 38 % thanh ghi có số lật từ mô phỏng.
- Mọi bản build đều dùng để fit. Mảng trên 49 PE là ngoại suy.
- Phần UART và giải mã lệnh chiếm khoảng 7 730 LE, không đổi theo cỡ mảng.

### 5.4. Lưu lượng SRAM

- Đọc: `Σ số ô * (B * (ru * n_if + cu * n_w) + 4 * cu)`. Tính cả byte thừa ở cuối cửa sổ, vì SRAM vẫn đọc đủ độ rộng. Với v0 là `K * (ru + cu) + 4 * cu`.
- Đọc của v2: đếm số từ 4 byte có byte cần dùng, nhân 4. Từ nào trong hàng không cần thì RTL không mở.
- Bias của v2: mỗi lượt dịch đọc đủ `C` cột, nên một lớp conv đọc `C * (số ô + 2)` từ, thay cho `Σ cu`. Khớp bộ đếm trong mô phỏng ở cả 6 lớp ECG, mảng 6×5.
- Ghi: `Σ số ô * n_out` (trừ GAP), cộng hàng đệm, phần gói GAP của FC1, đầu ra INT32 và argmax.

RTL v1 khớp từng byte với bộ đếm trong mô phỏng ở cả 6 lớp: ECG ở 3×3 và 6×5, `ppg_v1` ở 6×5. Ví dụ 6×5: conv1 của ECG đọc 181 440 byte.

RTL v2 khớp từng lần đọc với bộ đếm trong mô phỏng, cả mạng ECG và PPG v1, ở 6 mảng. Số từ 4 byte đọc từ SRAM mỗi lần suy luận:

| | 3×3 | 4×4 | 6×5 | 6×8 | 7×7 | 8×8 |
|---|---:|---:|---:|---:|---:|---:|
| ECG, ifmap | 140 617 | 101 936 | 85 325 | 50 972 | 64 163 | 50 972 |
| ECG, trọng số | 180 576 | 105 168 | 69 792 | 69 792 | 66 720 | 53 960 |
| PPG v1, ifmap | 105 785 | 77 216 | 66 029 | 38 612 | 47 879 | 38 612 |
| PPG v1, trọng số | 142 632 | 77 352 | 54 392 | 54 392 | 52 088 | 38 952 |

RTL v0 khớp từng byte với bộ đếm trong mô phỏng: conv0 ở 3×3, 4×8, 7×7; conv1–conv3 ở 7×7; FC ở 3×3, 4×8, 7×7.
Ví dụ v0 ở 7×7: conv1 đọc 152 640, conv2 182 400, conv3 174 208 byte. Không tính phần host nạp dữ liệu.

**Mức dùng SRAM.** Bảng [3] của `run_perf` in cho từng lớp:

- `IFMAP%`, `WGT%`, `FIFO%` là sức chứa: vùng lớn hơn trong vùng vào và vùng ra so với một bank ifmap; trọng số so với một bank trọng số; một cửa sổ so với FIFO.
- `IFMAP rd%`, `WGT rd%` là thời gian bận của cổng đọc: số lần đọc chia số chu kỳ của lớp. Gần 100 % nghĩa là băng thông SRAM sắp thành điểm nghẽn.

Ví dụ ECG ở 6×8: bank ifmap dùng nhiều nhất 73.4 %, bank trọng số 75.0 %, FIFO 9.4 %. Cổng đọc ifmap bận 64.0 % thời gian, cổng đọc trọng số 87.6 %.

### 5.5. ASIC sky130 `[Y]` (`--tech sky130`)

Số chu kỳ và lưu lượng giữ nguyên. Diện tích và năng lượng tính lại:

$$A = a_0 + a_1\, RC + a_2\, (R + C) + N_{4KB} \cdot 117\,647 + N_{FIFO} \cdot 190\,712.6 \quad (\mu m^2)$$

| RTL | $a_0$ | $a_1$ | $a_2$ | Macro 4 KB một cổng | Macro 1 KB hai cổng (FIFO) |
|---|---:|---:|---:|---|---|
| v2 | 190 635 | 9 671.2 | 5 517.4 | 11 khi `B` = 4, 13 khi `B` = 8 | `(R + C) * B / 4` |
| v1 | 187 454 | 9 676.5 | 5 863.2 | `4B + 1`, với `B` = 4 hoặc 8 | `(R + C) * B / 4` |
| v0 | 170 232 | 9 335.2 | 5 068.6 | `11 + ⌈R / 4⌉ + ⌈C / 4⌉`, gồm cả FIFO | 0 |

| RTL | Mảng | Logic đo (mm²) | Công thức lệch | Số macro (4 KB + FIFO) | SRAM (mm²) | Tổng theo công thức (mm²) | Flip-flop |
|---|---|---:|---:|---:|---:|---:|---:|
| **v2** | 3×3 | 0.310 | +0.21 % | 11 + 6 | 2.438 | 2.749 | 5 276 |
| **v2** | 4×4 | 0.390 | −0.22 % | 11 + 8 | 2.820 | 3.209 | 6 605 |
| **v2** | 6×5 | 0.546 | −0.77 % | 13 + 22 | 5.725 | 6.267 | 9 232 |
| **v2** | 7×7 | 0.740 | +0.18 % | 13 + 28 | 6.869 | 7.611 | 12 665 |
| **v2** | 8×4 | 0.563 | +0.59 % | 13 + 24 | 6.107 | 6.673 | 9 658 |
| **v2** | 6×8 | 0.735 | −0.43 % (kiểm, không dùng để khớp) | 13 + 28 | 6.869 | 7.601 | 12 571 |
| v1 | 3×3 | 0.309 | +0.10 % | 17 + 6 | 3.144 | 3.454 | 5 277 |
| v1 | 4×4 | 0.389 | +0.03 % | 17 + 8 | 3.526 | 3.915 | 6 600 |
| v1 | 6×5 | 0.547 | −0.89 % | 33 + 22 | 8.078 | 8.620 | 9 227 |
| v1 | 7×7 | 0.742 | +0.24 % | 33 + 28 | 9.222 | 9.966 | 12 648 |
| v1 | 8×4 | 0.565 | +0.51 % | 33 + 24 | 8.459 | 9.027 | 9 649 |
| v1 | 6×8 | 0.736 | −0.28 % (kiểm, không dùng để khớp) | 33 + 28 | 9.222 | 9.956 | 12 554 |
| v0 | 3×3 | 0.285 | fit | 13 | 1.529 | 1.814 | 4 818 |
| v0 | 6×5 | 0.506 | fit | 15 | 1.765 | 2.271 | 8 614 |
| v0 | 7×7 | 0.699 | fit | 15 | 1.765 | 2.463 | 11 986 |
| v0 | 6×8 | 0.692 | −0.41 % | 15 | 1.765 | 2.454 | 11 862 |
| v0 | 8×4 | 0.523 | +1.23 % | 14 | 1.647 | 2.177 | 9 057 |

**SRAM của v1 lớn vì cách chia bank, không phải vì cần nhiều chỗ chứa hơn.** Mỗi bank ifmap và trọng số chia thành `B` mảnh rộng 1 byte, mỗi mảnh có địa chỉ riêng để đọc được từ vị trí bất kỳ. Mỗi mảnh vì thế chiếm trọn một macro 4 KB, dù chỉ chứa 512 B tới 4 KB. Mỗi lane FIFO rộng `B` byte cũng cần `B / 4` macro riêng, loại hai cổng.

**v2 bỏ cách chia đó**: mỗi macro chứa 4 byte liền nhau, nên ifmap và trọng số chỉ cần 10 macro (`B` = 4) hoặc 12 macro (`B` = 8) thay vì 16 và 32. Phần còn lại là FIFO.

| Hệ số năng lượng | Giá trị |
|---|---|
| Đọc, ghi, chờ một macro 4 KB (`CF_SRAM_1024x32`) | 155.13 pJ, 139.90 pJ, 0.347 pJ mỗi chu kỳ |
| Một flip-flop, đã gồm phần của nó trong cây xung nhịp | 0.092 pJ mỗi chu kỳ |
| Mạch tổ hợp, đã có dây nối, chia đều cho số MAC | 6.4 pJ mỗi MAC |
| Rò của logic | 152 nW |
| Một flip-flop lúc rảnh, xung nhịp vẫn chạy (mục 5.6) | 0.0423 pJ, cộng 0.048 pJ của cây, mỗi chu kỳ |

Hai dòng đầu của phần logic đo **sau layout** ở 4×4, RTL v2, chạy 5 lớp đầu của ECG, có dây thật:

| pJ | Sau tổng hợp | Sau layout |
|---|---:|---:|
| Flip-flop, mỗi chu kỳ | 0.0445 | 0.0449 |
| Cây xung nhịp, chia cho số flip-flop, mỗi chu kỳ | chưa có | 0.0470 |
| Mạch tổ hợp, mỗi MAC | 4.0 | 6.4 |

- Mạch tổ hợp tăng 1.6 lần vì có thêm dây nối, buffer và cell trễ.
- **Mới đo ở một cỡ mảng và một mạng.** Các mảng khác dùng chung hai số này.
- Trước layout, số pJ mỗi MAC thay đổi 4.0 tới 5.0 giữa ECG với PPG và giữa 3×3 với 4×4, nên số 6.4 có thể lệch khoảng 25 %; phần này chỉ chiếm khoảng 6 % tổng.
- Tính riêng từng lớp thì lệch nhiều hơn, vì mạch tổ hợp phụ thuộc dữ liệu có bao nhiêu số 0.

| ECG, µJ mỗi nhịp | SRAM | FIFO | Chờ | Flip-flop và cây xung nhịp | Mạch tổ hợp | Tổng |
|---|---:|---:|---:|---:|---:|---:|
| v1, 4×4 | 129.7 | 60.7 | 0.6 | 69.4 | 10.3 | 270.6 |
| **v2, 4×4** | 34.2 | 61.1 | 0.5 | 69.8 | 10.3 | **176.0** |

- v2 đọc ifmap và trọng số ít hơn 4 lần. Hai phần lớn nhất còn lại là xung nhịp (flip-flop và cây) và FIFO.
- FIFO của v1, v2 tốn ít hơn v0 vì mỗi từ chỉ đọc một lần rồi tách ra từng byte.
- Giả định của v0: 4 FIFO dùng chung một macro, RTL chưa làm vậy.
- **FIFO của v1, v2 phải là macro hai cổng**: khoảng 25 % lần đọc FIFO trùng chu kỳ với một lần ghi (ECG, 3×3). Ifmap, trọng số và bias không trùng lần nào, nên dùng macro một cổng.
- Macro hai cổng là `sky130_sram_1kbyte_1rw1r_32x256_8` của OpenRAM, 1 KB. Diện tích tính theo macro này, nhưng **năng lượng FIFO vẫn dùng số của `CF_SRAM_1024x32`**, vì `.lib` của OpenRAM chỉ là số giải tích. FIFO chiếm khoảng 35 % tổng của v2 nên tổng này chưa chắc chắn.
- FIFO của v0 vẫn giả định dùng macro một cổng.
- Tổng hợp bằng `scripts/synth_sky130.sh`, góc tt 25 °C 1.8 V, 50 MHz. Diện tích chưa gồm buffer, cây xung nhịp và chân chip; layout 4×4 cộng cell ra 3.340 mm², khuôn 5.15 mm².

### 5.6. Năng lượng lúc rảnh

Chip tính xong một nhịp rồi chờ nhịp kế. Thời gian chờ là `chu kỳ suy luận - thời gian tính`; chu kỳ mặc định là 800 ms với ECG (75 nhịp/phút) và 2 000 ms với PPG (cửa sổ trượt 2 s), đổi bằng `--period`.

| | Xung nhịp vẫn chạy (RTL hiện tại) | Xung nhịp dừng hẳn |
|---|---|---|
| FPGA, mW ở 50 MHz | `99.6 + 24.3 + 0.72 * PE + 3.61 * B` | `99.6` (tĩnh và I/O) |
| sky130, mỗi chu kỳ | `số flip-flop * (0.0423 + 0.048) pJ + số macro * 0.347 pJ`, cộng rò | rò: 152 nW của logic, 41.6 nW mỗi macro |

Kết quả của v2 ở 4×4, 50 MHz:

| | Lúc tính | Lúc rảnh, xung nhịp chạy | Lúc rảnh, xung nhịp dừng | Công suất trung bình: chạy / dừng |
|---|---:|---:|---:|---:|
| ECG, sky130 | 176.0 µJ | 24 053 µJ | 0.8 µJ | 30.3 / 0.22 mW |
| PPG, sky130 | 131.4 µJ | 60 254 µJ | 1.9 µJ | 30.2 / 0.07 mW |
| ECG, FPGA | 547 µJ | 119 504 µJ | 79 419 µJ | 150 / 100 mW |

- **Trên sky130, gần như toàn bộ năng lượng mất ở lúc rảnh**, và dừng xung nhịp thì mất đi gần hết. Trên FPGA chỉ bớt được khoảng một phần ba, vì phần tĩnh của MAX 10 không tắt được.
- Nếu xung nhịp vẫn chạy thì mảng lớn tốn nhiều hơn dù tính nhanh hơn, vì có nhiều flip-flop hơn.
- "Xung nhịp dừng hẳn" là trường hợp tốt nhất: chưa tính mạch đánh thức và phần phải luôn bật để nhận tín hiệu.
- sky130: OpenSTA trên netlist của 6 mảng, mọi tín hiệu đứng yên: 0.0419 tới 0.0431 pJ mỗi flip-flop. Phần của cây xung nhịp bằng 0.092 − 0.044 pJ, lấy từ layout 4×4.
- Số flip-flop của mảng chưa tổng hợp: `3 207 + 166 * PE + 94 * (R + C)` với v2, lệch ≤ 0.6 %.
- FPGA: mô phỏng netlist mức cổng của 6 bản build v2 lúc chip đứng yên, đưa vào Quartus. Phần động đo được 43.4, 48.5, 51.0, 75.2, 87.2, 88.5 mW ở 3×3, 4×3, 4×4, 6×5, 6×8, 7×7; công thức lệch ≤ 4.2 %. v0 và v1 chưa đo.
- `smart` không dùng các số này, nên mảng được chọn không đổi.

## 6. Tùy chọn dòng lệnh

**`scripts/run_timing.sh`**

| Tùy chọn | Mặc định | Tác dụng |
|---|---|---|
| `--array RxC[,RxC]` | `7x7` | Các mảng cần tính |
| `--detail` | tắt | In từng pha của từng nhóm ô |
| `--sweep` | tắt | Mỗi mảng một dòng |
| `--set KEY=VAL`, `--keys` | | Đổi một hệ số; liệt kê hệ số |
| `--rtl v2\|v1\|v0` | `v2` | Phiên bản RTL; đặt trước các tùy chọn đổi hệ số |
| `--bpc W`, `--stream` | theo `--rtl` | Thử độ rộng đọc khác; bật chạy gối nhau |
| `--clk MHZ` | `50` | Xung nhịp |
| `--format text\|md\|csv`, `--csv FILE` | `text` | Định dạng in, ghi thêm file CSV |

**`scripts/run_perf.sh`** (thêm `MODEL=ppg` phía trước để tính mạng PPG)

Mạng PPG mặc định là `ppg_v1`, có dilation nên chỉ chạy được từ RTL v1 trở đi. Muốn tính PPG trên RTL v0 thì sinh lại code từ `ml/export/ppg_v0` bằng `gen_c_model.py` (xem [model/README.md](../../model/README.md)).

| Tùy chọn | Mặc định | Tác dụng |
|---|---|---|
| `--rtl v2\|v1\|v0` | `v2` | Phiên bản RTL |
| `--tech fpga\|sky130` | `fpga` | Công nghệ |
| `--objective KEY` | `smart` | `smart` cân bằng thời gian và diện tích (mục 6.1), `minpe` ít PE nhất, `lat`, `fps`, `pwr`, `eeff`, `aeff` |
| `--lat-max MS` | ECG 30, PPG 200 | Thời gian tối đa một lần suy luận (mục 6.2) |
| `--period MS` | ECG 800, PPG 2 000 | Khoảng cách giữa hai lần suy luận, để tính năng lượng lúc rảnh (mục 5.6) |
| `--fps-min N`, `--pwr-max MW` | không đặt | Ràng buộc thêm khi cần |
| `--lut-max`, `--dsp-max`, `--bram-max` | 44 784, 288, 182 | Giới hạn của 10M50, chỉ dùng với `fpga` |
| `--area-max MM2` | 5 | Giới hạn diện tích, chỉ dùng với `sky130` |
| `--freqs F1,F2` | `50` | Các tần số cần quét |
| `--fmax MHZ` | không có; `sky130` 125 | Tự đặt trần tần số. 125 MHz là giới hạn của macro SRAM |
| `--ifmap-depth N` | `4096` | Byte mỗi bank ifmap |
| `--format text\|md\|csv` | `text` | CSV in đủ ứng viên, cột `check` ghi lý do trượt |

`minpe` chỉ dựa trên số `[V]`. Các mục tiêu theo công suất và diện tích dựa trên ước lượng `[Q]`.

Bảng [1] chỉ in mảng đáng xem: mảng không bị mảng nào cùng tần số hơn ở cả thời gian lẫn diện tích, và mảng tốt nhất theo từng mục tiêu. Cột `Best for` ghi tên mục tiêu. Đủ mọi mảng thì dùng `--format csv`.

`PE util` là phần thời gian các PE thật sự nhân cộng: `số MAC / (số PE * số chu kỳ)`.

### 6.1. Cách chọn `smart`

Trong các mảng đạt ràng buộc, chọn mảng có điểm nhỏ nhất. Thời gian và diện tích nặng ngang nhau:

$$\text{điểm} = \frac{\ln T}{\ln (T_{max} / T_{min})} + \frac{\ln A}{\ln (A_{max} / A_{min})}$$

- `T` là thời gian một lần suy luận, `A` là LE (FPGA) hoặc mm² (sky130).
- Bốn giá trị max, min lấy trên **mọi mảng chạy được mạng và vừa chip**, không theo `--lat-max` hay `--lut-max`. Ràng buộc chỉ loại bớt ứng viên, nên siết dần thì kết quả lên dần từng bậc, không nhảy qua lại.
- Công suất không tham gia: nó gần như đi theo diện tích, và số hiện có còn kém tin cậy.

Kết quả với ECG, 50 MHz, giống nhau ở RTL v1 và v2:

| `--lat-max` (ms) | 30 đến 2.5 | 2 và 1.5 | 1.3 | 1.2 | 1.1 | 1 | 0.9 |
|---|---|---|---|---|---|---|---|
| Mảng được chọn | 4×4 | 6×4 | 6×5 | 4×8 | 6×6 | 6×7 | 6×8 |

4×4 thắng vì từ 4×3 lên 4×4 tốn thêm 9 % LE mà nhanh hơn 37 %, còn lên bậc kế (6×3) tốn thêm 17 % LE mà chỉ nhanh hơn 14 %: mảng có cạnh trên 4 phải đọc SRAM 8 byte thay vì 4.
**4×4 và 4×3 gần như hòa.** Đã build cả hai, trên v1 là 23 773 và 21 431 LE. `run_perf` tính LE của mọi mảng bằng công thức nên chọn 4×4; công thức đoán 4×4 thấp hơn thật 1.1 %. Nếu thay bằng LE thật thì 4×3 nhỉnh hơn, cách biệt chỉ tương đương 0.2 % LE với ECG và 0.5 % với PPG, nhỏ hơn sai số của công thức. Chọn giữa hai mảng này nên dựa vào nhu cầu: 4×4 nhanh hơn 37 %, tốn thêm 11 % LE. Về năng lượng trên FPGA thì 4×4 hơn rõ: 596 so với 776 µJ mỗi nhịp, ít hơn 23 %.

### 6.2. Cơ sở của ràng buộc mặc định

| Ràng buộc | Giá trị | Cơ sở |
|---|---|---|
| Thời gian, ECG | 30 ms mỗi nhịp | Mỗi nhịp một lần suy luận. Giả định nhịp nhanh nhất 220 lần/phút, tức 273 ms; chip chỉ thức khoảng 10 % thời gian |
| Thời gian, PPG | 200 ms mỗi cửa sổ | Cửa sổ trượt 2 s, cùng mốc thời gian thực 2 s của Burrello 2022; cũng thức 10 % |
| LE | 44 784 | 90 % của 10M50, chừa chỗ để đặt và nối dây |
| Bộ nhân, M9K | 288, 182 | Toàn bộ chip |
| Diện tích sky130 | 5 mm² | Ngân sách cả SoC ở 130 nm. Chip MLEM của Sauter 2025 cũng ở 130 nm: 5 mm², 350 kGE. CNN1D phải nhỏ hơn số này |
| Năng lượng sky130, ECG | đích 15 µJ mỗi nhịp | Cận trên của đích 5–15 µJ. Chỉ đối chiếu, không loại mảng nào |

- Để so sánh: các thiết bị đeo trong bài tham khảo mất 55.7 ms (Burrello 2022), 93.1 ms (Liu J. 2023), 95.5 ms (Rahman 2026) cho một lần suy luận.
- **Không đặt giới hạn công suất.** Riêng phần tĩnh của MAX 10 đã 90.9 mW, cao hơn cả thiết bị đeo (8.55 mW ở Rahman 2026), nên công suất trên FPGA không nói lên chip có đạt đích hay không.
- Mạng khác ECG và PPG dùng 30 ms cho tới khi thêm dòng của nó vào bảng `WORKLOADS` trong `main_eval.cpp`.

Với các ràng buộc này và `smart`, cả ECG và PPG, cả FPGA và sky130 đều chọn 4×4. Trên sky130, RTL v1 chỉ còn 8 mảng dưới 5 mm², đều có hai cạnh từ 4 trở xuống: mảng lớn hơn phải có ít nhất 45 macro SRAM, riêng SRAM đã 5.3 mm². RTL v2 có 38 mảng đạt, lớn nhất là 6×6.

**Đích năng lượng chưa đạt.** Ở 4×4, RTL v2 tốn 176 µJ mỗi nhịp, gấp 12 lần đích; RTL v1 là 271 µJ. Với 155 pJ một lần đọc macro, 15 µJ chỉ đủ khoảng 97 nghìn lần truy cập. RTL v1 cần 1.25 triệu lần, RTL v2 cần 0.64 triệu: SRAM 0.22 triệu, FIFO 0.41 triệu. Các số này chỉ tính lúc chạy. Nếu không dừng xung nhịp thì lúc rảnh còn tốn thêm khoảng 24 000 µJ mỗi nhịp (mục 5.6), nên phải xử lý phần đó trước; trong phần lúc chạy thì xung nhịp (70 µJ) và FIFO (61 µJ) tốn nhất.

## 7. Giới hạn

- RTL v1 và v2 chưa chạy trên board.
- Độ rộng đọc khác 4, 8, 16 byte (`--bpc`) và FC có `pad_next > 0` chưa được đối chiếu với RTL.
- Công suất chưa đo trên board.
- sky130: năng lượng cây xung nhịp và dây nối mới đo ở layout 4×4 với mạng ECG; layout này đã qua DRC, LVS nhưng còn 95 dây vi phạm antenna.
- Các hình `perf_*.png` lấy số từ RTL v0 (`run_timing --rtl v0 --array 7x7 --detail`).
