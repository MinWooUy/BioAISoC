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

static void add(LayerPlan* lp, uint16_t ru, uint16_t cu, uint16_t k, TileKind kind, uint32_t cnt){
	if(cnt == 0){
		return;
	}

	assert(lp->n_shapes < 4);
	TileShape* s = &lp->shapes[lp->n_shapes++];
	s->ru = ru;
	s->cu = cu;
	s->k = k;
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

	add(&layer, rpt, hw->pe_cols, l->k_len, kind, fr*fc);
	add(&layer, rpt, lc, l->k_len, kind, lc ? fr : 0);
	add(&layer, lr, hw->pe_cols, l->k_len, kind, lr ? fc : 0);
	add(&layer, lr, lc, l->k_len, kind, (lr && lc) ? 1 : 0);

	return layer;
}