/*
	run_perf: chọn cấu hình mảng PE cho workload ECG theo ràng buộc.
	  [1] HARDWARE DECISION : quét R x C (1..9) x tần số, lọc theo ràng buộc, chọn theo từng mục tiêu, WINNER
	  [2] METRIC DASHBOARD  : các chỉ số của WINNER, mỗi chỉ số có nhãn nguồn [V]/[D]/[Q]/[Y]/[S]
	  [3] PER-LAYER DETAIL  : chu kỳ từng layer của WINNER
	  [4] SUMMARY           : kết luận, mức tin cậy, ô chưa đo, lệnh chạy lại
	Công nghệ: --tech fpga (mặc định, MAX 10) hoặc sky130 (ASIC). Số chu kỳ dùng chung cho cả hai.
	Ô chưa có số đo in ra "chua do". Các bảng cần điền thêm khi có số: FPGA_BUILDS, FPGA_COST, ASIC_FF, ASIC_COST.
	Tùy chọn khác: xem usage() bên dưới.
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

// Chip 10M50DAF484C7G
#define DEVICE_LE 49760.0   // tổng logic element của 10M50
#define DEVICE_DSP 288.0     // tổng bộ nhân 9-bit
#define DEVICE_M9K 182.0     // tổng block M9K
#define N_CAND (R_MAX * C_MAX * MAX_FREQ)

typedef enum{
	TECH_FPGA,
	TECH_SKY130,
} Tech;

// ================================================================ bảng số đo và hệ số

// Build toàn chip từ RTL trong repo (commit 90d76d4), Quartus 18.1 Lite, 2026-12-12.
// LE và p_vless_mw là nguồn fit 4 hệ số trong FPGA_COST; p_act_mw chỉ ghi bên cạnh, chưa dùng trong công thức.
// p_act_mw đo trên bản build trước đó, còn conv1d_post_process cũ (LE cao hơn 1.2-2.2 %); chưa đo lại.
typedef struct{
	uint8_t r, c;
	double le;           // logic element sau fit
	double fmax_mhz;     // Slow 1200mV 85C
	double p_act_mw;     // công suất động @ 50 MHz, hoạt động lấy từ VCD, trung bình một lần suy luận
	double p_vless_mw;   // công suất động @ 50 MHz, vectorless
} FpgaBuild;

static const FpgaBuild FPGA_BUILDS[] = {
	{7, 7, 37407.0, 49.80, 148.14, 213.72},   // không đạt 50 MHz ở Slow 85C: slack -0.081 ns
	{6, 8, 37027.0, 55.39, 142.30, 208.50},
	{3, 3, 17982.0, 54.65, 92.36, 110.86},
	{6, 5, 28882.0, 54.85, 125.62, 171.54},
};

// Hệ số FPGA. Fit từ 4 bản build trong FPGA_BUILDS; cách fit và sai số: docs/model/perf_model.md
static const CostTable FPGA_COST = {
	PROFILE_RTL_V1,
	13855.8, 484.374, // base_ctrl_lut, lut_per_pe ; LE = 13855.8 + 484.374*PE, sai số <= 1.7 %
	8.0, 0.0,       // base_dsp, dsp_per_pe : 8 bộ nhân 9-bit cố định; bộ nhân PE làm bằng logic
	8.0, 2.0,       // bram_block_kbit, bram_misc_blocks
	90.8, 8.76,     // p_static_mw, p_io_mw : trung bình các bản build, lệch <= 0.4 %
	90.8, 2.511,    // p_dyn_base_mw, p_dyn_per_pe_mw tại 50 MHz (vectorless, sai số <= 3.2 %)
	50e6,           // f_ref_hz
	NOT_MEASURED,   // p_host_if_mw : Quartus suy diễn khoảng 34 mW; chờ đo với ngõ vào rảnh
	NOT_MEASURED,   // p_board_scale : chờ USB power meter
};

// Số flip-flop của lõi (không gồm SRAM macro), đếm trên netlist sky130 sau tổng hợp. Chỉ có ở mảng đã tổng hợp
typedef struct{
	uint8_t r, c;
	double n_ff;
} AsicFf;

static const AsicFf ASIC_FF[] = {
	{3, 3, 4818.0},
	{6, 5, 8614.0},
	{6, 8, 11862.0},
	{7, 7, 11986.0},
	{8, 4, 9057.0},
};

// Hệ số ASIC sky130 [Y]; ý nghĩa từng ô: ppa_types.h
static const AsicCost ASIC_COST = {
	4096, 4,        // macro_bytes, macro_lanes
	117647.0,       // macro_area_um2
	125.0,          // macro_fmax_mhz : min_period 8 ns
	155.13, 139.90, // e_rd_pj, e_wr_pj : cộng hai cạnh xung nhịp
	0.3474,         // e_idle_pj : 0.1737 pJ mỗi cạnh khi EN = 0
	41.6,           // macro_leak_nw
	170232.0,       // a0_um2 : a0, a1, a2 fit từ 3x3, 6x5, 7x7; kiểm ở 6x8 lệch -0.41 %, 8x4 lệch +1.23 %
	9335.2,         // a1_um2
	5068.6,         // a2_um2
	NOT_MEASURED,   // e_mac_pj : chờ phân tích công suất theo sự kiện
	0.041,          // e_ff_pin_pj : chỉ chân CLK
	NOT_MEASURED,   // e_ck_pj : như e_mac_pj
	NOT_MEASURED,   // logic_leak_nw : như e_mac_pj
	NOT_MEASURED,   // fmax_mhz : chờ phân tích timing
};

static const FpgaBuild* find_build(uint8_t r, uint8_t c){
	for(int i = 0; i < NCOL(FPGA_BUILDS); i++){
		if(FPGA_BUILDS[i].r == r && FPGA_BUILDS[i].c == c) return &FPGA_BUILDS[i];
	}
	return NULL;
}

// Fmax của bản build đúng mảng này; NOT_MEASURED nếu mảng chưa build
static double build_fmax(uint8_t r, uint8_t c){
	const FpgaBuild* b = find_build(r, c);
	return b != NULL ? b->fmax_mhz : NOT_MEASURED;
}

static double asic_ff(uint8_t r, uint8_t c){
	for(int i = 0; i < NCOL(ASIC_FF); i++){
		if(ASIC_FF[i].r == r && ASIC_FF[i].c == c) return ASIC_FF[i].n_ff;
	}
	return NOT_MEASURED;
}

// ================================================================ cột bảng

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

// Bảng quét khi --tech sky130. A = diện tích, E = năng lượng mỗi lần suy luận
static const TblCol DEC_COLS_ASIC[] = {
	{"Geometry", 8, AL_LEFT, "geometry"},
	{"PEs", 3, AL_RIGHT, "pes"},
	{"Freq MHz", 8, AL_RIGHT, "freq_mhz"},
	{"Lat ms", 7, AL_RIGHT, "latency_ms"},
	{"inf/s", 6, AL_RIGHT, "fps"},
	{"Util%", 5, AL_RIGHT, "util_pct"},
	{"Macro", 5, AL_RIGHT, "sram_macros"},
	{"A_sram mm2", 10, AL_RIGHT, "area_sram_mm2"},
	{"A mm2", 7, AL_RIGHT, "area_mm2"},
	{"E_sram uJ", 9, AL_RIGHT, "energy_sram_uj"},
	{"E_fifo uJ", 9, AL_RIGHT, "energy_fifo_uj"},
	{"E (uJ)", 7, AL_RIGHT, "energy_uj"},
	{"P (mW)", 7, AL_RIGHT, "power_mw"},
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

static const TblCol OPT_COLS_ASIC[] = {
	{"Objective", 31, AL_LEFT, "objective"},
	{"Best config", 13, AL_LEFT, "config"},
	{"PEs", 3, AL_RIGHT, "pes"},
	{"Lat ms", 7, AL_RIGHT, "latency_ms"},
	{"P (mW)", 7, AL_RIGHT, "power_mw"},
	{"GOPS/W", 7, AL_RIGHT, "gops_per_w"},
	{"GOPS/mm2", 9, AL_RIGHT, "gops_per_mm2"},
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
	double fmax_mhz; // tần số tối đa cho mọi mảng (--fmax); NOT_MEASURED: theo Fmax của từng mảng
}Limits;

typedef struct{
	uint8_t r,c;
	uint32_t clk_hz;
	TotalPPA x; // Kết quả eval_model; với sky130 thì công suất và năng lượng lấy từ y
	AsicPPA y;  // Kết quả eval_asic, chỉ dùng khi tech = TECH_SKY130
	bool pass;
	char why[48]; // VD: "fit,lat", rỗng nếu đạt
}Cand;

// OBJ_MINPE (mặc định) chỉ dựa vào số đã kiểm chứng: số PE là số đếm chính xác, latency khớp RTL.
// Các mục tiêu theo power / LE dùng hệ số fit từ Quartus [Q] (power: vectorless, độ tin cậy Low).
// Với sky130 các mục tiêu đó chưa xếp hạng được vì công suất và diện tích logic chưa đo.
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

// Tên mục tiêu khi in; hiệu suất diện tích của ASIC tính theo mm2 chứ không theo LE
static const char* obj_name(Objective o, Tech tech){
	if(tech == TECH_SKY130 && o == OBJ_AEFF) return "max area-eff (GOPS/mm2)";
	return OBJ_NAME[o];
}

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

// Đổi số thành chữ theo fmt; ô chưa có số đo thành "chua do"
static const char* fmt_val(char* buf, size_t n, const char* fmt, double v){
	if(has_value(v)) snprintf(buf, n, fmt, v);
	else             snprintf(buf, n, "chua do");
	return buf;
}

// Như row_f, nhưng ô chưa có số đo thì in "chua do"
static void row_val(TblRow* row, int i, const char* fmt, double v){
	if(has_value(v)) row_f(row, i, fmt, v);
	else             row_s(row, i, "chua do");
}

// Nối thêm 1 lý do trượt vào why, cách nhau dấu phẩy
static void add_why(char* why, size_t n, const char* tag){
	if(why[0] != '\0'){
		strncat(why, ",", n - strlen(why) - 1);
	}
	strncat(why, tag, n - strlen(why) - 1);
}

// Kiểm tần số theo thứ tự: --fmax, rồi Fmax đã đo của mảng.
// Mảng FPGA chưa build chỉ cho tới 50 MHz; cao hơn thì trượt với lý do "fmax?" (không biết, khác với đo được là trượt)
static void check_fmax(Cand* k, const Limits* L, Tech tech){
	double limit = L->fmax_mhz;
	const char* tag = "fmax";

	if(!has_value(limit) && tech == TECH_SKY130){
		limit = has_value(ASIC_COST.fmax_mhz) ? ASIC_COST.fmax_mhz : ASIC_COST.macro_fmax_mhz;
	}
	if(!has_value(limit)){
		limit = build_fmax(k->r, k->c);
	}
	if(!has_value(limit)){
		limit = F_VERIFIED_HZ / 1e6;
		tag = "fmax?";
	}
	if(k->clk_hz / 1e6 > limit){
		add_why(k->why, sizeof k->why, tag);
	}
}

// Đánh dấu ứng viên đạt/trượt và ghi lại các ràng buộc bị vi phạm. Công suất chưa đo thì không kiểm, không tính là trượt
static void check(Cand* k, const Limits* L, Tech tech){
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
	if(has_value(x->avg_power_mw) && x->avg_power_mw > L->pwr_max_mw){
		add_why(k->why, n, "pwr");
	}
	if(tech == TECH_FPGA && x->est_lut > L->lut_max){
		add_why(k->why, n, "lut");
	}
	if(tech == TECH_FPGA && x->est_dsp > L->dsp_max){
		add_why(k->why, n, "dsp");
	}
	if(tech == TECH_FPGA && x->est_bram_blocks > L->bram_max){
		add_why(k->why, n, "bram");
	}
	check_fmax(k, L, tech);
	if(!x->ifmap_fit){
		add_why(k->why, n, "ifmap");
	}

	k->pass = (k->why[0] == '\0');
}

// Hàm phụ: hiệu suất năng lượng và hiệu suất diện tích
static double gops_per_w(const TotalPPA* x){
	if(!has_value(x->energy_uj)) return NOT_MEASURED;
	return x->energy_uj > 0.0 ? 2.0 * (double)x->total_macs / (x->energy_uj * 1e3) : 0.0;
}

// Hàm phụ: hiệu suất diện tích (FPGA) - GOPS trên 1000 LE
static double gops_per_klut(const TotalPPA* x){
	return x->est_lut > 0.0 ? x->eff_gops / (x->est_lut / 1000.0) : 0.0;
}

// Hiệu suất diện tích theo công nghệ: GOPS/kLE (FPGA) hoặc GOPS/mm2 (sky130)
static double area_eff(const Cand* k, Tech tech){
	if(tech == TECH_SKY130) return k->x.eff_gops / k->y.area_mm2;
	return gops_per_klut(&k->x);
}

// Điểm của ứng viên kiến trúc theo mục tiêu: nhỏ hơn là tốt hơn (mục tiêu MAX trả về số âm)
static double score(const Cand* k, Objective o, Tech tech){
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
			return -area_eff(k, tech);
		case OBJ_FPS:
			return -(1000.0 / x->latency_ms);
		default: return 0.0;
	}
}
static int best(const Cand* c, int n, Objective o, Tech tech){
	int bi = -1;
	double bs = 0.0;
	for(int i = 0; i < n; i++){
		if(!c[i].pass) continue;
		double s = score(&c[i], o, tech);
		if(!has_value(s)) continue;      // chưa đo thì không xếp hạng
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

// Các dòng diện tích, công suất của FPGA
static void dash_fpga(Tbl* t, const Cand* w){
	const TotalPPA* x = &w->x;
	char v[32];

	snprintf(v, sizeof v, "%.0f", x->est_lut);
	dash_row(t, "Logic elements", v, "LE", "base + PEs*le_per_pe (Quartus fit)", "[Q]");
	snprintf(v, sizeof v, "%.1f", 100.0 * x->est_lut / DEVICE_LE);
	dash_row(t, "Device usage", v, "% LE", "LE / 49,760 (10M50)", "[Q]");
	snprintf(v, sizeof v, "%.0f", x->est_dsp);
	dash_row(t, "Multipliers", v, "9-bit", "fixed; PE multiplier built in LE", "[Q]");
	snprintf(v, sizeof v, "%u", x->est_bram_blocks);
	dash_row(t, "BRAM", v, "M9K", "banks + (R+C) FIFOs + skew pipes", "[Q]");
	fmt_val(v, sizeof v, "%.2f", build_fmax(w->r, w->c));
	dash_row(t, "Fmax", v, "MHz", "Quartus build of this array, 85C", "[Q]");
	snprintf(v, sizeof v, "%.1f", x->avg_power_mw);
	dash_row(t, "Power", v, "mW", "P_st + P_io + P_dyn(PEs)*f/50MHz", "[Q]");
	snprintf(v, sizeof v, "%.1f", x->energy_uj);
	dash_row(t, "Energy", v, "uJ/inf", "power * latency", "[Q]");
	snprintf(v, sizeof v, "%.2f", gops_per_w(x));
	dash_row(t, "Energy efficiency", v, "GOPS/W", "2*MACs/energy", "[Q]");
	snprintf(v, sizeof v, "%.4f", gops_per_klut(x));
	dash_row(t, "Area efficiency", v, "GOPS/kLE", "eff_GOPS/(LE/1000)", "[Q]");
}

// Một dòng của phần sky130: giá trị có thể chưa đo
static void dash_val(Tbl* t, const char* metric, const char* fmt, double value, const char* unit, const char* formula){
	char v[32];
	dash_row(t, metric, fmt_val(v, sizeof v, fmt, value), unit, formula, "[Y]");
}

// Các dòng diện tích, năng lượng của ASIC sky130
static void dash_asic(Tbl* t, const Cand* w){
	const AsicPPA* y = &w->y;
	dash_val(t, "SRAM macros", "%.0f", y->n_macro, "4 KB", "11 + ceil(R/4) + ceil(C/4)");
	dash_val(t, "Area SRAM", "%.3f", y->area_macro_mm2, "mm2", "macros * 0.1176");
	dash_val(t, "Area logic", "%.3f", y->area_logic_mm2, "mm2", "a0 + a1*R*C + a2*(R+C)");
	dash_val(t, "Area total", "%.3f", y->area_mm2, "mm2", "SRAM + logic, before layout");
	dash_val(t, "Fmax logic", "%.1f", ASIC_COST.fmax_mhz, "MHz", "the SRAM macro alone allows 125 MHz");
	dash_val(t, "E SRAM access", "%.2f", y->e_sram_uj, "uJ/inf", "N_rd*155.13 + N_wr*139.90 pJ");
	dash_val(t, "E feeder FIFO", "%.2f", y->e_fifo_uj, "uJ/inf", "same pJ; 1 write per loaded byte");
	dash_val(t, "E SRAM idle", "%.2f", y->e_idle_uj, "uJ/inf", "idle macro-cycles * 0.3474 pJ");
	dash_val(t, "E SRAM leakage", "%.4f", y->e_sram_leak_uj, "uJ/inf", "macros * 41.6 nW * latency");
	dash_val(t, "E MAC", "%.2f", y->e_mac_uj, "uJ/inf", "MACs * e_mac");
	dash_val(t, "E logic clock", "%.2f", y->e_ck_uj, "uJ/inf", "flip-flops * cycles * e_ck");
	dash_val(t, "  of which CLK pin", "%.2f", y->e_ff_pin_uj, "uJ/inf", "flip-flops * cycles * 0.041 pJ");
	dash_val(t, "E logic leakage", "%.4f", y->e_logic_leak_uj, "uJ/inf", "P_leak * latency");
	dash_val(t, "Energy total", "%.1f", y->energy_uj, "uJ/inf", "sum of the E rows above");
	dash_val(t, "Energy known part", "%.1f", y->e_known_uj, "uJ/inf", "lower bound, NOT the chip energy");
	dash_val(t, "Power", "%.2f", y->avg_power_mw, "mW", "energy total / latency");
}

static void print_dashboard(const Cand* w, Tech tech, TblFormat fmt){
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
	if(tech == TECH_FPGA) dash_fpga(&t, w);
	else                  dash_asic(&t, w);
	dash_row(&t, "Data type", "INT8", "-", "bit-exact vs golden (c_ref)", "[S]");
	dash_row(&t, "Supported ops", "4 types", "-", "Conv1D, MaxPool, GAP, FC", "[S]");
	tbl_end(&t);

	if(load_pct > 50.0)
		printf("  Bound : LOAD-BOUND - 8-bit SRAM loading (1 byte/cycle) takes %.1f %% of cycles\n"
		         "          -> widen the SRAM port or overlap load with compute (try run_timing --bpc 4 / --overlap)\n", load_pct);
	else
		printf("  Bound : COMPUTE-BOUND - SRAM loading takes %.1f %% of cycles\n", load_pct);
	printf("  Legend: [V] exact vs RTL simulation / board   [D] derived from [V]   [S] static/spec\n");
	if(tech == TECH_FPGA)
		printf("          [Q] fitted to Quartus 18.1 reports of 3x3, 6x5, 6x8, 7x7 (power: vectorless, confidence Low)\n");
	else
		printf("          [Y] Yosys + sky130 library values, after synthesis, no layout\n");
	printf("          chua do = not measured yet, see [4]\n");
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

static void dec_row_asic(TblRow* row, const Cand* k){
	tbl_row_clear(row);
	row_sf (row, 0, "%ux%u", k->r, k->c);
	row_u  (row, 1, (uint64_t)k->r * k->c);
	row_f  (row, 2, "%.0f", k->clk_hz / 1e6);
	row_f  (row, 3, "%.3f", k->x.latency_ms);
	row_f  (row, 4, "%.1f", 1000.0 / k->x.latency_ms);
	row_f  (row, 5, "%.1f", k->x.pe_util_pct);
	row_u  (row, 6, k->y.n_macro);
	row_val(row, 7, "%.3f", k->y.area_macro_mm2);
	row_val(row, 8, "%.3f", k->y.area_mm2);
	row_val(row, 9, "%.1f", k->y.e_sram_uj);
	row_val(row, 10, "%.1f", k->y.e_fifo_uj);
	row_val(row, 11, "%.1f", k->y.energy_uj);
	row_val(row, 12, "%.2f", k->y.avg_power_mw);
	if(k->pass) row_s (row, 13, "PASS");
	else        row_sf(row, 13, "fail: %s", k->why);
}

// Bảng quét và một dòng của nó, theo công nghệ
static Tbl dec_table(Tech tech, TblFormat fmt){
	if(tech == TECH_FPGA) return tbl_make(DEC_COLS, NCOL(DEC_COLS), fmt, stdout);
	return tbl_make(DEC_COLS_ASIC, NCOL(DEC_COLS_ASIC), fmt, stdout);
}

static void dec_row_tech(TblRow* row, const Cand* k, Tech tech){
	if(tech == TECH_FPGA) dec_row(row, k);
	else                  dec_row_asic(row, k);
}

// Dòng "Constraints" của phần [1]
static void print_limits(const Limits* lim, Tech tech){
	printf("  Constraints: latency <= %.1f ms, fps >= %.1f, power <= %.0f mW", lim->lat_max_ms, lim->fps_min, lim->pwr_max_mw);
	if(tech == TECH_FPGA)
		printf(", LE <= %.0f, DSP <= %.0f, M9K <= %.0f", lim->lut_max, lim->dsp_max, lim->bram_max);
	else
		printf(" (chua do, not checked)");

	if(has_value(lim->fmax_mhz)){
		printf(", f <= %.2f MHz\n", lim->fmax_mhz);
	}else if(tech == TECH_SKY130){
		printf(", f <= %.0f MHz (SRAM macro; logic Fmax chua do)\n", ASIC_COST.macro_fmax_mhz);
	}else{
		printf("\n               f <= Fmax of each array:");
		for(int i = 0; i < NCOL(FPGA_BUILDS); i++){
			const FpgaBuild* b = &FPGA_BUILDS[i];
			if(has_value(b->fmax_mhz)) printf(" %ux%u %.2f,", b->r, b->c, b->fmax_mhz);
		}
		printf(" others chua do (held at %.0f MHz)\n", F_VERIFIED_HZ / 1e6);
	}
}

// Lý do không có WINNER: không mảng nào đạt, hoặc mục tiêu cần số chưa đo
static const char* no_winner(const Cand* cands, int nc){
	for(int q = 0; q < nc; q++){
		if(cands[q].pass) return "cannot rank, this objective needs a value that is still chua do";
	}
	return "no configuration meets the constraints";
}

// [1] Quét mảng x tần số theo ràng buộc, chọn cấu hình theo từng mục tiêu, in WINNER
static void print_decision(const Cand* cands, int nc, const Limits* lim, Objective obj, int win, Tech tech, TblFormat fmt){
	tbl_subtitle(stdout, fmt, 0, "[1] HARDWARE DECISION - sweep geometry x frequency under constraints");
	if(tech == TECH_SKY130) printf("  Technology : sky130 ASIC, SRAM macro CF_SRAM_1024x32, typical corner 25C 1.8V\n");
	print_limits(lim, tech);
	printf("  Objective  : %s\n", obj_name(obj, tech));

	Tbl dt = dec_table(tech, fmt);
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
		dec_row_tech(&row, k, tech);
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
	Tbl ot = tbl_make(tech == TECH_FPGA ? OPT_COLS : OPT_COLS_ASIC, NCOL(OPT_COLS), fmt, stdout);
	tbl_header(&ot);
	for(int o = 0; o < N_OBJ; o++){
		int b = best(cands, nc, (Objective)o, tech);
		TblRow row;
		tbl_row_clear(&row);
		row_sf(&row, 0, "%s%s", obj_name((Objective)o, tech), OBJ_VERIFIED[o] ? "" : " (*)");
		if(b < 0){
			for(int q = 1; q < 7; q++) row_dash(&row, q);
			if(n_pass > 0) row_s(&row, 1, "chua do");   // có mảng đạt nhưng thiếu số để xếp hạng
		}else{
			const Cand* k = &cands[b];
			row_sf(&row, 1, "%ux%u @%.0fMHz", k->r, k->c, k->clk_hz / 1e6);
			row_u (&row, 2, (uint64_t)k->r * k->c);
			row_f (&row, 3, "%.3f", k->x.latency_ms);
			row_val(&row, 4, "%.2f", k->x.avg_power_mw);
			row_val(&row, 5, "%.2f", gops_per_w(&k->x));
			row_val(&row, 6, "%.4f", area_eff(k, tech));
		}
		row_s(&row, 7, o == obj ? "<- selected" : "");
		tbl_row(&ot, &row);
	}
	tbl_end(&ot);
	if(tech == TECH_FPGA)
		printf("  Objectives marked (*) rank on Quartus-fitted [Q] estimates (LE, power); see [4] SUMMARY.\n");
	else
		printf("  Objectives marked (*) rank on [Y] estimates (area, power); chua do = cannot be ranked yet; see [4] SUMMARY.\n");

	// ---- WINNER
	if(win < 0){
		printf("\n  WINNER (%s): %s\n", obj_name(obj, tech), no_winner(cands, nc));
		return;
	}
	const Cand* w = &cands[win];
	printf("\n  >> WINNER (%s): %ux%u @ %.0f MHz\n", obj_name(obj, tech), w->r, w->c, w->clk_hz / 1e6);
	if(tech == TECH_FPGA){
		printf("     latency %.3f ms | %.1f inf/s | LE %.0f | DSP %.0f | M9K %u | power %.1f mW | %.2f GOPS/W\n",
		       w->x.latency_ms, 1000.0 / w->x.latency_ms, w->x.est_lut, w->x.est_dsp, w->x.est_bram_blocks,
		       w->x.avg_power_mw, gops_per_w(&w->x));
	}else{
		char p[32];
		printf("     latency %.3f ms | %.1f inf/s | %u SRAM macros, %.3f mm2 | SRAM + FIFO access %.1f uJ/inf | power %s\n",
		       w->x.latency_ms, 1000.0 / w->x.latency_ms, w->y.n_macro, w->y.area_macro_mm2,
		       w->y.e_sram_uj + w->y.e_fifo_uj, fmt_val(p, sizeof p, "%.2f mW", w->y.avg_power_mw));
	}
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
static const struct{
	uint8_t r, c;
	const char* scope;   // phạm vi đã đo
} MEASURED[] = {
	{3, 3, "board total of the 6 layers"},
	{4, 4, "RTL simulation, 6 layers"},
	{6, 5, "RTL simulation, conv0-2 and fc1-2 complete, conv3 39 of 104 tiles (80 % of all cycles)"},
	{6, 8, "board total of the 6 layers"},
	{7, 7, "board and RTL simulation, 6 layers"},
	{8, 4, "RTL simulation, 6 layers"},
};

// Phạm vi đã đo của mảng, NULL nếu chưa đo
static const char* measured_scope(uint8_t r, uint8_t c){
	for(int i = 0; i < NCOL(MEASURED); i++){
		if(MEASURED[i].r == r && MEASURED[i].c == c) return MEASURED[i].scope;
	}
	return NULL;
}

// Mức tin cậy của phần diện tích, công suất FPGA
static void summary_fpga(const Cand* w, const CostTable* cost){
	const TotalPPA* x = &w->x;
	const FpgaBuild* b = find_build(w->r, w->c);
	char fmax[32], p_act[32], p_vless[32];

	printf("    [Q] LE = %.0f + %.1f*PEs, within 1.7 %% of 4 Quartus builds -> %.0f LE (%.1f %% of 10M50)\n",
	       cost->base_ctrl_lut, cost->lut_per_pe, x->est_lut, 100.0 * x->est_lut / DEVICE_LE);
	printf("        DSP = %.0f fixed (PE multipliers are built in LE); fmax of %ux%u: %s (slow 85C)\n",
	       cost->base_dsp, w->r, w->c, fmt_val(fmax, sizeof fmax, "%.2f MHz", build_fmax(w->r, w->c)));
	printf("    [Q] power = %.1f + %.2f + (%.1f + %.2f*PEs)*f/50MHz mW = %.1f mW: Quartus vectorless\n",
	       cost->p_static_mw, cost->p_io_mw, cost->p_dyn_base_mw, cost->p_dyn_per_pe_mw, x->avg_power_mw);
	printf("        (12.5 %% toggle, confidence Low); likely high for this load-bound design (PEs idle most cycles)\n");
	printf("        dynamic part within 3.2 %% of the same 4 builds; RTL activity gave 67-83 %% of it on the previous builds\n");
	printf("        -> the 4 builds use the RTL in this repo; the RTL-activity power is from the previous builds (old conv1d_post_process)\n");
	if(b != NULL && has_value(b->le))
		printf("        -> this array built from the repo RTL: %.0f LE, P_dyn %s (RTL activity), %s (vectorless)\n",
		       b->le, fmt_val(p_act, sizeof p_act, "%.2f mW", b->p_act_mw), fmt_val(p_vless, sizeof p_vless, "%.2f mW", b->p_vless_mw));
	printf("    [Q] M9K = %u of 182: SRAM banks + (R+C) feeder FIFOs + skew pipes; exact on 3x3, 6x5, 6x8, 7x7\n",
	       x->est_bram_blocks);
}

// Mức tin cậy của phần sky130
static void summary_asic(const Cand* w){
	const AsicPPA* y = &w->y;
	char v[32];
	printf("    [Y] SRAM  : %u macros, %.3f mm2; accesses per inference: %llu reads, %llu writes\n",
	       y->n_macro, y->area_macro_mm2, (unsigned long long)y->sram_rd, (unsigned long long)y->sram_wr);
	printf("        FIFO  : %llu reads, %llu writes; sharing a macro between 4 lanes needs common FIFO pointers in RTL\n",
	       (unsigned long long)y->fifo_rd, (unsigned long long)y->fifo_wr);
	printf("        counts follow the RTL (1 byte per access); pJ per access from the macro .lib, both clock edges\n");
	printf("    [Y] area  : logic %.3f + SRAM %.3f = %.3f mm2, after synthesis for 50 MHz, no clock tree, no placement or routing\n",
	       y->area_logic_mm2, y->area_macro_mm2, y->area_mm2);
	printf("        logic fitted on 3x3, 6x5, 7x7; checked on 6x8 (-0.4 %%) and 8x4 (+1.2 %%); above 49 PEs it is extrapolated\n");
	printf("    [Y] CLK pins of the flip-flops: %s without clock gating (count known for synthesized arrays only)\n",
	       fmt_val(v, sizeof v, "%.1f uJ/inf", y->e_ff_pin_uj));
}

// Một dòng của danh sách ô chưa đo: tên, đang chờ gì. Ô đã có số thì không in
static void pending_row(const char* name, double value, const char* waits_for){
	if(has_value(value)) return;
	printf("    %-36s : chua do, waits for %s\n", name, waits_for);
}

static void print_pending(const CostTable* cost, Tech tech){
	printf("\n  Not measured yet\n");
	if(tech == TECH_SKY130){
		pending_row("logic area a0, a1, a2", ASIC_COST.a0_um2, "synthesis at several array sizes");
		pending_row("logic Fmax", ASIC_COST.fmax_mhz, "static timing analysis");
		pending_row("energy per MAC", ASIC_COST.e_mac_pj, "event-based power analysis");
		pending_row("full clock energy per flip-flop", ASIC_COST.e_ck_pj, "event-based power analysis");
		pending_row("logic leakage", ASIC_COST.logic_leak_nw, "event-based power analysis");
		return;
	}
	for(int i = 0; i < NCOL(FPGA_BUILDS); i++){
		const FpgaBuild* b = &FPGA_BUILDS[i];
		char name[48];
		snprintf(name, sizeof name, "LE, Fmax of %ux%u", b->r, b->c);
		pending_row(name, b->le, "a Quartus build, then refit LE");
		snprintf(name, sizeof name, "P_dyn of %ux%u from RTL activity", b->r, b->c);
		pending_row(name, b->p_act_mw, "quartus_pow with the simulation VCD");
	}
	pending_row("P_dyn from activity, repo RTL", NOT_MEASURED, "quartus_pow with VCD on the new builds");
	pending_row("UART + command logic in P_dyn", cost->p_host_if_mw, "a power run with idle inputs");
	pending_row("board power / Quartus power [M]", cost->p_board_scale, "a USB power meter");
}

// [4] Kết luận, mức tin cậy và lệnh chạy lại
static void print_summary(const Cand* cands, int nc, const Limits* lim, Objective obj, int win,
                          const CostTable* cost, const uint32_t* freqs, int n_freq,
                          int argc, char** argv, Tech tech, TblFormat fmt){
	tbl_subtitle(stdout, fmt, 0, "[4] SUMMARY & CONCLUSIONS");
	int n_pass = 0;
	for(int q = 0; q < nc; q++) if(cands[q].pass) n_pass++;

	printf("  Search    : %d candidates (1x1..%dx%d, f =", nc, R_MAX, C_MAX);
	for(int f = 0; f < n_freq; f++) printf("%s%.0f", f ? "/" : " ", freqs[f] / 1e6);
	printf(" MHz), %d meet the constraints\n", n_pass);

	if(win < 0){
		printf("  Decision  : %s; see [1]\n", no_winner(cands, nc));
	}else{
		const Cand* w = &cands[win];
		const TotalPPA* x = &w->x;
		double load_pct = x->total_cycles ? 100.0 * (double)x->load_cycles / (double)x->total_cycles : 0.0;
		printf("  Decision  : %ux%u array (%u PEs) @ %.0f MHz, objective \"%s\"\n",
		       w->r, w->c, (unsigned)w->r * w->c, w->clk_hz / 1e6, obj_name(obj, tech));
		printf("  Result    : latency %.3f ms (limit %.1f ms, margin %.1f %%), %.1f inf/s, MAC util %.2f %%\n",
		       x->latency_ms, lim->lat_max_ms, 100.0 * (lim->lat_max_ms - x->latency_ms) / lim->lat_max_ms,
		       1000.0 / x->latency_ms, x->pe_util_pct);
		printf("  Bottleneck: %s (load phase %.1f %% of cycles)\n",
		       load_pct > 50.0 ? "SRAM loading, not MAC count" : "compute", load_pct);

		printf("\n  Confidence\n");
		printf("    [V] cycles / latency : cycle-exact vs RTL on 3x3, 4x4, 7x7, 8x4, 80 %% of 6x5, and vs board totals on 3x3, 6x8, 7x7 (50 MHz)\n");
		const char* scope = measured_scope(w->r, w->c);
		if(scope != NULL)
			printf("        -> %ux%u is a measured geometry: %s\n", w->r, w->c, scope);
		else
			printf("        -> %ux%u not measured; predicted by the same per-phase formula (extrapolation)\n", w->r, w->c);
		if(w->clk_hz != F_VERIFIED_HZ)
			printf("        -> %.0f MHz not run on board (only 50 MHz)\n", w->clk_hz / 1e6);
		printf("    [D] GOPS / util / load share : derived from [V], same confidence\n");
		if(tech == TECH_FPGA) summary_fpga(w, cost);
		else                  summary_asic(w);
		printf("    [V] SRAM traffic : %.1f KB/inf, byte-exact vs RTL simulation rd_en/wr_en counts (all 6 layers)\n",
		       (double)(x->sram_rd_bytes + x->sram_wr_bytes) / 1024.0);
		printf("    [D] IFMAP bank : peak %u of %u B (%.1f %%), from RTL address ranges incl. pad rows\n",
		       x->ifmap_peak_bytes, x->ifmap_bank_bytes,
		       x->ifmap_bank_bytes ? 100.0 * x->ifmap_peak_bytes / x->ifmap_bank_bytes : 0.0);
		if(OBJ_VERIFIED[obj])
			printf("        -> the decision uses only [V] data (latency, PE count); %s values are supporting data\n",
			       tech == TECH_FPGA ? "[Q]" : "[Y]");
		else
			printf("        -> NOTE: objective \"%s\" ranks on %s\n", obj_name(obj, tech),
			       tech == TECH_FPGA ? "[Q] estimates; power has Low confidence" : "[Y] estimates, after synthesis only");
	}

	print_pending(cost, tech);

	printf("\n  Reproduce: bash scripts/run_perf.sh");
	for(int i = 1; i < argc; i++) printf(" %s", argv[i]);
	printf("\n");
}

static void usage(void){
	fprintf(stderr,
		"Usage: run_perf [options]\n"
		"  --format text|md|csv   output format (default text; csv = all candidates)\n"
		"  --tech   fpga|sky130   technology (default fpga = MAX 10); values without data print \"chua do\"\n"
		"  --freqs  F1,F2,...     clock list in MHz (default 50, the board-verified clock; max %d)\n"
		"  --lat-max MS           latency limit per inference (default 10)\n"
		"  --fps-min N            throughput floor (default 0)\n"
		"  --pwr-max MW           power limit (default 1000)\n"
		"  --lut-max N            logic-element limit (default 44784 = 90 %% of 49,760 LE on 10M50)\n"
		"  --dsp-max N            9-bit multiplier limit (default 288)\n"
		"  --bram-max N           M9K block limit (default 182)\n"
		"  --ifmap-depth N        bytes per IFMAP ping-pong bank, 1..65535 (default 4096; changes M9K)\n"
		"  --fmax MHZ             clock ceiling for all arrays (default: Quartus fmax of each built array, 50 for the rest)\n"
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
	Limits lim = {10.0, 0.0, 1000.0, 0.9 * DEVICE_LE, DEVICE_DSP, DEVICE_M9K, NOT_MEASURED};
	Objective obj = OBJ_MINPE;
	Tech tech = TECH_FPGA;
	uint32_t freqs[MAX_FREQ] = { F_VERIFIED_HZ };
	int n_freq = 1;
	uint16_t ifmap_depth = 4096;   // byte / bank IFMAP (IFMAP_MEM_DEPTH trong RTL); HwParams dùng uint16_t

	for(int i = 1; i < argc; i++){
		const char* a = argv[i];
		const char* v = (i + 1 < argc) ? argv[i + 1] : NULL;
		bool ok = (v != NULL);
		if(!strcmp(a, "--format"))
			ok = ok && tbl_parse_format(v, &fmt);
		else if(!strcmp(a, "--tech")){
			if(ok && !strcmp(v, "fpga"))        tech = TECH_FPGA;
			else if(ok && !strcmp(v, "sky130")) tech = TECH_SKY130;
			else                                ok = false;
		}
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

				k.x = eval_model(MODEL_LAYERS, MODEL_NUM_LAYERS, &hw, &FPGA_COST, NULL);
				if(tech == TECH_SKY130){
					k.y = eval_asic(MODEL_LAYERS, MODEL_NUM_LAYERS, &hw, &k.x, &ASIC_COST, asic_ff(k.r, k.c));
					k.x.avg_power_mw = k.y.avg_power_mw;   // ràng buộc và mục tiêu đọc công suất, năng lượng từ x
					k.x.energy_uj = k.y.energy_uj;
				}
				check(&k, &lim, tech);
				cands[nc++] = k;
			}
		}
	}

	int win = best(cands, nc, obj, tech);

	// CSV: một bảng duy nhất gồm mọi ứng viên (đạt và trượt), để vẽ đồ thị hoặc lọc
	if(fmt == TBL_CSV){
		Tbl dt = dec_table(tech, fmt);
		tbl_header(&dt);
		for(int q = 0; q < nc; q++){
			TblRow row;
			dec_row_tech(&row, &cands[q], tech);
			tbl_row(&dt, &row);
		}
		tbl_end(&dt);
		return 0;
	}

	print_decision(cands, nc, &lim, obj, win, tech, fmt);      // [1]
	if(win >= 0){
		print_dashboard(&cands[win], tech, fmt);                // [2]
		print_layers(&cands[win], &hw_base, &FPGA_COST, fmt);   // [3], chỉ dùng phần chu kỳ
	}
	print_summary(cands, nc, &lim, obj, win, &FPGA_COST, freqs, n_freq, argc, argv, tech, fmt);   // [4]

	return 0;	
}