#include <stdio.h>
#include <string.h>

#include "table_print.h"
#include "estimator.h"
#include "model_graph.h"

#define ROW_BASE 4
#define COL_BASE 8

#define NCOL(a) ((int)(sizeof(a) / sizeof((a)[0])))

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

static const TblCol SWEEP_COLS[] = {
	{"Array", 5, AL_LEFT, "array"},
	{"PE", 3, AL_RIGHT, "pes"},
	{"Fit", 3, AL_LEFT, "fit"},
	{"ms", 7, AL_RIGHT, "ms"},
	{"Peak GOPs", 9, AL_RIGHT, "peak_gops"},
	{"Eff GOPs", 8, AL_RIGHT, "eff_gops"},
	{"Util%", 6, AL_RIGHT, "util_pct"},
	{"LUT", 6, AL_RIGHT, "lut"},
	{"E (uJ)", 8, AL_RIGHT, "energy_uj"},
	{"P (mW)", 6, AL_RIGHT, "power_mw"},
};

int main(int argc, char** argv){
	TblFormat fmt = TBL_TEXT;
	for(int i = 1; i < argc; i++){
		if(!strcmp(argv[i], "--format") && i + 1 < argc){
			if(!tbl_parse_format(argv[++i], &fmt)){
				fprintf(stderr, "--format: text | md | csv\n");
				return 2;
			}
		}else{
			fprintf(stderr, "Option no valid: %s\n", argv[i]);
			return 2;
		}
	}

	CostTable cost = {
		PROFILE_RTL_V1,
		1800.0, 120.0, 1.0, 10.0, // base_ctrl_lut, lut_per_pe, dsp_per_pe, bram_kb_per_block
		80.0, 1.5, 5.0, 6.0 // p_static_mw, e_mac_pj, e_sram_rd_pj_per_b, e_sram_wr_pj_per_b
	};

	HwParams hw_base = {
		ROW_BASE, COL_BASE,
		50000000,
		4096,
		16384,
		1024,
		64,
		256
	};

	LayerMetrics per[MODEL_NUM_LAYERS];
	TotalPPA base = eval_model(MODEL_LAYERS, MODEL_NUM_LAYERS, &hw_base, &cost, per);

	if(fmt != TBL_CSV){
		Tbl lt = tbl_make(LAYER_COLS, NCOL(LAYER_COLS), fmt, stdout);
		tbl_subtitle(stdout, fmt, 0, "Detail per layer (PE %ux%u @ %.2f MHz)", hw_base.pe_rows, hw_base.pe_cols, hw_base.clk_hz/1e6);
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
		tbl_kv(stdout, fmt, 2, 11, "Total cycle", "%s", tbl_fmt_u64(buf, sizeof buf, base.total_cycles));
		tbl_kv(stdout, fmt, 2, 11, "Time", "%.3f ms", base.latency_ms);
	}

	// DSE mảng PE
	Tbl sw = tbl_make(SWEEP_COLS, NCOL(SWEEP_COLS), fmt, stdout);
	tbl_subtitle(stdout, fmt, 0, "DSE sweep (ECG @ %.0f MHz)", hw_base.clk_hz/1e6);
	tbl_header(&sw);

	for(int r = 1; r < 10; r++){
		for(int c = 1; c < 10; c++){
			HwParams hw = hw_base;
			hw.pe_rows = (uint8_t)r;
			hw.pe_cols = (uint8_t)c;
			TotalPPA x = eval_model(MODEL_LAYERS, MODEL_NUM_LAYERS, &hw, &cost, NULL);	

			TblRow row;
			tbl_row_clear(&row);
			row_sf(&row, 0, "%dx%d", r, c);
			row_u(&row, 1, (uint64_t)r * c);
			row_s(&row, 2, x.all_fit ? "OK" : "NO");
			row_f(&row, 3, "%.3f", x.latency_ms);
			row_f(&row, 4, "%.3f", x.peak_gops);
			row_f(&row, 5, "%.3f", x.eff_gops);
			row_f(&row, 6, "%.1f", x.pe_util_pct);
			row_f(&row, 7, "%.0f", x.est_lut);
			row_f(&row, 8, "%.2f", x.energy_uj);
			row_f(&row, 9, "%.1f", x.avg_power_mw);

			tbl_row(&sw, &row);
		}
	}

	tbl_end(&sw);
	return 0;	
}