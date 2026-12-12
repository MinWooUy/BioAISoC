/*
	run_perf: chọn cấu hình mảng PE cho workload ECG theo ràng buộc.
	  [1] HARDWARE DECISION : quét R x C (1..9) x tần số, lọc theo ràng buộc, chọn theo từng mục tiêu, WINNER
	  [2] METRIC DASHBOARD  : các chỉ số của WINNER, mỗi chỉ số có nhãn nguồn [V]/[D]/[Q]/[S]
	  [3] PER-LAYER DETAIL  : chu kỳ từng layer của WINNER
	  [4] SUMMARY           : kết luận, mức tin cậy, lệnh chạy lại
	Tùy chọn: xem usage() bên dưới.
*/
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "table_print.h"
#include "estimator.h"
#include "model_graph.h"

#define R_MAX 9
#define C_MAX 9

#define ROW_BASE 4
#define COL_BASE 8

#define NCOL(a) ((int)(sizeof(a) / sizeof((a)[0])))

// Tần số quét: mặc định chỉ 50 MHz (tần số đã chạy trên board); đổi bằng --freqs
#define MAX_FREQ 8
#define F_VERIFIED_HZ 50000000u

// Số liệu Quartus 18.1 Lite, 10M50DAF484C7G, 3 bản build 3x3 / 6x8 / 7x7
#define DEVICE_LE 49760.0   // tổng logic element của 10M50
#define DEVICE_DSP 288.0     // tổng bộ nhân 9-bit
#define DEVICE_M9K 182.0     // tổng block M9K
#define FMAX_MIN_MHZ 50.21     // fmax nhỏ nhất (7x7, Slow 1200mV 85C); 3x3: 55.42, 6x8: 54.83
#define N_CAND (R_MAX * C_MAX * MAX_FREQ)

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
	{"PEs", 3, AL_RIGHT, "pes"},
	{"Freq MHz", 8, AL_RIGHT, "freq_mhz"},
	{"Lat ms", 7, AL_RIGHT, "latency_ms"},
	{"inf/s", 6, AL_RIGHT, "fps"},
	{"Util%", 5, AL_RIGHT, "util_pct"},
	{"LE", 6, AL_RIGHT, "le"},
	{"Mul9", 4, AL_RIGHT, "DSP"},
	{"M9K", 3, AL_RIGHT, "m9k"},
	{"P (mW)", 6, AL_RIGHT, "power_mw"},
	{"E (uJ)", 8, AL_RIGHT, "energy_uj"},
	{"Check", 14, AL_LEFT, "check"},
};

static const TblCol OPT_COLS[] = {
	{"Objective", 31, AL_LEFT, "objective"},
	{"Best config", 13, AL_LEFT, "config"},
	{"PEs", 3, AL_RIGHT, "pes"},
	{"Lat ms", 7, AL_RIGHT, "latency_ms"},
	{"P (mW)", 6, AL_RIGHT, "power_mw"},
	{"GOPS/W", 7, AL_RIGHT, "gops_per_w"},
	{"GOPS/kLE", 9, AL_RIGHT, "gops_per_kle"},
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
	double lut_max; // logic element tối đa
	double dsp_max; // bộ nhân 9-bit tối đa
	double bram_max; // block M9K tối đa
	double fmax_mhz; // tần số tối đa đạt timing (Quartus)
}Limits;

typedef struct{
	uint8_t r,c;
	uint32_t clk_hz;
	TotalPPA x; // Kết quả eval_model
	bool pass;
	char why[48]; // VD: "fit,lat", rỗng nếu đạt
}Cand;

// OBJ_MINPE (mặc định) chỉ dựa vào số đã kiểm chứng: số PE là số đếm chính xác, latency khớp RTL.
// Các mục tiêu theo power / LE dùng hệ số fit từ Quartus [Q] (power: vectorless, độ tin cậy Low).
typedef enum{
	OBJ_MINPE,
	OBJ_LAT,
	OBJ_PWR,
	OBJ_EEFF,
	OBJ_AEFF,
	OBJ_FPS,
	OBJ_SMART,
	N_OBJ
} Objective;

static const char* OBJ_NAME[N_OBJ] = {
	"meet latency with fewest PEs", "min latency", "min power", "max energy-eff (GOPS/W)",
	"max area-eff (GOPS/kLE)", "max throughput (inf/s)", "meet latency at least power",
};

// Tên dùng cho --objective, cùng thứ tự với Objective
static const char* OBJ_KEY[N_OBJ] = { 
	"minpe", 
	"lat", 
	"pwr", 
	"eeff", 
	"aeff", 
	"fps", 
	"smart" 
};

// true: mục tiêu chỉ dựa trên số [V]; false: xếp hạng theo ước lượng [Q]
static const bool OBJ_VERIFIED[N_OBJ] = { 
	true, 
	true, 
	false, 
	false, 
	false, 
	true, 
	false 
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
	if(x->est_bram_blocks > L->bram_max){
		add_why(k->why, n, "bram");
	}
	if(k->clk_hz / 1e6 > L->fmax_mhz){
		add_why(k->why, n, "fmax");
	}
	if(!x->ifmap_fit){
		add_why(k->why, n, "ifmap");
	}

	k->pass = (k->why[0] == '\0');
}

// Hàm phụ: hiệu suất năng lượng và hiệu suất diện tích
static double gops_per_w(const TotalPPA* x){
	return x->energy_uj > 0.0 ? 2.0 * (double)x->total_macs / (x->energy_uj * 1e3) : 0.0;
}

// Hàm phụ: hiệu suất diện tích (FPGA) - GOPS trên 1000 LE
static double gops_per_klut(const TotalPPA* x){
	return x->est_lut > 0.0 ? x->eff_gops / (x->est_lut / 1000.0) : 0.0;
}

// Điểm của ứng viên kiến trúc theo mục tiêu: nhỏ hơn là tốt hơn (mục tiêu MAX trả về số ân)
static double score(const Cand* k, Objective o){
	const TotalPPA* x = &k->x;
	switch(o){
		case OBJ_MINPE:
			return (double)k->r * k->c;      // hòa số PE thì best() lấy latency nhỏ hơn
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
	char v[32], f[48];

	tbl_subtitle(stdout, fmt, 0, "[2] METRIC DASHBOARD - configuration %ux%u @ %.0f MHz (%u PEs, INT8)", w->r, w->c, f_mhz, (unsigned)w->r * w->c);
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
	dash_row(&t, "SRAM traffic", v, "KB/inf", "K*(ru+cu) + bias + writer + pad", "[V]");
	snprintf(v, sizeof v, "%u", x->ifmap_peak_bytes);
	snprintf(f, sizeof f, "max in/out tensor; bank = %u B", x->ifmap_bank_bytes);
	dash_row(&t, "IFMAP bank peak", v, "B", f, "[D]");
	snprintf(v, sizeof v, "%.0f", x->est_lut);
	dash_row(&t, "Logic elements", v, "LE", "base + PEs*le_per_pe (Quartus fit)", "[Q]");
	snprintf(v, sizeof v, "%.1f", 100.0 * x->est_lut / DEVICE_LE);
	dash_row(&t, "Device usage", v, "% LE", "LE / 49,760 (10M50)", "[Q]");
	snprintf(v, sizeof v, "%.0f", x->est_dsp);
	dash_row(&t, "Multipliers", v, "9-bit", "fixed; PE multiplier built in LE", "[Q]");
	snprintf(v, sizeof v, "%u", x->est_bram_blocks);
	dash_row(&t, "BRAM", v, "M9K", "banks + (R+C) FIFOs + (R-2) skew", "[Q]");
	snprintf(v, sizeof v, "%.1f", x->avg_power_mw);
	dash_row(&t, "Power", v, "mW", "P_st + P_io + P_dyn(PEs)*f/50MHz", "[Q]");
	snprintf(v, sizeof v, "%.1f", x->energy_uj);
	dash_row(&t, "Energy", v, "uJ/inf", "power * latency", "[Q]");
	snprintf(v, sizeof v, "%.2f", gops_per_w(x));
	dash_row(&t, "Energy efficiency", v, "GOPS/W", "2*MACs/energy", "[Q]");
	snprintf(v, sizeof v, "%.4f", gops_per_klut(x));
	dash_row(&t, "Area efficiency", v, "GOPS/kLE", "eff_GOPS/(LE/1000)", "[Q]");
	dash_row(&t, "Data type", "INT8", "-", "bit-exact vs golden (c_ref)", "[S]");
	dash_row(&t, "Supported ops", "4 types", "-", "Conv1D, MaxPool, GAP, FC", "[S]");
	tbl_end(&t);

	if(load_pct > 50.0)
		printf("  Bound : LOAD-BOUND - 8-bit SRAM loading (1 byte/cycle) takes %.1f %% of cycles\n"
		         "          -> widen the SRAM port or overlap load with compute (try run_timing --bpc 4 / --overlap)\n", load_pct);
	else
		printf("  Bound : COMPUTE-BOUND - SRAM loading takes %.1f %% of cycles\n", load_pct);
	printf("  Legend: [V] exact vs RTL simulation / board   [D] derived from [V]   [S] static/spec\n"
	       "          [Q] fitted to Quartus 18.1 reports of 3x3, 6x8, 7x7 (power: vectorless, confidence Low)\n");
}

// Một dòng của bảng quét cho ứng viên k
static void dec_row(TblRow* row, const Cand* k){
	tbl_row_clear(row);
	row_sf(row, 0, "%ux%u", k->r, k->c);
	row_u (row, 1, (uint64_t)k->r * k->c);
	row_f (row, 2, "%.0f", k->clk_hz / 1e6);
	row_f (row, 3, "%.3f", k->x.latency_ms);
	row_f (row, 4, "%.1f", 1000.0 / k->x.latency_ms);
	row_f (row, 5, "%.1f", k->x.pe_util_pct);
	row_f (row, 6, "%.0f", k->x.est_lut);
	row_f (row, 7, "%.0f", k->x.est_dsp);
	row_u (row, 8, k->x.est_bram_blocks);
	row_f (row, 9, "%.1f", k->x.avg_power_mw);
	row_f (row, 10, "%.1f", k->x.energy_uj);
	if(k->pass) row_s (row, 11, "PASS");
	else        row_sf(row, 11, "fail: %s", k->why);
}

// [1] Quét mảng x tần số theo ràng buộc, chọn cấu hình theo từng mục tiêu, in WINNER
static void print_decision(const Cand* cands, int nc, const Limits* lim, Objective obj, int win, TblFormat fmt){
	tbl_subtitle(stdout, fmt, 0, "[1] HARDWARE DECISION - sweep geometry x frequency under constraints");
	printf("  Constraints: latency <= %.1f ms, fps >= %.1f, power <= %.0f mW, LE <= %.0f, DSP <= %.0f,"
	       " M9K <= %.0f, f <= %.2f MHz\n", lim->lat_max_ms, lim->fps_min, lim->pwr_max_mw, lim->lut_max,
	       lim->dsp_max, lim->bram_max, lim->fmax_mhz);
	printf("  Objective  : %s\n", OBJ_NAME[obj]);

	Tbl dt = tbl_make(DEC_COLS, NCOL(DEC_COLS), fmt, stdout);
	tbl_header(&dt);
	int n_pass = 0, n_fit = 0, n_lat = 0, n_fps = 0, n_pwr = 0, n_lut = 0, n_dsp = 0, n_bram = 0, n_fmax = 0, n_ifmap = 0;
	for(int q = 0; q < nc; q++){
		const Cand* k = &cands[q];
		if(strstr(k->why, "fit")) n_fit++;
		if(strstr(k->why, "lat")) n_lat++;
		if(strstr(k->why, "fps")) n_fps++;
		if(strstr(k->why, "pwr")) n_pwr++;
		if(strstr(k->why, "lut")) n_lut++;
		if(strstr(k->why, "dsp")) n_dsp++;
		if(strstr(k->why, "bram")) n_bram++;
		if(strstr(k->why, "fmax")) n_fmax++;
		if(strstr(k->why, "ifmap")) n_ifmap++;
		if(!k->pass) continue;          // chỉ in cấu hình đạt
		n_pass++;

		TblRow row;
		dec_row(&row, k);
		tbl_row(&dt, &row);
	}
	tbl_end(&dt);
	printf("  %d/%d configurations pass; failed by: fit %d, lat %d, fps %d, pwr %d, lut %d, dsp %d, bram %d, fmax %d, ifmap %d"
	       " (a configuration may fail several)\n", n_pass, nc, n_fit, n_lat, n_fps, n_pwr, n_lut, n_dsp, n_bram, n_fmax, n_ifmap);
	if(n_ifmap > 0)
		printf("  IFMAP overflow: the network needs %u B in one IFMAP bank, bank holds %u B (raise --ifmap-depth)\n",
		       cands[0].x.ifmap_peak_bytes, cands[0].x.ifmap_bank_bytes);

	// ---- OPTIONS: cấu hình tốt nhất theo từng mục tiêu
	tbl_subtitle(stdout, fmt, 2, "OPTIONS - best feasible configuration per objective");
	Tbl ot = tbl_make(OPT_COLS, NCOL(OPT_COLS), fmt, stdout);
	tbl_header(&ot);
	for(int o = 0; o < N_OBJ; o++){
		int b = best(cands, nc, (Objective)o);
		TblRow row;
		tbl_row_clear(&row);
		row_sf(&row, 0, "%s%s", OBJ_NAME[o], OBJ_VERIFIED[o] ? "" : " (*)");
		if(b < 0){
			for(int q = 1; q < 7; q++) row_dash(&row, q);
		}else{
			const Cand* k = &cands[b];
			row_sf(&row, 1, "%ux%u @%.0fMHz", k->r, k->c, k->clk_hz / 1e6);
			row_u (&row, 2, (uint64_t)k->r * k->c);
			row_f (&row, 3, "%.3f", k->x.latency_ms);
			row_f (&row, 4, "%.2f", k->x.avg_power_mw);
			row_f (&row, 5, "%.2f", gops_per_w(&k->x));
			row_f (&row, 6, "%.4f", gops_per_klut(&k->x));
		}
		row_s(&row, 7, o == obj ? "<- selected" : "");
		tbl_row(&ot, &row);
	}
	tbl_end(&ot);
	printf("  Objectives marked (*) rank on Quartus-fitted [Q] estimates (LE, power); see [4] SUMMARY.\n");

	// ---- WINNER
	if(win < 0){
		printf("\n  WINNER (%s): no configuration meets the constraints\n", OBJ_NAME[obj]);
		return;
	}
	const Cand* w = &cands[win];
	printf("\n  >> WINNER (%s): %ux%u @ %.0f MHz\n", OBJ_NAME[obj], w->r, w->c, w->clk_hz / 1e6);
	printf("     latency %.3f ms | %.1f inf/s | LE %.0f | DSP %.0f | M9K %u | power %.1f mW | %.2f GOPS/W\n",
	       w->x.latency_ms, 1000.0 / w->x.latency_ms, w->x.est_lut, w->x.est_dsp, w->x.est_bram_blocks,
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

// Các mảng đã đo trên RTL (tb_tile_timing / tb_fc_layers) hoặc board: mô hình chu kỳ khớp 0 chu kỳ
static const uint8_t MEASURED[][2] = { 
	{3,3}, 
	{4,4}, 
	{6,8}, 
	{7,7}, 
	{8,4} 
};

static bool is_measured(uint8_t r, uint8_t c){
	for(int i = 0; i < NCOL(MEASURED); i++){
		if(MEASURED[i][0] == r && MEASURED[i][1] == c) return true;
	}
	return false;
}

// [4] Kết luận, mức tin cậy và lệnh chạy lại
static void print_summary(const Cand* cands, int nc, const Limits* lim, Objective obj, int win,
                          const CostTable* cost, const uint32_t* freqs, int n_freq,
                          int argc, char** argv, TblFormat fmt){
	tbl_subtitle(stdout, fmt, 0, "[4] SUMMARY & CONCLUSIONS");
	int n_pass = 0;
	for(int q = 0; q < nc; q++) if(cands[q].pass) n_pass++;

	printf("  Search    : %d candidates (1x1..%dx%d, f =", nc, R_MAX, C_MAX);
	for(int f = 0; f < n_freq; f++) printf("%s%.0f", f ? "/" : " ", freqs[f] / 1e6);
	printf(" MHz), %d meet the constraints\n", n_pass);

	if(win < 0){
		printf("  Decision  : no configuration meets the constraints (latency <= %.1f ms, ...); see \"failed by\" in [1]\n", lim->lat_max_ms);
	}else{
		const Cand* w = &cands[win];
		const TotalPPA* x = &w->x;
		double load_pct = x->total_cycles ? 100.0 * (double)x->load_cycles / (double)x->total_cycles : 0.0;
		printf("  Decision  : %ux%u array (%u PEs) @ %.0f MHz, objective \"%s\"\n",
		       w->r, w->c, (unsigned)w->r * w->c, w->clk_hz / 1e6, OBJ_NAME[obj]);
		printf("  Result    : latency %.3f ms (limit %.1f ms, margin %.1f %%), %.1f inf/s, MAC util %.2f %%\n",
		       x->latency_ms, lim->lat_max_ms, 100.0 * (lim->lat_max_ms - x->latency_ms) / lim->lat_max_ms,
		       1000.0 / x->latency_ms, x->pe_util_pct);
		printf("  Bottleneck: %s (load phase %.1f %% of cycles)\n",
		       load_pct > 50.0 ? "SRAM loading, not MAC count" : "compute", load_pct);

		printf("\n  Confidence\n");
		printf("    [V] cycles / latency : cycle-exact vs RTL on 3x3, 4x4, 7x7, 8x4 and vs board totals on 3x3, 6x8, 7x7 (50 MHz)\n");
		if(is_measured(w->r, w->c))
			printf("        -> %ux%u is a measured geometry\n", w->r, w->c);
		else
			printf("        -> %ux%u not measured; predicted by the same per-phase formula (extrapolation)\n", w->r, w->c);
		if(w->clk_hz != F_VERIFIED_HZ)
			printf("        -> %.0f MHz not run on board (only 50 MHz)\n", w->clk_hz / 1e6);
		printf("    [D] GOPS / util / load share : derived from [V], same confidence\n");
		printf("    [Q] LE = %.0f + %.1f*PEs, within 2.9 %% of 3 Quartus builds -> %.0f LE (%.1f %% of 10M50)\n",
		       cost->base_ctrl_lut, cost->lut_per_pe, x->est_lut, 100.0 * x->est_lut / DEVICE_LE);
		printf("        DSP = %.0f fixed (PE multipliers are built in LE); fmax %.2f-55.42 MHz (slow 85C)\n",
		       cost->base_dsp, FMAX_MIN_MHZ);
		printf("    [Q] power = %.1f + %.2f + (%.1f + %.2f*PEs)*f/50MHz mW = %.1f mW: Quartus vectorless\n",
		       cost->p_static_mw, cost->p_io_mw, cost->p_dyn_base_mw, cost->p_dyn_per_pe_mw, x->avg_power_mw);
		printf("        (12.5 %% toggle, confidence Low); likely high for this load-bound design (PEs idle most cycles)\n");
		printf("    [Q] M9K = %u of 182: SRAM banks + (R+C) feeder FIFOs + (R-2) skew taps; 7x7 exact (63), 3x3 +1\n",
		       x->est_bram_blocks);
		printf("    [V] SRAM traffic : %.1f KB/inf, byte-exact vs RTL simulation rd_en/wr_en counts (all 6 layers)\n",
		       (double)(x->sram_rd_bytes + x->sram_wr_bytes) / 1024.0);
		printf("    [D] IFMAP bank : peak %u of %u B (%.1f %%), from RTL address ranges incl. pad rows\n",
		       x->ifmap_peak_bytes, x->ifmap_bank_bytes,
		       x->ifmap_bank_bytes ? 100.0 * x->ifmap_peak_bytes / x->ifmap_bank_bytes : 0.0);
		if(OBJ_VERIFIED[obj])
			printf("        -> the decision uses only [V] data (latency, PE count); [Q] values are supporting data\n");
		else
			printf("        -> NOTE: objective \"%s\" ranks on [Q] estimates; power has Low confidence\n", OBJ_NAME[obj]);
	}

	printf("\n  Reproduce: bash scripts/run_perf.sh");
	for(int i = 1; i < argc; i++) printf(" %s", argv[i]);
	printf("\n");
}

static void usage(void){
	fprintf(stderr,
		"Usage: run_perf [options]\n"
		"  --format text|md|csv   output format (default text; csv = all candidates)\n"
		"  --freqs  F1,F2,...     clock list in MHz (default 50, the board-verified clock; max %d)\n"
		"  --lat-max MS           latency limit per inference (default 10)\n"
		"  --fps-min N            throughput floor (default 0)\n"
		"  --pwr-max MW           power limit (default 1000)\n"
		"  --lut-max N            logic-element limit (default 44784 = 90 %% of 49,760 LE on 10M50)\n"
		"  --dsp-max N            9-bit multiplier limit (default 288)\n"
		"  --bram-max N           M9K block limit (default 182)\n"
		"  --ifmap-depth N        bytes per IFMAP ping-pong bank, 1..65535 (default 4096; changes M9K)\n"
		"  --fmax MHZ             clock ceiling (default 50.21, lowest Quartus fmax of 3 builds)\n"
		"  --objective KEY        minpe (default) | lat | pwr | eeff | aeff | fps | smart\n", MAX_FREQ);
}

// Đọc số thực; false nếu chuỗi không phải số hoặc âm
static bool parse_num(const char* s, double* out){
	char* end = NULL;
	double v = strtod(s, &end);
	if(end == s || *end != '\0' || v < 0.0) return false;
	*out = v;
	return true;
}

// Đọc danh sách MHz "25,50,100" vào freqs (Hz); trả về số phần tử, 0 nếu sai
static int parse_freqs(const char* s, uint32_t* freqs){
	int n = 0;
	const char* p = s;
	while(*p){
		char* end = NULL;
		double mhz = strtod(p, &end);
		if(end == p || mhz <= 0.0 || mhz > 1000.0 || n >= MAX_FREQ) return 0;
		freqs[n++] = (uint32_t)(mhz * 1e6 + 0.5);
		if(*end == ',') end++;
		else if(*end != '\0') return 0;
		p = end;
	}
	return n;
}

int main(int argc, char** argv){
	TblFormat fmt = TBL_TEXT;
	Limits lim = {10.0, 0.0, 1000.0, 0.9 * DEVICE_LE, DEVICE_DSP, DEVICE_M9K, FMAX_MIN_MHZ};
	Objective obj = OBJ_MINPE;
	uint32_t freqs[MAX_FREQ] = { F_VERIFIED_HZ };
	int n_freq = 1;
	uint16_t ifmap_depth = 4096;   // byte / bank IFMAP (IFMAP_MEM_DEPTH trong RTL); HwParams dùng uint16_t

	for(int i = 1; i < argc; i++){
		const char* a = argv[i];
		const char* v = (i + 1 < argc) ? argv[i + 1] : NULL;
		bool ok = (v != NULL);
		if(!strcmp(a, "--format"))
			ok = ok && tbl_parse_format(v, &fmt);
		else if(!strcmp(a, "--freqs"))
			ok = ok && (n_freq = parse_freqs(v, freqs)) > 0;
		else if(!strcmp(a, "--lat-max"))
			ok = ok && parse_num(v, &lim.lat_max_ms);
		else if(!strcmp(a, "--fps-min"))
			ok = ok && parse_num(v, &lim.fps_min);
		else if(!strcmp(a, "--pwr-max"))
			ok = ok && parse_num(v, &lim.pwr_max_mw);
		else if(!strcmp(a, "--lut-max"))
			ok = ok && parse_num(v, &lim.lut_max);
		else if(!strcmp(a, "--dsp-max"))   
			ok = ok && parse_num(v, &lim.dsp_max);
		else if(!strcmp(a, "--fmax"))      
			ok = ok && parse_num(v, &lim.fmax_mhz);
		else if(!strcmp(a, "--bram-max"))
			ok = ok && parse_num(v, &lim.bram_max);
		else if(!strcmp(a, "--ifmap-depth")){
			double d = 0.0;
			ok = ok && parse_num(v, &d) && d >= 1.0 && d <= 65535.0 && d == (double)(uint32_t)d;
			if(ok) ifmap_depth = (uint16_t)d;
		}
		else if(!strcmp(a, "--objective")){
			int o = 0;
			while(ok && o < N_OBJ && strcmp(v, OBJ_KEY[o])) o++;
			ok = ok && o < N_OBJ;
			if(ok) obj = (Objective)o;
		}
		else if(!strcmp(a, "-h") || !strcmp(a, "--help")){ 
			usage(); 
			return 0; 
		}
		else{
			fprintf(stderr, "Invalid option: %s\n", a);
			usage();
			return 2;
		}
		if(!ok){
			fprintf(stderr, "Invalid or missing value for %s\n", a);
			usage();
			return 2;
		}
		i++;
	}

	// Hệ số diện tích / công suất fit từ báo cáo Quartus 18.1 Lite của 3 bản build 3x3, 6x8, 7x7
	// (10M50DAF484C7G); cách fit và sai số: docs/model/perf_model.md
	CostTable cost = {
		PROFILE_RTL_V1,
		13347.0, 596.4, // base_ctrl_lut, lut_per_pe : LE = 13347 + 596.4*PE, sai số <= 2.9 %
		8.0, 0.0,       // base_dsp, dsp_per_pe      : 8 bộ nhân 9-bit cố định; bộ nhân PE làm bằng logic
		8.0, 3.0, 1.0,  // bram_block_kbit, bram_misc_blocks, bram_skew_per_row : M9K, khớp bảng RAM 7x7
		90.9, 8.76,     // p_static_mw, p_io_mw      : trung bình 3 bản build
		80.7, 3.41,     // p_dyn_base_mw, p_dyn_per_pe_mw tại 50 MHz (vectorless, sai số <= 6.6 %)
		50e6            // f_ref_hz
	};

	// Tham số phần cứng chung; pe_rows, pe_cols, clk_hz được ghi đè cho từng ứng viên khi quét
	HwParams hw_base = {
		ROW_BASE, COL_BASE,
		50000000,
		ifmap_depth,
		16384,
		1024,
		64,
		256
	};

	static Cand cands[N_CAND];
	int nc = 0;
	for(int i = 1; i <= R_MAX; i++){
		for(int j = 1; j <= C_MAX; j++){
			for(int f = 0; f < n_freq; f++){
				Cand k = {};
				k.r = (uint8_t)i;
				k.c = (uint8_t)j;
				k.clk_hz = freqs[f];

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
	print_summary(cands, nc, &lim, obj, win, &cost, freqs, n_freq, argc, argv, fmt);   // [4]

	return 0;	
}