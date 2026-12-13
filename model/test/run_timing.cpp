// Chạy thử model thời gian (tile planner + timing model) và in kết quả, không assert.
// Build và chạy: bash scripts/run_timing.sh [tùy chọn]
//
//   --array 7x7[,4x4,...]  mảng PE cần chạy (mặc định 7x7); lặp lại cờ cũng được
//   --clk MHZ              xung nhịp để đổi ra ms (mặc định 50)
//   --bpc W                byte loader đọc mỗi chu kỳ (= --set load_bpc=W)
//   --overlap              nạp chồng tính (= --set overlap=1)
//   --set KEY=VAL          đổi một hệ số của TimingProfile (xem --keys)
//   --detail               in thêm bảng 9 pha của từng nhóm ô
//   --sweep                chỉ in một dòng tổng cho mỗi mảng (để so nhiều mảng)
//   --csv FILE             ghi thêm bảng layer ra file CSV (số thô), song song với output màn hình
//   --format text|md|csv   dạng output: text (mặc định), md (dán vào log/report), csv (pipe sang công cụ khác)
//   --keys                 in danh sách hệ số và giá trị hiện tại
//
// Cột "Do" chỉ hiện khi profile chưa bị đổi: đó là số đo trên RTL hiện tại (main @ 7457648).
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "estimator.h"     // eval_layer chung với run_perf (kéo theo ppa_types, timing_model, tile_planner)
#include "model_graph.h"
#include "table_print.h"

// Thêm hệ số mới vào TimingProfile thì chỉ cần thêm 1 dòng vào bảng này.
static const struct { 
	const char* name; 
	uint32_t TimingProfile::* field; 
	const char* note; 
} KEYS[] = {
	{"load_lat",    &TimingProfile::load_lat,    "do tre loader + FIFO"},
	{"load_bpc",    &TimingProfile::load_bpc,    "byte loader doc moi chu ky (W)"},
	{"launch",      &TimingProfile::launch,      "S_CORE_START"},
	{"preload_c",   &TimingProfile::preload_c,   "preload = cu + preload_c"},
	{"compute_c",   &TimingProfile::compute_c,   "compute = K + ru + cu + compute_c"},
	{"drain_c",     &TimingProfile::drain_c,     "drain = cu + drain_c"},
	{"post_c",      &TimingProfile::post_c,      "post = R + post_c"},
	{"write_c",     &TimingProfile::write_c,     "write = n_out + write_c"},
	{"handshake",   &TimingProfile::handshake,   "commit + phat o ke"},
	{"layer_close", &TimingProfile::layer_close, "dong layer (conv)"},
	{"xs_per_col",  &TimingProfile::xs_per_col,  "FC: xs = xs_per_col * cu + xs_c"},
	{"xs_c",        &TimingProfile::xs_c,        "FC: hang so cua pha xs"},
	{"fc_close",    &TimingProfile::fc_close,    "ngoai cac o cua layer FC"},
	{"gpack_rows",  &TimingProfile::gpack_rows,  "FC, F_GAP_IN: + gpack_rows*k_len"},
};
static const int N_KEYS = (int)(sizeof(KEYS) / sizeof(KEYS[0]));

static bool set_key(TimingProfile* p, const char* kv){
	const char* eq = strchr(kv, '=');
	if(!eq) return false;
	size_t n = (size_t)(eq - kv);
	if(n == 7 && strncmp(kv, "overlap", 7) == 0){ p->overlap = atoi(eq + 1) != 0; return true; }
	for(int i = 0; i < N_KEYS; i++){
		if(strlen(KEYS[i].name) == n && strncmp(kv, KEYS[i].name, n) == 0){
			p->*(KEYS[i].field) = (uint32_t)strtoul(eq + 1, NULL, 10);
			return true;
		}
	}
	return false;
}

static void print_keys(const TimingProfile* p, TblFormat fmt){
	static const TblCol C[] = {
		{"He so", 12, AL_LEFT, "key"}, {"Gia tri", 7, AL_RIGHT, "value"}, {"Y nghia", 34, AL_LEFT, "note"},
	};
	Tbl t = tbl_make(C, 3, fmt, stdout);
	t.indent = 2;
	tbl_subtitle(stdout, fmt, 0, "He so TimingProfile (doi bang --set KEY=VAL)");
	tbl_header(&t);
	TblRow r;
	for(int i = 0; i < N_KEYS; i++){
		tbl_row_clear(&r);
		row_s(&r, 0, KEYS[i].name); row_u(&r, 1, p->*(KEYS[i].field)); row_s(&r, 2, KEYS[i].note);
		tbl_row(&t, &r);
	}
	tbl_row_clear(&r);
	row_s(&r, 0, "overlap"); row_u(&r, 1, p->overlap ? 1 : 0); row_s(&r, 2, "1: nap chong tinh");
	tbl_row(&t, &r);
	tbl_end(&t);
}

// 0 = chưa đo. Nguồn: board 7x7/6x8/3x3, tb_tile_timing LAST_LAYER=3 (4x4, 8x4),
// tb_fc_layers (FC 3x3, 4x4, 8x4, 6x5). tot = tổng 6 layer đo trên board.
// 6x5: mô phỏng dừng giữa conv3 (39/104 ô, từng ô lệch 0 chu kỳ) nên ô conv3 để 0.
typedef struct { 
	uint8_t r, c; 
	uint64_t cyc[MODEL_NUM_LAYERS]; 
	uint64_t tot; 
	const char* src; 
} Ref;
static const Ref REFS[] = {
	{7, 7, {21429, 104379, 124603, 113321, 3137, 222}, 367091,  "board + tb_tile_timing"},
	{4, 4, {29949, 161349, 194341, 194837, 3410, 219}, 0,       "tb_tile_timing (conv) + tb_fc_layers (FC)"},
	{8, 4, {22929, 141669, 171877, 164117, 3442, 223}, 0,       "tb_tile_timing (conv) + tb_fc_layers (FC)"},
	{3, 3, {0, 0, 0, 0, 3755, 274},                    1097565, "board (tong) + tb_fc_layers (FC)"},
	{6, 8, {0, 0, 0, 0, 0, 0},                         347003,  "board (tong)"},
	{6, 5, {25269, 130149, 143173, 0, 3396, 221},      0,       "tb_tile_timing (conv0-2) + tb_fc_layers (FC)"},
};

static const Ref* find_ref(uint8_t r, uint8_t c){
	for(size_t i = 0; i < sizeof(REFS) / sizeof(REFS[0]); i++)
		if(REFS[i].r == r && REFS[i].c == c) return &REFS[i];
	return NULL;
}

static const char* kind_name(TileKind k){
	switch(k){
		case TK_CONV:       return "conv";
		case TK_CONV_POOL:  return "pool";
		case TK_CONV_GAP:   return "gap";
		case TK_FC_COMBINE: return "fc_comb";
		case TK_FC_INT32:   return "fc_i32";
	}
	return "?";
}

static bool is_fc(TileKind k){ 
	return k == TK_FC_COMBINE || k == TK_FC_INT32; 
}

typedef struct { 
	uint8_t r, c; 
} Array;

static int parse_arrays(const char* s, Array* out, int n, int cap){
	while(*s && n < cap){
		unsigned r, c;
		if(sscanf(s, "%ux%u", &r, &c) != 2 || r == 0 || c == 0 || r > 255 || c > 255){
			fprintf(stderr, "Sai dinh dang mang: '%s' (vd 7x7)\n", s);
			exit(2);
		}
		out[n].r = (uint8_t)r; out[n].c = (uint8_t)c; n++;
		const char* comma = strchr(s, ',');
		if(!comma) break;
		s = comma + 1;
	}
	return n;
}

// Giới hạn phần cứng cho check_layer_fit; giữ giống hw_base trong main_eval.cpp.
// pe_rows, pe_cols, clk_hz được ghi đè theo --array và --clk.
static const HwParams HW_DEFAULT = {7, 7, 50000000, 4096, 16384, 1024, 64, 256};

// Kết quả 1 layer. Số liệu (chu kỳ, MAC, load, fit) lấy từ eval_layer chung trong analytical_model.cpp,
// cũng là hàm run_perf dùng, nên hai công cụ không thể lệch nhau. plan chỉ giữ để in loại ô và bảng --detail.
typedef struct {
	LayerMetrics m;
	LayerPlan plan;
} LayerResult;

static LayerResult eval_one(const LayerConfig* L, const HwParams* hw, const CostTable* cost){
	LayerResult r = {};
	r.m = eval_layer(L, hw, cost);
	r.plan = plan_layer(L, hw);   // parse_arrays đã chặn pe_rows/pe_cols = 0
	return r;
}

// Cột 0 ("Mang") chỉ in ở CSV (mỗi dòng cần biết thuộc mảng nào); TEXT/MD đã có tiêu đề mảng nên ẩn đi.
static const TblCol LAYER_COLS[] = {
	{"Mang", 6, AL_LEFT, "array"},     {"Layer", 6, AL_LEFT, "layer"},   {"Loai", 7, AL_LEFT, "kind"},
	{"So o", 6, AL_RIGHT, "tiles"},    {"Nhom", 4, AL_RIGHT, "groups"},  {"MAC", 9, AL_RIGHT, "macs"},
	{"Chu ky", 10, AL_RIGHT, "cycles"},{"ms", 7, AL_RIGHT, "ms"},        {"Util%", 6, AL_RIGHT, "util_pct"},
	{"Load%", 6, AL_RIGHT, "load_pct"},{"Do", 10, AL_RIGHT, "ref_cycles"},{"Lech%", 7, AL_RIGHT, "dev_pct"},
};
static const int N_LAYER_COLS = (int)(sizeof(LAYER_COLS) / sizeof(LAYER_COLS[0]));

static const TblCol PHASE_COLS[] = {
	{"Layer", 6, AL_LEFT, "layer"},   {"So o", 5, AL_RIGHT, "count"},   {"ru x cu", 7, AL_RIGHT, "shape"},
	{"K", 4, AL_RIGHT, "k"},          {"N_out", 5, AL_RIGHT, "n_out"},  {"load", 5, AL_RIGHT, "load"},
	{"lau", 3, AL_RIGHT, "launch"},   {"pre", 4, AL_RIGHT, "preload"},  {"comp", 5, AL_RIGHT, "compute"},
	{"drain", 5, AL_RIGHT, "drain"},  {"post", 4, AL_RIGHT, "post"},    {"xs", 3, AL_RIGHT, "xs"},
	{"write", 5, AL_RIGHT, "write"},  {"hs", 3, AL_RIGHT, "handshake"}, {"Tong/o", 7, AL_RIGHT, "total"},
	{"Load%", 6, AL_RIGHT, "load_pct"},
};
static const int N_PHASE_COLS = (int)(sizeof(PHASE_COLS) / sizeof(PHASE_COLS[0]));

static const TblCol SWEEP_COLS[] = {
	{"Mang", 6, AL_LEFT, "array"},       {"PE", 4, AL_RIGHT, "pes"},           {"Chu ky", 10, AL_RIGHT, "cycles"},
	{"ms", 7, AL_RIGHT, "ms"},           {"Util%", 6, AL_RIGHT, "util_pct"},   {"Load%", 6, AL_RIGHT, "load_pct"},
	{"so voi dau", 10, AL_RIGHT, "ratio_vs_first"}, {"Board do", 10, AL_RIGHT, "board_cycles"},
	{"Lech%", 7, AL_RIGHT, "dev_pct"},
};
static const int N_SWEEP_COLS = (int)(sizeof(SWEEP_COLS) / sizeof(SWEEP_COLS[0]));

static double pct(uint64_t a, uint64_t b){ return b ? 100.0 * (double)a / (double)b : 0.0; }
static double dev_pct(uint64_t model, uint64_t ref){ return 100.0 * ((double)model - (double)ref) / (double)ref; }

// Một dòng của bảng layer. mark: thêm '!' sau tên layer khi check_layer_fit báo không vừa (chỉ cho TEXT/MD).
static void fill_layer_row(TblRow* row, const HwParams* hw, int i, const LayerResult* r, const Ref* ref, bool mark){
	const LayerMetrics* m = &r->m;
	uint64_t rv = ref ? ref->cyc[i] : 0;

	tbl_row_clear(row);
	row_sf(row, 0, "%ux%u", hw->pe_rows, hw->pe_cols);
	row_sf(row, 1, "%s%s", m->name, (mark && !m->fits_hw) ? "!" : "");
	row_s (row, 2, r->plan.n_shapes ? kind_name(r->plan.shapes[0].kind) : "-");
	row_u (row, 3, m->tiles);
	row_u (row, 4, m->n_shapes);
	row_u (row, 5, m->macs);
	row_u (row, 6, m->cycles);
	row_f (row, 7, "%.3f", m->latency_ms);
	row_f (row, 8, "%.1f", m->pe_util_pct);
	row_f (row, 9, "%.1f", pct(m->load_cycles, m->cycles));
	if(rv){ row_u(row, 10, rv); row_f(row, 11, "%+.2f", dev_pct(m->cycles, rv)); }
	else  { row_dash(row, 10);  row_dash(row, 11); }
}

static void print_phase_table(const LayerResult* res, uint32_t R, const TimingProfile* p, TblFormat fmt){
	Tbl t = tbl_make(PHASE_COLS, N_PHASE_COLS, fmt, stdout);
	t.indent = 2;
	tbl_subtitle(stdout, fmt, 2, "Chi tiet 9 pha cua tung nhom o (chu ky moi o)");
	tbl_header(&t);
	bool any_fc = false;
	TblRow row;
	for(int i = 0; i < MODEL_NUM_LAYERS; i++){
		const LayerPlan* pl = &res[i].plan;
		for(uint32_t j = 0; j < pl->n_shapes; j++){
			const TileShape* s = &pl->shapes[j];
			TilePhase ph = tile_phase(s, R, p);
			bool fc = is_fc(s->kind);
			any_fc |= fc;
			uint32_t v[9] = {ph.load, ph.launch, ph.preload, ph.compute, ph.drain, ph.post, ph.xs, ph.write, ph.handshake};

			tbl_row_clear(&row);
			row_s (&row, 0, j == 0 ? MODEL_LAYERS[i].name : "");
			row_u (&row, 1, s->count);
			row_sf(&row, 2, "%ux%u", s->ru, s->cu);
			row_u (&row, 3, s->k);
			row_u (&row, 4, s->n_out);
			for(int q = 0; q < 9; q++){
				if(!fc && q == 6) row_dash(&row, 5 + q);   // xs chỉ có ở FC
				else              row_u(&row, 5 + q, v[q]);
			}
			row_u(&row, 14, ph.total);
			row_f(&row, 15, "%.1f", pct(ph.load, ph.total));
			tbl_row(&t, &row);
		}
	}
	tbl_end(&t);
	if(any_fc)
		tbl_note(stdout, fmt, 2, "FC: xs = %u*cu + %u (FSM xs), fc_i32 write = 0; layer FC cong them fc_close (%u) + gpack_rows*k_len (%u*k_len, khi F_GAP_IN)",
		         p->xs_per_col, p->xs_c, p->fc_close, p->gpack_rows);
	tbl_note(stdout, fmt, 2, "lau = launch, hs = handshake (commit + phat o ke)");
}

int main(int argc, char** argv){
	TimingProfile prof = PROFILE_RTL_V1;
	bool modified = false, detail = false, sweep = false, show_keys = false;
	double clk_mhz = 50.0;
	const char* csv_path = NULL;
	TblFormat fmt = TBL_TEXT;
	Array arrays[64];
	int n_arr = 0;

	for(int i = 1; i < argc; i++){
		const char* a = argv[i];
		bool has_val = (i + 1 < argc);
		if(!strcmp(a, "--array") && has_val)      n_arr = parse_arrays(argv[++i], arrays, n_arr, 64);
		else if(!strcmp(a, "--clk") && has_val)   clk_mhz = atof(argv[++i]);
		else if(!strcmp(a, "--bpc") && has_val)   { prof.load_bpc = (uint32_t)atoi(argv[++i]); modified = true; }
		else if(!strcmp(a, "--overlap"))          { prof.overlap = true; modified = true; }
		else if(!strcmp(a, "--set") && has_val)   {
			if(!set_key(&prof, argv[++i])){ fprintf(stderr, "Khong biet he so '%s' (xem --keys)\n", argv[i]); return 2; }
			modified = true;
		}
		else if(!strcmp(a, "--detail"))           detail = true;
		else if(!strcmp(a, "--sweep"))            sweep = true;
		else if(!strcmp(a, "--csv") && has_val)   csv_path = argv[++i];
		else if(!strcmp(a, "--format") && has_val){
			if(!tbl_parse_format(argv[++i], &fmt)){ fprintf(stderr, "--format: text | md | csv\n"); return 2; }
		}
		else if(!strcmp(a, "--keys"))             show_keys = true;
		else { fprintf(stderr, "Tuy chon khong hop le: %s (xem dau file run_timing.cpp)\n", a); return 2; }
	}
	if(show_keys){ print_keys(&prof, fmt); return 0; }
	if(n_arr == 0){ arrays[0].r = 7; arrays[0].c = 7; n_arr = 1; }
	if(prof.load_bpc == 0){ fprintf(stderr, "load_bpc phai > 0\n"); return 2; }
	if(clk_mhz <= 0.0 || clk_mhz > 4000.0){ fprintf(stderr, "clk phai trong (0, 4000] MHz\n"); return 2; }

	// eval_layer nhận CostTable; run_timing chỉ cần phần thời gian, các hệ số diện tích/năng lượng để 0.
	CostTable cost = {};
	cost.timing = prof;
	if(detail && fmt == TBL_CSV) fprintf(stderr, "Luu y: --detail bo qua khi --format csv (CSV chi co mot bang)\n");

	FILE* csv = NULL;
	Tbl csv_t = {};
	if(csv_path){
		csv = fopen(csv_path, "w");
		if(!csv){ fprintf(stderr, "Khong mo duoc %s\n", csv_path); return 1; }
		csv_t = tbl_make(LAYER_COLS, N_LAYER_COLS, TBL_CSV, csv);
		tbl_header(&csv_t);
	}

	// ---- thông tin chung
	if(fmt == TBL_TEXT) printf("Model thoi gian CNN1D\n");
	if(fmt == TBL_MD)   printf("## Model thoi gian CNN1D\n\n");
	tbl_kv(stdout, fmt, 2, 8, "Profile", "%s", modified ? "DA DOI (khong so voi so do RTL)" : "PROFILE_RTL_V1 (RTL main @ 7457648)");
	tbl_kv(stdout, fmt, 2, 8, "Load", "%u byte/chu ky, %s", prof.load_bpc, prof.overlap ? "nap chong tinh" : "nap xong moi tinh");
	tbl_kv(stdout, fmt, 2, 8, "Clock", "%.1f MHz", clk_mhz);
	tbl_kv(stdout, fmt, 2, 8, "Workload", "ECG, %d layer", MODEL_NUM_LAYERS);

	Tbl sw = tbl_make(SWEEP_COLS, N_SWEEP_COLS, fmt, stdout);
	Tbl lt = tbl_make(LAYER_COLS, N_LAYER_COLS, fmt, stdout);
	lt.skip = (fmt == TBL_CSV) ? 0 : 1;
	if(sweep){
		if(fmt == TBL_TEXT) printf("\n");
		tbl_header(&sw);
	}

	uint64_t first_total = 0;
	bool sweep_rc_bad = false;
	for(int a = 0; a < n_arr; a++){
		HwParams hw = HW_DEFAULT;
		hw.pe_rows = arrays[a].r;
		hw.pe_cols = arrays[a].c;
		hw.clk_hz = (uint32_t)(clk_mhz * 1e6 + 0.5);
		uint32_t pes = (uint32_t)hw.pe_rows * hw.pe_cols;
		const Ref* ref = modified ? NULL : find_ref(hw.pe_rows, hw.pe_cols);

		LayerResult res[MODEL_NUM_LAYERS];
		uint64_t tot_cyc = 0, tot_mac = 0, tot_load = 0;
		bool rc_bad = false;   // có layer check_layer_fit báo không vừa: RTL không chạy được
		for(int i = 0; i < MODEL_NUM_LAYERS; i++){
			res[i] = eval_one(&MODEL_LAYERS[i], &hw, &cost);
			tot_cyc += res[i].m.cycles; tot_mac += res[i].m.macs; tot_load += res[i].m.load_cycles;
			if(!res[i].m.fits_hw) rc_bad = true;
		}
		if(a == 0) first_total = tot_cyc;
		double tot_ms = (double)tot_cyc / (clk_mhz * 1e3);
		double tot_util = tot_cyc ? 100.0 * (double)tot_mac / ((double)tot_cyc * pes) : 0.0;
		bool has_tot = ref && ref->tot;

		TblRow row;
		if(sweep){
			sweep_rc_bad |= rc_bad;
			tbl_row_clear(&row);
			row_sf(&row, 0, "%ux%u%s", hw.pe_rows, hw.pe_cols, (rc_bad && fmt != TBL_CSV) ? "!" : "");
			row_u (&row, 1, pes);
			row_u (&row, 2, tot_cyc);
			row_f (&row, 3, "%.3f", tot_ms);
			row_f (&row, 4, "%.2f", tot_util);
			row_f (&row, 5, "%.1f", pct(tot_load, tot_cyc));
			row_f (&row, 6, "%.2fx", (double)tot_cyc / (double)first_total);
			if(has_tot){ row_u(&row, 7, ref->tot); row_f(&row, 8, "%+.3f", dev_pct(tot_cyc, ref->tot)); }
			else       { row_dash(&row, 7);       row_dash(&row, 8); }
			tbl_row(&sw, &row);
		}else{
			if(ref) tbl_title(stdout, fmt, tbl_width(&lt), "Mang %ux%u (%u PE)   so do: %s", hw.pe_rows, hw.pe_cols, pes, ref->src);
			else    tbl_title(stdout, fmt, tbl_width(&lt), "Mang %ux%u (%u PE)", hw.pe_rows, hw.pe_cols, pes);
			if(fmt != TBL_CSV || a == 0) tbl_header(&lt);   // CSV: một dòng tiêu đề cho mọi mảng
			for(int i = 0; i < MODEL_NUM_LAYERS; i++){
				fill_layer_row(&row, &hw, i, &res[i], ref, fmt != TBL_CSV);
				tbl_row(&lt, &row);
			}
			if(fmt != TBL_CSV) tbl_end(&lt);

			char b0[32], b1[32];
			tbl_kv(stdout, fmt, 2, 11, "Tong chu ky", "%s", tbl_fmt_u64(b0, sizeof b0, tot_cyc));
			tbl_kv(stdout, fmt, 2, 11, "Thoi gian", "%.3f ms @ %.1f MHz", tot_ms, clk_mhz);
			tbl_kv(stdout, fmt, 2, 11, "MAC", "%s", tbl_fmt_u64(b1, sizeof b1, tot_mac));
			tbl_kv(stdout, fmt, 2, 11, "Util PE", "%.2f %%", tot_util);
			tbl_kv(stdout, fmt, 2, 11, "Pha load", "%.1f %% so chu ky", pct(tot_load, tot_cyc));
			if(has_tot)
				tbl_kv(stdout, fmt, 2, 11, "Board do", "%s  (lech %+.3f %%)", tbl_fmt_u64(b0, sizeof b0, ref->tot),
				       dev_pct(tot_cyc, ref->tot));
			if(rc_bad) tbl_note(stdout, fmt, 2, "! layer khong vua phan cung (check_layer_fit): RTL khong chay duoc, so chu ky chi de tham khao");
			if(detail && fmt != TBL_CSV) print_phase_table(res, hw.pe_rows, &prof, fmt);
		}

		if(csv){
			for(int i = 0; i < MODEL_NUM_LAYERS; i++){
				fill_layer_row(&row, &hw, i, &res[i], ref, false);
				tbl_row(&csv_t, &row);
			}
		}
	}
	if(sweep){
		tbl_end(&sw);
		if(sweep_rc_bad) tbl_note(stdout, fmt, 0, "! co layer khong vua phan cung (check_layer_fit): RTL khong chay duoc, so chu ky chi de tham khao");
	}
	if(csv){
		fclose(csv);
		if(fmt == TBL_CSV) fprintf(stderr, "Da ghi CSV: %s\n", csv_path);   // stdout đang là CSV: không chen chữ vào
		else               printf("\nDa ghi CSV: %s\n", csv_path);
	}
	return 0;
}
