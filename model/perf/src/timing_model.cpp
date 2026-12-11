#include <stdio.h>
#include <algorithm>
#include "timing_model.h"

using namespace std;

TilePhase tile_phase(const TileShape* s, uint32_t R, const TimingProfile* p){
	TilePhase t = {};

	t.load = ((s->k + p->load_bpc - 1) / p->load_bpc) * max(s->ru,s->cu) + p->load_lat;
	t.launch = p->launch;
	t.preload = s->cu + p->preload_c;
	t.compute = s->k + s->ru + s->cu + p->compute_c;
	t.drain = s->cu + p->drain_c;
	t.post = R + p->post_c;
	t.write = s->n_out + p->write_c;
	t.handshake = p->handshake;

	if(s->kind == TK_FC_COMBINE || s->kind == TK_FC_INT32){
		t.xs = p->xs_per_col * s->cu + p->xs_c;
		if(s->kind == TK_FC_INT32){
			t.write = 0;
		}
	}

	if(p->overlap){
		t.total = max(t.load, t.compute) + t.launch + t.preload + t.drain + t.post + t.write + t.handshake + t.xs;
	}else{
		t.total = t.load + t.launch + t.preload + t.compute + t.drain + t.post + t.write + t.handshake + t.xs;
	}

	return t;
}

uint64_t layer_cycles(const LayerConfig* l, const LayerPlan* lp, uint32_t R, const TimingProfile* p){
	uint64_t c = 0;

	for(uint8_t j = 0; j < lp->n_shapes; j++){
		c += (uint64_t)tile_phase(&lp->shapes[j], R, p).total * lp->shapes[j].count;
	}

	TileKind k = lp->shapes[0].kind;
	if(lp->n_shapes > 0 && (k == TK_CONV || k == TK_CONV_POOL || k == TK_CONV_GAP)){
		c += (uint64_t)2 * l->pad_next * l->cout + p->layer_close;
	}else if(lp->n_shapes > 0 && (k == TK_FC_COMBINE || k == TK_FC_INT32)){
		c += p->fc_close;

		if(l->flags & F_GAP_IN){
			c += p->gpack_rows*l->k_len;
		}
	}
	return c;
}
