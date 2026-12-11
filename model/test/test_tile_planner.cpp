#include <stdio.h>
#include "tile_planner.h"
#include "model_graph.h"   // MODEL_LAYERS, MODEL_NUM_LAYERS (6 layer ECG)

// Số ô kỳ vọng của từng layer: conv0, conv1, conv2, conv3, fc1, fc2
static const struct { 
	uint8_t r, c; 
	uint32_t tiles[6]; 
} EXPECT[] = {
	{7,7,{180,150,150,70,5,1}}, 
	{6,8,{120,120,120,64,4,1}}, 
	{3,3,{1080,990,990,330,11,2}},
	{4,4,{360,360,368,192,8,1}}, 
	{8,4,{180,184,192,96,8,1}},
};

int main(void){
	int fails = 0;
	for(const auto& e : EXPECT){
		HwParams hw = {};
		hw.pe_rows = e.r;
		hw.pe_cols = e.c;
		for(int i = 0; i < MODEL_NUM_LAYERS; i++){
			LayerPlan p = plan_layer(&MODEL_LAYERS[i], &hw);
			uint32_t sum = 0;
			for(uint32_t j = 0; j < p.n_shapes; j++) sum += p.shapes[j].count;
			int ok = (p.n_tiles == e.tiles[i]) && (sum == e.tiles[i]);
			if(!ok){
				fails++;
				printf("[FAIL] %ux%u %s: n_tiles=%u sum_count=%u, ky vong %u\n",
				       e.r, e.c, MODEL_LAYERS[i].name, p.n_tiles, sum, e.tiles[i]);
			}
		}
	}
	printf(fails ? "RESULT: %d layer sai\n" : "RESULT: PASS (%d layer sai)\n", fails);
	return fails != 0;   // mã thoát khác 0 khi sai, để script bắt được
}