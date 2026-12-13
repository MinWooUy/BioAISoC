#ifndef PPG_GRAPH_H
#define PPG_GRAPH_H
#include "hw_contract.h"
#include "model_weights.h"

#define MODEL_NUM_LAYERS 6

static const LayerConfig MODEL_LAYERS[MODEL_NUM_LAYERS] = {
    { "conv0", 256, 16, 4, 7, 1, 28, 1, 0, 2, F_NONE, 0, 0, CONV0_W, CONV0_B, CONV0_SHIFT, NULL },
    { "conv1", 128, 32, 16, 5, 1, 80, 1, 0, 2, F_NONE, 0, 0, CONV1_W, CONV1_B, CONV1_SHIFT, NULL },
    { "conv2", 64, 48, 32, 5, 1, 160, 1, 0, 1, F_NONE, 0, 0, CONV2_W, CONV2_B, CONV2_SHIFT, NULL },
    { "conv3", 32, 64, 48, 3, 1, 144, 0, 1, 0, F_NONE, 0, 0, CONV3_W, CONV3_B, CONV3_SHIFT, NULL },
    { "fc1", 3, 32, 68, 1, 1, 68, 0, 0, 0, F_ROW_COMBINE | F_GAP_IN, 64, 4, FC1_W, FC1_B, FC1_SHIFT, FC1_PRESHIFT },
    { "fc2", 1, 1, 32, 1, 1, 32, 0, 0, 0, F_OUT_INT32, 0, 0, FC2_W, FC2_B, NULL, NULL },
};

#endif /* PPG_GRAPH_H */