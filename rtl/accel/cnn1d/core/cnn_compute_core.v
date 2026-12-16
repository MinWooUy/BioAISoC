`default_nettype none
// Dùng tích hợp conv1d
module cnn_compute_core #(
	parameter DATA_W = 8,
	parameter ACC_W = 32,
	parameter ARRAY_ROWS = 3,
	parameter ARRAY_COLS = 3,
	parameter ROW_W = (ARRAY_ROWS <= 1) ? 1 : $clog2(ARRAY_ROWS + 1),
	parameter COL_W = (ARRAY_COLS <= 1) ? 1 : $clog2(ARRAY_COLS + 1)
)(
	input wire i_clk,
	input wire i_reset,
	
	// Điều khiển và cấu hình
	input wire i_start,
	// Kích thước của tile vào mảng trước nhất, conv1d_tile_top giữ ổn định tới o_drain_start
	input wire [ROW_W-1:0] i_active_rows,
	input wire [COL_W-1:0] i_active_cols,
	
	// Chạy liên tiếp (conv), xem cnn_control_fsm
	input wire i_stream,
	input wire i_issue,
	input wire i_more,
	input wire i_drain_free,
	input wire i_pass_start, i_pass_out,
	output wire o_pass_tail,
	output wire o_drain_start,
	
	// IFMAP stream đã được skew từ IFMAP feeder
	input wire [ARRAY_ROWS*DATA_W-1:0] i_ifm_data,
	input wire [ARRAY_ROWS-1:0] i_ifm_valid,
	input wire [ARRAY_ROWS-1:0] i_ifm_first,
	input wire [ARRAY_ROWS-1:0] i_ifm_last,
	
	// WEIGHT stream đã được skew từ Weight feeder
	input wire [ARRAY_COLS*DATA_W-1:0] i_wgt_data,
	input wire [ARRAY_COLS-1:0] i_wgt_valid,
	input wire [ARRAY_COLS-1:0] i_wgt_first,
	input wire [ARRAY_COLS-1:0] i_wgt_last,

	//------
	// PSM
	//------
	input wire i_preload_mode,
	input wire [ACC_W-1:0] i_bias_rd_data,
	//Drain stream
	input wire i_drain_ready,
	output wire o_drain_valid,
	output wire [COL_W-1:0] o_drain_idx,
	output wire [ARRAY_ROWS*ACC_W-1:0] o_drain_vec,

	// Start cho các feeder bên ngoài
	output wire o_feeder_start,
	output wire o_bias_rd_en,
	output wire [COL_W-1:0] o_bias_rd_idx,

	// Kết quả tile
	output wire [ARRAY_ROWS*ARRAY_COLS*ACC_W-1:0] o_tile,
	output wire o_tile_valid,
	
	// Trạng thái
	output wire o_busy,
	output wire o_done,
	output wire [2:0] o_state_dbg
);

	// ---------
	// Controller signal
	// ---------
	wire feeder_start;
	wire psm_clr;
	wire sa_tile_done;
	wire psm_capture_done;
	wire drain_shift;

	// preload signal
	wire preload_start, preload_done, preload_shift;
	wire[ARRAY_ROWS*ACC_W-1:0] preload_vec;
	
	assign o_feeder_start = feeder_start;
	// synthesis translate_off
	reg drain_shift_q;
	always @(posedge i_clk) drain_shift_q <= drain_shift;
	// synthesis translate_on
	
	// ---------
	// Controller FSM
	// ---------
	cnn_control_fsm u_controller(
		.i_clk(i_clk),
		.i_reset(i_reset),
		
		.i_start(i_start),
		.i_sa_tile_done(sa_tile_done),
		.i_psm_capture_done(psm_capture_done),
		.i_preload_done(preload_done),

		.i_stream(i_stream),
		.i_issue(i_issue),
		.i_more(i_more),
		.i_drain_free(i_drain_free),
		.i_pass_out(i_pass_out),
		.o_drain_start(o_drain_start),

		.o_preload_start(preload_start),
		.o_feeder_start(feeder_start),
		.o_psm_clr(psm_clr),
		
		.busy(o_busy),
		.done(o_done),
		.state_dbg(o_state_dbg)
	);
	
	// ---------
	// Systolic array
	// ---------
	wire [ARRAY_ROWS*ARRAY_COLS*ACC_W-1:0] sa_scan_taps;
	wire [ARRAY_ROWS*ARRAY_COLS-1:0] sa_capture_done;
	wire [ARRAY_ROWS*DATA_W-1:0] sa_out_image;
	wire [ARRAY_COLS*DATA_W-1:0] sa_out_weight;
	
	pe_array #(
		.DATA_W(DATA_W),
		.ACC_W(ACC_W),
		.ARRAY_ROWS(ARRAY_ROWS),
		.ARRAY_COLS(ARRAY_COLS)
	) u_sa(
		.i_clk(i_clk),
		.i_reset(i_reset),
		
		.i_clear_acc(1'b0),
		.i_scan_en(drain_shift | preload_shift),
		.i_swap_en(i_stream),
		.i_preload(preload_vec),
		
		// IFMAP stream
		.i_act_valid(i_ifm_valid),
		.i_act_first(i_ifm_first),
		.i_act_last(i_ifm_last),
		
		// Weight stream
		.i_wgt_valid(i_wgt_valid),
		.i_wgt_first(i_wgt_first),
		.i_wgt_last(i_wgt_last),
		
		.i_image(i_ifm_data),
		.i_weight(i_wgt_data),

		.o_scan_out(sa_scan_taps),
		.o_capture_done(sa_capture_done),
		
		.o_image(sa_out_image),
		.o_weight(sa_out_weight)
	);
	
	// ---------
	// Select SA Tile done
	//
	// last active PE:
	// PE[active_rows-1][active_cols-1]
	//
	// index:
	// (active_rows-1)*ARRAY_COLS + (active_cols-1)
	// ---------
	reg sa_tile_done_sel;
	
	always @(*) begin
		sa_tile_done_sel = 1'b0;
		
		if((i_active_rows != {ROW_W{1'b0}}) && (i_active_rows <= ARRAY_ROWS) && (i_active_cols != {COL_W{1'b0}}) && (i_active_cols <= ARRAY_COLS)) begin
			sa_tile_done_sel = sa_capture_done[((i_active_rows - 1'b1)*ARRAY_COLS) + (i_active_cols - 1'b1)];
		end
	end
	
	assign sa_tile_done = sa_tile_done_sel;
	
	// ---------
	// Partial Sum Manager
	// ---------
	partial_sum_manager #(
		.ACC_W(ACC_W),
		.ARRAY_ROWS(ARRAY_ROWS),
		.ARRAY_COLS(ARRAY_COLS),
		.ROW_W(ROW_W),
		.COL_W(COL_W)
	) u_psm(
		.i_clk(i_clk),
		.i_reset(i_reset),
		
		.i_clr(psm_clr),
		.i_drain_start(o_drain_start),
		.i_stream(i_stream),
		.i_pass_start(i_pass_start),
		.o_pass_tail(o_pass_tail),
		
		.i_active_rows(i_active_rows),
		.i_active_cols(i_active_cols),
		
		.i_scan_taps(sa_scan_taps),
		.i_drain_ready(i_drain_ready),

		.i_preload_start(preload_start),
		.i_preload_mode(i_preload_mode),
		.i_bias_rd_data(i_bias_rd_data),

		.o_bias_rd_en(o_bias_rd_en),
		.o_bias_rd_idx(o_bias_rd_idx),
		.o_preload_shift(preload_shift),
		.o_preload_vec(preload_vec),
		.o_preload_done(preload_done),
		.o_drain_valid(o_drain_valid),
		.o_drain_idx(o_drain_idx),
		.o_drain_vec(o_drain_vec),
		.o_drain_shift(drain_shift),

		.o_tile(o_tile),
		.o_tile_valid(o_tile_valid),
		.o_capture_done(psm_capture_done)
	);

endmodule
`default_nettype wire
