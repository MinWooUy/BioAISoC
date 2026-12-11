// Thư viện in bảng dùng chung cho các công cụ trong model/ (perf, dse, c_ref...).
//
// Một bảng khai báo cột một lần; cùng khai báo đó xuất được 3 dạng:
//   TBL_TEXT  terminal: cột căn thẳng, số nguyên có dấu phẩy ngăn nghìn (1,097,506)
//   TBL_MD    Markdown: dán thẳng vào log/report
//   TBL_CSV   CSV: số thô, tiêu đề cột lấy từ TblCol.key (tên máy đọc được). Chỉ có dữ liệu:
//             tbl_title/tbl_subtitle/tbl_kv/tbl_note không in gì để file vẫn đọc được bằng pandas/Excel.
//
// Cách dùng:
//   static const TblCol COLS[] = {{"Layer", 6, AL_LEFT, "layer"}, {"Chu ky", 10, AL_RIGHT, "cycles"}};
//   Tbl t = tbl_make(COLS, 2, TBL_TEXT, stdout);
//   tbl_header(&t);
//   TblRow r; tbl_row_clear(&r);
//   row_s(&r, 0, "conv0"); row_u(&r, 1, 21429);
//   tbl_row(&t, &r);
//   tbl_end(&t);
//
// Ô của một dòng được lưu kèm kiểu (chuỗi, số nguyên, số thực, gạch ngang) và chỉ được định dạng
// lúc in, nên cùng một TblRow in ra bảng TEXT và file CSV vẫn đúng dạng của từng bên.
// Chỉ hỗ trợ chữ ASCII: độ rộng cột đếm theo byte.
#ifndef TABLE_PRINT_H
#define TABLE_PRINT_H

#include <stdio.h>
#include <stdint.h>
#include <stdbool.h>

#define TBL_MAX_COLS 32
#define TBL_CELL_LEN 48

typedef enum { AL_LEFT, AL_RIGHT } TblAlign;
typedef enum { TBL_TEXT, TBL_MD, TBL_CSV } TblFormat;

typedef struct {
	const char* title;   // tiêu đề hiển thị (TEXT, MD)
	int width;           // độ rộng tối thiểu của cột
	TblAlign align;
	const char* key;     // tiêu đề CSV; NULL thì dùng title
} TblCol;

typedef struct {
	const TblCol* cols;
	int n;               // tổng số cột của khai báo
	int skip;            // ẩn `skip` cột đầu (vd cột "Mang" chỉ cần trong CSV); ô của dòng vẫn đánh số từ 0
	int indent;          // số dấu cách thụt đầu dòng (chỉ TEXT)
	TblFormat fmt;
	FILE* out;
} Tbl;

typedef enum { CELL_EMPTY, CELL_STR, CELL_U64, CELL_F64, CELL_DASH } TblCellKind;

typedef struct {
	TblCellKind kind[TBL_MAX_COLS];
	char s[TBL_MAX_COLS][TBL_CELL_LEN];
	uint64_t u[TBL_MAX_COLS];
	double f[TBL_MAX_COLS];
	const char* ffmt[TBL_MAX_COLS];
} TblRow;

// ---- bảng
Tbl  tbl_make(const TblCol* cols, int n, TblFormat fmt, FILE* out);
int  tbl_width(const Tbl* t);                         // bề rộng dòng TEXT (không tính indent)
void tbl_header(const Tbl* t);                        // tiêu đề cột (+ đường kẻ ở TEXT/MD)
void tbl_row(const Tbl* t, const TblRow* r);
void tbl_rule(const Tbl* t, char ch);                 // đường kẻ, chỉ TEXT
void tbl_end(const Tbl* t);                           // TEXT: kẻ '-'; MD: dòng trống; CSV: không in

// ---- ô của một dòng
void tbl_row_clear(TblRow* r);
void row_s (TblRow* r, int i, const char* s);
void row_sf(TblRow* r, int i, const char* fmt, ...);  // chuỗi kiểu printf
void row_u (TblRow* r, int i, uint64_t v);            // TEXT/MD: 1,097,506; CSV: 1097506
void row_f (TblRow* r, int i, const char* fmt, double v);   // fmt chỉ cho TEXT/MD; CSV luôn in "%.6g"
void row_dash(TblRow* r, int i);                      // TEXT/MD: "-"; CSV: rỗng

// ---- văn bản quanh bảng (tự đổi dạng theo fmt)
void tbl_title(FILE* out, TblFormat fmt, int width, const char* text_fmt, ...);   // tiêu đề mục (khung '=')
void tbl_subtitle(FILE* out, TblFormat fmt, int indent, const char* text_fmt, ...); // tiêu đề phụ trên một bảng
void tbl_kv(FILE* out, TblFormat fmt, int indent, int key_w, const char* key, const char* val_fmt, ...);
void tbl_note(FILE* out, TblFormat fmt, int indent, const char* text_fmt, ...);   // chú thích dưới bảng

// ---- tiện ích
const char* tbl_fmt_u64(char* buf, size_t sz, uint64_t v);    // 1097506 -> "1,097,506"
bool tbl_parse_format(const char* s, TblFormat* fmt);          // "text" | "md" | "csv"

#endif /* TABLE_PRINT_H */
