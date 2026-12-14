#include <cassert>
#include "tile_planner.h"

static TileKind kind_of(const LayerConfig* l){
	if(l->flags & F_OUT_INT32){
		return TK_FC_INT32;
	}

	if(l->flags & F_ROW_COMBINE){
		return TK_FC_COMBINE;
	}

	if(l->gap){
		return TK_CONV_GAP;
	}

	if(l->pool){
		return TK_CONV_POOL;
	}

	return TK_CONV;
}

static uint16_t n_out_of(TileKind kind, uint16_t ru, uint16_t cu){
	switch(kind){
		case TK_CONV_POOL:{
			return (ru >> 1) * cu;
		}
		case TK_FC_COMBINE:{
			return cu;
		}
		case TK_FC_INT32:{
			return 0;
		}
		case TK_CONV_GAP:
		case TK_CONV:{
			return ru*cu;
		}
	}
	return 0;
}

static void add(LayerPlan* lp, uint16_t ru, uint16_t cu, const LayerConfig* l, TileKind kind, uint32_t cnt){
	if(cnt == 0){
		return;
	}

	assert(lp->n_shapes < 4);
	TileShape* s = &lp->shapes[lp->n_shapes++];
	s->ru = ru;
	s->cu = cu;
	s->k = l->k_len;
	s->seg = (l->dilation > 1) ? l->cin : l->k_len;
	s->seg_step = (uint32_t)l->dilation * l->cin;
	bool fc = (kind == TK_FC_COMBINE || kind == TK_FC_INT32);
	s->win_step = fc ? l->k_len : l->cin;      // FC: mỗi hàng PE đọc một vùng k byte riêng
	s->kind = kind;
	s->n_out = n_out_of(kind, ru, cu);
	s->count = cnt;
	lp->n_tiles += cnt;
}

LayerPlan plan_layer(const LayerConfig* l, const HwParams* hw){
	LayerPlan layer = {};
	layer.row_per_tile = l->pool ? (hw->pe_rows >= 2 ? (hw->pe_rows & ~1) : 1) : hw->pe_rows;
	
	TileKind kind = kind_of(l);
	uint32_t rpt = layer.row_per_tile;
	uint32_t fr = l->out_len / rpt;
	uint32_t lr = l->out_len % rpt;
	uint32_t fc = l->cout / hw->pe_cols;
	uint32_t lc = l->cout % hw->pe_cols;

	layer.cols_per_row = fc + (lc ? 1 : 0);
	layer.cols_per_tile = hw->pe_cols;

	add(&layer, rpt, hw->pe_cols, l, kind, fr*fc);
	add(&layer, rpt, lc, l, kind, lc ? fr : 0);
	add(&layer, lr, hw->pe_cols, l, kind, lr ? fc : 0);
	add(&layer, lr, lc, l, kind, (lr && lc) ? 1 : 0);

	return layer;
}

TileShape tile_at(const LayerPlan* lp, uint32_t i){
	// Dải hàng cuối có thể thiếu hàng, ô cuối mỗi dải có thể thiếu cột
	bool last_row = i / lp->cols_per_row == (lp->n_tiles - 1) / lp->cols_per_row;
	bool last_col = i % lp->cols_per_row == lp->cols_per_row - 1;
	const TileShape* first = &lp->shapes[0];
	const TileShape* last = &lp->shapes[lp->n_shapes - 1];
	uint16_t ru = last_row ? last->ru : first->ru;
	uint16_t cu = last_col ? last->cu : first->cu;
	TileShape s = {};
	for(uint32_t j = 0; j < lp->n_shapes; j++){
		if(lp->shapes[j].ru == ru && lp->shapes[j].cu == cu) s = lp->shapes[j];
	}
	s.row = i / lp->cols_per_row * lp->row_per_tile;
	s.col = i % lp->cols_per_row * lp->cols_per_tile;
	return s;
}
