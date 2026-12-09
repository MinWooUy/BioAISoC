#include <stdio.h>
#include <math.h>

#include "hw_contract.h"
#include "ppa_types.h"

static uint32_t ceil_div(uint32_t a, uint32_t b){
	return (a + b - 1) / b;
}

// kiểm tra layer có vừa với giới hạn phần cứng HwParams không
static bool check_layer_fit(const LayerConfig* L, const HwParams* hw){
	// Số kênh vượt quá số kênh tối đa
	if(L->cout > hw->cout_max){
		return false;
	}

	// Độ sâu tích lũy lớn hơn độ sâu FIFO nạp data (Giới hạn phần cứng) 
	if(L->k_len > hw->feeder_depth){
		return false;
	}

	// Số kênh đầu ra và độ sâu tích lũy > Độ sâu FIFO nạp Weight
	if((uint32_t)L->cout * L->k_len > hw->wgt_depth){
		return false;
	}

	// Nếu có ArgMax, Số hàng so sánh phải bằng số hàng PE
	if((L->flags & F_ROW_COMBINE) && hw->pe_rows < 3){
		return false;
	}

	return true;
}

// Đánh giá 1 layer
LayerMetrics eval_layer(const LayerConfig* L, const HwParams* hw, const CostTable* cost){
	LayerMetrics m = {}; // Khởi tạo cấu trúc Metrics
	m.name = L->name; // Metrics m: tên
	m.fits_hw = check_layer_fit(L, hw); // Kiểm tra có thỏa giới hạn HW không?

	// Số hàng PE thực dùng: pool cần cặp 2 hàng, FC dùng min(rows, out_len)
	uint32_t rows = L->pool ? (hw->pe_rows >= 2 ? 2 : 1) : hw->pe_rows;
	if(rows > L->out_len){
		rows = L->out_len;
	}
	m.rows_used = rows;

	// 1 tile = row x col
	uint32_t row_tiles = ceil_div(L->out_len, rows);
	uint32_t col_tiles = ceil_div(L->cout, hw->pe_cols);
	m.tiles = row_tiles * col_tiles; 

	// MACs & Cycles có hiệu chuẩn
	m.macs = (uint64_t)L->out_len * L->cout * L->k_len;
	m.cycles = (uint64_t)m.tiles * (L->k_len + cost->tile_overhead_cyc) + cost->layer_setup_cyc;

	// Ước lượng truy cập SRAM (bytes)
	uint64_t in_bytes = (uint64_t)L->out_len * L->cin;
	uint64_t wgt_bytes = (uint64_t)L->cout * L->k_len;
	uint64_t out_t = (L->flags & F_ROW_COMBINE) ? 1 : (L->pool ? L->out_len/2 : L->out_len);
	uint64_t out_bytes = L->gap ? (L->cout * 2) : (out_t * L->cout);

	m.sram_rd_bytes = in_bytes * col_tiles + wgt_bytes * row_tiles;
	m.sram_wr_bytes = out_bytes;	

	// Latency & PE Utilization
	uint32_t total_pes = (uint32_t)hw->pe_rows * hw->pe_cols;
	m.latency_ms = ((double)m.cycles / (double)hw->clk_hz) * 1e3;
	m.pe_util_pct = m.cycles ? (100.0 * (double)m.macs / ((double)m.cycles * total_pes)) : 0.0;
	return m;
}

// Đánh giá toàn mạng
TotalPPA eval_model(const LayerConfig* layers, int n_layers, const HwParams* hw, const CostTable* cost, bool print_detail){
	TotalPPA tot = {};
	tot.all_fit = true;
	uint64_t tot_rd = 0;
	uint64_t tot_wr = 0;

	if(print_detail){
		printf("\n%-8s %4s %10s %8s %10s %9s %7s\n", "Layer", "Fit", "MACs", "Tiles", "Cycles", "Time(ms)", "Utilization(%)");
		printf("------------------------------------------------------------------------------------\n");
	}

	for(int i = 0; i < n_layers; i++){
		LayerMetrics m = eval_layer(&layers[i], hw, cost);
		if(!m.fits_hw) tot.all_fit = false;
		tot.total_macs += m.macs;
		tot.total_cycles += m.cycles;
		tot.total_tiles += m.tiles;
		tot_rd += m.sram_rd_bytes;
		tot_wr += m.sram_wr_bytes;

		if(print_detail){
			printf("%-8s %4s %10llu %8u %10llu %9.3f %6.1f%%\n",m.name, m.fits_hw ? "OK" : "NO", (unsigned long long)m.macs, m.tiles, (unsigned long long)m.cycles, m.latency_ms, m.pe_util_pct);
		}
	}

	uint32_t pes = (uint32_t) hw->pe_rows * hw->pe_cols;
	double t_sec = (double)tot.total_cycles / (double)hw->clk_hz;

	tot.latency_ms = t_sec * 1e3;
	tot.peak_gops = (2.0 * pes * (double)hw->clk_hz/1e9);
	tot.eff_gops = (t_sec > 0.0) ? ((2.0 * (double)tot.total_macs)/(t_sec*1e9)) : 0.0;
	tot.pe_util_pct = tot.total_cycles ? (100.0 * (double)tot.total_macs / ((double)tot.total_cycles * pes)) : 0.0;

	// Diện tích
	tot.est_lut = cost->base_ctrl_lut + pes * cost->lut_per_pe;
	tot.est_dsp = pes * cost->dsp_per_pe;
	double total_sram_kb = (2.0 * hw->ifmap_depth + 2.0 * hw->wgt_depth + 4.0 * hw->bias_depth) * 8.0/ 1024.0;
	tot.est_bram_blocks = (uint32_t)ceil(total_sram_kb / cost->bram_kb_per_block);

	// Năng lượng (uJ) và Công suất (mW)
	double e_dyn_pj = (double)tot.total_macs * cost->e_mac_pj + (double)tot_rd * cost->e_sram_rd_pj_per_b + (double)tot_wr * cost->e_sram_wr_pj_per_b;
	double e_stat_uj = cost->p_static_mw * tot.latency_ms; //mW * ms = uJ
	tot.energy_uj = e_stat_uj + (e_dyn_pj * 1e-6); // pJ -> uJ
	tot.avg_power_mw = (tot.latency_ms > 0.0) ? (tot.energy_uj / tot.latency_ms) : 0.0;

	return tot;
}