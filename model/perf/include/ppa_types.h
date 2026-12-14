/*
	Kiểu dữ liệu cho mô hình PPA / DSE, dùng chung cho main_eval (run_perf) và run_timing.
	- CostTable: TimingProfile (hệ số các pha, timing_model.h) + hệ số diện tích / năng lượng.
	- LayerMetrics, TotalPPA: kết quả của eval_layer / eval_model (estimator.h).
	- Độ đúng thời gian (timing_model.h): conv0..conv3, fc1, fc2 lệch 0 chu kỳ so với RTL
	  ở mọi mảng đã đo; tổng 6 layer khớp board ở 3x3, 6x8, 7x7.
	- LE / bộ nhân 9-bit / công suất: hệ số CostTable fit từ báo cáo Quartus 18.1 (3x3, 6x5, 6x8, 7x7,
	  RTL v1 thêm 4x3, 4x4; trên 10M50DAF484C7G) của RTL đã sửa partial_sum_manager và scan_endpoint_mux.
	  Công suất là ước lượng vectorless (độ tin cậy Low).
	- Số M9K: tính theo cấu trúc bộ nhớ RTL, khớp bảng RAM của Quartus ở 3x3, 6x5, 6x8, 7x7 (RTL v1: 50, 77, 84, 85, thêm 4x3 và 4x4: 52; RTL v0: 50, 58, 62, 63).
	- AsicCost: hệ số sky130 [Y] (Yosys + thư viện sky130, sau tổng hợp, chưa layout).
	- Ô chưa có số đo mang giá trị NOT_MEASURED; khi in hiện "chua do".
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
#include <math.h>

#include "timing_model.h"

// Đánh dấu hệ số chưa đo. Dùng NAN để mọi phép tính có ô này cũng ra "chưa đo", không thể ra một số sai.
// Lưu ý: so sánh với NAN luôn sai, nên phải hỏi has_value() trước khi xếp hạng hoặc kiểm ràng buộc.
#define NOT_MEASURED NAN
static inline bool has_value(double v){
	return !isnan(v);
}

// Hệ số hiệu chuẩn (thời gian: RTL sim; diện tích / công suất: Quartus Fitter / Power Analyzer)
typedef struct{
	TimingProfile timing;

	// Diện tích FPGA (MAX 10 tính theo logic element, LE). Hai hệ số LE fit theo số PE
	double base_ctrl_lut;     // LE cố định: UART, controller, FC/post-process
	double lut_per_pe;        // LE tăng thêm cho mỗi PE (PE + logic tăng theo kích thước mảng)
	double lut_per_rd_byte;   // LE tăng thêm cho mỗi byte đọc mỗi chu kỳ (read_bytes); RTL v0 luôn 1 byte nên để 0
	double base_dsp;          // bộ nhân 9-bit cố định, nằm ngoài mảng PE
	double dsp_per_pe;        // bộ nhân 9-bit cho mỗi PE (0: bộ nhân PE viết bằng logic)
	// Số block BRAM (M9K) = 2 bank ifmap + 2 bank weight + bias + RAM nhỏ cố định
	//                      + (R + C) FIFO feeder + mạch trễ của feeder (skew_blocks, analytical_model.cpp)
	double bram_block_kbit;   // dung lượng dùng được của 1 block ở độ rộng 8 bit (M9K: 1024 x 8 = 8 kbit)
	double bram_misc_blocks;  // RAM nhỏ cố định ngoài các bank (preshift_mem, bản sao shift_mem cho FC)

	// Công suất: P = p_static + p_io + (p_dyn_base + p_dyn_per_pe * PEs) * f / f_ref
	// Năng lượng mỗi lần suy luận: E = P * latency
	double p_static_mw;       // công suất tĩnh của lõi (mW)
	double p_io_mw;           // công suất I/O (mW)
	double p_dyn_base_mw;     // công suất động phần cố định, tại f_ref (mW)
	double p_dyn_per_pe_mw;   // công suất động thêm cho mỗi PE, tại f_ref (mW)
	double p_dyn_per_rd_byte_mw; // công suất động thêm cho mỗi byte đọc mỗi chu kỳ, tại f_ref (mW)
	double f_ref_hz;          // tần số khi lấy các hệ số công suất động

	// Công suất động lúc rảnh mà xung nhịp vẫn chạy, tại f_ref (mW); cùng dạng với công suất động ở trên
	double p_idle_base_mw;
	double p_idle_per_pe_mw;
	double p_idle_per_rd_byte_mw;

	// Chưa tham gia công thức, chỉ để in trạng thái
	double p_host_if_mw;      // phần của p_dyn_base_mw thuộc UART + bộ lệnh, đo khi ngõ vào rảnh
	double p_board_scale;     // công suất đo trên board / công suất Quartus (USB power meter) [M]
} CostTable;

// Hệ số ASIC sky130 [Y]. Chu kỳ vẫn lấy từ TimingProfile vì không phụ thuộc công nghệ.
//   A = a0 + a1*R*C + a2*(R + C) + N_macro*A_macro
//   E = N_mac*e_mac + N_rd*e_rd + N_wr*e_wr + N_idle*e_idle + N_ck*e_ck + P_leak*t
typedef struct{
	// SRAM macro CF_SRAM_1024x32 (1 cổng, 32 bit, ghi riêng từng byte), .lib corner tt 25C 1.8V
	uint32_t macro_bytes;     // dung lượng 1 macro
	uint32_t macro_lanes;     // RTL v0: số lane FIFO feeder dùng chung 1 macro (mỗi lane 1 byte của từ 32 bit)
	double macro_area_um2;
	uint32_t fifo_macro_bytes;   // RTL v1, v2: FIFO vừa đọc vừa ghi trong một chu kỳ nên cần macro hai cổng (sky130_sram_1kbyte_1rw1r_32x256_8)
	double fifo_macro_area_um2;
	double macro_fmax_mhz;    // trần tần số do macro (min_period trong .lib)
	double e_rd_pj;           // một lần đọc (cả hai cạnh xung nhịp)
	double e_wr_pj;           // một lần ghi
	double e_idle_pj;         // một chu kỳ macro không đọc không ghi (EN = 0)
	double macro_leak_nw;

	// Phần logic
	double a0_um2;            // điều khiển, không đổi theo mảng
	double a1_um2;            // mỗi PE
	double a2_um2;            // mỗi lane feeder (R + C)
	double e_mac_pj;          // mọi mạch tổ hợp, chia đều cho số phép nhân cộng
	double e_ff_pin_pj;       // một flip-flop mỗi chu kỳ, chưa gồm cây xung nhịp; là cận dưới của e_ck_pj
	double e_ff_idle_pj;      // như trên nhưng lúc rảnh: xung nhịp chạy, dữ liệu đứng yên
	double e_ck_pj;           // đầy đủ mỗi flip-flop mỗi chu kỳ: flip-flop + cây xung nhịp
	double logic_leak_nw;     // rò của phần logic
} AsicCost;

// Kết quả đánh giá 1 layer
typedef struct{
	const char* name;
	bool fits_hw;
	uint32_t rows_used;
	uint32_t tiles;
	uint32_t n_shapes;
	uint64_t load_cycles;     // mảng PE chờ nạp dữ liệu (RTL v0: cả pha load)
	uint64_t back_cycles;     // mảng PE chờ xả, hậu xử lý, ghi (RTL v1)
	uint64_t macs;
	uint64_t cycles;
	uint64_t sram_rd_bytes;
	uint64_t sram_wr_bytes;
	uint32_t ifmap_in_bytes;  // Vùng đầu vào layer đọc trong bank IFMAP (gồm hàng đệm)
	uint32_t ifmap_out_bytes; // Vùng layer ghi vào bank IFMAP còn lại (gồm hàng đệm cho layer sau)
	uint32_t wgt_bytes;       // Trọng số của layer trong một bank WEIGHT
	uint32_t fifo_words;      // Số từ của FIFO feeder mà một cửa sổ chiếm
	uint32_t fifo_depth;      // Số từ của FIFO feeder
	uint64_t ifmap_rd;        // Số chu kỳ cổng đọc IFMAP bận (= số lần đọc)
	uint64_t wgt_rd;          // Số chu kỳ cổng đọc WEIGHT bận
	double latency_ms;
	double pe_util_pct;
} LayerMetrics;


// Đánh giá toàn mạng
typedef struct{
	bool all_fit;
	uint64_t total_macs;
	uint64_t total_cycles;
	uint64_t total_tiles;
	uint64_t load_cycles; // Tổng chu kỳ chờ nạp dữ liệu của cả mạng
	uint64_t back_cycles; // Tổng chu kỳ chờ khâu sau của cả mạng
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

// Kết quả ASIC của toàn mạng (eval_asic). Năng lượng tính cho 1 lần suy luận, đơn vị uJ.
typedef struct{
	uint32_t n_macro;     // mọi macro, gồm cả macro hai cổng của FIFO
	uint32_t n_fifo_macro; // số macro hai cổng
	uint64_t sram_rd;     // số lần đọc ifmap, weight, bias
	uint64_t sram_wr;     // số lần ghi ifmap
	uint64_t fifo_rd;     // số lần đọc macro FIFO feeder
	uint64_t fifo_wr;     // số lần ghi macro FIFO feeder

	double area_macro_mm2;
	double area_logic_mm2;
	double area_mm2;

	double e_sram_uj;     // đọc + ghi ifmap, weight, bias
	double e_fifo_uj;     // đọc + ghi FIFO feeder
	double e_idle_uj;     // macro chờ
	double e_sram_leak_uj;
	double e_ff_pin_uj;   // flip-flop, chưa gồm cây xung nhịp
	double e_mac_uj;
	double e_ck_uj;       // toàn bộ phần xung nhịp của logic (đã gồm e_ff_pin_uj)
	double e_logic_leak_uj;
	double e_known_uj;    // tổng các ô đã có số: cận dưới, KHÔNG phải năng lượng của chip
	double energy_uj;
	double avg_power_mw;
} AsicPPA;

// Năng lượng từ lúc suy luận xong tới lần suy luận kế (idle_fpga, idle_asic). Đơn vị uJ.
typedef struct{
	double idle_ms;
	double e_clk_on_uj;   // xung nhịp vẫn chạy: RTL hiện tại
	double e_clk_off_uj;  // xung nhịp dừng hẳn: chỉ còn phần tĩnh
} IdleEnergy;

#endif