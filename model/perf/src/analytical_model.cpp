#include <stdio.h>
#include <math.h>

#include "estimator.h"

static uint32_t ceil_div(uint32_t a, uint32_t b){
	return (a + b - 1) / b;
}

// Vùng đầu vào trong bank IFMAP (byte). Bộ sinh địa chỉ đọc addr = t*Cin + k với
// t < out_len, k < Kw*Cin (conv1d_address_generating), nên cần (out_len + Kw - 1) * Cin byte.
// fc1 (F_GAP_IN) đọc 3 hàng do L_GPACK ghi: cùng công thức với out_len = 3, Kw = 1.
static uint32_t ifmap_in_bytes(const LayerConfig* L){
	return ((uint32_t)L->out_len + L->kw - 1u) * L->cin;
}

// Vùng layer ghi vào bank IFMAP kia (byte), theo địa chỉ trong RTL:
//   fmap_writer: (out_pos + pad) * Cout + c; đệm 0: [0, pad*Cout) và [(len_post+pad)*Cout, (len_post+2*pad)*Cout)
//   INT32 (fc2): {ch, byte} = 4*Cout byte, argmax ghi thêm 1 byte ngay sau
//   GAP (conv3): cộng dồn vào thanh ghi, không ghi bank
static uint32_t ifmap_out_bytes(const LayerConfig* L){
	if(L->flags & F_OUT_INT32) return 4u * L->cout + ((L->flags & F_ARGMAX) ? 1u : 0u);
	if(L->gap) return 0;
	uint32_t len_post = (L->flags & F_ROW_COMBINE) ? 1u : (L->pool ? L->out_len / 2u : L->out_len);
	return (len_post + 2u * L->pad_next) * L->cout;
}

// kiểm tra layer có vừa với giới hạn phần cứng HwParams không
static bool check_layer_fit(const LayerConfig* L, const HwParams* hw){
	if(hw->pe_rows == 0 || hw->pe_cols == 0){
		return false;
	}

	if(L->pool && hw->pe_rows < 2){
		return false;
	}

	// Số kênh vượt quá số kênh tối đa
	if(L->cout > hw->cout_max){
		return false;
	}

	// Độ sâu tích lũy lớn hơn độ sâu FIFO nạp data (Giới hạn phần cứng) 
	if(L->k_len > hw->feeder_depth){
		return false;
	}

	// Số kênh đầu ra và độ sâu tích lũy > Độ sâu FIFO nạp Weight
	if((uint32_t)L->cout * L->k_len > hw->wgt_depth){
		return false;
	}

	// Nếu có ArgMax, Số hàng so sánh phải bằng số hàng PE
	if((L->flags & F_ROW_COMBINE) && hw->pe_rows < 3){
		return false;
	}

	// Tensor vào / ra phải vừa 1 bank IFMAP; RTL không báo lỗi khi tràn (địa chỉ ghi bị cắt bit, ghi đè)
	if(ifmap_in_bytes(L) > hw->ifmap_depth || ifmap_out_bytes(L) > hw->ifmap_depth){
		return false;
	}

	return true;
}

// Đánh giá 1 layer
LayerMetrics eval_layer(const LayerConfig* L, const HwParams* hw, const CostTable* cost){
	LayerMetrics m = {}; // Khởi tạo cấu trúc Metrics
	m.name = L->name; // Metrics m: tên
	m.fits_hw = check_layer_fit(L, hw); // Kiểm tra có thỏa giới hạn HW không?
	m.ifmap_in_bytes = ifmap_in_bytes(L);
	m.ifmap_out_bytes = ifmap_out_bytes(L);

	// Mảng rỗng: dừng trước plan_layer (bên trong có phép chia cho pe_cols)
	if(hw->pe_rows == 0 || hw->pe_cols == 0) return m;

	// Chia ô và tính chu kỳ giống RTL
	LayerPlan plan = plan_layer(L, hw);
	m.rows_used = plan.row_per_tile;
	m.tiles = plan.n_tiles;
	m.n_shapes = plan.n_shapes;
	m.cycles = layer_cycles(L, &plan, hw->pe_rows, &cost->timing);

	// Chu kỳ pha load = tổng (load của 1 tile) x (số tile) quả từng nhóm tile
	for(uint32_t j = 0; j < plan.n_shapes; j++){
		TilePhase ph = tile_phase(&plan.shapes[j], hw->pe_rows, &cost->timing);
		m.load_cycles += (uint64_t)ph.load * plan.shapes[j].count;
	}

	// MAC theo thuật toán: layer row-combine (fc1) chỉ có 1 vị trí
	uint64_t pos = (L->flags & F_ROW_COMBINE) ? 1 : L->out_len;
	m.macs = pos * L->cout * L->k_len;

	// Truy cập SRAM (byte), đếm theo hành vi RTL; khớp bộ đếm rd_en / wr_en trong mô phỏng
	// (conv0..conv3 và fc1, fc2 ở nhiều mảng, xem docs/model/perf_model.md mục 5.4)
	for(uint32_t j = 0; j < plan.n_shapes; j++){
		const TileShape* s = &plan.shapes[j];
		uint64_t n = s->count;
		m.sram_rd_bytes += n * s->k * s->ru;      // ifmap loader: K byte cho mỗi hàng PE dùng
		m.sram_rd_bytes += n * s->k * s->cu;      // weight loader: K byte cho mỗi cột PE dùng
		m.sram_rd_bytes += n * 4u * s->cu;        // bias 32 bit cho mỗi cột
		if(s->kind != TK_CONV_GAP){               // GAP cộng dồn vào thanh ghi, không ghi SRAM
			m.sram_wr_bytes += n * s->n_out;      // fmap_writer
		}
	}
	if(L->flags & F_GAP_IN){                     // fc1: đóng gói hàng GAP_lo, GAP_hi, RR vào SRAM
		uint32_t rr = L->gap_channels < L->k_len ? L->gap_channels : L->k_len;
		m.sram_wr_bytes += (uint64_t)(cost->timing.gpack_rows - 1) * L->k_len + rr;
	}
	if(L->flags & F_OUT_INT32) m.sram_wr_bytes += 4u * L->cout;   // logits INT32
	if(L->flags & F_ARGMAX)    m.sram_wr_bytes += 1;               // nhãn argmax
	if(!(L->flags & (F_ROW_COMBINE | F_OUT_INT32))){
		m.sram_wr_bytes += 2u * L->pad_next * L->cout;             // ghi 0 vào vùng đệm của layer sau
	}

	// Latency & PE Utilization
	uint32_t total_pes = (uint32_t)hw->pe_rows * hw->pe_cols;
	m.latency_ms = ((double)m.cycles / (double)hw->clk_hz) * 1e3;
	m.pe_util_pct = m.cycles ? (100.0 * (double)m.macs / ((double)m.cycles * total_pes)) : 0.0;
	return m;
}

// Đánh giá toàn mạng
TotalPPA eval_model(const LayerConfig* layers, int n_layers, const HwParams* hw, const CostTable* cost, LayerMetrics* per_layer){
	TotalPPA tot = {};
	tot.all_fit = true;
	uint64_t tot_rd = 0;
	uint64_t tot_wr = 0;

	for(int i = 0; i < n_layers; i++){
		LayerMetrics m = eval_layer(&layers[i], hw, cost);
		if(!m.fits_hw) tot.all_fit = false;
		tot.total_macs += m.macs;
		tot.total_cycles += m.cycles;
		tot.total_tiles += m.tiles;
		tot.load_cycles += m.load_cycles;

		tot_rd += m.sram_rd_bytes;
		tot_wr += m.sram_wr_bytes;
		if(m.ifmap_in_bytes > tot.ifmap_peak_bytes) tot.ifmap_peak_bytes = m.ifmap_in_bytes;
		if(m.ifmap_out_bytes > tot.ifmap_peak_bytes) tot.ifmap_peak_bytes = m.ifmap_out_bytes;

		if(per_layer) per_layer[i] = m;
	}

	tot.sram_rd_bytes = tot_rd;
	tot.sram_wr_bytes = tot_wr;
	tot.ifmap_bank_bytes = hw->ifmap_depth;
	tot.ifmap_fit = tot.ifmap_peak_bytes <= hw->ifmap_depth;

	uint32_t pes = (uint32_t) hw->pe_rows * hw->pe_cols;
	double t_sec = (double)tot.total_cycles / (double)hw->clk_hz;

	tot.latency_ms = t_sec * 1e3;
	tot.peak_gops = (2.0 * pes * (double)hw->clk_hz/1e9);
	tot.eff_gops = (t_sec > 0.0) ? ((2.0 * (double)tot.total_macs)/(t_sec*1e9)) : 0.0;
	tot.pe_util_pct = tot.total_cycles ? (100.0 * (double)tot.total_macs / ((double)tot.total_cycles * pes)) : 0.0;

	// Diện tích
	tot.est_lut = cost->base_ctrl_lut + pes * cost->lut_per_pe;
	tot.est_dsp = cost->base_dsp + pes * cost->dsp_per_pe;
	// BRAM: đếm block theo từng bộ nhớ của RTL (mỗi bộ nhớ chiếm số block nguyên)
	if(cost->bram_block_kbit > 0.0){
		uint32_t blk_bytes = (uint32_t)(cost->bram_block_kbit * 1024.0 / 8.0);    // 1024 byte với M9K
		uint32_t n = 2 * ceil_div(hw->ifmap_depth, blk_bytes)                     // 2 bank ifmap (ping-pong)
		           + 2 * ceil_div(hw->wgt_depth, blk_bytes)                       // 2 bank weight
		           + ceil_div((uint32_t)hw->bias_depth * 4, blk_bytes)            // bias 32 bit
		           + (hw->pe_rows + hw->pe_cols) * ceil_div(hw->feeder_depth, blk_bytes); // FIFO mỗi lane feeder
		uint32_t skew_rows = hw->pe_rows > 2 ? hw->pe_rows - 2u : 0u;
		tot.est_bram_blocks = n + (uint32_t)ceil(cost->bram_misc_blocks + cost->bram_skew_per_row * skew_rows);
	}

	// Công suất (mW): tĩnh + I/O + động theo số PE, tỉ lệ với tần số (hệ số lấy tại f_ref)
	double f_scale = (cost->f_ref_hz > 0.0) ? (double)hw->clk_hz / cost->f_ref_hz : 0.0;
	tot.avg_power_mw = cost->p_static_mw + cost->p_io_mw + (cost->p_dyn_base_mw + pes * cost->p_dyn_per_pe_mw) * f_scale;
	
	// Năng lượng mỗi lần suy luận (uJ): mW * ms = uJ
	tot.energy_uj = tot.avg_power_mw * tot.latency_ms;

	return tot;
}