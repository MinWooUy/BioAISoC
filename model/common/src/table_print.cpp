#include "table_print.h"

#include <stdarg.h>
#include <string.h>

static const int GAP = 2;   // số dấu cách giữa hai cột ở TEXT

static void put_n(FILE* out, char ch, int n){ for(int i = 0; i < n; i++) fputc(ch, out); }   // n <= 0: không in

// ================================================================ tiện ích
const char* tbl_fmt_u64(char* buf, size_t sz, uint64_t v){
	char raw[32];
	int len = snprintf(raw, sizeof raw, "%llu", (unsigned long long)v);
	size_t o = 0;
	for(int i = 0; i < len && o + 1 < sz; i++){
		if(i && (len - i) % 3 == 0 && o + 2 < sz) buf[o++] = ',';
		buf[o++] = raw[i];
	}
	buf[o] = '\0';
	return buf;
}

bool tbl_parse_format(const char* s, TblFormat* fmt){
	if(!strcmp(s, "text")){ *fmt = TBL_TEXT; return true; }
	if(!strcmp(s, "md"))  { *fmt = TBL_MD;   return true; }
	if(!strcmp(s, "csv")) { *fmt = TBL_CSV;  return true; }
	return false;
}

// ================================================================ ô
void tbl_row_clear(TblRow* r){ memset(r, 0, sizeof *r); }

void row_s(TblRow* r, int i, const char* s){
	if(i < 0 || i >= TBL_MAX_COLS) return;
	r->kind[i] = CELL_STR;
	snprintf(r->s[i], TBL_CELL_LEN, "%s", s ? s : "");
}

void row_sf(TblRow* r, int i, const char* fmt, ...){
	if(i < 0 || i >= TBL_MAX_COLS) return;
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(r->s[i], TBL_CELL_LEN, fmt, ap);
	va_end(ap);
	r->kind[i] = CELL_STR;
}

void row_u(TblRow* r, int i, uint64_t v){
	if(i < 0 || i >= TBL_MAX_COLS) return;
	r->kind[i] = CELL_U64;
	r->u[i] = v;
}

void row_f(TblRow* r, int i, const char* fmt, double v){
	if(i < 0 || i >= TBL_MAX_COLS) return;
	r->kind[i] = CELL_F64;
	r->f[i] = v;
	r->ffmt[i] = fmt;
}

void row_dash(TblRow* r, int i){
	if(i < 0 || i >= TBL_MAX_COLS) return;
	r->kind[i] = CELL_DASH;
}

// Chuyển ô thành chữ theo dạng xuất
static const char* cell_text(const Tbl* t, const TblRow* r, int i, char* buf, size_t sz){
	switch(r->kind[i]){
		case CELL_STR:  return r->s[i];
		case CELL_U64:
			if(t->fmt == TBL_CSV){ snprintf(buf, sz, "%llu", (unsigned long long)r->u[i]); return buf; }
			return tbl_fmt_u64(buf, sz, r->u[i]);
		case CELL_F64:   // CSV: bỏ fmt hiển thị (làm tròn, hậu tố "x"), in đủ chữ số để máy đọc
			snprintf(buf, sz, (t->fmt == TBL_CSV || !r->ffmt[i]) ? "%.6g" : r->ffmt[i], r->f[i]);
			return buf;
		case CELL_DASH: return t->fmt == TBL_CSV ? "" : "-";
		case CELL_EMPTY: break;
	}
	return "";
}

// ================================================================ bảng
Tbl tbl_make(const TblCol* cols, int n, TblFormat fmt, FILE* out){
	Tbl t;
	t.cols = cols;
	t.n = n < TBL_MAX_COLS ? n : TBL_MAX_COLS;
	t.skip = 0;
	t.indent = 0;
	t.fmt = fmt;
	t.out = out ? out : stdout;
	return t;
}

int tbl_width(const Tbl* t){
	int w = 0;
	for(int i = t->skip; i < t->n; i++) w += t->cols[i].width + (i > t->skip ? GAP : 0);
	return w;
}

static void csv_cell(FILE* out, const char* s){
	if(!strpbrk(s, ",\"\n")){ fputs(s, out); return; }
	fputc('"', out);
	for(const char* p = s; *p; p++){ if(*p == '"') fputc('"', out); fputc(*p, out); }
	fputc('"', out);
}

// Ô Markdown: thoát '|' (thành "\|") rồi đệm cho thẳng cột trong file nguồn
static void md_cell(FILE* out, const char* s, int width, TblAlign al){
	int len = 0;
	for(const char* p = s; *p; p++) len += (*p == '|') ? 2 : 1;
	fputc(' ', out);
	if(al == AL_RIGHT) put_n(out, ' ', width - len);
	for(const char* p = s; *p; p++){ if(*p == '|') fputc('\\', out); fputc(*p, out); }
	if(al != AL_RIGHT) put_n(out, ' ', width - len);
	fputs(" |", out);
}

// In một dòng từ mảng chuỗi (dùng chung cho tiêu đề và dữ liệu)
static void emit(const Tbl* t, const char* const* cell){
	FILE* out = t->out;
	switch(t->fmt){
		case TBL_TEXT:
			put_n(out, ' ', t->indent);
			for(int i = t->skip; i < t->n; i++){
				const TblCol* c = &t->cols[i];
				if(i > t->skip) put_n(out, ' ', GAP);
				if(c->align == AL_RIGHT)  fprintf(out, "%*s", c->width, cell[i]);
				else if(i == t->n - 1)    fputs(cell[i], out);            // cột cuối căn trái: không đệm cuối dòng
				else                      fprintf(out, "%-*s", c->width, cell[i]);
			}
			break;
		case TBL_MD:
			fputc('|', out);
			for(int i = t->skip; i < t->n; i++) md_cell(out, cell[i], t->cols[i].width, t->cols[i].align);
			break;
		case TBL_CSV:
			for(int i = t->skip; i < t->n; i++){
				if(i > t->skip) fputc(',', out);
				csv_cell(out, cell[i]);
			}
			break;
	}
	fputc('\n', out);
}

void tbl_header(const Tbl* t){
	if(t->fmt == TBL_MD) fputc('\n', t->out);   // bảng MD phải cách đoạn/danh sách phía trên một dòng trống
	const char* cell[TBL_MAX_COLS];
	for(int i = 0; i < t->n; i++){
		const TblCol* c = &t->cols[i];
		cell[i] = (t->fmt == TBL_CSV && c->key) ? c->key : c->title;
	}
	emit(t, cell);
	if(t->fmt == TBL_TEXT) tbl_rule(t, '-');
	if(t->fmt == TBL_MD){
		fputc('|', t->out);
		for(int i = t->skip; i < t->n; i++){
			int w = t->cols[i].width < 3 ? 3 : t->cols[i].width;
			fputc(' ', t->out);
			if(t->cols[i].align == AL_RIGHT){ put_n(t->out, '-', w - 1); fputc(':', t->out); }
			else put_n(t->out, '-', w);
			fputs(" |", t->out);
		}
		fputc('\n', t->out);
	}
}

void tbl_row(const Tbl* t, const TblRow* r){
	char buf[TBL_MAX_COLS][TBL_CELL_LEN];
	const char* cell[TBL_MAX_COLS];
	for(int i = 0; i < t->n; i++) cell[i] = cell_text(t, r, i, buf[i], TBL_CELL_LEN);
	emit(t, cell);
}

void tbl_rule(const Tbl* t, char ch){
	if(t->fmt != TBL_TEXT) return;
	put_n(t->out, ' ', t->indent);
	put_n(t->out, ch, tbl_width(t));
	fputc('\n', t->out);
}

void tbl_end(const Tbl* t){
	if(t->fmt == TBL_TEXT) tbl_rule(t, '-');
	else if(t->fmt == TBL_MD) fputc('\n', t->out);
}

// ================================================================ văn bản quanh bảng (CSV: không in)
#define FORMAT_TEXT(buf, fmt_arg) \
	do{ va_list ap; va_start(ap, fmt_arg); vsnprintf(buf, sizeof buf, fmt_arg, ap); va_end(ap); }while(0)

void tbl_title(FILE* out, TblFormat fmt, int width, const char* text_fmt, ...){
	if(fmt == TBL_CSV) return;
	char text[256];
	FORMAT_TEXT(text, text_fmt);
	if(fmt == TBL_MD){ fprintf(out, "\n### %s\n", text); return; }   // dòng trống sau do tbl_header/tbl_kv lo
	fputc('\n', out);
	put_n(out, '=', width); fputc('\n', out);
	fprintf(out, "%s\n", text);
	put_n(out, '=', width); fputc('\n', out);
}

void tbl_subtitle(FILE* out, TblFormat fmt, int indent, const char* text_fmt, ...){
	if(fmt == TBL_CSV) return;
	char text[256];
	FORMAT_TEXT(text, text_fmt);
	if(fmt == TBL_MD){ fprintf(out, "\n**%s**\n", text); return; }
	fputc('\n', out);
	put_n(out, ' ', indent);
	fprintf(out, "%s\n", text);
}

void tbl_kv(FILE* out, TblFormat fmt, int indent, int key_w, const char* key, const char* val_fmt, ...){
	if(fmt == TBL_CSV) return;
	char val[256];
	FORMAT_TEXT(val, val_fmt);
	if(fmt == TBL_MD){ fprintf(out, "- **%s**: %s\n", key, val); return; }
	put_n(out, ' ', indent);
	fprintf(out, "%-*s : %s\n", key_w, key, val);
}

void tbl_note(FILE* out, TblFormat fmt, int indent, const char* text_fmt, ...){
	if(fmt == TBL_CSV) return;
	char text[256];
	FORMAT_TEXT(text, text_fmt);
	if(fmt == TBL_MD){   // đoạn riêng; ký tự đầu là cú pháp MD (* - + # > |) thì thoát để không thành danh sách/tiêu đề
		fputc('\n', out);
		if(text[0] && strchr("*-+#>|", text[0])) fputc('\\', out);
		fprintf(out, "%s\n", text);
		return;
	}
	put_n(out, ' ', indent);
	fprintf(out, "%s\n", text);
}
