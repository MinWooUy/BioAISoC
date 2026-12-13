# Hậu xử lý sau mảng PE

| File | Việc | Dùng ở |
|---|---|---|
| `conv1d_post_process.v` | Dịch phải làm tròn, ReLU, kẹp về INT8 | `conv1d_tile_top` |
| `fmap_writer.v` | Ghi ô kết quả vào ifmap SRAM, kèm MaxPool 2 hoặc cộng dồn GAP | `conv1d_layer_top` |
| `maxpool1d2.v` | MaxPool 2 dạng luồng | Chưa nối; pool đang làm trong `fmap_writer` |

## `conv1d_post_process`

Hàng của ô là vị trí thời gian, cột là kênh ra. Bias đã được cộng trước đó trong bộ tích lũy.

```
q   = (acc + 2^(s-1)) >>> s      0 < s < 32
q   = acc                        s <= 0
q   = 0                          s >= 32
out = clamp(q, 0, 127)           ReLU bật (đường lớp luôn bật)
out = clamp(q, -127, 127)        ReLU tắt
```

- Cùng quy tắc với `hw_rshift_round` trong [`hw_contract.h`](../../../../model/c_ref/include/hw_contract.h).
- Mỗi cột có một bộ làm tròn, mỗi chu kỳ xử lý một hàng: `o_valid` lên sau `ROWS + 1` chu kỳ.
- `i_tile` phải giữ nguyên từ `i_valid` đến `o_valid`; `i_valid` bị bỏ qua khi `o_busy` cao.
- Hàng và cột không dùng luôn cho ra 0.

## `fmap_writer`

- Địa chỉ ghi: `(vị trí + pad) * số_kênh + kênh`, mỗi chu kỳ một byte.
- Pool lấy giá trị lớn hơn của từng cặp hàng trong cùng một ô, nên ô của lớp có pool phải có số hàng chẵn.
- GAP cộng dồn vào thanh ghi 16 bit, không ghi SRAM.
- `o_overrun` lên khi có ô mới trong lúc chưa ghi xong ô trước.

## Kiểm tra

```bash
sim/run_tb.sh tb_post_process
sim/run_tb.sh tb_fmap_writer
```
