#ifndef ESTIMATOR_H
#define ESTIMATOR_H

#include <stdint.h>
#include "hw_contract.h"
#include "ppa_types.h"

// Đánh giá 1 layer
LayerMetrics eval_layer(const LayerConfig* L, const HwParams* hw, const CostTable* cost);
// Đánh giá toàn mạng
TotalPPA eval_model(const LayerConfig* layers, int n_layers, const HwParams* hw, const CostTable* cost, LayerMetrics* per_layer);
// Diện tích và năng lượng ASIC, dùng chu kỳ và lưu lượng đã có trong x. n_ff: số flip-flop của lõi (NOT_MEASURED nếu chưa tổng hợp)
// period_ms: khoảng cách giữa hai lần suy luận. Suy luận lâu hơn period_ms thì không có lúc rảnh
IdleEnergy idle_fpga(const TotalPPA* x, const HwParams* hw, const CostTable* cost, double period_ms);
IdleEnergy idle_asic(const TotalPPA* x, const AsicPPA* y, const HwParams* hw, const AsicCost* a, double n_ff, double period_ms);

AsicPPA eval_asic(const LayerConfig* layers, int n_layers, const HwParams* hw, const TotalPPA* x, const TimingProfile* p, const AsicCost* a, double n_ff);
#endif /* ESTIMATOR_H */