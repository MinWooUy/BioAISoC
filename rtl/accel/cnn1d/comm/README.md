# Giao thức UART giữa PC và bộ tăng tốc

Đường đi: `uart_rx` → `packet_rx` (kiểm CRC) → `top/layer_cmd_controller.v` (giải mã lệnh) → `conv1d_layer_top` (chạy trọn một lớp) → `packet_tx` → `uart_tx`.
Phía PC dùng [`host/ecg_layer_host.py`](../../../../host/ecg_layer_host.py).

| Top | Dùng cho | Baud |
|---|---|---|
| `top/ecg_accel_top.v` | Mô phỏng, tham số hóa được (mặc định mảng 3×3) | 921 600 |
| `de10_lite_top.v` | Board DE10-Lite, mảng 7×7, 50 MHz | 1 500 000 (host cần `--baud 1500000`) |

## Khung truyền

```
A5 5A | CMD:u8 | SEQ:u8 | LEN:u16 | PAYLOAD | CRC:u16        (little-endian, UART 8N1)
```

- **CRC-16/CCITT-FALSE:** đa thức `1021`, khởi tạo `FFFF`. Tính từ CMD đến hết PAYLOAD. Chuỗi kiểm `123456789` cho `29B1`.
- **Mỗi lần một lệnh:** PC phải chờ trả lời rồi mới gửi lệnh sau; không có hàng đợi, gửi dồn sẽ mất gói. SEQ chỉ để ghép cặp.
- **Payload tối đa 128 byte** (`MAX_PAYLOAD`), nên mỗi lệnh ghi mang tối đa 126 byte dữ liệu.
- **Gói lỗi:** sai CRC trả NACK 1; gói dở dang bị bỏ sau 100 ms không có byte mới. Host không tự gửi lại.

## Lệnh

| Mã | Lệnh | Payload | Trả lời |
|---|---|---|---|
| `08` | WRITE_X | `addr:u16, data[n]` | ACK. Ghi bank ghi của ifmap |
| `09` | WRITE_W | `addr:u16, data[n]` | ACK. Ghi bank ghi của trọng số |
| `0A` | WRITE_BIAS | `base:u16, int32[n]` | ACK |
| `0B` | WRITE_SHIFT | `base:u16, int8[n]` | ACK. `0..COUT_MAX-1`: shift; từ `COUT_MAX`: preshift của `row_combine` |
| `0C` | SWAP | `flags:u8` (bit 0 ifmap, bit 1 trọng số) | ACK. Đổi bank ghi thành bank đọc |
| `0D` | CONFIG | xem dưới | ACK |
| `0E` | RUN | rỗng | RESULT `status:u8, cycles:u32` khi lớp chạy xong |
| `0F` | READ_GAP | rỗng | RESULT `COUT_MAX` số u16 |
| `10` | READ_FMAP | `offset:u16, len:u8` | RESULT `len` byte |
| `15` | INFO | rỗng | RESULT 22 byte: kích thước mảng, clock, dung lượng bộ nhớ, tính năng |

Mã `11`–`14` (chạy nối tiếp nhiều lớp) mới giữ chỗ, hiện trả NACK 4.

Trả lời: `80` ACK `[cmd, 0]`, `81` NACK `[cmd, mã]`, `82` RESULT. Mã NACK: 1 lỗi CRC/khung, 2 sai tham số, 3 sai trạng thái, 4 lệnh lạ.

Thứ tự cho một lớp: WRITE_W → SWAP → WRITE_BIAS → WRITE_SHIFT → CONFIG → RUN. Chỉ lớp đầu cần WRITE_X; đầu ra của mỗi lớp tự thành đầu vào của lớp sau.

### CONFIG

| Byte | Trường | Ghi chú |
|---|---|---|
| 0–7 | `out_len, cout, k_len, window_step` (u16) | `k_len` = kernel × số kênh vào; `window_step` = stride × số kênh vào |
| 8–10 | `pool, gap, pad_next` (u8) | `pad_next`: số hàng 0 ghi ở mỗi đầu cho lớp sau |
| 11 | `flags` (u8, tùy chọn) | Bảng dưới |
| 12–15 | `w_base, b_base` (u16, tùy chọn) | Vị trí trọng số và bias của lớp, để nạp cả mô hình một lần |
| 16–19 | `row_len, row_skip` (u16, tùy chọn) | Dilation `d`: `row_len` = số kênh vào, `row_skip` = (d−1) × số kênh vào. `row_skip = 0`: không giãn |

CONFIG dài 11, 12, 16 hoặc 20 byte. Có dilation thì một cửa sổ phải vừa FIFO: kernel × ⌈số kênh vào / `RD_BYTES`⌉ ≤ 256, vượt thì NACK 2.

| Bit của `flags` | Tên | Tác dụng |
|---|---|---|
| 0 | `out_int32` | Xuất INT32 thô, 4 byte mỗi kênh; cần `out_len = 1` |
| 1 | `argmax` | Ghi thêm chỉ số kênh lớn nhất tại địa chỉ `4*cout`; bằng nhau thì lấy chỉ số nhỏ |
| 2 | `row_combine` | Ghép 3 hàng PE thành một đầu ra (FC1); cần `out_len = 3`, mảng từ 3 hàng |
| 3 | `gap_in` | Lấy GAP trên chip làm đầu vào; host chỉ ghi nhánh phụ |

Lớp FC là conv có kernel 1: FC1 dùng `row_combine + gap_in`, FC2 dùng `out_int32` (thêm `argmax` khi phân lớp).

`INFO` byte 3 báo tính năng: bit 0–3 ứng với bốn cờ trên, bit 4 có `w_base/b_base`, bit 5 lớp có pool dùng số hàng chẵn lớn nhất.
Bit 6: có dilation (CONFIG 20 byte).

## Kiểm tra

```bash
sim/run_tb.sh tb_uart_crc_top        # gói hỏng, sai tham số, sai thứ tự, không được ghi nhầm
sim/run_tb.sh tb_ecg_accel_top       # chạy lớp qua UART
python host/ecg_layer_host.py --model ecg --export ml/export/ecg_v1 --all --sim   # phía host, không cần board
```

`protocol/host_command_controller.v` là bộ lệnh cũ (`01`–`07`, chạy từng ô 3×3), không còn nối vào top.
