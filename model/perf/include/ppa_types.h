/*
	Kiểu dữ liệu cho mô hình PPA / DSE, dùng chung cho main_eval (run_perf) và run_timing.
	- CostTable: TimingProfile (hệ số các pha, timing_model.h) + hệ số diện tích / năng lượng.
	- LayerMetrics, TotalPPA: kết quả của eval_layer / eval_model (estimator.h).
	- Độ đúng thời gian (PROFILE_RTL_V1): conv0..conv3, fc1, fc2 lệch 0 chu kỳ so với RTL
	  ở mọi mảng đã đo; tổng 6 layer khớp board ở 3x3, 6x8, 7x7.
	- LE / bộ nhân 9-bit / công suất: hệ số CostTable fit từ báo cáo Quartus 18.1 (3 bản build
	  3x3, 6x8, 7x7 trên 10M50DAF484C7G). Công suất là ước lượng vectorless (độ tin cậy Low).
	- Số M9K: tính theo cấu trúc bộ nhớ RTL, khớp bảng RAM của Quartus (7x7: 63, 3x3: 50 + 1).
	- Lưu lượng SRAM (sram_rd_bytes / sram_wr_bytes): khớp từng byte với bộ đếm rd_en / wr_en
	  trong mô phỏng RTL (conv0..conv3, fc1, fc2).
	- Chi tiết: docs/model/perf_model.md.
*/

#ifndef PPA_TYPES
#define PPA_TYPES

#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <stdbool.h>

#include "timing_model.h"

// Hệ số hiệu chuẩn (thời gian: RTL sim; diện tích / công suất: Quartus Fitter / Power Analyzer)
typedef struct{
	TimingProfile timing;

	// Diện tích FPGA (MAX 10 tính theo logic element, LE)
	double base_ctrl_lut;     // LE cố định: UART, controller, FC/post-process
	double lut_per_pe;        // LE tăng thêm cho mỗi PE (PE + logic tăng theo kích thước mảng)
	double base_dsp;          // bộ nhân 9-bit cố định, nằm ngoài mảng PE
	double dsp_per_pe;        // bộ nhân 9-bit cho mỗi PE (0: bộ nhân PE viết bằng logic)
	// Số block BRAM (M9K) = 2 bank ifmap + 2 bank weight + bias + RAM nhỏ cố định
	//                      + (R + C) FIFO feeder + thanh ghi trễ skew của lane ifmap
	double bram_block_kbit;   // dung lượng dùng được của 1 block ở độ rộng 8 bit (M9K: 1024 x 8 = 8 kbit)
	double bram_misc_blocks;  // RAM nhỏ cố định ngoài các bank (preshift, shift_mem)
	double bram_skew_per_row; // block cho trễ skew mỗi lane ifmap từ hàng thứ 3 (Quartus altshift_taps)

	// Công suất: P = p_static + p_io + (p_dyn_base + p_dyn_per_pe * PEs) * f / f_ref
	// Năng lượng mỗi lần suy luận: E = P * latency
	double p_static_mw;       // công suất tĩnh của lõi (mW)
	double p_io_mw;           // công suất I/O (mW)
	double p_dyn_base_mw;     // công suất động phần cố định, tại f_ref (mW)
	double p_dyn_per_pe_mw;   // công suất động thêm cho mỗi PE, tại f_ref (mW)
	double f_ref_hz;          // tần số khi lấy các hệ số công suất động
} CostTable;

// Kết quả đánh giá 1 layer
typedef struct{
	const char* name;
	bool fits_hw;
	uint32_t rows_used;
	uint32_t tiles;
	uint32_t n_shapes;
	uint64_t load_cycles;
	uint64_t macs;
	uint64_t cycles;
	uint64_t sram_rd_bytes;
	uint64_t sram_wr_bytes;
	uint32_t ifmap_in_bytes;  // Vùng đầu vào layer đọc trong bank IFMAP (gồm hàng đệm)
	uint32_t ifmap_out_bytes; // Vùng layer ghi vào bank IFMAP còn lại (gồm hàng đệm cho layer sau)
	double latency_ms;
	double pe_util_pct;
} LayerMetrics;


// Đánh giá toàn mạng
typedef struct{
	bool all_fit;
	uint64_t total_macs;
	uint64_t total_cycles;
	uint64_t total_tiles;
	uint64_t load_cycles; // Tổng chu kỳ pha load của cả mạng
	uint64_t sram_rd_bytes; // Tổng byte đọc SRAM
	uint64_t sram_wr_bytes; // Tổng byte ghi SRAM
	uint32_t ifmap_peak_bytes; // Vùng lớn nhất cần trong 1 bank IFMAP (mọi layer, đọc và ghi)
	uint32_t ifmap_bank_bytes; // Dung lượng 1 bank IFMAP (= hw->ifmap_depth)
	bool ifmap_fit;            // ifmap_peak_bytes <= ifmap_bank_bytes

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