`default_nettype none

module cnn1d_wrapper #(
	parameter VERSION = 2,
	parameter ARRAY_ROWS = 4, ARRAY_COLS = 4,
	parameter IFMAP_MEM_DEPTH = 4096,
	parameter WGT_MEM_DEPTH = 16384,
	parameter FEEDER_DEPTH = 1024,
	parameter COUT_MAX = 64,
	parameter DATA_W = 8,
	parameter ACC_W = 32,
	parameter BIAS_DEPTH = 256
)(
	// cnn1d_ahbl_if
	input wire HCLK, HRESETn,
	input wire HSEL,
	input wire [17:0] HADDR,
	input wire [1:0] HTRANS,
	input wire HWRITE,
	input wire [2:0] HSIZE,
	input wire HREADY,
	input wire [31:0] HWDATA,
	
	output wire [31:0] HRDATA,
	output wire HREADYOUT, HRESP,
	output wire o_irq
);

	localparam ADDR_WIDTH = 18;
	localparam DATA_WIDTH = 32;

	wire i_reset = ~HRESETn;
	wire core_clk; // xung của lõi, ngừng khi rảnh

	// ahbl_if <-> csr
	wire csr_wr_en, access_err, busy, x_swap, w_swap, cg_bypass;
	wire [7:0] csr_addr;
	wire [31:0] csr_wdata, csr_rdata;

	// ahbl_if <-> byte_split
	wire split_valid, split_write, split_done;
	wire [2:0] split_region;
	wire [15:0] split_addr;
	wire [1:0] split_size;
	wire [31:0] split_wdata, split_rdata;

	// csr <-> layer_top
	wire layer_start, pool_en, gap_en, relu_en;
	wire [3:0] flags;
	wire [15:0] out_len, cout, k_len, window_step, pad_next;
	wire [15:0] w_base, b_base, row_len, row_skip;
	wire core_busy, core_done, core_err, core_cfg_err;
	wire ifmap_read_bank, wgt_read_bank;

	// byte_split <-> layer_top
	wire x_wr_en, w_wr_en, bias_wr_en, shift_wr_en;
	wire [15:0] x_wr_addr, w_wr_addr, bias_wr_addr, shift_wr_addr;
	wire [7:0] x_wr_data, w_wr_data, shift_wr_data;
	wire [31:0] bias_wr_data;
	wire dbg_rd_en, dbg_rd_valid;
	wire [15:0] dbg_rd_addr, gap_rd_idx, gap_rd_data;
	wire [7:0] dbg_rd_data;

	// cnn1d_ahbl_if
	cnn1d_ahbl_if #(
		.IFMAP_MEM_DEPTH(IFMAP_MEM_DEPTH),
		.WGT_MEM_DEPTH(WGT_MEM_DEPTH),
		.COUT_MAX(COUT_MAX),
		.BIAS_DEPTH(BIAS_DEPTH),
		.ADDR_WIDTH(ADDR_WIDTH),
		.DATA_WIDTH(DATA_WIDTH)
	) u_ahbl_if(
		.i_clk(HCLK), 
		.i_reset(i_reset),

		.HSEL          (HSEL),
		.HADDR         (HADDR),
		.HTRANS        (HTRANS),
		.HWRITE        (HWRITE),
		.HSIZE         (HSIZE),
		.HREADY        (HREADY),
		.HWDATA        (HWDATA),
		.HRDATA        (HRDATA),
		.HREADYOUT     (HREADYOUT),
		.HRESP         (HRESP),

		.o_csr_wr_en(csr_wr_en),
		.o_csr_addr(csr_addr),
		.o_csr_wdata(csr_wdata),
		.i_csr_rdata(csr_rdata),
		.o_access_err(access_err),
		.i_busy(busy),
		.i_swap(x_swap | w_swap),

		.o_split_valid(split_valid),
		.o_split_write(split_write),
		.o_split_region(split_region),
		.o_split_addr(split_addr),
		.o_split_size(split_size),
		.o_split_wdata(split_wdata),
		.i_split_done(split_done),
		.i_split_rdata(split_rdata)
	);

	// cnn1d_csr
	cnn1d_csr #(
		.VERSION(VERSION),
		.ARRAY_ROWS(ARRAY_ROWS),
		.ARRAY_COLS(ARRAY_COLS),
		.IFMAP_MEM_DEPTH(IFMAP_MEM_DEPTH),
		.WGT_MEM_DEPTH(WGT_MEM_DEPTH),
		.FEEDER_DEPTH(FEEDER_DEPTH),
		.COUT_MAX(COUT_MAX),
		.BIAS_DEPTH(BIAS_DEPTH)
	) u_csr(
		.i_clk(HCLK),
		.i_reset(i_reset),

		.i_csr_wr_en(csr_wr_en),
		.i_csr_addr(csr_addr),
		.i_csr_wdata(csr_wdata),
		.o_csr_rdata(csr_rdata),
		.o_cg_bypass(cg_bypass),
		.i_access_err(access_err),
		.o_busy(busy),
		.o_irq(o_irq),

		.o_layer_start(layer_start),
		.o_x_swap(x_swap),
		.o_w_swap(w_swap),
		.o_out_len(out_len),
		.o_cout(cout),
		.o_k_len(k_len),
		.o_window_step(window_step),
		.o_pad_next(pad_next),
		.o_pool_en(pool_en),
		.o_gap_en(gap_en),
		.o_flags(flags),
		.o_relu_en(relu_en),
		.o_w_base(w_base),
		.o_b_base(b_base),
		.o_row_len(row_len),
		.o_row_skip(row_skip),
		.i_core_busy(core_busy),
		.i_core_done(core_done),
		.i_core_err(core_err),
		.i_core_cfg_err(core_cfg_err),
		.i_ifmap_read_bank(ifmap_read_bank),
		.i_wgt_read_bank(wgt_read_bank)
	);

	// cnn1d byte split
	cnn1d_byte_split #(
		.COUT_MAX(COUT_MAX)
	) u_byte_split(
		.i_clk(HCLK), .i_reset(i_reset),

		.i_req_valid(split_valid),
		.i_req_write(split_write),
		.i_req_region(split_region),
		.i_req_addr(split_addr),
		.i_req_size(split_size),
		.i_req_wdata(split_wdata),
		.o_done(split_done),
		.o_rdata(split_rdata),

		.i_dbg_rd_valid(dbg_rd_valid),
		.i_dbg_rd_data(dbg_rd_data),
		.o_dbg_rd_en(dbg_rd_en),
		.o_dbg_rd_addr(dbg_rd_addr),
		.o_x_wr_en(x_wr_en),
		.o_x_wr_addr(x_wr_addr),
		.o_x_wr_data(x_wr_data),
		.o_w_wr_en(w_wr_en),
		.o_w_wr_addr(w_wr_addr),
		.o_w_wr_data(w_wr_data),
		.o_bias_wr_en(bias_wr_en),
		.o_bias_wr_addr(bias_wr_addr),
		.o_bias_wr_data(bias_wr_data),
		.o_shift_wr_en(shift_wr_en),
		.o_shift_wr_addr(shift_wr_addr),
		.o_shift_wr_data(shift_wr_data),
		.i_gap_rd_data(gap_rd_data),
		.o_gap_rd_idx(gap_rd_idx)
	);

	// Cắt xung lõi khi rảnh: mở lúc bận, lúc truy cập bộ nhớ, lúc đổi bank và thêm 4 chu kỳ đuôi.
	// Bộ đếm đuôi chạy bằng HCLK, vì core_clk có thể đang ngừng.
	wire core_active = busy | split_valid;
	reg [2:0] tail_cnt_q;
	always @(posedge HCLK or posedge i_reset) begin
		if(i_reset) begin
			tail_cnt_q <= 3'd0;
		end else if(core_active) begin
			tail_cnt_q <= 3'd4;
		end else if(tail_cnt_q != 3'd0) begin
			tail_cnt_q <= tail_cnt_q - 3'd1;
		end
	end

	wire cg_en = core_active | x_swap | w_swap | (tail_cnt_q != 3'd0) | cg_bypass;

	icg_cell u_icg(
		.i_clk(HCLK),
		.i_en(cg_en),
		.i_test_en(1'b0),
		.o_gclock(core_clk)
	);

	// conv1d layer top
	conv1d_layer_top #(
		.DATA_W(DATA_W),
		.ACC_W(ACC_W),
		.ARRAY_ROWS(ARRAY_ROWS),
		.ARRAY_COLS(ARRAY_COLS),
		.IFMAP_MEM_DEPTH(IFMAP_MEM_DEPTH),
		.WGT_MEM_DEPTH(WGT_MEM_DEPTH),
		.FEEDER_DEPTH(FEEDER_DEPTH),
		.COUT_MAX(COUT_MAX),
		.BIAS_DEPTH(BIAS_DEPTH)
	) u_layer_top(
		.i_clk(core_clk), .i_reset(i_reset),

		.i_x_wr_en(x_wr_en),
		.i_x_wr_addr(x_wr_addr),
		.i_x_wr_data(x_wr_data),
		.i_x_swap(x_swap),
		.i_w_wr_en(w_wr_en),
		.i_w_wr_addr(w_wr_addr),
		.i_w_wr_data(w_wr_data),
		.i_w_swap(w_swap),
		.i_bias_wr_en(bias_wr_en),
		.i_bias_wr_addr(bias_wr_addr),
		.i_bias_wr_data(bias_wr_data),
		.i_shift_wr_en(shift_wr_en),
		.i_shift_wr_addr(shift_wr_addr),
		.i_shift_wr_data(shift_wr_data),

		.i_layer_start(layer_start),
		.i_out_len(out_len),
		.i_cout(cout),
		.i_k_len(k_len),
		.i_window_step(window_step),
		.i_pool_en(pool_en),
		.i_gap_en(gap_en),
		.i_pad_next(pad_next),
		.i_flags(flags),
		.i_relu_en(relu_en),
		.i_w_base(w_base),
		.i_b_base(b_base),
		.i_row_len(row_len),
		.i_row_skip(row_skip),

		.i_gap_rd_idx(gap_rd_idx),
		.o_gap_rd_data(gap_rd_data),

		.i_dbg_rd_en(dbg_rd_en),
		.i_dbg_rd_addr(dbg_rd_addr),
		.o_dbg_rd_data(dbg_rd_data),
		.o_dbg_rd_valid(dbg_rd_valid),

		.o_busy(core_busy),
		.o_done(core_done),
		.o_err(core_err),
		.o_cfg_err(core_cfg_err),
		.o_ifmap_read_bank(ifmap_read_bank),
		.o_wgt_read_bank(wgt_read_bank)
	);
endmodule

`default_nettype wire
