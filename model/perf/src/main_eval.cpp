#include <stdio.h>
#include <string.h>

#include "table_print.h"
#include "estimator.h"
#include "model_graph.h"

#define R_MAX 9
#define C_MAX 9

#define ROW_BASE 4
#define COL_BASE 8

#define NCOL(a) ((int)(sizeof(a) / sizeof((a)[0])))

static const uint32_t FREQS[] = {
	25000000,
	50000000,
	100000000
}; // Hz

#define N_FREQ NCOL(FREQS)
#define N_CAND (R_MAX * C_MAX * N_FREQ)

// topic / độ rộng / căn lề/ key CSV
static const TblCol LAYER_COLS[] = {
	{"Layer", 6, AL_LEFT, "layer"},
	{"Fit", 3, AL_LEFT, "fit"},
	{"MAC", 9, AL_RIGHT, "macs"},
	{"n Tiles", 7, AL_RIGHT, "tiles"},
	{"Cycle", 9, AL_RIGHT, "cycles"},
	{"ms", 7, AL_RIGHT, "ms"},
	{"Util (%)", 8, AL_RIGHT, "util_pct"},
	{"Load%", 6, AL_RIGHT, "load_pct"},
};

// Bảng quét: TEXT/MD chỉ in cấu hình đạt, CSV in mọi ứng viên (cột Check ghi lý do trượt)
static const TblCol DEC_COLS[] = {
	{"Geometry", 8, AL_LEFT, "geometry"},
	{"Freq MHz", 8, AL_RIGHT, "freq_mhz"},
	{"Lat ms", 7, AL_RIGHT, "latency_ms"},
	{"inf/s", 6, AL_RIGHT, "fps"},
	{"Util%", 5, AL_RIGHT, "util_pct"},
	{"LUT", 6, AL_RIGHT, "lut"},
	{"DSP", 4, AL_RIGHT, "dsp"},
	{"P (mW)", 6, AL_RIGHT, "power_mw"},
	{"E (uJ)", 8, AL_RIGHT, "energy_uj"},
	{"Check", 14, AL_LEFT, "check"},
};

static const TblCol OPT_COLS[] = {
	{"Objective", 27, AL_LEFT, "objective"},
	{"Best config", 13, AL_LEFT, "config"},
	{"Lat ms", 7, AL_RIGHT, "latency_ms"},
	{"P (mW)", 6, AL_RIGHT, "power_mw"},
	{"GOPS/W", 7, AL_RIGHT, "gops_per_w"},
	{"GOPS/kLUT", 9, AL_RIGHT, "gops_per_klut"},
	{"", 10, AL_LEFT, "selected"},
};

static const TblCol DASH_COLS[] = {
	{"Metric", 18, AL_LEFT, "metric"},
	{"Value", 10, AL_RIGHT, "value"},
	{"Unit", 9, AL_LEFT, "unit"},
	{"Formula", 36, AL_LEFT, "formula"},
	{"Src", 3, AL_LEFT, "src"},
};

typedef struct{
	double lat_max_ms; // latency tối đa mỗi lần suy luận
	double fps_min;	// throughput tối thiểu (inf/s)
	double pwr_max_mw; // Công suất tối đa (mW)
	double lut_max; // tài nguyên FPGA
	double dsp_max;
}Limits;

typedef struct{
	uint8_t r,c;
	uint32_t clk_hz;
	TotalPPA x; // Kết quả eval_model
	bool pass;
	char why[32]; // VD: "fit,lat", rỗng nếu đạt
}Cand;

typedef enum{
	OBJ_LAT,
	OBJ_PWR,
	OBJ_EEFF,
	OBJ_AEFF,
	OBJ_FPS,
	OBJ_SMART,
	N_OBJ
} Objective;

static const char* OBJ_NAME[N_OBJ] = {
	"min latency", "min power", "max energy-eff (GOPS/W)",
	"max area-eff (GOPS/kLUT)", "max throughput (inf/s)", "meet latency at least power",
};

// Nối thêm 1 lý do trượt vào why, cách nhau dấu phẩy
static void add_why(char* why, size_t n, const char* tag){
	if(why[0] != '\0'){
		strncat(why, ",", n - strlen(why) - 1);
	}
	strncat(why, tag, n - strlen(why) - 1);
}

// Đánh dấu ứng viên đạt/trượt và ghi lại các ràng buộc bị vi phạm
static void check(Cand* k, const Limits* L){
	const TotalPPA* x = &k->x;
	size_t n = sizeof k->why;
	k->why[0] = '\0';

	if(!x->all_fit){
		add_why(k->why, n, "fit");
	}
	if(x->latency_ms > L->lat_max_ms){
		add_why(k->why, n, "lat");
	}
	if(x->latency_ms > 0.0 && 1000.0 / x->latency_ms < L->fps_min){
		add_why(k->why, n, "fps");
	}
	if(x->avg_power_mw > L->pwr_max_mw){
		add_why(k->why, n, "pwr");
	}
	if(x->est_lut > L->lut_max){
		add_why(k->why, n, "lut");
	}
	if(x->est_dsp > L->dsp_max){
		add_why(k->why, n, "dsp");
	}

	k->pass = (k->why[0] == '\0');
}

// Hàm phụ: hiệu suất năng lượng và hiệu suất diện tích
static double gops_per_w(const TotalPPA* x){
	return x->energy_uj > 0.0 ? 2.0 * (double)x->total_macs / (x->energy_uj * 1e3) : 0.0;
}

// Hàm phụ: hiệu suât diện tích (FPGA) - GOPS trên 1000 LUT
static double gops_per_klut(const TotalPPA* x){
	return x->est_lut > 0.0 ? x->eff_gops / (x->est_lut / 1000.0) : 0.0;
}

// Điểm của ứng viên kiến trúc theo mục tiêu: nhỏ hơn là tốt hơn (mục tiêu MAX trả về số ân)
static double score(const Cand* k, Objective o){
	const TotalPPA* x = &k->x;
	switch(o){
		case OBJ_LAT:
			return x->latency_ms;
		case OBJ_PWR:
		case OBJ_SMART:
			return x->avg_power_mw;
		case OBJ_EEFF:
			return -gops_per_w(x);
		case OBJ_AEFF:
			return -gops_per_klut(x);
		case OBJ_FPS:
			return -(1000.0 / x->latency_ms);
		default: return 0.0;
	}
}
static int best(const Cand* c, int n, Objective o){
	int bi = -1;
	double bs = 0.0;
	for(int i = 0; i < n; i++){
		if(!c[i].pass) continue;
		double s = score(&c[i], o);
		bool better = (bi < 0) || (s < bs - 1e-12) || (s <= bs + 1e-12 && c[i].x.latency_ms < c[bi].x.latency_ms);

		if(better){
			bi = i;
			bs = s;
		}
	}
	return bi;
}

// Bảng metric cho cấu hình được chọn
static void dash_row(Tbl* t, const char* metric, const char* value, const char* unit, const char* formula, const char* src){
	TblRow row;
	tbl_row_clear(&row);
	row_s(&row, 0, metric);
	row_s(&row, 1, value);
	row_s(&row, 2, unit);
	row_s(&row, 3, formula);
	row_s(&row, 4, src);
	tbl_row(t, &row);
}

static void print_dashboard(const Cand* w, TblFormat fmt){
	const TotalPPA* x = &w->x;
	double f_mhz = w->clk_hz / 1e6;
	double load_pct = x->total_cycles ? 100.0 * (double)x->load_cycles / (double)x->total_cycles : 0.0;
	char v[32];

	tbl_subtitle(stdout, fmt, 0, "[2] METRIC DASHBOARD - configuration %ux%u @ %.0f MHz (%u PEs, INT8)",
	             w->r, w->c, f_mhz, (unsigned)w->r * w->c);
	Tbl t = tbl_make(DASH_COLS, NCOL(DASH_COLS), fmt, stdout);
	tbl_header(&t);

	snprintf(v, sizeof v, "%.3f", x->peak_gops);
	dash_row(&t, "Peak compute", v, "GOPS", "2*PEs*f", "[S]");
	snprintf(v, sizeof v, "%.4f", x->eff_gops);
	dash_row(&t, "Real perf", v, "GOPS", "2*MACs/(cycles/f)", "[D]");
	tbl_fmt_u64(v, sizeof v, x->total_cycles);
	dash_row(&t, "Cycles", v, "cycles", "sum tile phases + layer overhead", "[V]");
	snprintf(v, sizeof v, "%.3f", x->latency_ms);
	dash_row(&t, "Latency", v, "ms/inf", "cycles/f", "[V]");
	snprintf(v, sizeof v, "%.1f", 1000.0 / x->latency_ms);
	dash_row(&t, "Throughput", v, "inf/s", "1000/latency", "[D]");
	snprintf(v, sizeof v, "%.2f", x->pe_util_pct);
	dash_row(&t, "MAC utilization", v, "%", "MACs/(PEs*cycles)", "[D]");
	snprintf(v, sizeof v, "%.1f", load_pct);
	dash_row(&t, "Load share", v, "%", "load_cycles/cycles", "[D]");
	snprintf(v, sizeof v, "%.1f", (double)(x->sram_rd_bytes + x->sram_wr_bytes) / 1024.0);
	dash_row(&t, "SRAM traffic", v, "KB/inf", "rd + wr bytes", "[A]");
	snprintf(v, sizeof v, "%.0f", x->est_lut);
	dash_row(&t, "LUT", v, "LUT", "base_ctrl + PEs*lut_per_pe", "[A]");
	snprintf(v, sizeof v, "%.0f", x->est_dsp);
	dash_row(&t, "DSP", v, "DSP", "PEs*dsp_per_pe", "[A]");
	snprintf(v, sizeof v, "%u", x->est_bram_blocks);
	dash_row(&t, "BRAM", v, "blocks", "SRAM bytes / block size", "[A]");
	snprintf(v, sizeof v, "%.2f", x->avg_power_mw);
	dash_row(&t, "Power", v, "mW", "P_static + E_dyn/latency", "[A]");
	snprintf(v, sizeof v, "%.1f", x->energy_uj);
	dash_row(&t, "Energy", v, "uJ/inf", "P_static*lat + MAC*e_mac + SRAM*e_b", "[A]");
	snprintf(v, sizeof v, "%.2f", gops_per_w(x));
	dash_row(&t, "Energy efficiency", v, "GOPS/W", "2*MACs/energy", "[A]");
	snprintf(v, sizeof v, "%.4f", gops_per_klut(x));
	dash_row(&t, "Area efficiency", v, "GOPS/kLUT", "eff_GOPS/(LUT/1000)", "[A]");
	dash_row(&t, "Data type", "INT8", "-", "bit-exact vs golden (c_ref)", "[S]");
	dash_row(&t, "Supported ops", "4 types", "-", "Conv1D, MaxPool, GAP, FC", "[S]");
	tbl_end(&t);

	if(load_pct > 50.0)
		printf("  Bound : LOAD-BOUND - 8-bit SRAM loading (1 byte/cycle) takes %.1f %% of cycles\n"
		         "          -> widen the SRAM port or overlap load with compute (try run_timing --bpc 4 / --overlap)\n", load_pct);
	else
		printf("  Bound : COMPUTE-BOUND - SRAM loading takes %.1f %% of cycles\n", load_pct);
	printf("  Legend: [V] cycle-exact vs RTL/board   [D] derived from [V]\n"
	       "          [A] analytic model, not calibrated   [S] static/spec\n");
}

// Một dòng của bảng quét cho ứng viên k
static void dec_row(TblRow* row, const Cand* k){
	tbl_row_clear(row);
	row_sf(row, 0, "%ux%u", k->r, k->c);
	row_f (row, 1, "%.0f", k->clk_hz / 1e6);
	row_f (row, 2, "%.3f", k->x.latency_ms);
	row_f (row, 3, "%.1f", 1000.0 / k->x.latency_ms);
	row_f (row, 4, "%.1f", k->x.pe_util_pct);
	row_f (row, 5, "%.0f", k->x.est_lut);
	row_f (row, 6, "%.0f", k->x.est_dsp);
	row_f (row, 7, "%.1f", k->x.avg_power_mw);
	row_f (row, 8, "%.1f", k->x.energy_uj);
	if(k->pass) row_s (row, 9, "PASS");
	else        row_sf(row, 9, "fail: %s", k->why);
}

// [1] Quét mảng x tần số theo ràng buộc, chọn cấu hình theo từng mục tiêu, in WINNER
static void print_decision(const Cand* cands, int nc, const Limits* lim, Objective obj, int win, TblFormat fmt){
	tbl_subtitle(stdout, fmt, 0, "[1] HARDWARE DECISION - sweep geometry x frequency under constraints");
	printf("  Constraints: latency <= %.1f ms, fps >= %.1f, power <= %.0f mW, LUT <= %.0f, DSP <= %.0f\n",
	       lim->lat_max_ms, lim->fps_min, lim->pwr_max_mw, lim->lut_max, lim->dsp_max);
	printf("  Objective  : %s\n", OBJ_NAME[obj]);

	Tbl dt = tbl_make(DEC_COLS, NCOL(DEC_COLS), fmt, stdout);
	tbl_header(&dt);
	int n_pass = 0, n_fit = 0, n_lat = 0, n_fps = 0, n_pwr = 0, n_lut = 0, n_dsp = 0;
	for(int q = 0; q < nc; q++){
		const Cand* k = &cands[q];
		if(strstr(k->why, "fit")) n_fit++;
		if(strstr(k->why, "lat")) n_lat++;
		if(strstr(k->why, "fps")) n_fps++;
		if(strstr(k->why, "pwr")) n_pwr++;
		if(strstr(k->why, "lut")) n_lut++;
		if(strstr(k->why, "dsp")) n_dsp++;
		if(!k->pass) continue;          // chỉ in cấu hình đạt
		n_pass++;

		TblRow row;
		dec_row(&row, k);
		tbl_row(&dt, &row);
	}
	tbl_end(&dt);
	printf("  %d/%d configurations pass; failed by: fit %d, lat %d, fps %d, pwr %d, lut %d, dsp %d"
	       " (a configuration may fail several)\n", n_pass, nc, n_fit, n_lat, n_fps, n_pwr, n_lut, n_dsp);

	// ---- OPTIONS: cấu hình tốt nhất theo từng mục tiêu
	tbl_subtitle(stdout, fmt, 2, "OPTIONS - best feasible configuration per objective");
	Tbl ot = tbl_make(OPT_COLS, NCOL(OPT_COLS), fmt, stdout);
	tbl_header(&ot);
	for(int o = 0; o < N_OBJ; o++){
		int b = best(cands, nc, (Objective)o);
		TblRow row;
		tbl_row_clear(&row);
		row_s(&row, 0, OBJ_NAME[o]);
		if(b < 0){
			for(int q = 1; q < 6; q++) row_dash(&row, q);
		}else{
			const Cand* k = &cands[b];
			row_sf(&row, 1, "%ux%u @%.0fMHz", k->r, k->c, k->clk_hz / 1e6);
			row_f (&row, 2, "%.3f", k->x.latency_ms);
			row_f (&row, 3, "%.2f", k->x.avg_power_mw);
			row_f (&row, 4, "%.2f", gops_per_w(&k->x));
			row_f (&row, 5, "%.4f", gops_per_klut(&k->x));
		}
		row_s(&row, 6, o == obj ? "<- selected" : "");
		tbl_row(&ot, &row);
	}
	tbl_end(&ot);

	// ---- WINNER
	if(win < 0){
		printf("\n  WINNER (%s): no configuration meets the constraints\n", OBJ_NAME[obj]);
		return;
	}
	const Cand* w = &cands[win];
	printf("\n  >> WINNER (%s): %ux%u @ %.0f MHz\n", OBJ_NAME[obj], w->r, w->c, w->clk_hz / 1e6);
	printf("     latency %.3f ms | %.1f inf/s | LUT %.0f | DSP %.0f | power %.2f mW | %.2f GOPS/W\n",
	       w->x.latency_ms, 1000.0 / w->x.latency_ms, w->x.est_lut, w->x.est_dsp,
	       w->x.avg_power_mw, gops_per_w(&w->x));
	printf("     HARDWARE OUTPUT -> PEs=%u (%ux%u array) . INT8 . %.0f MHz . output-stationary . SRAM 8-bit\n",
	       (unsigned)w->r * w->c, w->r, w->c, w->clk_hz / 1e6);
}

// [3] Chi tiết từng layer của cấu hình được chọn
static void print_layers(const Cand* w, const HwParams* hw_base, const CostTable* cost, TblFormat fmt){
	HwParams hw = *hw_base;
	hw.pe_rows = w->r;
	hw.pe_cols = w->c;
	hw.clk_hz = w->clk_hz;
	LayerMetrics per[MODEL_NUM_LAYERS];
	TotalPPA x = eval_model(MODEL_LAYERS, MODEL_NUM_LAYERS, &hw, cost, per);

	tbl_subtitle(stdout, fmt, 0, "[3] PER-LAYER DETAIL - configuration %ux%u @ %.0f MHz", w->r, w->c, w->clk_hz / 1e6);
	Tbl lt = tbl_make(LAYER_COLS, NCOL(LAYER_COLS), fmt, stdout);
	tbl_header(&lt);
	for(int i = 0; i < MODEL_NUM_LAYERS; i++){
		TblRow row;
		tbl_row_clear(&row);
		row_s(&row, 0, per[i].name);
		row_s(&row, 1, per[i].fits_hw ? "OK" : "NO");
		row_u(&row, 2, per[i].macs);
		row_u(&row, 3, per[i].tiles);
		row_u(&row, 4, per[i].cycles);
		row_f(&row, 5, "%.3f", per[i].latency_ms);
		row_f(&row, 6, "%.1f", per[i].pe_util_pct);
		row_f(&row, 7, "%.1f", per[i].cycles ? 100 * (double)per[i].load_cycles / (double)per[i].cycles : 0.0);
		tbl_row(&lt, &row);
	}
	tbl_end(&lt);

	char buf[32];
	tbl_kv(stdout, fmt, 2, 11, "Total cycle", "%s", tbl_fmt_u64(buf, sizeof buf, x.total_cycles));
	tbl_kv(stdout, fmt, 2, 11, "Time", "%.3f ms", x.latency_ms);
}

int main(int argc, char** argv){
	TblFormat fmt = TBL_TEXT;
	for(int i = 1; i < argc; i++){
		if(!strcmp(argv[i], "--format") && i + 1 < argc){
			if(!tbl_parse_format(argv[++i], &fmt)){
				fprintf(stderr, "--format: text | md | csv\n");
				return 2;
			}
		}else{
			fprintf(stderr, "Invalid option: %s (only --format text|md|csv)\n", argv[i]);
			return 2;
		}
	}

	CostTable cost = {
		PROFILE_RTL_V1,
		1800.0, 120.0, 1.0, 10.0, // base_ctrl_lut, lut_per_pe, dsp_per_pe, bram_kb_per_block
		80.0, 1.5, 5.0, 6.0 // p_static_mw, e_mac_pj, e_sram_rd_pj_per_b, e_sram_wr_pj_per_b
	};

	// Tham số phần cứng chung; pe_rows, pe_cols, clk_hz được ghi đè cho từng ứng viên khi quét
	HwParams hw_base = {
		ROW_BASE, COL_BASE,
		50000000,
		4096,
		16384,
		1024,
		64,
		256
	};

	Limits lim = {10.0, 0.0, 1000.0, 49760.0, 144.0};
	static Cand cands[N_CAND];
	int nc = 0;
	for(int i = 1; i <= R_MAX; i++){
		for(int j = 1; j <= C_MAX; j++){
			for(int f = 0; f < N_FREQ; f++){
				Cand k = {};
				k.r = (uint8_t)i;
				k.c = (uint8_t)j;
				k.clk_hz = FREQS[f];

				HwParams hw = hw_base;
				hw.pe_rows = k.r;
				hw.pe_cols = k.c;
				hw.clk_hz = k.clk_hz;

				k.x = eval_model(MODEL_LAYERS, MODEL_NUM_LAYERS, &hw, &cost, NULL);
				check(&k, &lim);
				cands[nc++] = k;
			}
		}
	}

	Objective obj = OBJ_SMART;
	int win = best(cands, nc, obj);

	// CSV: một bảng duy nhất gồm mọi ứng viên (đạt và trượt), để vẽ đồ thị hoặc lọc
	if(fmt == TBL_CSV){
		Tbl dt = tbl_make(DEC_COLS, NCOL(DEC_COLS), fmt, stdout);
		tbl_header(&dt);
		for(int q = 0; q < nc; q++){
			TblRow row;
			dec_row(&row, &cands[q]);
			tbl_row(&dt, &row);
		}
		tbl_end(&dt);
		return 0;
	}

	print_decision(cands, nc, &lim, obj, win, fmt);        // [1]
	if(win >= 0){
		print_dashboard(&cands[win], fmt);                  // [2]
		print_layers(&cands[win], &hw_base, &cost, fmt);     // [3]
	}

	return 0;	
}