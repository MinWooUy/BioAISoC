#include <stdio.h>
#include <math.h>
#include <algorithm>

#include "estimator.h"

using namespace std;

static uint32_t ceil_div(uint32_t a, uint32_t b){
	return (a + b - 1) / b;
}

// Số M9K Quartus dùng cho mạch trễ của hai feeder (feed_lane.v, feed_delay.v).
// Lane d trễ d chu kỳ: ống điều khiển (valid, first, last: 3 bit) dài d + 1 thanh ghi, ống dữ liệu (8 bit) dài d.
// Quartus gộp mọi ống cùng độ dài thành một altshift_taps chiếm 1 M9K; ống quá nhỏ thì để lại trong LE.
// Ngưỡng: độ dài 2 không gộp, dài 3 có gộp; 24 bit không, 42 bit có (4 bản build). Giữa 24 và 42 bit chưa có bản
// build nào; 32 là giá trị chọn, chỉ ảnh hưởng 1 block ở 5x5, 6x6 và các mảng có cạnh 9.
static const uint32_t SHIFT_MIN_LEN = 3;
static const uint32_t SHIFT_MIN_BITS = 32;

static uint32_t skew_blocks(uint32_t rows, uint32_t cols){
	const uint32_t lanes[2] = {rows, cols};
	uint32_t longest = rows > cols ? rows : cols;
	uint32_t n = 0;
	for(uint32_t len = SHIFT_MIN_LEN; len <= longest; len++){
		uint32_t width = 0;
		for(int f = 0; f < 2; f++){
			if(len <= lanes[f]) width += 3;   // ống điều khiển của lane len - 1
			if(len < lanes[f])  width += 8;   // ống dữ liệu của lane len
		}
		if(width * len >= SHIFT_MIN_BITS) n++;
	}
	return n;
}

// Vùng đầu vào trong bank IFMAP (byte). Hàng thời gian xa nhất được đọc là (out_len - 1) + (Kw - 1)*dilation,
// nên cần (out_len + (Kw - 1)*dilation) * Cin byte. dilation = 1 thì là (out_len + Kw - 1) * Cin.
// fc1 (F_GAP_IN) đọc 3 hàng do L_GPACK ghi: cùng công thức với out_len = 3, Kw = 1.
static uint32_t ifmap_in_bytes(const LayerConfig* L){
	return ((uint32_t)L->out_len + (L->kw - 1u) * L->dilation) * L->cin;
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

// Số từ FIFO mà một cửa sổ ifmap chiếm nhiều nhất. RTL v2: hàng kernel (seg byte) bắt đầu giữa từ thì có thể thêm một từ;
// địa chỉ đầu hàng luôn là bội của cin nên lệch nhiều nhất bytes - ước chung lớn nhất của cin và bytes
static uint32_t fifo_words(const LayerConfig* L, const TimingProfile* p, uint32_t bytes){
	uint32_t seg = (L->dilation > 1) ? L->cin : L->k_len;
	uint32_t off = 0;
	if(p->aligned){
		uint32_t gcd = bytes;
		while(L->cin % gcd != 0) gcd /= 2;
		off = bytes - gcd;
	}
	return L->k_len / seg * ceil_div(off + seg, bytes);
}

// kiểm tra layer có vừa với giới hạn phần cứng HwParams không
static bool check_layer_fit(const LayerConfig* L, const HwParams* hw, const TimingProfile* p){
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

	// Dilation: RTL v1 trở đi mới có. Mỗi hàng kernel chiếm số từ FIFO nguyên, FIFO có feeder_depth / 4 từ
	if(L->dilation > 1){
		if(!p->stream) return false;
		if(fifo_words(L, p, read_bytes(hw, p)) > hw->feeder_depth / 4u) return false;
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
	m.fits_hw = check_layer_fit(L, hw, &cost->timing); // Kiểm tra có thỏa giới hạn HW không?
	m.ifmap_in_bytes = ifmap_in_bytes(L);
	m.ifmap_out_bytes = ifmap_out_bytes(L);
	m.wgt_bytes = (uint32_t)L->cout * L->k_len;

	// Mảng rỗng: dừng trước plan_layer (bên trong có phép chia cho pe_cols)
	if(hw->pe_rows == 0 || hw->pe_cols == 0) return m;

	// Chia ô và tính chu kỳ giống RTL
	LayerPlan plan = plan_layer(L, hw);
	m.rows_used = plan.row_per_tile;
	m.tiles = plan.n_tiles;
	m.n_shapes = plan.n_shapes;
	LayerTiming time = layer_timing(L, &plan, hw, &cost->timing);
	m.cycles = time.cycles;
	m.load_cycles = time.load_cycles;
	m.back_cycles = time.back_cycles;

	// MAC theo thuật toán: layer row-combine (fc1) chỉ có 1 vị trí
	uint64_t pos = (L->flags & F_ROW_COMBINE) ? 1 : L->out_len;
	m.macs = pos * L->cout * L->k_len;

	// Truy cập SRAM (byte), đếm theo hành vi RTL; khớp bộ đếm rd_en / wr_en trong mô phỏng
	// (conv0..conv3 và fc1, fc2 ở nhiều mảng, xem docs/model/perf_model.md mục 5.4).
	// Đếm cả byte thừa ở đầu, cuối cửa sổ, vì SRAM vẫn tốn năng lượng cho phần đó.
	// RTL v0, v1: mỗi lần đọc lấy đủ bytes byte. v2: chỉ mở những từ 4 byte có byte cần dùng
	uint32_t bytes = read_bytes(hw, &cost->timing);
	m.fifo_depth = (bytes == 1) ? hw->feeder_depth : hw->feeder_depth / 4u;
	bool aligned = cost->timing.aligned;
	uint32_t unit = aligned ? 4 : bytes;             // phần nhỏ nhất đọc riêng được
	m.fifo_words = min(fifo_words(L, &cost->timing, bytes), m.fifo_depth);
	for(uint32_t i = 0; i < plan.n_tiles; i++){
		TileShape s = tile_at(&plan, i);
		m.ifmap_rd += ifmap_reads(&s, bytes, aligned);   // ifmap loader: một cửa sổ cho mỗi hàng PE
		m.wgt_rd += weight_reads(&s, bytes, aligned);    // weight loader: K byte cho mỗi cột PE
		m.sram_rd_bytes += (uint64_t)unit * (ifmap_reads(&s, unit, aligned) + weight_reads(&s, unit, aligned));
		if(s.kind != TK_CONV_GAP) m.sram_wr_bytes += s.n_out;   // fmap_writer; GAP cộng dồn vào thanh ghi, không ghi SRAM
	}
	if(plan.n_tiles > 0) m.sram_rd_bytes += 4u * bias_reads(&plan, hw, &cost->timing);   // bias 32 bit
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
		tot.back_cycles += m.back_cycles;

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
	uint32_t bytes = read_bytes(hw, &cost->timing);
	tot.est_lut = cost->base_ctrl_lut + pes * cost->lut_per_pe + bytes * cost->lut_per_rd_byte;
	tot.est_dsp = cost->base_dsp + pes * cost->dsp_per_pe;
	// BRAM: đếm block theo từng bộ nhớ của RTL (mỗi bộ nhớ chiếm số block nguyên)
	if(cost->bram_block_kbit > 0.0){
		uint32_t blk_bytes = (uint32_t)(cost->bram_block_kbit * 1024.0 / 8.0);    // 1024 byte với M9K
		// FIFO một lane: v0 là feeder_depth từ 8 bit; v1 là feeder_depth / 4 từ, mỗi từ bytes byte. M9K rộng nhất 36 bit x 256
		uint32_t fifo = (bytes == 1) ? ceil_div(hw->feeder_depth, blk_bytes)
		                             : ceil_div(8 * bytes, 36) * ceil_div(hw->feeder_depth / 4u, 256);
		// Mỗi bank SRAM chia thành bytes mảnh rộng 8 bit để đọc được bytes byte một lúc
		uint32_t n = 2 * bytes * ceil_div(ceil_div(hw->ifmap_depth, bytes), blk_bytes)   // 2 bank ifmap (ping-pong)
		           + 2 * bytes * ceil_div(ceil_div(hw->wgt_depth, bytes), blk_bytes)     // 2 bank weight
		           + ceil_div((uint32_t)hw->bias_depth * 4, blk_bytes)                   // bias 32 bit
		           + (hw->pe_rows + hw->pe_cols) * fifo;                                 // FIFO mỗi lane feeder
		// shift_mem thêm 1 M9K cho cổng đọc của cột 0, trừ khi C là lũy thừa của 2. Đo: C = 3, 5, 7 có; C = 4, 8 không
		uint32_t shift_port = (hw->pe_cols & (hw->pe_cols - 1u)) ? 1u : 0u;
		tot.est_bram_blocks = n + (uint32_t)ceil(cost->bram_misc_blocks) + shift_port + skew_blocks(hw->pe_rows, hw->pe_cols);
	}

	// Công suất (mW): tĩnh + I/O + động theo số PE và số byte đọc, tỉ lệ với tần số (hệ số lấy tại f_ref)
	double f_scale = (cost->f_ref_hz > 0.0) ? (double)hw->clk_hz / cost->f_ref_hz : 0.0;
	tot.avg_power_mw = cost->p_static_mw + cost->p_io_mw + (cost->p_dyn_base_mw + pes * cost->p_dyn_per_pe_mw + bytes * cost->p_dyn_per_rd_byte_mw) * f_scale;
	
	// Năng lượng mỗi lần suy luận (uJ): mW * ms = uJ
	tot.energy_uj = tot.avg_power_mw * tot.latency_ms;

	return tot;
}

// Năng lượng lúc rảnh trên FPGA: phần tĩnh và I/O luôn có; phần động chỉ có khi xung nhịp còn chạy
IdleEnergy idle_fpga(const TotalPPA* x, const HwParams* hw, const CostTable* cost, double period_ms){
	uint32_t pes = (uint32_t)hw->pe_rows * hw->pe_cols;
	uint32_t bytes = read_bytes(hw, &cost->timing);
	double p_static = cost->p_static_mw + cost->p_io_mw;
	double p_clock = cost->p_idle_base_mw + pes * cost->p_idle_per_pe_mw + bytes * cost->p_idle_per_rd_byte_mw;

	IdleEnergy z;
	z.idle_ms = max(period_ms - x->latency_ms, 0.0);
	z.e_clk_off_uj = p_static * z.idle_ms;      // mW * ms = uJ
	z.e_clk_on_uj = z.e_clk_off_uj + p_clock * ((double)hw->clk_hz / cost->f_ref_hz) * z.idle_ms;
	return z;
}

// Năng lượng lúc rảnh trên sky130: rò luôn có; chân xung nhịp của flip-flop và macro chỉ tốn khi xung nhịp còn chạy.
// Cây xung nhịp chạy y như lúc tính nên phần của nó bằng e_ck_pj - e_ff_pin_pj; chưa có e_ck_pj thì bỏ qua (cận dưới)
IdleEnergy idle_asic(const TotalPPA* x, const AsicPPA* y, const HwParams* hw, const AsicCost* a, double n_ff, double period_ms){
	double leak_nw = y->n_macro * a->macro_leak_nw + a->logic_leak_nw;
	double tree_pj = has_value(a->e_ck_pj) ? a->e_ck_pj - a->e_ff_pin_pj : 0.0;
	double cycle_pj = n_ff * (a->e_ff_idle_pj + tree_pj) + y->n_macro * a->e_idle_pj;

	IdleEnergy z;
	z.idle_ms = max(period_ms - x->latency_ms, 0.0);
	double idle_cycles = z.idle_ms * 1e-3 * (double)hw->clk_hz;
	z.e_clk_off_uj = leak_nw * z.idle_ms * 1e-6;    // nW * ms = pJ
	z.e_clk_on_uj = z.e_clk_off_uj + cycle_pj * idle_cycles * 1e-6;
	return z;
}

// Diện tích và năng lượng ASIC. Ô nào dùng hệ số NOT_MEASURED thì kết quả cũng là NOT_MEASURED.
AsicPPA eval_asic(const LayerConfig* layers, int n_layers, const HwParams* hw, const TotalPPA* x, const TimingProfile* p, const AsicCost* a, double n_ff){
	const double PJ_TO_UJ = 1e-6;
	const double NW_MS_TO_UJ = 1e-6;      // 1 nW * 1 ms = 1 pJ
	const double UM2_TO_MM2 = 1e-6;
	AsicPPA y = {};
	uint32_t pes = (uint32_t)hw->pe_rows * hw->pe_cols;
	uint32_t lanes = (uint32_t)hw->pe_rows + hw->pe_cols;

	uint32_t bytes = read_bytes(hw, p);
	uint32_t word_macros = ceil_div(bytes, 4);     // RTL v1, v2: số macro 32 bit ghép thành một từ FIFO

	// Số macro của FIFO. v0: gom macro_lanes lane 8 bit vào 1 macro một cổng, vì nạp xong mới tính.
	// v1, v2: mỗi lane rộng bytes byte nên có macro riêng, loại hai cổng vì vừa nạp ô sau vừa tính ô trước.
	uint32_t fifo_macros;
	if(bytes == 1){
		uint32_t groups = ceil_div(hw->pe_rows, a->macro_lanes) + ceil_div(hw->pe_cols, a->macro_lanes);
		fifo_macros = groups * ceil_div(hw->feeder_depth * a->macro_lanes, a->macro_bytes);
	}else{
		fifo_macros = lanes * word_macros * ceil_div(ceil_div(hw->feeder_depth, word_macros), a->fifo_macro_bytes);
		y.n_fifo_macro = fifo_macros;
	}
	// Mỗi bank ifmap, weight chia thành n_part mảnh đọc song song. v0, v1: mảnh 8 bit có địa chỉ riêng. v2: mảnh 32 bit
	uint32_t n_part = p->aligned ? word_macros : bytes;
	y.n_macro = 2 * n_part * ceil_div(ceil_div(hw->ifmap_depth, n_part), a->macro_bytes)
	          + 2 * n_part * ceil_div(ceil_div(hw->wgt_depth, n_part), a->macro_bytes)
	          + ceil_div((uint32_t)hw->bias_depth * 4, a->macro_bytes)
	          + fifo_macros;

	// Số lần truy cập macro. v0, v1: mỗi lần nạp đọc cả bytes mảnh; v2: chỉ đọc mảnh 32 bit có byte cần dùng.
	// Sau đó ghi một từ rộng bytes byte vào FIFO; bias đọc cả từ 32 bit.
	// Đọc FIFO: v0 mỗi bước k đọc mọi macro có lane đang dùng; v1, v2 mỗi từ chỉ đọc một lần rồi tách ra từng byte.
	for(int i = 0; i < n_layers; i++){
		LayerPlan plan = plan_layer(&layers[i], hw);
		if(plan.n_tiles > 0) y.sram_rd += bias_reads(&plan, hw, p);
		for(uint32_t j = 0; j < plan.n_tiles; j++){
			TileShape s = tile_at(&plan, j);
			uint32_t loads = ifmap_reads(&s, bytes, p->aligned) + weight_reads(&s, bytes, p->aligned);
			y.sram_rd += p->aligned ? ifmap_reads(&s, 4, true) + weight_reads(&s, 4, true) : loads * bytes;
			if(bytes == 1){
				y.fifo_wr += loads;
				y.fifo_rd += s.k * (ceil_div(s.ru, a->macro_lanes) + ceil_div(s.cu, a->macro_lanes));
			}else{
				y.fifo_wr += loads * word_macros;
				y.fifo_rd += loads * word_macros;
			}
		}
	}
	y.sram_wr = x->sram_wr_bytes;
	uint64_t busy = y.sram_rd + y.sram_wr + y.fifo_rd + y.fifo_wr;
	uint64_t idle = x->total_cycles * y.n_macro - busy;   // số (macro x chu kỳ) không truy cập

	y.area_macro_mm2 = ((y.n_macro - y.n_fifo_macro) * a->macro_area_um2 + y.n_fifo_macro * a->fifo_macro_area_um2) * UM2_TO_MM2;
	y.area_logic_mm2 = (a->a0_um2 + a->a1_um2 * pes + a->a2_um2 * lanes) * UM2_TO_MM2;
	y.area_mm2 = y.area_macro_mm2 + y.area_logic_mm2;

	double ff_cycles = n_ff * (double)x->total_cycles;
	y.e_sram_uj = (y.sram_rd * a->e_rd_pj + y.sram_wr * a->e_wr_pj) * PJ_TO_UJ;
	y.e_fifo_uj = (y.fifo_rd * a->e_rd_pj + y.fifo_wr * a->e_wr_pj) * PJ_TO_UJ;
	y.e_idle_uj = idle * a->e_idle_pj * PJ_TO_UJ;
	y.e_sram_leak_uj = y.n_macro * a->macro_leak_nw * x->latency_ms * NW_MS_TO_UJ;
	y.e_ff_pin_uj = ff_cycles * a->e_ff_pin_pj * PJ_TO_UJ;
	y.e_mac_uj = (double)x->total_macs * a->e_mac_pj * PJ_TO_UJ;
	y.e_ck_uj = ff_cycles * a->e_ck_pj * PJ_TO_UJ;
	y.e_logic_leak_uj = a->logic_leak_nw * x->latency_ms * NW_MS_TO_UJ;

	y.energy_uj = y.e_sram_uj + y.e_fifo_uj + y.e_idle_uj + y.e_sram_leak_uj + y.e_mac_uj + y.e_ck_uj + y.e_logic_leak_uj;
	y.avg_power_mw = x->latency_ms > 0.0 ? y.energy_uj / x->latency_ms : NOT_MEASURED;

	// Cận dưới: cộng các ô đã có số. Chưa có e_ck đầy đủ thì tạm lấy phần flip-flop.
	double clock_uj = has_value(y.e_ck_uj) ? y.e_ck_uj : y.e_ff_pin_uj;
	const double parts[] = {
		y.e_sram_uj, 
		y.e_fifo_uj, 
		y.e_idle_uj, 
		y.e_sram_leak_uj, 
		y.e_mac_uj, 
		clock_uj, 
		y.e_logic_leak_uj
	};
	for(double part : parts){
		if(has_value(part)) y.e_known_uj += part;
	}
	return y;
}