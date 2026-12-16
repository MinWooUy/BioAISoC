/*
	run_perf: chọn cấu hình mảng PE cho mạng đang tính (MODEL=ecg|ppg) theo ràng buộc.
	  [1] HARDWARE DECISION : quét R x C (1..9) x tần số, lọc theo ràng buộc, chọn theo từng mục tiêu, WINNER
	  [2] METRIC DASHBOARD  : các chỉ số của WINNER, mỗi chỉ số có nhãn nguồn [V]/[D]/[Q]/[Y]/[S]
	  [3] PER-LAYER DETAIL  : chu kỳ và mức dùng SRAM từng layer của WINNER
	  [4] SUMMARY           : kết luận, mức tin cậy, ô chưa đo, lệnh chạy lại
	Công nghệ: --tech fpga (mặc định, MAX 10) hoặc sky130 (ASIC). Số chu kỳ dùng chung cho cả hai.
	Ô chưa có số đo in ra "not yet measured". Các bảng cần điền thêm khi có số: RTL_VERSIONS, ASIC_COST.
	Tùy chọn khác: xem usage() bên dưới.
*/
#include <math.h>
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
#define LE_USABLE (0.9 * DEVICE_LE)   // chừa 10 % LE cho việc đặt và nối dây
#define DEVICE_DSP 288.0     // tổng bộ nhân 9-bit
#define DEVICE_M9K 182.0     // tổng block M9K
#define N_CAND (R_MAX * C_MAX * MAX_FREQ)

typedef enum{
	TECH_FPGA,
	TECH_SKY130,
} Tech;

// ================================================================ bảng số đo và hệ số

// Build toàn chip từ RTL trong repo (commit 90d76d4), Quartus 18.1 Lite, 2026-12-12.
// LE và p_vless_mw là nguồn fit các hệ số LE và công suất động; p_act_mw chỉ ghi bên cạnh, chưa dùng trong công thức.
// p_act_mw: mạng ECG, trung bình theo số chu kỳ từng lớp. Của v0 đo trên bản build trước đó (LE cao hơn 1.2-2.2 %).
typedef struct{
	uint8_t r, c;
	double le;           // logic element sau fit
	double p_act_mw;     // công suất động @ 50 MHz, hoạt động lấy từ VCD, trung bình một lần suy luận
	double p_vless_mw;   // công suất động @ 50 MHz, vectorless
} FpgaBuild;

// Số flip-flop của lõi (không gồm SRAM macro), đếm trên netlist sky130 sau tổng hợp. Chỉ có ở mảng đã tổng hợp
typedef struct{
	uint8_t r, c;
	double n_ff;
} AsicFf;

// Một phiên bản RTL: hệ số của nó và các bản build để kiểm hệ số
typedef struct{
	const char* key;          // giá trị của --rtl
	const char* built;        // các mảng đã build Quartus, dùng để fit
	const char* le_err;       // sai số lớn nhất của công thức LE so với các bản build
	const char* p_err;        // sai số lớn nhất của phần công suất động
	CostTable cost;
	FpgaBuild builds[6];      // v0 chỉ có 4 bản, dòng còn lại để 0

	// sky130 [Y]: diện tích logic = asic_a0 + asic_a1*R*C + asic_a2*(R + C) (um2)
	double asic_a0, asic_a1, asic_a2;
	const char* asic_check;   // cách fit và kiểm
	AsicFf asic_ff[6];
	double ff_a0, ff_a1, ff_a2;   // số flip-flop của mảng chưa tổng hợp: ff_a0 + ff_a1*R*C + ff_a2*(R + C), lệch <= 0.6 %
} RtlVersion;

static const RtlVersion RTL_VERSIONS[] = {
	// RTL v2: v1 + gói 4 byte vào một từ SRAM, đọc theo hàng thẳng; bias conv qua accumulator (2026-12-16, bản này chưa nạp board).
	// Hệ số LE, công suất, diện tích lấy từ các build 2026-12-14, trước khi đổi đường bias; 4x4 build lại ra 23 303 LE.
	// Chưa có công suất theo hoạt động
	{"v2", "3x3, 4x3, 4x4, 6x5, 6x8, 7x7", "1.1", "3.0", {
		PROFILE_RTL_V2,
		12379.4, 493.81, 744.82,
		10.0, 0.0,
		8.0, 2.0,
		90.8, 8.76,
		70.03, 2.349, 7.649,
		50e6,
		24.29, 0.719, 3.614,   // p_idle_* : mô phỏng mức cổng lúc chip rảnh, 6 bản build, lệch <= 4.2 %
		NOT_MEASURED,
		NOT_MEASURED,
	}, {
		{7, 7, 42492.0, NOT_MEASURED, 245.10},
		{6, 8, 42003.0, NOT_MEASURED, 244.87},
		{6, 5, 33233.0, NOT_MEASURED, 202.02},
		{4, 4, 23473.0, NOT_MEASURED, 137.55},
		{4, 3, 21285.0, NOT_MEASURED, 132.73},
		{3, 3, 19589.0, NOT_MEASURED, 118.50},
	},
	190634.5, 9671.2, 5517.4, "fitted on 3x3, 4x4, 6x5, 7x7, 8x4 (within 0.8 %); checked on 6x8 (-0.4 %)",
	{{3, 3, 5276.0}, {4, 4, 6605.0}, {6, 5, 9232.0}, {7, 7, 12665.0}, {8, 4, 9658.0}, {6, 8, 12571.0}},
	3206.9, 166.11, 94.32},

	// RTL v1: đọc rộng, conv chạy gối nhau. Chưa nạp board
	{"v1", "3x3, 4x3, 4x4, 6x5, 6x8, 7x7", "1.1", "1.8", {
		PROFILE_RTL_V1,
		12524.4, 503.41, 734.38, // base_ctrl_lut, lut_per_pe, lut_per_rd_byte
		10.0, 0.0,      // base_dsp, dsp_per_pe : bộ nhân 9-bit cố định; bộ nhân PE làm bằng logic
		8.0, 2.0,       // bram_block_kbit, bram_misc_blocks
		90.8, 8.76,     // p_static_mw, p_io_mw : trung bình các bản build, lệch <= 0.5 %
		72.74, 2.575, 6.631,  // p_dyn_base_mw, p_dyn_per_pe_mw, p_dyn_per_rd_byte_mw tại 50 MHz (vectorless)
		50e6,           // f_ref_hz
		NOT_MEASURED, NOT_MEASURED, NOT_MEASURED,   // p_idle_* : chỉ đo trên RTL v2
		NOT_MEASURED,   // p_host_if_mw : chờ đo với ngõ vào rảnh
		NOT_MEASURED,   // p_board_scale : chờ USB power meter
	}, {
		{7, 7, 43000.0, 296.76, 251.67},
		{6, 8, 42361.0, 311.28, 247.29},
		{6, 5, 33670.0, 217.01, 204.63},
		{4, 4, 23773.0, 161.25, 142.98},
		{4, 3, 21431.0, 148.04, 129.21},
		{3, 3, 19875.0, 130.62, 121.45},
	},
	187454.4, 9676.5, 5863.2, "fitted on 3x3, 4x4, 6x5, 7x7, 8x4 (within 0.9 %); checked on 6x8 (-0.3 %)",
	{{3, 3, 5277.0}, {4, 4, 6600.0}, {6, 5, 9227.0}, {7, 7, 12648.0}, {8, 4, 9649.0}, {6, 8, 12554.0}},
	3207.8, 165.57, 94.98},

	// RTL v0: nạp 1 byte mỗi chu kỳ, đã chạy trên board
	{"v0", "3x3, 6x5, 6x8, 7x7", "1.7", "3.2", {
		PROFILE_RTL_V0,
		13855.8, 484.374, 0.0,
		8.0, 0.0,
		8.0, 2.0,
		90.8, 8.76,
		90.8, 2.511, 0.0,
		50e6,
		NOT_MEASURED, NOT_MEASURED, NOT_MEASURED,
		NOT_MEASURED,   // Quartus suy diễn khoảng 34 mW
		NOT_MEASURED,
	}, {
		{7, 7, 37407.0, 148.14, 213.72},
		{6, 8, 37027.0, 142.30, 208.50},
		{3, 3, 17982.0, 92.36, 110.86},
		{6, 5, 28882.0, 125.62, 171.54},
	},
	170232.0, 9335.2, 5068.6, "fitted on 3x3, 6x5, 7x7; checked on 6x8 (-0.4 %) and 8x4 (+1.2 %)",
	{{3, 3, 4818.0}, {6, 5, 8614.0}, {6, 8, 11862.0}, {7, 7, 11986.0}, {8, 4, 9057.0}},
	2873.3, 163.69, 77.65},

};

static const RtlVersion* rtl = &RTL_VERSIONS[0];   // đổi bằng --rtl

// Hệ số ASIC sky130 [Y]; ý nghĩa từng ô: ppa_types.h
static const AsicCost ASIC_COST = {
	4096, 4,        // macro_bytes, macro_lanes
	117647.0,       // macro_area_um2
	1024, 190712.6, // fifo_macro_bytes, fifo_macro_area_um2 : từ .lib của macro hai cổng
	125.0,          // macro_fmax_mhz : min_period 8 ns
	155.13, 139.90, // e_rd_pj, e_wr_pj : cộng hai cạnh xung nhịp
	0.3474,         // e_idle_pj : 0.1737 pJ mỗi cạnh khi EN = 0
	41.6,           // macro_leak_nw
	NOT_MEASURED,   // a0_um2, a1_um2, a2_um2 : khác nhau theo phiên bản RTL, asic_cost() lấy từ RTL_VERSIONS
	NOT_MEASURED,
	NOT_MEASURED,
	6.4,            // e_mac_pj : OpenSTA sau layout 4x4, có dây thật (RTL v2, ECG); trước layout là 4.0
	0.044,          // e_ff_pin_pj : OpenSTA sau tổng hợp (RTL v1, ECG): 0.0442 ở 3x3, 0.0444 ở 4x4
	0.0423,         // e_ff_idle_pj : OpenSTA, mọi tín hiệu đứng yên; 0.0419 (6x8, 7x7) tới 0.0431 (3x3)
	0.092,          // e_ck_pj : flip-flop 0.045 + cây xung nhịp 0.047, sau layout 4x4; mảng khác dùng chung số này
	152.0,          // logic_leak_nw : 4x4; 3x3 là 120
};

// Hệ số ASIC của phiên bản RTL đang chọn
static AsicCost asic_cost(void){
	AsicCost a = ASIC_COST;
	a.a0_um2 = rtl->asic_a0;
	a.a1_um2 = rtl->asic_a1;
	a.a2_um2 = rtl->asic_a2;
	return a;
}

static const FpgaBuild* find_build(uint8_t r, uint8_t c){
	for(int i = 0; i < NCOL(rtl->builds); i++){
		if(rtl->builds[i].r == r && rtl->builds[i].c == c) return &rtl->builds[i];
	}
	return NULL;
}

// Số flip-flop: số đếm nếu mảng đã tổng hợp, không thì theo công thức
static double asic_ff(uint8_t r, uint8_t c){
	for(int i = 0; i < NCOL(rtl->asic_ff); i++){
		if(rtl->asic_ff[i].r == r && rtl->asic_ff[i].c == c) return rtl->asic_ff[i].n_ff;
	}
	return rtl->ff_a0 + rtl->ff_a1 * r * c + rtl->ff_a2 * (r + c);
}

// ================================================================ cột bảng

// topic / độ rộng / căn lề/ key CSV
// Bốn cột cuối là SRAM: IFMAP%, WGT%, FIFO% = sức chứa đã dùng; rd% = thời gian cổng đọc bận
static const TblCol LAYER_COLS[] = {
	{"Layer", 6, AL_LEFT, "layer"},
	{"MAC", 9, AL_RIGHT, "macs"},
	{"Tiles", 5, AL_RIGHT, "tiles"},
	{"Cycles", 9, AL_RIGHT, "cycles"},
	{"ms", 7, AL_RIGHT, "ms"},
	{"PE util%", 8, AL_RIGHT, "pe_util_pct"},
	{"Load%", 5, AL_RIGHT, "load_pct"},
	{"IFMAP%", 6, AL_RIGHT, "ifmap_pct"},
	{"WGT%", 5, AL_RIGHT, "wgt_pct"},
	{"FIFO%", 5, AL_RIGHT, "fifo_pct"},
	{"IFMAP rd%", 9, AL_RIGHT, "ifmap_busy_pct"},
	{"WGT rd%", 7, AL_RIGHT, "wgt_busy_pct"},
};

// Bảng quét. Idle mJ: năng lượng lúc rảnh tới lần suy luận kế, xung nhịp vẫn chạy. Cột cuối: TEXT/MD ghi mảng này tốt nhất theo mục tiêu nào, CSV ghi PASS hoặc lý do trượt
static const TblCol DEC_COLS[] = {
	{"Array", 5, AL_LEFT, "geometry"},
	{"PEs", 3, AL_RIGHT, "pes"},
	{"MHz", 3, AL_RIGHT, "freq_mhz"},
	{"Lat ms", 7, AL_RIGHT, "latency_ms"},
	{"inf/s", 6, AL_RIGHT, "fps"},
	{"PE util%", 8, AL_RIGHT, "util_pct"},
	{"LE", 6, AL_RIGHT, "le"},
	{"Mul9", 4, AL_RIGHT, "DSP"},
	{"M9K", 3, AL_RIGHT, "m9k"},
	{"P (mW)", 6, AL_RIGHT, "power_mw"},
	{"E (uJ)", 8, AL_RIGHT, "energy_uj"},
	{"Idle mJ", 7, AL_RIGHT, "energy_idle_mj"},
	{"Best for", 14, AL_LEFT, "check"},
};

// Bảng quét khi --tech sky130. A = diện tích, E = năng lượng mỗi lần suy luận
static const TblCol DEC_COLS_ASIC[] = {
	{"Array", 5, AL_LEFT, "geometry"},
	{"PEs", 3, AL_RIGHT, "pes"},
	{"MHz", 3, AL_RIGHT, "freq_mhz"},
	{"Lat ms", 7, AL_RIGHT, "latency_ms"},
	{"inf/s", 6, AL_RIGHT, "fps"},
	{"PE util%", 8, AL_RIGHT, "util_pct"},
	{"Macro", 5, AL_RIGHT, "sram_macros"},
	{"A_sram mm2", 10, AL_RIGHT, "area_sram_mm2"},
	{"A mm2", 7, AL_RIGHT, "area_mm2"},
	{"E_sram uJ", 9, AL_RIGHT, "energy_sram_uj"},
	{"E_fifo uJ", 9, AL_RIGHT, "energy_fifo_uj"},
	{"E (uJ)", 7, AL_RIGHT, "energy_uj"},
	{"P (mW)", 7, AL_RIGHT, "power_mw"},
	{"Idle mJ", 7, AL_RIGHT, "energy_idle_mj"},
	{"Best for", 14, AL_LEFT, "check"},
};

static const TblCol DASH_COLS[] = {
	{"Metric", 17, AL_LEFT, "metric"},
	{"Value", 10, AL_RIGHT, "value"},
	{"Unit", 8, AL_LEFT, "unit"},
	{"Limit", 9, AL_LEFT, "limit"},
	{"Src", 3, AL_LEFT, "src"},
	{"How", 40, AL_LEFT, "formula"},
};

// ================================================================ yêu cầu của bài toán

// Mạng đang tính do run_perf.sh chọn (MODEL=ecg|ppg), truyền vào qua -DMODEL_KEY
#ifndef MODEL_KEY
#define MODEL_KEY "ecg"
#endif

// Ràng buộc latency: khoảng 10 % khoảng cách giữa hai lần suy luận, phần còn lại để chip ngủ.
//   ECG: một suy luận mỗi nhịp, nhịp nhanh nhất 220 lần/phút = 273 ms
//   PPG: một suy luận mỗi cửa sổ, cửa sổ trượt 2 s
// period_ms: khoảng cách điển hình giữa hai lần suy luận, dùng để tính năng lượng lúc rảnh. ECG: 75 nhịp/phút
// Nguồn và so sánh với bài báo: docs/model/perf_model.md mục 6.
typedef struct{
	const char* key;
	const char* unit;       // một lần suy luận ứng với gì
	double lat_max_ms;
	double period_ms;
	double e_target_uj;     // đích năng lượng ở 130 nm; chỉ đối chiếu, không loại ứng viên
} Workload;

static const Workload WORKLOADS[] = {
	{"ecg", "beat", 30.0, 800.0, 15.0},
	{"ppg", "window", 200.0, 2000.0, NOT_MEASURED},
};

// Mạng chưa có trong bảng thì dùng yêu cầu chặt hơn trong hai mạng trên
static const Workload WORKLOAD_OTHER = {MODEL_KEY, "inference", 30.0, 800.0, NOT_MEASURED};

static const Workload* find_workload(void){
	for(int i = 0; i < NCOL(WORKLOADS); i++){
		if(!strcmp(WORKLOADS[i].key, MODEL_KEY)) return &WORKLOADS[i];
	}
	return &WORKLOAD_OTHER;
}

// Ngân sách diện tích của cả SoC ở 130 nm. Phần CNN1D phải nhỏ hơn số này
#define SOC_AREA_MM2 5.0

#define NO_LIMIT INFINITY

typedef struct{
	double lat_max_ms; // latency tối đa mỗi lần suy luận
	double fps_min;	// throughput tối thiểu (inf/s)
	double pwr_max_mw; // Công suất tối đa (mW); mặc định NO_LIMIT
	double lut_max; // logic element tối đa
	double dsp_max; // bộ nhân 9-bit tối đa
	double bram_max; // block M9K tối đa
	double area_max_mm2; // diện tích tối đa (sky130)
	double fmax_mhz; // trần tần số tự đặt (--fmax); NOT_MEASURED: không giới hạn
}Limits;

typedef struct{
	uint8_t r,c;
	uint32_t clk_hz;
	TotalPPA x; // Kết quả eval_model; với sky130 thì công suất và năng lượng lấy từ y
	AsicPPA y;  // Kết quả eval_asic, chỉ dùng khi tech = TECH_SKY130
	IdleEnergy z;  // Năng lượng từ lúc suy luận xong tới lần suy luận kế
	bool pass;
	char why[48]; // VD: "fit,lat", rỗng nếu đạt
}Cand;

// OBJ_SMART (mặc định): điểm cân bằng giữa latency và diện tích, xem balance_score().
// OBJ_MINPE chỉ dựa vào số đã kiểm chứng: số PE là số đếm chính xác, latency khớp RTL.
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
	"max area-eff (GOPS/kLE)", "max throughput (inf/s)", "balance latency and area",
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

// Đổi số thành chữ theo fmt; ô chưa có số đo thành "not yet measured"
static const char* fmt_val(char* buf, size_t n, const char* fmt, double v){
	if(has_value(v)) snprintf(buf, n, fmt, v);
	else             snprintf(buf, n, "not yet measured");
	return buf;
}

// Như row_f, nhưng ô chưa có số đo thì in "not yet measured"
static void row_val(TblRow* row, int i, const char* fmt, double v){
	if(has_value(v)) row_f(row, i, fmt, v);
	else             row_s(row, i, "not yet measured");
}

static double pct(double part, double whole){
	return whole > 0.0 ? 100.0 * part / whole : 0.0;
}

// Nối thêm một từ vào list, cách từ trước bằng sep
static void add_word(char* list, size_t n, const char* sep, const char* word){
	if(list[0] != '\0') strncat(list, sep, n - strlen(list) - 1);
	strncat(list, word, n - strlen(list) - 1);
}

// Trần tần số của lần quét. DSE chỉ quét tần số, không đoán mạch có chạy kịp hay không: việc đó biết khi build,
// không kịp thì thêm pipeline. Riêng macro SRAM sky130 có trần cứng của thư viện, pipeline không vượt được.
static double clock_limit(const Limits* L, Tech tech){
	if(has_value(L->fmax_mhz)) return L->fmax_mhz;
	return tech == TECH_SKY130 ? ASIC_COST.macro_fmax_mhz : NOT_MEASURED;
}

// Đánh dấu ứng viên đạt/trượt và ghi lại các ràng buộc bị vi phạm. Công suất chưa đo thì không kiểm, không tính là trượt
static void check(Cand* k, const Limits* L, Tech tech){
	const TotalPPA* x = &k->x;
	size_t n = sizeof k->why;
	k->why[0] = '\0';

	if(!x->all_fit){
		add_word(k->why, n, ",", "fit");
	}
	if(x->latency_ms > L->lat_max_ms){
		add_word(k->why, n, ",", "lat");
	}
	if(x->latency_ms > 0.0 && 1000.0 / x->latency_ms < L->fps_min){
		add_word(k->why, n, ",", "fps");
	}
	if(has_value(x->avg_power_mw) && x->avg_power_mw > L->pwr_max_mw){
		add_word(k->why, n, ",", "pwr");
	}
	if(tech == TECH_FPGA && x->est_lut > L->lut_max){
		add_word(k->why, n, ",", "lut");
	}
	if(tech == TECH_FPGA && x->est_dsp > L->dsp_max){
		add_word(k->why, n, ",", "dsp");
	}
	if(tech == TECH_FPGA && x->est_bram_blocks > L->bram_max){
		add_word(k->why, n, ",", "bram");
	}
	if(tech == TECH_SKY130 && k->y.area_mm2 > L->area_max_mm2){
		add_word(k->why, n, ",", "area");
	}
	double f_max = clock_limit(L, tech);
	if(has_value(f_max) && k->clk_hz / 1e6 > f_max){
		add_word(k->why, n, ",", "fmax");
	}
	if(!x->ifmap_fit){
		add_word(k->why, n, ",", "ifmap");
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

// Diện tích theo công nghệ: LE (FPGA) hoặc mm2 (sky130)
static double area_of(const Cand* k, Tech tech){
	return tech == TECH_SKY130 ? k->y.area_mm2 : k->x.est_lut;
}

// Thước đo cho balance_score(): khoảng giá trị của mọi mảng chạy được mạng và vừa chip.
// Không tính các ràng buộc người dùng đặt (--lat-max, --lut-max...): chúng chỉ loại ứng viên, không làm thước co giãn.
// Nhờ vậy siết ràng buộc thì kết quả chỉ chuyển dần sang mảng kế, không nhảy qua lại.
// Thời gian đo bằng chu kỳ để quét nhiều tần số không làm đổi thước.
typedef struct{
	double cyc_min, cyc_max;
	double area_min, area_max;
}Range;

static Range fit_range(const Cand* c, int n, Tech tech){
	Range g = {INFINITY, 0.0, INFINITY, 0.0};
	for(int i = 0; i < n; i++){
		if(!c[i].x.all_fit) continue;
		if(tech == TECH_FPGA && c[i].x.est_lut > LE_USABLE) continue;
		g.cyc_min = fmin(g.cyc_min, (double)c[i].x.total_cycles);
		g.cyc_max = fmax(g.cyc_max, (double)c[i].x.total_cycles);
		g.area_min = fmin(g.area_min, area_of(&c[i], tech));
		g.area_max = fmax(g.area_max, area_of(&c[i], tech));
	}
	return g;
}

// v theo thang tỉ lệ, đơn vị là khoảng [lo, hi] của thước
static double log_pos(double v, double lo, double hi){
	return hi > lo ? log(v) / log(hi / lo) : 0.0;
}

// Điểm cân bằng: latency và diện tích nặng ngang nhau. Dùng thang tỉ lệ vì điều cần so là nhanh hơn mấy lần,
// tốn thêm mấy phần trăm. Công suất không tham gia: nó gần như đi theo diện tích và độ tin cậy còn thấp.
static double balance_score(const Cand* k, const Range* g, Tech tech){
	return log_pos(k->x.latency_ms, g->cyc_min, g->cyc_max) + log_pos(area_of(k, tech), g->area_min, g->area_max);
}

// Điểm của ứng viên kiến trúc theo mục tiêu: nhỏ hơn là tốt hơn (mục tiêu MAX trả về số âm)
static double score(const Cand* k, Objective o, const Range* g, Tech tech){
	const TotalPPA* x = &k->x;
	switch(o){
		case OBJ_MINPE:
			return (double)k->r * k->c;      // hòa số PE thì best() lấy latency nhỏ hơn
		case OBJ_LAT:
			return x->latency_ms;
		case OBJ_PWR:
			return x->avg_power_mw;
		case OBJ_SMART:
			return balance_score(k, g, tech);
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
	Range g = fit_range(c, n, tech);
	for(int i = 0; i < n; i++){
		if(!c[i].pass) continue;
		double s = score(&c[i], o, &g, tech);
		if(!has_value(s)) continue;      // chưa đo thì không xếp hạng
		bool better = (bi < 0) || (s < bs - 1e-12) || (s <= bs + 1e-12 && c[i].x.latency_ms < c[bi].x.latency_ms);

		if(better){
			bi = i;
			bs = s;
		}
	}
	return bi;
}

// Một dòng của bảng metric. Giá trị chưa có số thì in "not yet measured"; limit là "" nếu không có ràng buộc
static void dash_row(Tbl* t, const char* metric, const char* fmt, double value, const char* unit, const char* limit, const char* src, const char* how){
	char v[32];
	TblRow row;
	tbl_row_clear(&row);
	row_s(&row, 0, metric);
	row_s(&row, 1, fmt_val(v, sizeof v, fmt, value));
	row_s(&row, 2, unit);
	row_s(&row, 3, limit);
	row_s(&row, 4, src);
	row_s(&row, 5, how);
	tbl_row(t, &row);
}

// Chữ của cột Limit; rỗng nếu không đặt ràng buộc
static const char* limit_text(char* buf, size_t n, const char* fmt, double limit){
	buf[0] = '\0';
	if(isfinite(limit) && limit > 0.0) snprintf(buf, n, fmt, limit);
	return buf;
}

// Các dòng diện tích, công suất của FPGA
static void dash_fpga(Tbl* t, const Cand* w, const Limits* lim){
	const TotalPPA* x = &w->x;
	char l[16], how[48];

	snprintf(how, sizeof how, "base + PEs + read width; %.1f %% of 10M50", 100.0 * x->est_lut / DEVICE_LE);
	dash_row(t, "Logic elements", "%.0f", x->est_lut, "LE", limit_text(l, sizeof l, "<= %g", lim->lut_max), "[Q]", how);
	dash_row(t, "DSP", "%.0f", x->est_dsp, "9-bit", limit_text(l, sizeof l, "<= %g", lim->dsp_max), "[Q]", "fixed; PE multipliers are built in LE");
	dash_row(t, "Block RAM", "%.0f", x->est_bram_blocks, "M9K", limit_text(l, sizeof l, "<= %g", lim->bram_max), "[Q]", "SRAM banks + feeder FIFOs + skew pipes");
	dash_row(t, "Power", "%.1f", x->avg_power_mw, "mW", limit_text(l, sizeof l, "<= %g", lim->pwr_max_mw), "[Q]", "static + I/O + dynamic*f/50MHz");
	dash_row(t, "Energy", "%.1f", x->energy_uj, "uJ/inf", "", "[Q]", "power * latency");
	dash_row(t, "Energy efficiency", "%.2f", gops_per_w(x), "GOPS/W", "", "[Q]", "2*MACs/energy");
	dash_row(t, "Area efficiency", "%.4f", gops_per_klut(x), "GOPS/kLE", "", "[Q]", "real perf / (LE/1000)");
}

// Năng lượng ASIC: tổng nếu đã đủ các phần, nếu chưa thì cận dưới (phần đã biết)
static double asic_energy(const AsicPPA* y, bool* is_total){
	*is_total = has_value(y->energy_uj);
	return *is_total ? y->energy_uj : y->e_known_uj;
}

// Các dòng diện tích, năng lượng của ASIC sky130
static void dash_asic(Tbl* t, const Cand* w, const Limits* lim){
	const AsicPPA* y = &w->y;
	char l[16], how[48];

	snprintf(how, sizeof how, "%u x 4 KB 1-port + %u x 1 KB 2-port (FIFO)", y->n_macro - y->n_fifo_macro, y->n_fifo_macro);
	dash_row(t, "SRAM macros", "%.0f", y->n_macro, "", "", "[Y]", how);
	snprintf(how, sizeof how, "SRAM %.3f + logic %.3f, before layout", y->area_macro_mm2, y->area_logic_mm2);
	dash_row(t, "Area", "%.3f", y->area_mm2, "mm2", limit_text(l, sizeof l, "<= %g", lim->area_max_mm2), "[Y]", how);
	dash_row(t, "Area efficiency", "%.4f", area_eff(w, TECH_SKY130), "GOPS/mm2", "", "[Y]", "real perf / area");

	double e_access = y->e_sram_uj + y->e_fifo_uj;
	snprintf(how, sizeof how, "access %.1f + idle %.1f + leakage %.1f", e_access, y->e_idle_uj, y->e_sram_leak_uj);
	dash_row(t, "Energy SRAM+FIFO", "%.1f", e_access + y->e_idle_uj + y->e_sram_leak_uj, "uJ/inf", "", "[Y]", how);
	double e_clock = has_value(y->e_ck_uj) ? y->e_ck_uj : y->e_ff_pin_uj;
	snprintf(how, sizeof how, "flip-flops %.1f + gates %.1f + leakage %.1f", e_clock, y->e_mac_uj, y->e_logic_leak_uj);
	dash_row(t, "Energy logic", "%.1f", e_clock + y->e_mac_uj + y->e_logic_leak_uj, "uJ/inf", "", "[Y]", how);

	bool is_total;
	double e = asic_energy(y, &is_total);
	double p_mw = e / w->x.latency_ms;
	const char* how_e = is_total ? "sum of the energy rows" : "lower bound: no clock tree";
	dash_row(t, "Energy", is_total ? "%.1f" : ">= %.1f", e, "uJ/inf", limit_text(l, sizeof l, "aim %g", find_workload()->e_target_uj), "[Y]", how_e);
	dash_row(t, "Power", is_total ? "%.1f" : ">= %.1f", p_mw, "mW", limit_text(l, sizeof l, "<= %g", lim->pwr_max_mw), "[Y]", "energy / latency, while running");
}

// Các dòng về lúc rảnh, chung cho hai công nghệ. Công suất trung bình = (lúc chạy + lúc rảnh) / chu kỳ suy luận
static void dash_idle(Tbl* t, const Cand* w, double period_ms, Tech tech){
	bool is_total = true;
	double e_run = (tech == TECH_FPGA) ? w->x.energy_uj : asic_energy(&w->y, &is_total);
	const char* src = (tech == TECH_FPGA) ? "[Q]" : "[Y]";
	const char* fmt_mw = is_total ? "%.2f" : ">= %.2f";
	const char* rest = (tech == TECH_FPGA) ? "clock stopped: static + I/O" : "clock stopped: leakage only";
	double cycle_ms = w->x.latency_ms + w->z.idle_ms;   // bằng period_ms, trừ khi suy luận không kịp
	char how[48];

	snprintf(how, sizeof how, "idle %.1f %% of %g ms per %s", pct(w->z.idle_ms, period_ms), period_ms, find_workload()->unit);
	dash_row(t, "Idle time", "%.1f", w->z.idle_ms, "ms", "", "[S]", how);
	dash_row(t, "Idle energy", is_total ? "%.1f" : ">= %.1f", w->z.e_clk_on_uj, "uJ", "", src, "clock keeps running, as the RTL does now");
	dash_row(t, "", "%.1f", w->z.e_clk_off_uj, "uJ", "", src, rest);
	dash_row(t, "Average power", fmt_mw, (e_run + w->z.e_clk_on_uj) / cycle_ms, "mW", "", src, "(run + idle) / period, clock running");
	dash_row(t, "", fmt_mw, (e_run + w->z.e_clk_off_uj) / cycle_ms, "mW", "", src, "same, clock stopped while idle");
}

static double load_share(const TotalPPA* x){
	return x->total_cycles ? 100.0 * (double)x->load_cycles / (double)x->total_cycles : 0.0;
}

// [2] Bảng metric cho cấu hình được chọn
static void print_dashboard(const Cand* w, const Limits* lim, double period_ms, Tech tech, TblFormat fmt){
	const TotalPPA* x = &w->x;
	char l[16];

	tbl_subtitle(stdout, fmt, 0, "[2] METRIC DASHBOARD - %ux%u @ %.0f MHz (%u PEs, INT8)", w->r, w->c, w->clk_hz / 1e6, (unsigned)w->r * w->c);
	Tbl t = tbl_make(DASH_COLS, NCOL(DASH_COLS), fmt, stdout);
	tbl_header(&t);
	dash_row(&t, "Latency", "%.3f", x->latency_ms, "ms/inf", limit_text(l, sizeof l, "<= %g", lim->lat_max_ms), "[V]", "cycles / f");
	dash_row(&t, "Throughput", "%.1f", 1000.0 / x->latency_ms, "inf/s", limit_text(l, sizeof l, ">= %g", lim->fps_min), "[D]", "1000 / latency");
	dash_row(&t, "Peak compute", "%.3f", x->peak_gops, "GOPS", "", "[S]", "2*PEs*f");
	dash_row(&t, "Real perf", "%.4f", x->eff_gops, "GOPS", "", "[D]", "2*MACs / latency");
	dash_row(&t, "PE utilization", "%.2f", x->pe_util_pct, "%", "", "[D]", "MACs / (PEs*cycles)");
	dash_row(&t, "Load share", "%.1f", load_share(x), "%", "", "[D]", "cycles the PEs wait for SRAM data");
	dash_row(&t, "SRAM traffic", "%.1f", (double)(x->sram_rd_bytes + x->sram_wr_bytes) / 1024.0, "KB/inf", "", "[V]", "reads + writes at full port width");
	if(tech == TECH_FPGA) dash_fpga(&t, w, lim);
	else                  dash_asic(&t, w, lim);
	dash_idle(&t, w, period_ms, tech);
	tbl_end(&t);
	printf("  [V] exact vs RTL simulation  [D] computed from [V]  [S] by definition  %s\n",
	       tech == TECH_FPGA ? "[Q] fitted to Quartus builds" : "[Y] Yosys + sky130 library, no layout");
}

// Một dòng của bảng quét cho ứng viên k. Ô cuối mặc định là kết quả kiểm ràng buộc (cho CSV)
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
	row_val(row, 11, "%.1f", k->z.e_clk_on_uj / 1e3);
	if(k->pass) row_s (row, 12, "PASS");
	else        row_sf(row, 12, "fail: %s", k->why);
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
	row_val(row, 13, "%.2f", k->z.e_clk_on_uj / 1e3);
	if(k->pass) row_s (row, 14, "PASS");
	else        row_sf(row, 14, "fail: %s", k->why);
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

// Dòng "Limits" của phần [1]: chỉ in ràng buộc đang dùng
static void print_limits(const Limits* lim, Tech tech){
	printf("  Limits   : latency <= %g ms/%s", lim->lat_max_ms, find_workload()->unit);
	if(lim->fps_min > 0.0) printf(", inf/s >= %g", lim->fps_min);
	if(isfinite(lim->pwr_max_mw)) printf(", power <= %g mW", lim->pwr_max_mw);
	if(tech == TECH_FPGA) printf(", LE <= %g, mul9 <= %g, M9K <= %g", lim->lut_max, lim->dsp_max, lim->bram_max);
	else                  printf(", area <= %g mm2", lim->area_max_mm2);

	double f_max = clock_limit(lim, tech);
	if(has_value(f_max)) printf(", f <= %g MHz", f_max);
	printf("\n");
}

// Lý do trượt: nhãn trong Cand.why và chữ in ra
static const struct{
	const char* tag;
	const char* text;
} FAIL_TEXT[] = {
	{"fit", "a layer does not fit"},
	{"lat", "latency"},
	{"fps", "inf/s"},
	{"pwr", "power"},
	{"lut", "LE"},
	{"dsp", "mul9"},
	{"bram", "M9K"},
	{"area", "area"},
	{"ifmap", "IFMAP bank"},
	{"fmax", "clock"},
};

// Dòng "Pass": số mảng đạt, và mỗi lý do loại bao nhiêu mảng (một mảng có thể trượt nhiều lý do)
static void print_pass_count(const Cand* cands, int nc){
	int n_pass = 0;
	for(int q = 0; q < nc; q++) if(cands[q].pass) n_pass++;
	printf("  Pass     : %d of %d", n_pass, nc);

	const char* sep = "; rejected by ";
	for(int i = 0; i < NCOL(FAIL_TEXT); i++){
		int n = 0;
		for(int q = 0; q < nc; q++) if(strstr(cands[q].why, FAIL_TEXT[i].tag)) n++;
		if(n == 0) continue;
		printf("%s%s (%d)", sep, FAIL_TEXT[i].text, n);
		sep = ", ";
	}
	printf("\n");

	for(int q = 0; q < nc; q++){
		if(cands[q].x.ifmap_fit) continue;
		printf("  IFMAP overflow: the network needs %u B in one IFMAP bank, bank holds %u B (raise --ifmap-depth)\n",
		       cands[q].x.ifmap_peak_bytes, cands[q].x.ifmap_bank_bytes);
		break;
	}
}

// true nếu có mảng khác, cùng tần số, không thua ở latency lẫn diện tích và hơn ở ít nhất một thứ
static bool is_beaten(const Cand* cands, int nc, const Cand* k, Tech tech){
	for(int q = 0; q < nc; q++){
		const Cand* o = &cands[q];
		if(!o->pass || o->clk_hz != k->clk_hz) continue;
		double lat_gain = k->x.latency_ms - o->x.latency_ms;
		double area_gain = area_of(k, tech) - area_of(o, tech);
		if(lat_gain >= 0.0 && area_gain >= 0.0 && lat_gain + area_gain > 0.0) return true;
	}
	return false;
}

// Lý do không có WINNER: không mảng nào đạt, hoặc mục tiêu cần số chưa đo
static const char* no_winner(const Cand* cands, int nc){
	for(int q = 0; q < nc; q++){
		if(cands[q].pass) return "cannot rank, this objective needs a value that is still not yet measured";
	}
	return "no configuration meets the limits";
}

// [1] Quét mảng x tần số theo ràng buộc, chọn cấu hình theo từng mục tiêu, in WINNER
static void print_decision(const Cand* cands, int nc, const Limits* lim, Objective obj, int win, Tech tech, TblFormat fmt){
	tbl_subtitle(stdout, fmt, 0, "[1] HARDWARE DECISION - %s network, RTL %s, %s, arrays 1x1..%dx%d", MODEL_KEY, rtl->key,
	             tech == TECH_FPGA ? "MAX 10 FPGA" : "sky130 ASIC", R_MAX, C_MAX);
	print_limits(lim, tech);
	print_pass_count(cands, nc);

	int best_of[N_OBJ];
	for(int o = 0; o < N_OBJ; o++) best_of[o] = best(cands, nc, (Objective)o, tech);

	// Chỉ in mảng đáng xem: không bị mảng nào hơn cả latency lẫn diện tích, hoặc tốt nhất theo một mục tiêu.
	// Xếp từ chậm, nhỏ đến nhanh, lớn.
	int show[N_CAND];
	int n_show = 0;
	for(int q = 0; q < nc; q++){
		if(!cands[q].pass) continue;
		bool is_best = false;
		for(int o = 0; o < N_OBJ; o++) if(best_of[o] == q) is_best = true;
		if(!is_best && is_beaten(cands, nc, &cands[q], tech)) continue;

		int at = n_show++;
		while(at > 0 && cands[show[at - 1]].x.latency_ms < cands[q].x.latency_ms){
			show[at] = show[at - 1];
			at--;
		}
		show[at] = q;
	}
	if(n_show == 0){
		printf("  >> WINNER: none, %s\n", no_winner(cands, nc));
		return;
	}
	printf("  Shown    : %d arrays, the best latency-area trade-offs and the best of each objective (all: --format csv)\n", n_show);

	Tbl dt = dec_table(tech, fmt);
	tbl_header(&dt);
	for(int i = 0; i < n_show; i++){
		int q = show[i];
		char note[TBL_CELL_LEN] = "";
		for(int o = 0; o < N_OBJ; o++) if(best_of[o] == q) add_word(note, sizeof note, " ", OBJ_KEY[o]);
		if(q == win) add_word(note, sizeof note, " ", "<== chosen");

		TblRow row;
		dec_row_tech(&row, &cands[q], tech);
		row_s(&row, dt.n - 1, note);
		tbl_row(&dt, &row);
	}
	tbl_end(&dt);

	if(win < 0){
		printf("  >> WINNER: none, %s\n", no_winner(cands, nc));
		return;
	}
	const Cand* w = &cands[win];
	printf("  >> WINNER: %ux%u @ %.0f MHz by \"%s\" - %s\n", w->r, w->c, w->clk_hz / 1e6, OBJ_KEY[obj], obj_name(obj, tech));
	if(obj == OBJ_SMART){
		Range g = fit_range(cands, nc, tech);
		double area = area_of(w, tech);
		double cyc = (double)w->x.total_cycles;
		printf("     of all arrays that run this network, the smallest is %.2fx smaller, the slowest %.1fx slower, the fastest %.1fx faster\n",
		       area / g.area_min, g.cyc_max / cyc, cyc / g.cyc_min);
	}
}

// Một dòng của bảng layer; dòng "total" dùng cùng hàm với số của cả mạng
static void layer_row(Tbl* t, const LayerMetrics* m, const HwParams* hw){
	uint32_t ifmap = m->ifmap_in_bytes > m->ifmap_out_bytes ? m->ifmap_in_bytes : m->ifmap_out_bytes;
	TblRow row;
	tbl_row_clear(&row);
	row_s(&row, 0, m->name);
	row_u(&row, 1, m->macs);
	row_u(&row, 2, m->tiles);
	row_u(&row, 3, m->cycles);
	row_f(&row, 4, "%.3f", m->latency_ms);
	row_f(&row, 5, "%.1f", m->pe_util_pct);
	row_f(&row, 6, "%.1f", pct((double)m->load_cycles, (double)m->cycles));
	row_f(&row, 7, "%.1f", pct(ifmap, hw->ifmap_depth));
	row_f(&row, 8, "%.1f", pct(m->wgt_bytes, hw->wgt_depth));
	row_f(&row, 9, "%.1f", pct(m->fifo_words, m->fifo_depth));
	row_f(&row, 10, "%.1f", pct((double)m->ifmap_rd, (double)m->cycles));
	row_f(&row, 11, "%.1f", pct((double)m->wgt_rd, (double)m->cycles));
	tbl_row(t, &row);
}

// [3] Chi tiết từng layer của cấu hình được chọn: chu kỳ và mức dùng SRAM
static void print_layers(const Cand* w, const HwParams* hw_base, const CostTable* cost, TblFormat fmt){
	HwParams hw = *hw_base;
	hw.pe_rows = w->r;
	hw.pe_cols = w->c;
	hw.clk_hz = w->clk_hz;
	LayerMetrics per[MODEL_NUM_LAYERS];
	TotalPPA x = eval_model(MODEL_LAYERS, MODEL_NUM_LAYERS, &hw, cost, per);

	// Dòng tổng: cộng số đếm, lấy mức chứa cao nhất
	LayerMetrics all = {};
	all.name = "total";
	all.macs = x.total_macs;
	all.cycles = x.total_cycles;
	all.load_cycles = x.load_cycles;
	all.latency_ms = x.latency_ms;
	all.pe_util_pct = x.pe_util_pct;
	all.ifmap_in_bytes = x.ifmap_peak_bytes;
	all.fifo_depth = per[0].fifo_depth;

	tbl_subtitle(stdout, fmt, 0, "[3] PER-LAYER DETAIL - %ux%u @ %.0f MHz", w->r, w->c, w->clk_hz / 1e6);
	Tbl t = tbl_make(LAYER_COLS, NCOL(LAYER_COLS), fmt, stdout);
	tbl_header(&t);
	for(int i = 0; i < MODEL_NUM_LAYERS; i++){
		const LayerMetrics* m = &per[i];
		layer_row(&t, m, &hw);
		all.tiles += m->tiles;
		all.ifmap_rd += m->ifmap_rd;
		all.wgt_rd += m->wgt_rd;
		if(m->wgt_bytes > all.wgt_bytes) all.wgt_bytes = m->wgt_bytes;
		if(m->fifo_words > all.fifo_words) all.fifo_words = m->fifo_words;
	}
	tbl_rule(&t, '-');
	layer_row(&t, &all, &hw);
	tbl_end(&t);
	printf("  IFMAP%%, WGT%%, FIFO%%: part of one bank in use (%u B, %u B, %u words); rd%%: cycles the read port is active\n",
	       hw.ifmap_depth, hw.wgt_depth, all.fifo_depth);
}

// Các mảng đã đo trên RTL hoặc board: mô hình chu kỳ khớp 0 chu kỳ
static const struct{
	const char* rtl_key;
	uint8_t r, c;
	const char* scope;   // phạm vi đã đo
} MEASURED[] = {
	{"v2", 3, 3, "RTL simulation, 6 layers"},
	{"v2", 4, 4, "RTL simulation, 6 layers"},
	{"v2", 6, 5, "RTL simulation, 6 layers"},
	{"v2", 6, 8, "RTL simulation, 6 layers"},
	{"v2", 7, 7, "RTL simulation, 6 layers"},
	{"v2", 8, 8, "RTL simulation, 6 layers"},
	{"v1", 3, 2, "RTL simulation, 6 layers"},
	{"v1", 3, 3, "RTL simulation, 6 layers"},
	{"v1", 4, 1, "RTL simulation, 6 layers"},
	{"v1", 4, 4, "RTL simulation, 6 layers"},
	{"v1", 6, 5, "RTL simulation, 6 layers"},
	{"v1", 6, 8, "RTL simulation, 6 layers"},
	{"v1", 7, 7, "RTL simulation, 6 layers"},
	{"v1", 8, 8, "RTL simulation, 6 layers"},
	{"v0", 3, 3, "board total of the 6 layers"},
	{"v0", 4, 4, "RTL simulation, 6 layers"},
	{"v0", 6, 5, "RTL simulation, 6 layers"},
	{"v0", 6, 8, "board total of the 6 layers"},
	{"v0", 7, 7, "board and RTL simulation, 6 layers"},
	{"v0", 8, 4, "RTL simulation, 6 layers"},
};

// Phạm vi đã đo của mảng, NULL nếu chưa đo
static const char* measured_scope(uint8_t r, uint8_t c){
	for(int i = 0; i < NCOL(MEASURED); i++){
		if(!strcmp(MEASURED[i].rtl_key, rtl->key) && MEASURED[i].r == r && MEASURED[i].c == c) return MEASURED[i].scope;
	}
	return NULL;
}

// Mức tin cậy của phần diện tích, công suất FPGA. Công thức và cách kiểm: perf_model.md mục 5
static void summary_fpga(const Cand* w, const CostTable* cost){
	const FpgaBuild* b = find_build(w->r, w->c);
	char p_act[32], p_vless[32];
	HwParams hw = {};
	hw.pe_rows = w->r;
	hw.pe_cols = w->c;
	uint32_t bytes = read_bytes(&hw, &cost->timing);

	printf("    LE, M9K  : fitted on %s; LE within %s %%, M9K exact\n", rtl->built, rtl->le_err);
	printf("    power    : Quartus vectorless, Low confidence; dynamic part within %s %% of the same builds\n", rtl->p_err);
	if(has_value(cost->p_idle_base_mw))
		printf("    idle     : Quartus, gate-level simulation of the idle chip; dynamic part within 4.2 %% of the same builds\n");
	if(b != NULL)
		printf("               this array was built: %.0f LE, P_dyn %s from RTL activity, %s vectorless\n",
		       b->le, fmt_val(p_act, sizeof p_act, "%.2f mW", b->p_act_mw), fmt_val(p_vless, sizeof p_vless, "%.2f mW", b->p_vless_mw));
	else if(bytes > 8)
		printf("    WARNING  : no build reads %u byte/cycle; LE, M9K and power of this array are extrapolated\n", bytes);
}

// Mức tin cậy của phần sky130
static void summary_asic(const Cand* w){
	printf("    area     : after synthesis at 50 MHz, no clock tree or layout; logic %s\n", rtl->asic_check);
	printf("    energy   : SRAM macro .lib values; every macro access counted\n");
	printf("    logic    : clock tree and wires measured on the 4x4 layout only; other arrays reuse those values\n"
	       "    idle     : OpenSTA with every signal still, within 2 %% on 6 arrays, plus the clock tree\n");
	if((uint32_t)w->r * w->c > 49)
		printf("    WARNING  : more than 49 PEs, logic area is extrapolated\n");
}

// Nối tên một ô chưa đo vào danh sách; ô đã có số thì bỏ qua
static void add_pending(char* list, size_t n, const char* name, double value){
	if(!has_value(value)) add_word(list, n, "; ", name);
}

// Dòng "not yet measured": các số còn thiếu
static void print_pending(const CostTable* cost, Tech tech){
	char list[256] = "";
	if(tech == TECH_SKY130){
		add_pending(list, sizeof list, "energy per MAC", ASIC_COST.e_mac_pj);
		add_pending(list, sizeof list, "clock tree energy", ASIC_COST.e_ck_pj);
		add_pending(list, sizeof list, "logic leakage", ASIC_COST.logic_leak_nw);
	}else{
		for(int i = 0; i < NCOL(rtl->builds); i++){
			char name[40];
			snprintf(name, sizeof name, "%ux%u", rtl->builds[i].r, rtl->builds[i].c);
			if(!has_value(rtl->builds[i].p_act_mw)) add_word(list, sizeof list, " ", name);
		}
		if(list[0] != '\0') add_word(list, sizeof list, " ", "power from RTL activity");
		add_pending(list, sizeof list, "UART + command power", cost->p_host_if_mw);
		add_pending(list, sizeof list, "board power", cost->p_board_scale);
	}
	if(list[0] != '\0') printf("  not yet measured    : %s\n", list);
}

// [4] Kết luận, mức tin cậy và lệnh chạy lại
static void print_summary(const Cand* cands, Objective obj, int win, const CostTable* cost,
                          int argc, char** argv, Tech tech, TblFormat fmt){
	tbl_subtitle(stdout, fmt, 0, "[4] SUMMARY");
	if(win >= 0){
		const Cand* w = &cands[win];
		printf("  Result     : %ux%u meets every limit", w->r, w->c);
		double aim = find_workload()->e_target_uj;
		if(tech == TECH_SKY130 && has_value(aim)){
			bool is_total;
			double e = asic_energy(&w->y, &is_total);
			if(e > aim)        printf("; energy misses the %g uJ aim, %s%.1fx over", aim, is_total ? "" : "at least ", e / aim);
			else if(is_total)  printf(" and the %g uJ energy aim", aim);
		}
		printf("\n");

		double load = load_share(&w->x);
		printf("  Bottleneck : %s, the PEs wait for SRAM data %.1f %% of cycles\n", load > 50.0 ? "SRAM loading" : "compute", load);

		// So với tổng của một chu kỳ suy luận: lúc rảnh chiếm bao nhiêu, dừng xung nhịp thì bớt bao nhiêu
		bool is_total;
		double e_run = (tech == TECH_FPGA) ? w->x.energy_uj : asic_energy(&w->y, &is_total);
		double e_all = e_run + w->z.e_clk_on_uj;
		if(has_value(e_all))
			printf("  Idle       : %.1f %% of all energy per %s; stopping the clock while idle saves %.1f %%\n",
			       pct(w->z.e_clk_on_uj, e_all), find_workload()->unit, pct(w->z.e_clk_on_uj - w->z.e_clk_off_uj, e_all));
		printf("  Confidence\n");
		const char* scope = measured_scope(w->r, w->c);
		printf("    cycles   : exact vs RTL %s; %ux%u: %s\n", rtl->key, w->r, w->c,
		       scope != NULL ? scope : "not simulated itself, same formula as the simulated arrays");
		if(tech == TECH_FPGA) summary_fpga(w, cost);
		else                  summary_asic(w);
		if(obj == OBJ_PWR || obj == OBJ_EEFF)
			printf("    WARNING  : objective \"%s\" ranks on power, the least certain number here\n", OBJ_KEY[obj]);
		if(w->clk_hz != F_VERIFIED_HZ)
			printf("    WARNING  : %.0f MHz never ran on the board (only 50 MHz); timing is checked by the build, not here\n", w->clk_hz / 1e6);
	}

	print_pending(cost, tech);

	printf("  Reproduce  : ");
	if(strcmp(MODEL_KEY, "ecg")) printf("MODEL=%s ", MODEL_KEY);
	printf("bash scripts/run_perf.sh");
	for(int i = 1; i < argc; i++) printf(" %s", argv[i]);
	printf("\n");
}

static void usage(void){
	fprintf(stderr,
		"Usage: run_perf [options]          (network: MODEL=ecg|ppg in front of the command)\n"
		"  --format text|md|csv   output format (default text; csv = all candidates)\n"
		"  --tech   fpga|sky130   technology (default fpga = MAX 10); values without data print \"not yet measured\"\n"
		"  --rtl    v2|v1|v0      RTL version (default v2; v0 = 1 byte/cycle loading, the one on the board)\n"
		"  --freqs  F1,F2,...     clock list in MHz (default 50, the board-verified clock; max %d)\n"
		"  --lat-max MS           latency limit per inference (default %g for this network)\n"
		"  --period MS            time between two inferences, for the idle energy (default %g for this network)\n"
		"  --fps-min N            throughput floor (default none)\n"
		"  --pwr-max MW           power limit while running (default none)\n"
		"  --lut-max N            logic-element limit (default 44784 = 90 %% of 49,760 LE on 10M50)\n"
		"  --dsp-max N            9-bit multiplier limit (default 288)\n"
		"  --bram-max N           M9K block limit (default 182)\n"
		"  --area-max MM2         sky130 area limit (default %g, the budget of the whole SoC)\n"
		"  --ifmap-depth N        bytes per IFMAP ping-pong bank, 1..65535 (default 4096; changes M9K)\n"
		"  --fmax MHZ             clock ceiling for all arrays (default: none; timing is checked at build, not here)\n"
		"  --objective KEY        smart (default: balance latency and area) | minpe | lat | pwr | eeff | aeff | fps\n",
		MAX_FREQ, find_workload()->lat_max_ms, find_workload()->period_ms, SOC_AREA_MM2);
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
	Limits lim = {find_workload()->lat_max_ms, 0.0, NO_LIMIT, LE_USABLE, DEVICE_DSP, DEVICE_M9K, SOC_AREA_MM2, NOT_MEASURED};
	double period_ms = find_workload()->period_ms;
	Objective obj = OBJ_SMART;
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
		else if(!strcmp(a, "--rtl")){
			int k = 0;
			while(ok && k < NCOL(RTL_VERSIONS) && strcmp(v, RTL_VERSIONS[k].key)) k++;
			ok = ok && k < NCOL(RTL_VERSIONS);
			if(ok) rtl = &RTL_VERSIONS[k];
		}
		else if(!strcmp(a, "--freqs"))
			ok = ok && (n_freq = parse_freqs(v, freqs)) > 0;
		else if(!strcmp(a, "--lat-max"))
			ok = ok && parse_num(v, &lim.lat_max_ms);
		else if(!strcmp(a, "--period"))
			ok = ok && parse_num(v, &period_ms) && period_ms > 0.0;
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
		else if(!strcmp(a, "--area-max"))
			ok = ok && parse_num(v, &lim.area_max_mm2);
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

	const AsicCost asic = asic_cost();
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

				k.x = eval_model(MODEL_LAYERS, MODEL_NUM_LAYERS, &hw, &rtl->cost, NULL);
				if(tech == TECH_SKY130){
					k.y = eval_asic(MODEL_LAYERS, MODEL_NUM_LAYERS, &hw, &k.x, &rtl->cost.timing, &asic, asic_ff(k.r, k.c));
					k.x.avg_power_mw = k.y.avg_power_mw;   // ràng buộc và mục tiêu đọc công suất, năng lượng từ x
					k.x.energy_uj = k.y.energy_uj;
					k.z = idle_asic(&k.x, &k.y, &hw, &asic, asic_ff(k.r, k.c), period_ms);
				}else{
					k.z = idle_fpga(&k.x, &hw, &rtl->cost, period_ms);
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
		print_dashboard(&cands[win], &lim, period_ms, tech, fmt);   // [2]
		print_layers(&cands[win], &hw_base, &rtl->cost, fmt);   // [3]
	}
	print_summary(cands, obj, win, &rtl->cost, argc, argv, tech, fmt);   // [4]

	return 0;	
}