#ifndef ESTIMATOR_H
#define ESTIMATOR_H

#include <stdint.h>
#include "hw_contract.h"
#include "ppa_types.h"

// Đánh giá 1 layer
LayerMetrics eval_layer(const LayerConfig* L, const HwParams* hw, const CostTable* cost);
// Đánh giá toàn mạng
TotalPPA eval_model(const LayerConfig* layers, int n_layers, const HwParams* hw, const CostTable* cost, LayerMetrics* per_layer);
#endif /* ESTIMATOR_H */