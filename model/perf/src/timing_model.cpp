#include <stdio.h>
#include <algorithm>
#include "timing_model.h"

using namespace std;

static uint32_t ceil_div(uint32_t a, uint32_t b){
	return (a + b - 1) / b;
}

static bool is_fc(TileKind kind){
	return kind == TK_FC_COMBINE || kind == TK_FC_INT32;
}

// Giống tham số RD_BYTES của conv1d_tile_top.v
uint32_t read_bytes(const HwParams* hw, const TimingProfile* p){
	if(p->load_bpc > 0) return p->load_bpc;
	uint32_t side = max(hw->pe_rows, hw->pe_cols);
	if(side <= 4) return 4;
	if(side <= 8) return 8;
	return 16;
}

// Số hàng rộng unit byte mà vùng [addr, addr + len) chạm tới
static uint32_t lines_touched(uint32_t addr, uint32_t len, uint32_t unit){
	return (addr + len - 1) / unit - addr / unit + 1;
}

// Có dilation thì mỗi hàng của kernel (seg byte) là một đoạn riêng, đọc tròn số lần cho từng đoạn
uint32_t ifmap_reads(const TileShape* s, uint32_t unit, bool aligned){
	uint32_t n_seg = s->k / s->seg;
	if(!aligned) return s->ru * n_seg * ceil_div(s->seg, unit);

	uint32_t n = 0;
	for(uint32_t r = 0; r < s->ru; r++){
		for(uint32_t j = 0; j < n_seg; j++){
			n += lines_touched((s->row + r) * s->win_step + j * s->seg_step, s->seg, unit);
		}
	}
	return n;
}

uint32_t weight_reads(const TileShape* s, uint32_t unit, bool aligned){
	if(!aligned) return s->cu * ceil_div(s->k, unit);

	uint32_t n = 0;
	for(uint32_t c = 0; c < s->cu; c++){
		n += lines_touched((s->col + c) * s->k, s->k, unit);
	}
	return n;
}

// Conv với shared_shift: mỗi lượt dịch đọc đủ C cột. Một lượt cho bias ô đầu, một lượt sau mỗi ô, một lượt xả ô cuối.
// Còn lại: mỗi ô đọc bias của những cột nó dùng
uint32_t bias_reads(const LayerPlan* lp, const HwParams* hw, const TimingProfile* p){
	if(p->stream && p->shared_shift && !is_fc(lp->shapes[0].kind)) return hw->pe_cols * (lp->n_tiles + 2);

	uint32_t n = 0;
	for(uint32_t i = 0; i < lp->n_tiles; i++) n += tile_at(lp, i).cu;
	return n;
}

static uint32_t load_phase(const TileShape* s, const HwParams* hw, const TimingProfile* p){
	uint32_t bytes = read_bytes(hw, p);
	return max(ifmap_reads(s, bytes, p->aligned), weight_reads(s, bytes, p->aligned)) + p->load_lat;
}

// Từ lúc ô vào mảng tới lúc mọi PE đã tráo bias với kết quả ô cũ: lượt dịch bắt đầu được
static uint32_t swap_wait(const HwParams* hw){
	return hw->pe_rows + hw->pe_cols + 1;
}

// Từ lúc lượt dịch bắt đầu tới lúc ô kế được vào mảng: bias cột cuối tới nơi vừa kịp phép nhân đầu tiên
static uint32_t shift_wait(const HwParams* hw){
	return max(hw->pe_cols - 1, 1);
}

// Các pha của một ô chạy một mình
TilePhase tile_phase(const TileShape* s, const HwParams* hw, const TimingProfile* p){
	TilePhase t = {};

	t.load = load_phase(s, hw, p);
	t.launch = p->launch;
	t.preload = s->cu + p->preload_c;
	t.compute = s->k + s->ru + s->cu + p->compute_c;
	t.drain = s->cu + p->drain_c;
	t.post = hw->pe_rows + p->post_c;
	t.write = s->n_out + p->write_c;
	t.handshake = p->handshake;

	if(is_fc(s->kind)){
		t.xs = p->xs_per_col * s->cu + p->xs_c;
		if(s->kind == TK_FC_INT32){
			t.write = 0;
		}
	}else if(p->stream){
		t.launch = 0;       // bias cộng lúc xả, hoặc nạp trong lượt dịch dùng chung, nên không có pha preload riêng
		t.preload = 0;
		t.handshake = 0;
		if(p->shared_shift){
			// Kết quả chỉ ra shadow khi có ô sau (hoặc xung đẩy cuối lớp) vào mảng, rồi xả đủ C cột
			t.compute = max(s->k + p->feed_c, swap_wait(hw) + shift_wait(hw)) + swap_wait(hw);
			t.drain = hw->pe_cols + p->drain_c;
		}
	}

	t.total = t.load + t.launch + t.preload + t.compute + t.drain + t.post + t.write + t.handshake + t.xs;
	return t;
}

// Khoảng cách từ lúc ô prev vào mảng tới lúc ô s vào mảng khi bias cộng lúc xả (RTL v1)
TileGap tile_gap(const TileShape* s, const TileShape* prev, const HwParams* hw, const TimingProfile* p){
	uint32_t R = hw->pe_rows, C = hw->pe_cols;
	uint32_t rows_written = (s->kind == TK_CONV_POOL) ? R / 2 : R;
	TileGap g = {};

	g.load = load_phase(s, hw, p);
	g.feed = s->k + p->feed_c;
	g.back = max(max(R + 2 * C, R + C + p->back_c), rows_written * C + p->back_c);
	// Ô sau nhỏ hơn thì tính xong sớm hơn, nên phải vào mảng muộn hơn từng ấy
	if(prev->ru > s->ru) g.back += prev->ru - s->ru;
	if(prev->cu > s->cu) g.back += prev->cu - s->cu;
	g.gap = max(max(g.load, g.feed), g.back);
	return g;
}

// Conv chạy gối nhau, bias và kết quả dùng chung lượt dịch (khâu phát ô của conv1d_tile_top.v):
//   ô i vào mảng -> đẩy kết quả ô i-1 ra shadow -> một lượt dịch xả ô i-1 và nạp bias ô i+1 -> ô i+1 được vào mảng.
// Vòng cuối (i = n_tiles) là xung đẩy rỗng để xả ô cuối.
static LayerTiming shared_shift_timing(const LayerPlan* lp, const HwParams* hw, const TimingProfile* p){
	LayerTiming t = {};
	TileShape prev = tile_at(lp, 0);
	uint32_t first_load = load_phase(&prev, hw, p);
	uint64_t enter = max(first_load, p->first_c + shift_wait(hw));   // lúc ô i vào mảng
	uint64_t finish = 0;     // lúc ô gần nhất ghi xong
	uint64_t drain_free = 0; // sớm nhất được xả ô kế
	t.load_cycles = first_load;

	for(uint32_t i = 1; i <= lp->n_tiles + 1; i++){
		uint64_t shift = enter + swap_wait(hw);      // lượt dịch sau khi ô i-1 vào mảng
		if(i >= 2){                                  // có ô i-2 để xả
			TileShape out = tile_at(lp, i - 2);
			shift = max(shift, drain_free);
			uint64_t ready = shift + hw->pe_cols + p->drain_c + hw->pe_rows + p->post_c;
			uint64_t write = max(ready, finish);     // khối ghi phục vụ từng ô một
			finish = write + out.n_out + p->write_c;
			drain_free = write + p->free_c;
		}
		if(i > lp->n_tiles) break;

		uint64_t feed = enter + prev.k + p->feed_c;  // feeder phát xong ô trước
		uint64_t back = shift + shift_wait(hw);      // bias của ô này đã vào shadow
		uint64_t load = 0;
		if(i < lp->n_tiles){
			prev = tile_at(lp, i);
			load = enter + load_phase(&prev, hw, p);
		}
		enter = max(max(load, feed), back);
		if(enter == load && load > feed){
			t.load_cycles += load - feed;
		}else if(enter == back && back > feed){
			t.back_cycles += back - feed;
		}
	}
	t.cycles = finish;
	return t;
}

// Conv chạy gối nhau, bias cộng lúc xả: đi theo đúng thứ tự phát ô của RTL (hàng ngoài, cột trong)
static LayerTiming stream_timing(const LayerPlan* lp, const HwParams* hw, const TimingProfile* p){
	LayerTiming t = {};
	TileShape prev = {};
	uint64_t enter = 0;      // lúc ô hiện tại vào mảng
	uint64_t finish = 0;     // lúc ô cuối cùng ghi xong

	for(uint32_t i = 0; i < lp->n_tiles; i++){
		TileShape s = tile_at(lp, i);
		if(i == 0){
			enter = load_phase(&s, hw, p);
			t.load_cycles += enter;
		}else{
			TileGap g = tile_gap(&s, &prev, hw, p);
			enter += g.gap;
			if(g.gap == g.load && g.load > g.feed){
				t.load_cycles += g.load - g.feed;
			}else if(g.gap == g.back && g.back > g.feed){
				t.back_cycles += g.back - g.feed;
			}
		}
		TilePhase ph = tile_phase(&s, hw, p);
		// Khối ghi phục vụ từng ô một: ô này chỉ ghi khi đã hậu xử lý xong và ô trước đã ghi xong
		uint64_t ready = enter + ph.total - ph.load - ph.write;
		finish = max(finish, ready) + ph.write;
		prev = s;
	}
	t.cycles = finish;
	return t;
}

LayerTiming layer_timing(const LayerConfig* l, const LayerPlan* lp, const HwParams* hw, const TimingProfile* p){
	LayerTiming t = {};
	if(lp->n_shapes == 0) return t;
	bool fc = is_fc(lp->shapes[0].kind);

	if(p->stream && !fc){
		t = p->shared_shift ? shared_shift_timing(lp, hw, p) : stream_timing(lp, hw, p);
	}else{
		for(uint32_t i = 0; i < lp->n_tiles; i++){
			TileShape s = tile_at(lp, i);
			TilePhase ph = tile_phase(&s, hw, p);
			t.cycles += ph.total;
			t.load_cycles += ph.load;
		}
	}

	if(fc){
		t.cycles += p->fc_close;
		if(l->flags & F_GAP_IN) t.cycles += p->gpack_rows * l->k_len + 1;
		if(l->flags & F_ARGMAX) t.cycles += p->argmax_c;
	}else{
		t.cycles += (uint64_t)2 * l->pad_next * l->cout + p->layer_close;
	}
	return t;
}
