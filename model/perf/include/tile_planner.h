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
	uint16_t seg;      // số byte liền nhau trong cửa sổ ifmap: k, hoặc cin khi có dilation
	uint32_t seg_step; // hai đoạn liên tiếp của một cửa sổ cách nhau seg_step byte
	uint32_t win_step; // hai cửa sổ liên tiếp cách nhau win_step byte
	TileKind kind;
	uint32_t count;	
	uint32_t row, col; // vị trí ra và kênh ra đầu tiên của ô; chỉ tile_at điền, trong shapes[] để 0
}TileShape;

typedef struct{
	uint32_t row_per_tile;
	uint32_t n_tiles;
	uint32_t n_shapes;
	uint32_t cols_per_row;   // số ô trên một dải hàng
	uint32_t cols_per_tile;  // số cột của mảng
	TileShape shapes[4];
}LayerPlan;

LayerPlan plan_layer(const LayerConfig* L, const HwParams* hw);
// Ô thứ i theo thứ tự phát của RTL: hàng ngoài, cột trong
TileShape tile_at(const LayerPlan* lp, uint32_t i);

#endif /* TILE_PLANNER_H */