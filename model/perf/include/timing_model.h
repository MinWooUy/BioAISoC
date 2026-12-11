#ifndef TIMING_MODEL_H
#define TIMING_MODEL_H

#include <stdint.h>
#include <stdlib.h>
#include <stdbool.h>
#include "tile_planner.h"

typedef struct{
	uint32_t load_lat;	// 6   độ trễ loader và FIFO
    uint32_t load_bpc;	// 1   số byte loader đọc mỗi chu kỳ (W); SRAM 32 bit thì = 4
    uint32_t launch;	// 1   S_CORE_START
    uint32_t preload_c;	// 5   preload = cu + preload_c
    uint32_t compute_c;	// 3   compute = K + ru + cu + compute_c
    uint32_t drain_c;	// 1   drain = cu + drain_c
    uint32_t post_c;	// 1   post = R + post_c
    uint32_t write_c;	// 1   write = n_out + write_c
    uint32_t handshake;	// 2   commit + phát ô kế
    uint32_t layer_close;// 5   đóng layer (conv)
    uint32_t xs_per_col; // 4 xs = xs_per_col * cu + xs_c (FSM xs của FC)
    uint32_t xs_c; // 1
    uint32_t fc_close; // 6 Phần ngoài các tile của layer FC
    uint32_t gpack_rows; // 3 L_GPACK = gpack_rows * k_len (Chỉ khi có F_GAP_IN)
    bool overlap;	// false: nạp xong mới tính (RTL hiện tại)
}TimingProfile;

static const TimingProfile PROFILE_RTL_V1 = {
	6, 
    1, 
    1, 
    5, 
    3, 
    1, 
    1, 
    1, 
    2, 
    5, 
    4,
    1,
    6,
    3, 
    false
};

typedef struct{
	uint32_t load, launch, preload, compute, drain, post, xs, write, handshake;
	uint32_t total;
}TilePhase;

TilePhase tile_phase(const TileShape* s, uint32_t R, const TimingProfile* p);
uint64_t layer_cycles(const LayerConfig* l, const LayerPlan* lp, uint32_t R, const TimingProfile* p);

#endif /* TIMING_MODEL_H*/