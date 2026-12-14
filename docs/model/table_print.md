# Thư viện in bảng `table_print`

Khai báo cột một lần, điền giá trị theo kiểu gốc, in ra ba định dạng. Dùng trong `model/test/run_timing.cpp` và `model/perf/src/main_eval.cpp`.

| Định dạng | `--format` | Kết quả |
|---|---|---|
| `TBL_TEXT` | `text` | Cột căn thẳng, số có dấu phẩy nghìn |
| `TBL_MD` | `md` | Bảng Markdown |
| `TBL_CSV` | `csv` | Số thô, tiêu đề cột lấy từ `key`, bỏ mọi chữ quanh bảng |

Biên dịch: thêm `-Imodel/common/include model/common/src/table_print.cpp`.

## Ví dụ

```cpp
#include "table_print.h"

static const TblCol COLS[] = {          // tiêu đề, độ rộng, căn lề, tên cột CSV
    {"Layer",  8,  AL_LEFT,  "layer"},
    {"Cycles", 10, AL_RIGHT, "cycles"},
    {"Time",   9,  AL_RIGHT, "time_ms"},
};
TblFormat fmt = TBL_TEXT;               // hoặc tbl_parse_format("md", &fmt)
Tbl t = tbl_make(COLS, 3, fmt, stdout);

tbl_title(stdout, fmt, tbl_width(&t), "KET QUA 7x7");
tbl_header(&t);

TblRow r;
tbl_row_clear(&r);                      // luôn xóa trước khi điền dòng mới
row_s(&r, 0, "conv0");
row_u(&r, 1, 21429);
row_f(&r, 2, "%.3f ms", 0.429);         // CSV bỏ qua định dạng này, in "%.6g"
tbl_row(&t, &r);

tbl_end(&t);
```

## Hàm

| Nhóm | Hàm |
|---|---|
| Bảng | `tbl_make`, `tbl_header`, `tbl_row`, `tbl_rule` (kẻ ngang, chỉ ở TEXT), `tbl_end`, `tbl_width` |
| Điền ô | `row_s` chuỗi, `row_sf` chuỗi kiểu `printf`, `row_u` số nguyên, `row_f` số thực, `row_dash` ô chưa có số |
| Chữ quanh bảng | `tbl_title`, `tbl_subtitle`, `tbl_kv`, `tbl_note` (không in ở CSV) |
| Tiện ích | `tbl_fmt_u64`, `tbl_parse_format` |

- `t.indent`: số dấu cách thụt lề ở TEXT.
- `t.skip`: ẩn vài cột đầu khi in. Nhờ đó cùng một `TblRow` in ra màn hình thiếu cột `array`, còn file CSV có đủ; chỉ số ô vẫn đếm từ 0.

## Giới hạn

- Chữ trong bảng nên là ASCII: độ rộng tính theo byte, tiếng Việt có dấu làm lệch cột.
- Tối đa 32 cột, 47 ký tự mỗi ô, 255 ký tự mỗi dòng chữ quanh bảng.
