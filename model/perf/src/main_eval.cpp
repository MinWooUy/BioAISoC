#include <stdio.h>

#include "hw_contract.h"
#include "ppa_types.h"
#include "model_graph.h"

TotalPPA eval_model(const LayerConfig* layers, int n_layers, const HwParams* hw, const CostTable* cost, bool print_detail);

int main(void){
	CostTable cost = {
		12, 20, // tile_overhead_cyc, layer_setup_cyc
		1800.0, 120.0, 1.0, 10.0, // base_ctrl_lut, lut_per_pe, dsp_per_pe, bram_kb_per_block
		80.0, 1.5, 5.0, 6.0 // p_static_mw, e_mac_pj, e_sram_rd_pj_per_b, e_sram_wr_pj_per_b
	};

	HwParams hw_base = {
		4,8,
		50000000,
		4096,
		16384,
		1024,
		64,
		256
	};

	printf("CHI TIẾT TỪNG LAYER (PE %ux%u @ %.1F MHz)\n", hw_base.pe_rows, hw_base.pe_cols, hw_base.clk_hz/1e6);
	TotalPPA base = eval_model(MODEL_LAYERS, MODEL_NUM_LAYERS, &hw_base, &cost, 1);
	printf("--------------------------------------------------------------------------\n");
	printf("TOTAL: MACs = %llu | Cycles=%llu | Time=%.3f ms | Eff=%.3f GOPs (Peaks=%.3f) | Util=%.1f%%\n\n", base.total_macs, (unsigned long long)base.total_cycles, base.latency_ms, base.eff_gops, base.peak_gops, base.pe_util_pct);

	// DSE mảng PE
	uint8_t configs[][2] = {
		{1,8},
		{1,10},
		{2,8},
		{2,6},
		{3,3},
		{4,4},
		{8,4},
		{4,8},
		{6,4},
		{4,6},
		{6,6},
		{8,8},
		{10,2}
	};

	printf("DSE Sweep (ECG MODEL @ 50 MHz)\n");
	printf("%-8s %9s %9s %9s %7s %8s %6s %9s %8s\n", "Array", "Time(ms)", "Peak GOPs", "Eff GOPs", "Util (%)", "Estimate LUT", "BRAM", "Energy(uJ)", "Power (mW)");
	printf("------------------------------------------------------------------------------\n");
	
	for(int i = 0; i < 13; i++){
		HwParams hw = hw_base;

		hw.pe_rows = configs[i][0];
		hw.pe_cols = configs[i][1];
		TotalPPA r = eval_model(MODEL_LAYERS, MODEL_NUM_LAYERS, &hw, &cost, false);	
		printf("%ux%-6u %9.3f %9.3f %9.3f %7.1f%% %12.0f %6u %10.2f %10.1f\n", hw.pe_rows, hw.pe_cols, r.latency_ms, r.peak_gops, r.eff_gops, r.pe_util_pct, r.est_lut, r.est_bram_blocks, r.energy_uj, r.avg_power_mw);
	}	
}