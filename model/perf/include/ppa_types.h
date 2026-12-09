/*
	Mô Phỏng DSE
	- Sai số khoảng: <5-10%
	- Quét kích thước mảng PR (3x3 -> 16x16 ...)
	- Vẽ đồ thị Pareto (GOPs, Area/Energy)
*/

#ifndef PPA_TYPES
#define PPA_TYPES
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <stdbool.h>

// Hệ số hiệu chuẩn (lấy từ RTL sim / Synthesis / Power Analyzer)
typedef struct{
	// Hiệu chuẩn chu kỳ
	uint32_t tile_overhead_cyc; // Độ trễ nạp + xả mỗi tile 
	uint32_t layer_setup_cyc; // Chu kỳ cấu hình mỗi layer (t_cfg)
	
	// Mô hình diện tích (FPGA: LUT, DSP, BRAM)
	double base_ctrl_lut; // LUT cố định: UART, CONTROLLER, AGU
	double lut_per_pe;	// LUT cho 1 pe
	double dsp_per_pe;	// DSP cho 1 pe (0 nếu nhân bằng LUT)
	double bram_kb_per_block; // Dung lượng 1 block BRAM

	// Mô hình công suất và năng lượng
	double p_static_mw; // Công suất tĩnh toàn mạch (mW)
	double e_mac_pj;	// Nặng lượng động / 1 phép MAC(pJ)
	double e_sram_rd_pj_per_b; // Năng lượng đọc 1 byte SRAM (pJ)
	double e_sram_wr_pj_per_b; // Năng lượng ghi 1 byte SRAM (pJ) 
} CostTable;

// Kết quả đánh giá 1 layer
typedef struct{
	const char* name;
	bool fits_hw;
	uint32_t rows_used;
	uint32_t tiles;
	uint64_t macs;
	uint64_t cycles;
	uint64_t sram_rd_bytes;
	uint64_t sram_wr_bytes;
	double latency_ms;
	double pe_util_pct;
} LayerMetrics;


// Đánh giá toàn mạng
typedef struct{
	bool all_fit;
	uint64_t total_macs;
	uint64_t total_cycles;
	uint64_t total_tiles;
	double latency_ms;
	double peak_gops;
	double eff_gops;
	double pe_util_pct;

	// Diện tích ước lượng
	double est_lut;
	double est_dsp;
	uint32_t est_bram_blocks;

	// Năng lượng và công suất ước lượng
	double energy_uj;	// Năng lượng / 1 inference (uJ)
	double avg_power_mw; // Công suất trung bình (mW)
} TotalPPA;

#endif