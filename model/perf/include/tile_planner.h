#ifndef TILE_PLANNER_H
#define TILE_PLANNER_H

#include <stdint.h>
#include <stdlib.h>

#include "hw_contract.h"

typedef enum {
	TK_CONV,
	TK_CONV_POOL,
	TK_CONV_GAP,
	TK_FC_COMBINE,
	TK_FC_INT32
}TileKind;

typedef struct
{
	uint16_t ru,cu;
	uint16_t k, n_out;
	TileKind kind;
	uint32_t count;	
}TileShape;

typedef struct{
	uint32_t row_per_tile;
	uint32_t n_tiles;
	uint32_t n_shapes;
	TileShape shapes[4];
}LayerPlan;

LayerPlan plan_layer(const LayerConfig* L, const HwParams* hw);

#endif /* TILE_PLANNER_H */