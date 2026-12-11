# Hướng dẫn sử dụng `table_print.h`

Thư viện in bảng dùng chung cho các công cụ C/C++ trong `model/` (`perf`, `test`, `dse`, `c_ref`...).

- **Header**: `model/common/include/table_print.h`
- **Source**: `model/common/src/table_print.cpp`
- **Ví dụ thực tế trong repo**: `model/test/run_timing.cpp`

---

## 1. Ý tưởng thiết kế & 3 định dạng xuất

Khai báo danh sách cột **một lần** (`TblCol[]`) và nạp giá trị **theo kiểu gốc** vào `TblRow` (chuỗi, `uint64_t`, `double`, hoặc gạch ngang). Thư viện chỉ định dạng lúc in nên cùng một `TblRow` có thể xuất ra cả 3 dạng mà vẫn đúng chuẩn từng định dạng:

| Hằng số | Tên CLI (`tbl_parse_format`) | Mục đích & cách hiển thị |
|---|---|---|
| `TBL_TEXT` | `"text"` | In ra terminal: căn thẳng cột, ngăn cách 2 dấu cách, số nguyên có dấu phẩy nghìn (`1,097,506`), có khung `=` / `-`. |
| `TBL_MD` | `"md"` | Bảng Markdown chuẩn: dán thẳng vào log / báo cáo, tự căn lề (`---:` cho `AL_RIGHT`), tự escape ký tự `\|`. |
| `TBL_CSV` | `"csv"` | Xuất dữ liệu cho Python/pandas/Excel: dùng `TblCol.key` làm header, số thô không dấu phẩy nghìn, số thực luôn in `%.6g`, bỏ qua toàn bộ tiêu đề/chú thích quanh bảng. |

---

## 2. Cách biên dịch & include

Thêm đường dẫn include `model/common/include` và biên dịch kèm `model/common/src/table_print.cpp`:

```bash
g++ -Wall -Wextra -static \
  -Imodel/common/include \
  model/common/src/table_print.cpp \
  <file_cua_ban>.cpp \
  -o build/app.exe
```

Trong code:
```cpp
#include "table_print.h"
```

---

## 3. Ví dụ nhanh (Quick Start)

```cpp
#include <stdio.h>
#include "table_print.h"

int main(void) {
    // 1. Khai báo cột: { title, width, align, csv_key }
    static const TblCol COLS[] = {
        {"Layer",  8,  AL_LEFT,  "layer"},
        {"Cycles", 10, AL_RIGHT, "cycles"},
        {"Time",   9,  AL_RIGHT, "time_ms"},
        {"Err",    7,  AL_RIGHT, "err_pct"},
    };

    TblFormat fmt = TBL_TEXT; // đổi sang TBL_MD hoặc TBL_CSV để đổi định dạng
    Tbl t = tbl_make(COLS, 4, fmt, stdout);
    t.indent = 2;             // thụt lề 2 dấu cách (chỉ tác dụng ở TBL_TEXT)

    // 2. Văn bản mở đầu & tiêu đề bảng (tự động ẩn ở TBL_CSV)
    tbl_title(stdout, fmt, tbl_width(&t) + t.indent, "KET QUA DO TIMING (7x7)");
    tbl_kv(stdout, fmt, 2, 10, "Clock", "50 MHz");
    tbl_header(&t);

    // 3. Điền và in từng dòng
    TblRow r;
    tbl_row_clear(&r);
    row_s(&r, 0, "conv0");
    row_u(&r, 1, 21429);
    row_f(&r, 2, "%.3f ms", 0.429);
    row_f(&r, 3, "%+.2f%%", 0.005);
    tbl_row(&t, &r);

    tbl_row_clear(&r);
    row_s(&r, 0, "fc2");
    row_u(&r, 1, 222);
    row_f(&r, 2, "%.3f ms", 0.004);
    row_dash(&r, 3);          // TEXT/MD in "-", CSV để rỗng
    tbl_row(&t, &r);

    // 4. Kết thúc bảng & ghi chú
    tbl_end(&t);
    tbl_note(stdout, fmt, 2, "Note: so lieu đo tren ModelSim 10.5b.");
    return 0;
}
```

### Kết quả tương ứng theo từng `TblFormat`

- **`TBL_TEXT`**:
  ```text
  ==========================================
  KET QUA DO TIMING (7x7)
  ==========================================
    Clock      : 50 MHz
    Layer         Cycles       Time      Err
    ----------------------------------------
    conv0         21,429   0.429 ms   +0.01%
    fc2              222   0.004 ms        -
    ----------------------------------------
    Note: so lieu đo tren ModelSim 10.5b.
  ```
- **`TBL_MD`**:
  ```markdown
  ### KET QUA DO TIMING (7x7)
  - **Clock**: 50 MHz

  | Layer    |     Cycles |      Time |     Err |
  | -------- | ---------: | --------: | ------: |
  | conv0    |     21,429 |  0.429 ms |  +0.01% |
  | fc2      |        222 |  0.004 ms |       - |

  Note: so lieu đo tren ModelSim 10.5b.
  ```
- **`TBL_CSV`**:
  ```csv
  layer,cycles,time_ms,err_pct
  conv0,21429,0.429,0.005
  fc2,222,0.004,
  ```

---

## 4. Tham chiếu API chi tiết

### 4.1. Khai báo cột & cấu hình bảng

```cpp
typedef struct {
    const char* title;  // Tiêu đề hiển thị ở TEXT và MD
    int width;          // Độ rộng tối thiểu của cột (tính theo byte ASCII)
    TblAlign align;     // AL_LEFT hoặc AL_RIGHT
    const char* key;    // Tiêu đề cột ở CSV; để NULL sẽ lấy theo title
} TblCol;
```

| Hàm / Trường | Chức năng |
|---|---|
| `tbl_make(cols, n, fmt, out)` | Tạo bảng gồm `n` cột (tối đa `TBL_MAX_COLS = 32`); `out == NULL` tự lấy `stdout`; mặc định `skip = 0`, `indent = 0`. |
| `t.skip` | Ẩn `skip` cột đầu tiên khi in (xem mẹo xuất song song ở mục 5). Chỉ số `i` khi gọi `row_*` **vẫn đánh từ `0`**. |
| `t.indent` | Số dấu cách thụt lề trái cho cả tiêu đề, đường kẻ và dòng dữ liệu (chỉ áp dụng ở `TBL_TEXT`). |
| `tbl_width(&t)` | Trả về tổng bề rộng 1 dòng `TBL_TEXT` (gồm khoảng cách 2 dấu cách giữa các cột, không tính `indent`). |
| `tbl_header(&t)` | In dòng tiêu đề cột; ở `TBL_TEXT` kẻ thêm `-`; ở `TBL_MD` thêm dòng trống phía trên và dòng `| --- | ---: |`. |
| `tbl_row(&t, &r)` | Định dạng và in một `TblRow` theo `t.fmt`. |
| `tbl_rule(&t, ch)` | In đường kẻ ngang lặp ký tự `ch` (chỉ có tác dụng ở `TBL_TEXT`, vd ngăn cách trước dòng `TOTAL`). |
| `tbl_end(&t)` | Đóng bảng: `TBL_TEXT` kẻ `-`; `TBL_MD` in 1 dòng trống; `TBL_CSV` không in gì. |

### 4.2. Điền dữ liệu cho từng dòng (`TblRow`)

> **Luôn gọi `tbl_row_clear(&r)` trước khi điền một dòng mới.** Các ô không được điền mang kiểu `CELL_EMPTY` (in chuỗi rỗng).

| Hàm | Hành vi ở `TBL_TEXT` / `TBL_MD` | Hành vi ở `TBL_CSV` |
|---|---|---|
| `tbl_row_clear(&r)` | Xóa sạch toàn bộ dòng về `CELL_EMPTY`. | Như bên trái. |
| `row_s(&r, i, s)` | In chuỗi `s` (`NULL` thành `""`). | In `s` (tự bọc ngoặc kép nếu có `,`, `"`, `\n`). |
| `row_sf(&r, i, fmt, ...)` | In chuỗi định dạng kiểu `printf` (vd `row_sf(&r, 0, "%ux%u", R, C)`). | In đúng chuỗi đã định dạng. |
| `row_u(&r, i, v)` | Số nguyên `uint64_t` có dấu phẩy nghìn (`1,097,506`). | Số nguyên thô (`1097506`). |
| `row_f(&r, i, fmt, v)` | Số thực `double` theo `fmt` (vd `"%.2f%%"`, `"%.3f ms"`; `NULL` dùng `"%.6g"`). | **Bỏ qua `fmt` hiển thị**, luôn in `"%.6g"` để máy đọc được. |
| `row_dash(&r, i)` | In dấu `"-"` (dùng cho giá trị chưa đo / N/A). | Ô rỗng `""`. |

### 4.3. Văn bản quanh bảng (tự bỏ qua khi `fmt == TBL_CSV`)

| Hàm | `TBL_TEXT` | `TBL_MD` | `TBL_CSV` |
|---|---|---|---|
| `tbl_title(out, fmt, width, fmt_str, ...)` | Khung `=` rộng `width` trên/dưới tiêu đề | `### <text>` | Không in |
| `tbl_subtitle(out, fmt, indent, fmt_str, ...)` | Dòng trống + thụt `indent` + `<text>` | `**<text>**` | Không in |
| `tbl_kv(out, fmt, indent, key_w, key, val_fmt, ...)` | Thụt `indent` + `key : val` (căn trái `key_w`) | `- **key**: val` | Không in |
| `tbl_note(out, fmt, indent, fmt_str, ...)` | Thụt `indent` + `<text>` | Đoạn riêng (tự thoát ký tự đầu `*-+#>\|`) | Không in |

### 4.4. Hàm tiện ích

- `const char* tbl_fmt_u64(char* buf, size_t sz, uint64_t v)`: Chuyển số nguyên thành chuỗi có dấu phẩy ngăn nghìn (dùng khi cần in số trong `tbl_kv` hoặc `tbl_note`).
- `bool tbl_parse_format(const char* s, TblFormat* fmt)`: Đọc tham số dòng lệnh `--format`: nhận `"text"`, `"md"`, `"csv"`, trả về `false` nếu sai.

---

## 5. Mẹo dùng thực chiến trong `BioAISoC`

### Xuất song song Terminal + File CSV từ cùng một `TblRow` (dùng `t.skip`)

Khi quét nhiều mảng PE, file CSV cần thêm cột đầu tiên `array` (ví dụ `7x7`) ở mọi dòng để lọc bằng pandas, còn bảng in trên màn hình đã ghi tên mảng ở tiêu đề nên không cần lặp cột `array`:

```cpp
static const TblCol COLS[] = {
    {"Array",  5, AL_LEFT,  "array"},   // cột 0: chỉ hiện trong CSV
    {"Layer",  6, AL_LEFT,  "layer"},   // cột 1
    {"Cycles", 9, AL_RIGHT, "cycles"},  // cột 2
};

Tbl scr = tbl_make(COLS, 3, fmt, stdout);
scr.skip = 1;                           // ẩn cột 0 trên màn hình

Tbl csv = tbl_make(COLS, 3, TBL_CSV, fp_csv);
// csv.skip = 0 -> giữ đủ cả 3 cột trong file CSV

// Cùng một TblRow, đánh số cột đầy đủ 0..2:
TblRow r;
tbl_row_clear(&r);
row_sf(&r, 0, "%ux%u", R, C);
row_s(&r, 1, "conv0");
row_u(&r, 2, 21429);

tbl_row(&scr, &r);   // in: conv0     21,429
tbl_row(&csv, &r);   // in: 7x7,conv0,21429
```

### Tích hợp cờ `--format` trên CLI

```cpp
TblFormat fmt = TBL_TEXT;
if (strcmp(argv[i], "--format") == 0 && i + 1 < argc) {
    if (!tbl_parse_format(argv[++i], &fmt)) {
        fprintf(stderr, "Format khong hop le (chi nhan: text, md, csv)\n");
        return 1;
    }
}
```

---

## 6. Lưu ý & Giới hạn cần tránh

1. **Chỉ dùng ký tự ASCII trong tên cột và nội dung ô**: Độ rộng cột căn theo số byte (`strlen` / `fprintf("%*s")`), nên chuỗi tiếng Việt có dấu UTF-8 (2–3 byte/ký tự) sẽ làm cột bị lệch khi in `TBL_TEXT` và `TBL_MD`.
2. **Giới hạn kích thước tĩnh**:
   - Tối đa **`TBL_MAX_COLS = 32`** cột (chỉ số `i < 0` hoặc `i >= 32` bị bỏ qua an toàn).
   - Độ dài tối đa mỗi ô **`TBL_CELL_LEN = 48`** byte (gồm ký tự kết thúc `'\0'`).
   - Buffer văn bản của `tbl_title`, `tbl_subtitle`, `tbl_kv`, `tbl_note` là **256 byte**.
3. **Thứ tự gọi `tbl_rule` trước dòng tổng**: Khi muốn chèn dòng `TOTAL`, gọi `tbl_rule(&t, '-')` rồi gọi `tbl_row(&t, &r_total)` và cuối cùng `tbl_end(&t)` — ở chế độ `TBL_MD` và `TBL_CSV`, `tbl_rule` tự động bỏ qua nên không làm hỏng bảng.
4. **Độ rộng cột Markdown (`TBL_MD`)**: `tbl_header` tự bảo đảm gạch ngang phân cách có tối thiểu 3 ký tự (`---` / `--:`) ngay cả khi `width < 3`.
