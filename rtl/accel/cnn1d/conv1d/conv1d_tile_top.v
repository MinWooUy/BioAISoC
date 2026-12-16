`default_nettype none
// conv1d_tile_top
// 
// 	 tensor_pingpong_buffer  <- raw X, mỗi hàng RD_BYTES byte
// 
// 	 conv1d_ifmap_feeder_top
// 		 conv1d_ifmap_loader
// 			AGU
// 		 ifmap_feeder
// 
// 	 tensor_pingpong_buffer  <- packed W, mỗi hàng RD_BYTES byte
// 
// 	 conv1d_weight_feeder_top
// 		 conv1d_weight_loader
// 			AGU
// 		 weight_feeder
// 
// 	 cnn_compute_core
//    	cnn_control_fsm
//     	pe_array
//     	partial_sum_manager

module conv1d_tile_top #(
	parameter POST_ENABLE = 0, // opt-in INT32 -> INT8 post processing
	parameter DATA_W = 8,
	parameter ACC_W = 32,
	
	parameter ADDR_W = 16,
	parameter CFG_W = 16,
	
	parameter IFMAP_MEM_DEPTH = 1024,
	parameter WGT_MEM_DEPTH = 1024,
	
	parameter FEEDER_DEPTH = 1024,
	parameter K_W = 16,
	
	parameter ARRAY_ROWS = 3,
	parameter ARRAY_COLS = 3,

	// Số byte đọc từ mỗi SRAM mỗi chu kỳ: 4, 8 hoặc 16. Không nhỏ hơn cạnh lớn của mảng thì
	// nạp một tile không lâu hơn tính nó (K chu kỳ), nên nạp không thành nút thắt.
	parameter RD_BYTES = (ARRAY_ROWS <= 4 && ARRAY_COLS <= 4) ? 4 : (ARRAY_ROWS <= 8 && ARRAY_COLS <= 8) ? 8 : 16,
	
	parameter ROW_W = (ARRAY_ROWS <= 1) ? 1 : $clog2(ARRAY_ROWS + 1),
	parameter COL_W = (ARRAY_COLS <= 1) ? 1 : $clog2(ARRAY_COLS + 1)
)(
	input wire i_clk,
	input wire i_reset,
	
	// =====================================================
	// TILE CONTROL
	// =====================================================
	input wire i_start,
	
	// K = Kw * Cin
	input wire [CFG_W-1:0] i_k_len,
	
	// stride * Cin
	input wire [ADDR_W-1:0] i_window_step,
	
	// Window chia đoạn (dilation), xem conv1d_address_generating. Không đổi trong một layer
	input wire [CFG_W-1:0] i_row_len,
	input wire [ADDR_W-1:0] i_row_skip,
	
	// Dynamic physical tile size
	input wire [ROW_W-1:0] i_active_rows,
	input wire [COL_W-1:0] i_active_cols,
	
	// Base address trong SRAM
	input wire [ADDR_W-1:0] i_ifmap_base_addr,
	input wire [ADDR_W-1:0] i_wgt_base_addr,
	
	// =====================================================
	// CHẠY LIÊN TIẾP (i_stream = 1, dùng cho conv)
	// i_start là xung báo có tile mới; cấu hình của nó phải đứng yên tới khi o_accept = 1.
	// Trong khi tile trước đang tính thì tile sau được nạp sẵn vào FIFO, rồi vào mảng ngay khi
	// feeder rảnh và bias của nó đã ở trong PE; xả và hậu xử lý chạy nền. Các tile chạy liên tiếp phải cùng K,
	// và i_drain_ready phải luôn bằng 1.
	// i_stream = 0 (FC): mỗi lần một tile, nạp bias rồi mới tính.
	// =====================================================
	input wire i_stream,
	input wire i_drain_free,	// phần sau PSM đã rảnh, được xả tile mới
	input wire i_no_more,		// layer không còn tile nào sau các tile đã nhận
	output wire o_accept,		// xung: đã chốt cấu hình của tile
	output wire o_drain_start,	// xung: bắt đầu xả một tile đã tính xong
	
	// Vị trí của tile trong output: vào cùng cấu hình, ra cùng o_post_tile
	input wire [CFG_W-1:0] i_row_base,
	input wire [CFG_W-1:0] i_col_base,
	output wire [CFG_W-1:0] o_load_col_base,	// tile đang ở khâu nạp: bias của nó được nạp lúc xả tile cũ
	output reg [CFG_W-1:0] o_post_row_base,
	output reg [CFG_W-1:0] o_post_col_base,
	output reg [ROW_W-1:0] o_post_rows,
	output reg [COL_W-1:0] o_post_cols,
	
	// =====================================================
	// PSM: preload
	// =====================================================
	input wire i_preload_mode,
	input wire [ACC_W-1:0] i_bias_rd_data,
	// DRAIN STREAM: mỗi lần bắt tay = cột o_drain_idx(kênh col_base + idx), ARRAY_ROWS vị trí.
	// i_drain_ready = 1 cố định thì hành vi giống hệt bản cũ
	input wire i_drain_ready,
	output wire o_drain_valid,
	output wire [COL_W-1:0] o_drain_idx,
	output wire [ARRAY_ROWS*ACC_W-1:0] o_drain_vec,

	// =====================================================
	// IFMAP SRAM LOAD PORT
	// CPU / TB ghi raw input tensor vào write bank
	// trước khi accelerator chạy
	// =====================================================
	input wire i_ifmap_mem_wr_en,
	input wire [ADDR_W-1:0] i_ifmap_mem_wr_addr,
	input wire signed [DATA_W-1:0] i_ifmap_mem_wr_data,
	input wire i_ifmap_mem_swap,
	
	// =====================================================
	// WEIGHT SRAM LOAD PORT
	// =====================================================
	input wire i_wgt_mem_wr_en,
	input wire [ADDR_W-1:0] i_wgt_mem_wr_addr,
	input wire signed [DATA_W-1:0] i_wgt_mem_wr_data,
	input wire i_wgt_mem_swap,
	
	// =====================================================
	// PSM: RESULT
	// =====================================================
	// Bias RAM bên ngoài: địa chỉ = (cbase + col_base) + o_bias_rd_idx, đọc trễ 1 chu kỳ
	output wire o_bias_rd_en,
	output wire [COL_W-1:0] o_bias_rd_idx,
	output wire [ARRAY_ROWS*ARRAY_COLS*ACC_W-1:0] o_tile,
	output wire o_tile_valid,
	
	// =====================================================
	// STATUS
	// =====================================================
	output wire o_busy,
	output wire o_done,
	
	output wire [2:0] o_state_dbg,
	output wire [2:0] o_core_state_dbg,
	
	output wire [2:0] o_ifmap_loader_state,
	output wire [2:0] o_wgt_loader_state,
	
	// =====================================================
	// MEMORY DEBUG
	// =====================================================
	output wire o_ifmap_read_bank,
	output wire o_ifmap_write_bank,
	
	output wire o_wgt_read_bank,
	output wire o_wgt_write_bank,

  // Shift của các kênh thuộc tile ở o_post_col_base. Used only with POST_ENABLE=1, ACC_W=32.
  input wire [ARRAY_COLS*8-1:0] i_post_shift,
  input wire i_post_relu,
  output wire [ARRAY_ROWS*ARRAY_COLS*8-1:0] o_post_tile,
	output wire o_post_valid,

	// =====================================================
	// CONFIG ERROR
	// 1 khi tile bị từ chối: k_len == 0 hoặc k_len > FEEDER_DEPTH.
	// Tile không chạy, vẫn trả o_done. Giữ tới lần start hợp lệ tiếp theo.
	// Khi o_cfg_err = 1, o_tile/o_tile_valid là của tile TRƯỚC, không được dùng.
	// =====================================================
	output wire o_cfg_err,

	//======================================================
	// debug read của IFMap (Bank đọc). Chỉ dùng khi tile đang IDLE:
	// Host đọc lại output trung gian của Layer. Dữ liệu trả về sau 1 chu kỳ
	// ======================================================
	input wire i_dbg_rd_en,
	input wire [ADDR_W-1:0] i_dbg_rd_addr,
	output wire signed [DATA_W-1:0] o_dbg_rd_data,
	output wire o_dbg_rd_valid
);
	localparam BYTE_W = $clog2(RD_BYTES);
	localparam RD_WORDS = (RD_BYTES <= 4) ? 1 : RD_BYTES/4;   // mỗi từ 4 byte của một hàng có chân đọc riêng
	localparam FIFO_BYTES = FEEDER_DEPTH/4*RD_BYTES; // mỗi FIFO luôn có FEEDER_DEPTH/4 từ, vừa một khối M9K 36 bit

	reg cfg_err_q;
	assign o_cfg_err = cfg_err_q;

	// =====================================================
	// TILE FSM STATES
	// =====================================================
	localparam S_IDLE       = 3'd0;
	localparam S_LOAD_WAIT  = 3'd2;
	localparam S_CORE_START = 3'd3;
	localparam S_COMPUTE    = 3'd4;
	localparam S_DONE       = 3'd5;
	
	reg [2:0] state_q;
	
	assign o_state_dbg = state_q;
	assign o_busy = (state_q != S_IDLE) && (state_q != S_DONE);
	assign o_done = (state_q == S_DONE);
	
	// =====================================================
	// KHÂU NẠP: giữ một tile từ lúc nhận tới lúc vào mảng
	// Nhận tile thì chốt cấu hình, chu kỳ sau cho hai loader chạy.
	// =====================================================
	reg [CFG_W-1:0] k_len_q;
	reg [ADDR_W-1:0] window_step_q;
	reg [ROW_W-1:0] active_rows_q;
	reg [COL_W-1:0] active_cols_q;
	reg [ADDR_W-1:0] ifmap_base_addr_q;
	reg [ADDR_W-1:0] wgt_base_addr_q;
	reg [CFG_W-1:0] row_base_q;
	reg [CFG_W-1:0] col_base_q;
	
	reg pending;       // có tile chờ nhận
	reg ld_full;       // khâu nạp đang giữ một tile
	reg load_start_q;
	reg ifmap_load_done_seen;   // hai loader không nhất thiết done cùng cycle
	reg wgt_load_done_seen;
	
	wire ifmap_load_done;
	wire wgt_load_done;
	assign o_load_col_base = col_base_q;
	wire loaded = ld_full && (ifmap_load_done_seen || ifmap_load_done) && (wgt_load_done_seen || wgt_load_done);
	wire issue;                 // xung: tile ở khâu nạp vào mảng
	wire core_run = (o_core_state_dbg == 3'd2);   // core ở S_COMPUTE
	wire cfg_bad = (i_k_len == 0) || (i_k_len > FEEDER_DEPTH);
	
	assign o_accept = i_stream ? pending && !ld_full && (state_q == S_IDLE || (state_q == S_COMPUTE && core_run))
	                           : i_start && (state_q == S_IDLE);
	
	always @(posedge i_clk or posedge i_reset) begin
		if(i_reset) begin
			k_len_q <= {CFG_W{1'b0}};
			window_step_q <= {ADDR_W{1'b0}};
			active_rows_q <= {ROW_W{1'b0}};
			active_cols_q <= {COL_W{1'b0}};
			ifmap_base_addr_q <= {ADDR_W{1'b0}};
			wgt_base_addr_q <= {ADDR_W{1'b0}};
			row_base_q <= {CFG_W{1'b0}};
			col_base_q <= {CFG_W{1'b0}};
			
			pending <= 1'b0;
			ld_full <= 1'b0;
			load_start_q <= 1'b0;
			ifmap_load_done_seen <= 1'b0;
			wgt_load_done_seen <= 1'b0;
		end else begin
			load_start_q <= o_accept && !cfg_bad;
			
			if(i_start && i_stream) pending <= 1'b1;
			else if(o_accept) pending <= 1'b0;
			
			if(o_accept) begin
				k_len_q <= i_k_len;
				window_step_q <= i_window_step;
				active_rows_q <= i_active_rows;
				active_cols_q <= i_active_cols;
				ifmap_base_addr_q <= i_ifmap_base_addr;
				wgt_base_addr_q <= i_wgt_base_addr;
				row_base_q <= i_row_base;
				col_base_q <= i_col_base;
				
				ld_full <= !cfg_bad;
				ifmap_load_done_seen <= 1'b0;
				wgt_load_done_seen <= 1'b0;
			end else begin
				if(issue) ld_full <= 1'b0;
				if(ifmap_load_done) ifmap_load_done_seen <= 1'b1;
				if(wgt_load_done) wgt_load_done_seen <= 1'b1;
			end
		end
	end
	
	// =====================================================
	// HÀNG ĐỢI TILE ĐANG Ở TRONG MẢNG PE (tối đa 2)
	// Ngăn 0: tile vào trước (đang tính nốt), ngăn 1: tile vào sau.
	// Tile tính xong rời mảng thì vị trí và kích thước của nó đi theo phần xả, hậu xử lý, ghi.
	// =====================================================
	localparam INFO_W = 2*CFG_W + ROW_W + COL_W;
	wire [INFO_W-1:0] tile_in = {row_base_q, col_base_q, active_rows_q, active_cols_q};
	reg [INFO_W-1:0] slot0, slot1, post_info;
	reg [1:0] n_tile;
	wire slot0_free = (n_tile == 2'd0) || (n_tile == 2'd1 && o_drain_start);
	
	always @* {o_post_row_base, o_post_col_base, o_post_rows, o_post_cols} = post_info;
	
	always @(posedge i_clk or posedge i_reset) begin
		if(i_reset) begin
			n_tile <= 2'd0;
			slot0 <= {INFO_W{1'b0}};
			slot1 <= {INFO_W{1'b0}};
			post_info <= {INFO_W{1'b0}};
		end else begin
			n_tile <= n_tile + issue - o_drain_start;
			if(issue && slot0_free) slot0 <= tile_in;
			else if(o_drain_start) slot0 <= slot1;
			if(issue && !slot0_free) slot1 <= tile_in;
			if(o_drain_start) post_info <= slot0;
		end
	end
	
	// =====================================================
	// CHO TILE VÀO MẢNG (i_stream = 1)
	// Mỗi PE chỉ có một shadow, dùng lần lượt cho bias rồi cho kết quả:
	//   - lúc tile n vào PE: accumulator lấy bias n từ shadow, shadow nhận kết quả tile n-1 (cùng cạnh clock)
	//   - sau khi mọi PE đã tráo: một lượt dịch ARRAY_COLS bước đẩy kết quả n-1 ra và kéo bias n+1 vào
	// Mỗi tile vào mảng kéo theo đúng một lượt dịch. Tile chỉ được vào khi bias của nó đã nằm ở shadow.
	// Hết tile thì phát một xung first rỗng (flush) để tile cuối cũng được tráo ra shadow.
	// =====================================================
	wire core_start = (state_q == S_CORE_START);
	wire core_feeder_start;      // lệnh phát của core: 1 chu kỳ sau issue (i_stream = 1)
	reg flush_start, flush_q;    // cùng nhịp với core_feeder_start và với phần tử đầu ra khỏi FIFO
	reg flushed;                 // đã phát flush của layer này
	reg need_pass;               // tile vừa vào mảng chưa có lượt dịch
	reg bias_have;               // bias của tile kế đã hoặc sắp nằm ở shadow
	reg [CFG_W-1:0] since_feed;  // số chu kỳ kể từ lúc tile trước bắt đầu vào mảng, bão hòa
	wire feed_start = core_feeder_start || flush_start;
	wire feeder_free = (since_feed >= k_len_q);
	wire swapped = !feed_start && (since_feed >= ARRAY_ROWS + ARRAY_COLS);
	wire pass_tail;
	
	wire no_more = i_no_more && !pending && !ld_full;
	wire has_out = (n_tile == 2'd2) || flushed;
	wire pass_start = i_stream && core_run && need_pass && swapped && pass_tail
	                  && (ld_full || no_more) && (!has_out || i_drain_free);
	
	wire core_take = i_stream && loaded && (n_tile != 2'd2) && feeder_free && bias_have && pass_tail;
	wire flush_issue = i_stream && core_run && no_more && (n_tile == 2'd1) && !flushed && !need_pass && feeder_free && pass_tail;
	assign issue = i_stream ? core_take : core_start;
	
	always @(posedge i_clk or posedge i_reset) begin
		if(i_reset) begin
			since_feed <= {CFG_W{1'b1}};
			flush_start <= 1'b0;
			flush_q <= 1'b0;
			flushed <= 1'b0;
			need_pass <= 1'b0;
			bias_have <= 1'b0;
		end else begin
			if(feed_start) since_feed <= 1;
			else if(!(&since_feed)) since_feed <= since_feed + 1'b1;
			
			flush_start <= flush_issue;
			flush_q <= flush_start;
			
			if(state_q == S_IDLE) flushed <= 1'b0;
			else if(flush_issue) flushed <= 1'b1;
			
			if(core_start || core_take || flush_issue) need_pass <= 1'b1;
			else if(pass_start) need_pass <= 1'b0;
			
			if(pass_start) bias_have <= ld_full;
			else if(core_take) bias_have <= 1'b0;
		end
	end
	
	// =====================================================
	// IFMAP SRAM
	// =====================================================
	wire [RD_WORDS-1:0] ifmap_ld_rd_en;
	wire [ADDR_W-1:0] ifmap_ld_rd_addr;
	wire [RD_WORDS-1:0] ifmap_sram_rd_en = ifmap_ld_rd_en | {RD_WORDS{i_dbg_rd_en}};
	wire [ADDR_W-1:0] ifmap_sram_rd_addr = i_dbg_rd_en ? i_dbg_rd_addr : ifmap_ld_rd_addr;
	
	wire signed [RD_BYTES*DATA_W-1:0] ifmap_sram_rd_data;
	wire ifmap_sram_rd_valid;

	// Byte ở địa chỉ a nằm ở hàng a / RD_BYTES, vị trí a % RD_BYTES. Mỗi lần đọc lấy một hàng, chỉ mở những từ 4 byte cần dùng; ghi thì từng byte.
	tensor_pingpong_buffer #(
		.DATA_W(DATA_W),
		.WORD(RD_BYTES),
		.DEPTH(IFMAP_MEM_DEPTH/RD_BYTES),
		.ADDR_W(ADDR_W-BYTE_W)
	) u_ifmap_mem(
		.i_clk(i_clk),
		.i_reset(i_reset),
		.i_swap(i_ifmap_mem_swap),

		.i_wr_en({{(RD_BYTES-1){1'b0}}, i_ifmap_mem_wr_en} << i_ifmap_mem_wr_addr[BYTE_W-1:0]),
		.i_wr_addr(i_ifmap_mem_wr_addr[ADDR_W-1:BYTE_W]),
		.i_wr_data({RD_BYTES{i_ifmap_mem_wr_data}}),

		.i_rd_en(ifmap_sram_rd_en),
		.i_rd_addr(ifmap_sram_rd_addr[ADDR_W-1:BYTE_W]),
		.o_rd_data(ifmap_sram_rd_data),
		.o_rd_valid(ifmap_sram_rd_valid),

		.o_read_bank(o_ifmap_read_bank),
		.o_write_bank(o_ifmap_write_bank)
	);
	
	// Cổng debug trả về đúng một byte
	reg [BYTE_W-1:0] dbg_pos_q;
	always @(posedge i_clk) if(i_dbg_rd_en) dbg_pos_q <= i_dbg_rd_addr[BYTE_W-1:0];
	assign o_dbg_rd_data = ifmap_sram_rd_data[dbg_pos_q*DATA_W +: DATA_W];
	assign o_dbg_rd_valid = ifmap_sram_rd_valid;
	
	// =====================================================
	// WEIGHT SRAM
	// =====================================================
	wire [RD_WORDS-1:0] wgt_sram_rd_en;
	wire [ADDR_W-1:0] wgt_sram_rd_addr;
	
	wire signed [RD_BYTES*DATA_W-1:0] wgt_sram_rd_data;
	wire wgt_sram_rd_valid;
	
	// Xếp byte giống ifmap
	tensor_pingpong_buffer #(
		.DATA_W(DATA_W),
		.WORD(RD_BYTES),
		.DEPTH(WGT_MEM_DEPTH/RD_BYTES),
		.ADDR_W(ADDR_W-BYTE_W)
	) u_wgt_mem(
		.i_clk(i_clk),
		.i_reset(i_reset),
		.i_swap(i_wgt_mem_swap),

		.i_wr_en({{(RD_BYTES-1){1'b0}}, i_wgt_mem_wr_en} << i_wgt_mem_wr_addr[BYTE_W-1:0]),
		.i_wr_addr(i_wgt_mem_wr_addr[ADDR_W-1:BYTE_W]),
		.i_wr_data({RD_BYTES{i_wgt_mem_wr_data}}),

		.i_rd_en(wgt_sram_rd_en),
		.i_rd_addr(wgt_sram_rd_addr[ADDR_W-1:BYTE_W]),
		.o_rd_data(wgt_sram_rd_data),
		.o_rd_valid(wgt_sram_rd_valid),

		.o_read_bank(o_wgt_read_bank),
		.o_write_bank(o_wgt_write_bank)
	);
	
	// =====================================================
	// IFMAP FEEDER TOP SIGNALS
	// =====================================================
	wire ifmap_load_busy;
	wire ifmap_ready;
	wire ifmap_feed_done;
	
	wire [ARRAY_ROWS*DATA_W-1:0] ifmap_data;
	
	wire [ARRAY_ROWS-1:0] ifmap_valid;
	wire [ARRAY_ROWS-1:0] ifmap_first;
	wire [ARRAY_ROWS-1:0] ifmap_last;
	
	wire [ARRAY_ROWS-1:0] ifmap_mem_empty;
	
	// =====================================================
	// WEIGHT FEEDER TOP SIGNALS
	// =====================================================
	wire wgt_load_busy;
	wire wgt_ready;
	wire wgt_feed_done;
	
	wire [ARRAY_COLS*DATA_W-1:0] wgt_data;
	
	wire [ARRAY_COLS-1:0] wgt_valid;
	wire [ARRAY_COLS-1:0] wgt_first;
	wire [ARRAY_COLS-1:0] wgt_last;
	
	wire [ARRAY_COLS-1:0] wgt_mem_empty;
	
	// =====================================================
	// GLOBAL FEED LOCKSTEP
	// Chỉ khi cả IFMAP và Weight cùng sẵn sàng mới advance k
	// =====================================================
	wire global_feed_step;
	
	assign global_feed_step = ifmap_ready & wgt_ready;
	
	// =====================================================
	// CONV1D IFMAP FEEDER TOP
	// =====================================================
	conv1d_ifmap_feeder_top #(
		.DATA_W(DATA_W),
		.ADDR_W(ADDR_W),
		.CFG_W(CFG_W),
		
		.ARRAY_ROWS(ARRAY_ROWS),
		.ROW_W(ROW_W),
		
		.DEPTH(FIFO_BYTES),
		.RD_BYTES(RD_BYTES),
		.K_W(K_W)
	) u_ifmap_feeder_top(
		.i_clk(i_clk),
		.i_reset(i_reset),
		
		// Conv1D load
		.i_load_start(load_start_q),
		
		.i_base_addr(ifmap_base_addr_q),
		.i_k_len(k_len_q),
		.i_window_step(window_step_q),
		.i_row_len(i_row_len), .i_row_skip(i_row_skip),
		.i_active_rows(active_rows_q),
		
		.o_load_busy(ifmap_load_busy),
		.o_load_done(ifmap_load_done),
		
		// SRAM
		.o_sram_rd_en(ifmap_ld_rd_en),
		.o_sram_rd_addr(ifmap_ld_rd_addr),
		
		.i_sram_rd_data(ifmap_sram_rd_data),
		.i_sram_rd_valid(ifmap_sram_rd_valid),
		
		// Feed
		.i_feed_start(core_feeder_start),
		.i_flush(flush_q),
		.i_feed_step(global_feed_step),
		
		.o_ready(ifmap_ready),
		.o_feed_done(ifmap_feed_done),
		
		// SA stream
		.o_data(ifmap_data),
		.o_valid(ifmap_valid),
		.o_first(ifmap_first),
		.o_last(ifmap_last),
		
		.o_mem_empty(ifmap_mem_empty),
		.o_loader_state(o_ifmap_loader_state)
	);
	
	// =====================================================
	// CONV1D WEIGHT FEEDER TOP
	// =====================================================
	conv1d_weight_feeder_top #(
		.DATA_W(DATA_W),
		.ADDR_W(ADDR_W),
		.CFG_W(CFG_W),
		
		.ARRAY_COLS(ARRAY_COLS),
		
		.DEPTH(FIFO_BYTES),
		.RD_BYTES(RD_BYTES),
		.K_W(K_W),
		
		.COL_W(COL_W)
	) u_wgt_feeder_top(
		.i_clk(i_clk),
		.i_reset(i_reset),
		
		// Weight load
		.i_load_start(load_start_q),
		
		.i_base_addr(wgt_base_addr_q),
		.i_k_len(k_len_q),
		.i_active_cols(active_cols_q),
		
		.o_load_busy(wgt_load_busy),
		.o_load_done(wgt_load_done),
		
		// SRAM
		.o_sram_rd_en(wgt_sram_rd_en),
		.o_sram_rd_addr(wgt_sram_rd_addr),
		
		.i_sram_rd_data(wgt_sram_rd_data),
		.i_sram_rd_valid(wgt_sram_rd_valid),
		
		// Feed
		.i_feed_start(core_feeder_start),
		.i_flush(flush_q),
		.i_feed_step(global_feed_step),
		
		.o_ready(wgt_ready),
		.o_feed_done(wgt_feed_done),
		
		// SA stream
		.o_data(wgt_data),
		.o_valid(wgt_valid),
		.o_first(wgt_first),
		.o_last(wgt_last),
		
		.o_mem_empty(wgt_mem_empty),
		.o_loader_state(o_wgt_loader_state)
	);
	
	// =====================================================
	// CNN COMPUTE CORE
	// =====================================================
	wire core_busy;
	wire core_done;
	
	cnn_compute_core #(
		.DATA_W(DATA_W),
		.ACC_W(ACC_W),
		
		.ARRAY_ROWS(ARRAY_ROWS),
		.ARRAY_COLS(ARRAY_COLS),
		
		.ROW_W(ROW_W),
		.COL_W(COL_W)
	) u_compute_core(
		.i_clk(i_clk),
		.i_reset(i_reset),
		
		.i_start(core_start),
		
		.i_preload_mode(i_preload_mode),
		.i_bias_rd_data(i_bias_rd_data),
		.i_drain_ready(i_drain_ready),

		.i_active_rows(slot0[COL_W +: ROW_W]),
		.i_active_cols(slot0[0 +: COL_W]),
		
		.i_stream(i_stream),
		.i_issue(core_take),
		.i_more(!flushed || (n_tile == 2'd2)),
		.i_drain_free(i_drain_free),
		.i_pass_start(pass_start),
		.i_pass_out(pass_start && has_out),
		.o_pass_tail(pass_tail),
		.o_drain_start(o_drain_start),
		
		// IFMAP stream
		.i_ifm_data(ifmap_data),
		.i_ifm_valid(ifmap_valid),
		.i_ifm_first(ifmap_first),
		.i_ifm_last(ifmap_last),
		
		// Weight stream
		.i_wgt_data(wgt_data),
		.i_wgt_valid(wgt_valid),
		.i_wgt_first(wgt_first),
		.i_wgt_last(wgt_last),
		
		// Start external feeders
		.o_feeder_start(core_feeder_start),
		
		// Result
		.o_tile(o_tile),
		.o_tile_valid(o_tile_valid),
		.o_bias_rd_idx(o_bias_rd_idx),
		.o_bias_rd_en(o_bias_rd_en),
		.o_drain_valid(o_drain_valid),
		.o_drain_idx(o_drain_idx),
		.o_drain_vec(o_drain_vec),
		
		// Status
		.o_busy(core_busy),
		.o_done(core_done),
		.o_state_dbg(o_core_state_dbg)
	);
	
	// =====================================================
	// TILE FSM
	// =====================================================
	always @(posedge i_clk or posedge i_reset) begin
		if(i_reset) begin
			state_q <= S_IDLE;
			cfg_err_q <= 1'b0;
		end else begin
			case(state_q)
				
				// -----------------------------------------
				// IDLE
				// -----------------------------------------
				S_IDLE: begin
					if(o_accept) begin
						if(cfg_bad) begin
							cfg_err_q <= 1'b1;
							state_q <= S_DONE; // Done không chạy loader
						end else begin
							cfg_err_q <= 1'b0;
							state_q <= i_stream ? S_CORE_START : S_LOAD_WAIT;
						end
					end
				end
				
				// -----------------------------------------
				// Wait BOTH load paths (i_stream = 1: nạp chạy nền, không qua đây)
				// -----------------------------------------
				S_LOAD_WAIT: begin
					if(loaded) begin
						state_q <= S_CORE_START;
					end
				end
				
				// -----------------------------------------
				// Pulse start cho compute core
				// -----------------------------------------
				S_CORE_START: begin
					state_q <= S_COMPUTE;
				end
				
				// -----------------------------------------
				// Compute + drain
				// -----------------------------------------
				S_COMPUTE: begin
					if(core_done) begin
						state_q <= S_DONE;
					end
				end
				
				// -----------------------------------------
				// DONE
				// -----------------------------------------
				S_DONE: begin
					if(!i_start) begin
						state_q <= S_IDLE;
					end
				end
				
				default: begin
					state_q <= S_IDLE;
				end
				
			endcase
		end
	end

    generate if (POST_ENABLE) begin : g_post
        // o_tile_valid remains high after a capture. Trigger post only
        // on the new tile's rising edge, never on stale tile data.
        reg tile_valid_d;
        always @(posedge i_clk or posedge i_reset) begin
            if(i_reset) tile_valid_d<=0;
            else tile_valid_d<=o_tile_valid;
        end
        wire post_fire = o_tile_valid && !tile_valid_d;
        conv1d_post_process #(.ROWS(ARRAY_ROWS),.COLS(ARRAY_COLS),
            .ROW_W(ROW_W),.COL_W(COL_W)) u_post(
            .i_clk(i_clk),.i_reset(i_reset),
            .i_valid(post_fire),
            .i_tile(o_tile),.i_shift(i_post_shift),.i_relu(i_post_relu),
            .i_active_rows(o_post_rows),.i_active_cols(o_post_cols),
            .o_tile(o_post_tile),.o_valid(o_post_valid));
`ifndef SYNTHESIS
        initial if(ACC_W!=32) $fatal(1,"Post processing requires ACC_W=32");
`endif
    end else begin : g_no_post
        assign o_post_tile=0;
        assign o_post_valid=0;
    end endgenerate

	// synthesis translate_off
	// Hai điều khâu phát tile phải bảo đảm
	always @(posedge i_clk) if(!i_reset && i_stream && n_tile != 0) begin
		if(|(u_compute_core.sa_capture_done) && u_compute_core.drain_shift_q) begin
			$display("[FAIL] %m t=%0t: co PE trao shadow trong luc dang dich", $time);
			$finish;
		end
	end

	always @(posedge i_clk) begin
		if(!i_reset && o_accept && cfg_bad) begin
			$display("[CFG] conv1d_tile_top t=%0t: tu choi tile, i_k_len=%0d (can 1..%0d)", $time, i_k_len, FEEDER_DEPTH);
		end
	end
	// synthesis translate_on

endmodule
`default_nettype wire
