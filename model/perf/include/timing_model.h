#ifndef TIMING_MODEL_H
#define TIMING_MODEL_H

#include <stdint.h>
#include <stdlib.h>
#include <stdbool.h>
#include "tile_planner.h"

// Hệ số thời gian của một phiên bản RTL. Ý nghĩa từng pha: docs/model/perf_model.md mục 3
typedef struct{
	uint32_t load_bpc;    // số byte loader đọc mỗi chu kỳ; 0: lấy theo cạnh lớn của mảng (read_bytes)
	bool aligned;         // true: mỗi lần đọc lấy một hàng SRAM thẳng hàng; false: đọc từ địa chỉ bất kỳ
	bool stream;          // true: các ô conv chạy gối nhau, nạp ô sau trong khi tính ô trước; FC vẫn chạy từng ô
	bool shared_shift;    // chỉ khi stream. true: bias nạp vào PE trong cùng lượt dịch xả kết quả ô cũ; false: bias cộng lúc xả

	// Một ô, từ lúc phát tới lúc ghi xong
	uint32_t load_lat;    // độ trễ loader và FIFO
	uint32_t launch;      // S_CORE_START (không có khi stream)
	uint32_t preload_c;   // preload = cu + preload_c (không có khi stream)
	uint32_t compute_c;   // compute = K + ru + cu + compute_c
	uint32_t drain_c;     // drain = cu + drain_c
	uint32_t post_c;      // post = R + post_c
	uint32_t write_c;     // write = n_out + write_c
	uint32_t handshake;   // commit + phát ô kế (không có khi stream)
	uint32_t layer_close; // mở và đóng layer conv

	// Khoảng cách giữa hai ô liên tiếp khi stream
	uint32_t feed_c;      // feeder rảnh sau K + feed_c chu kỳ
	uint32_t back_c;      // phần dư của khâu xả, hậu xử lý, ghi (shared_shift = false)
	uint32_t free_c;      // khối ghi nhận một ô thì free_c chu kỳ sau mới được xả ô kế (shared_shift = true)
	uint32_t first_c;     // lượt dịch nạp bias của ô đầu bắt đầu ở chu kỳ này (shared_shift = true)

	// Riêng FC
	uint32_t xs_per_col;  // xs = xs_per_col * cu + xs_c
	uint32_t xs_c;
	uint32_t fc_close;    // ngoài các ô của layer FC
	uint32_t gpack_rows;  // L_GPACK = gpack_rows * k_len + 1, chỉ khi có F_GAP_IN
	uint32_t argmax_c;    // L_PRED, chỉ khi có F_ARGMAX
}TimingProfile;

//                                        bpc  align stream shared | lat lau pre com dra pos wri han clo | feed back free first | xs xs_c close gpack argmax
// RTL v0: nạp xong một ô mới tính, đọc 1 byte mỗi chu kỳ. Khớp board 3x3, 6x8, 7x7
static const TimingProfile PROFILE_RTL_V0 = {1, false, false, false,   6,  1,  5,  3,  1,  1,  1,  2,  5,      0,   0,   0,   0,     4,  1,   5,    3,   1};
// RTL v1: đọc 4, 8 hoặc 16 byte mỗi chu kỳ, conv chạy gối nhau, có dilation. Khớp mô phỏng RTL
static const TimingProfile PROFILE_RTL_V1 = {0, false, true,  false,   6,  1,  5,  3,  1,  1,  1,  2,  7,      1,   4,   0,   0,     4,  1,   5,    3,   1};
// RTL v2: như v1, nhưng SRAM gói 4 byte vào một từ và đọc theo hàng thẳng; bias của conv cộng bằng accumulator của PE.
// Khớp mô phỏng RTL. Đặt shared_shift = false thì ra v2 trước 2026-12-16 (bias cộng lúc xả)
static const TimingProfile PROFILE_RTL_V2 = {0, true,  true,  true,    6,  1,  5,  3,  1,  1,  1,  2,  7,      1,   4,   2,   4,     4,  1,   5,    3,   1};

typedef struct{
	uint32_t load, launch, preload, compute, drain, post, xs, write, handshake;
	uint32_t total;
}TilePhase;

// Ba mức mà một ô conv phải chờ trước khi vào mảng, tính từ lúc ô trước vào mảng; mức lớn nhất quyết định.
// Chỉ dùng khi bias cộng lúc xả; với shared_shift thì lịch phụ thuộc cả các ô trước đó, xem shared_shift_timing
typedef struct{
	uint32_t load;        // nạp xong dữ liệu của ô này
	uint32_t feed;        // feeder phát xong ô trước
	uint32_t back;        // xả, hậu xử lý, ghi của ô trước kịp xong
	uint32_t gap;         // khoảng cách thật = max(load, feed, back)
}TileGap;

typedef struct{
	uint64_t cycles;      // tổng chu kỳ của layer
	uint64_t load_cycles; // chu kỳ mảng PE đứng chờ nạp dữ liệu
	uint64_t back_cycles; // chu kỳ mảng PE đứng chờ khâu sau (chỉ khi stream)
}LayerTiming;

// Số byte mỗi lần đọc SRAM ifmap / weight
uint32_t read_bytes(const HwParams* hw, const TimingProfile* p);
// Số lần đọc để nạp ifmap (mọi hàng PE) hoặc weight (mọi cột PE) của một ô, mỗi lần đọc rộng unit byte.
// aligned: cửa sổ lệch hàng thì đọc thêm một hàng, nên số lần đọc tùy vị trí s->row, s->col của ô
uint32_t ifmap_reads(const TileShape* s, uint32_t unit, bool aligned);
uint32_t weight_reads(const TileShape* s, uint32_t unit, bool aligned);

// Số lần đọc bias (mỗi lần một từ 32 bit) của cả lớp, chưa tính row_combine
uint32_t bias_reads(const LayerPlan* lp, const HwParams* hw, const TimingProfile* p);

TilePhase tile_phase(const TileShape* s, const HwParams* hw, const TimingProfile* p);
TileGap tile_gap(const TileShape* s, const TileShape* prev, const HwParams* hw, const TimingProfile* p);
LayerTiming layer_timing(const LayerConfig* l, const LayerPlan* lp, const HwParams* hw, const TimingProfile* p);

#endif /* TIMING_MODEL_H*/
