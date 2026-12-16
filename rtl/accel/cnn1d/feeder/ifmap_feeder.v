`default_nettype none
module ifmap_feeder #(
	parameter DATA_W = 8,
	parameter DEPTH = 16,
	parameter RD_BYTES = 1, // số phần tử mỗi từ FIFO, lũy thừa của 2
	parameter K_W = 16,
	parameter ADDR_W = 16,
	parameter ARRAY_ROWS = 3,
	parameter ROW_W = (ARRAY_ROWS <= 1) ? 1 : $clog2(ARRAY_ROWS + 1),
	parameter POS_W = (RD_BYTES == 1) ? 1 : $clog2(RD_BYTES)
)(
	input wire i_clk,
	input wire i_reset,
	
	// preload FIFO
	input wire [ARRAY_ROWS-1:0] i_wr_en,
	input wire [ARRAY_ROWS*RD_BYTES*DATA_W-1:0] i_wr_data,
	
	// input lockstep
	input wire i_feed_step,
	
	// control
	input wire i_start_tile,
	input wire i_flush,	// phát riêng xung first, không có dữ liệu: đẩy tổng của tile cuối layer sang shadow
	input wire [ADDR_W-1:0] i_base_addr,  // window của làn r bắt đầu ở i_base_addr + r*i_window_step
	input wire [ADDR_W-1:0] i_window_step,
	input wire [K_W-1:0] i_k_len,
	input wire [K_W-1:0] i_row_len,       // chia đoạn giống conv1d_address_generating
	input wire [ADDR_W-1:0] i_row_skip,
	input wire [ROW_W-1:0] i_active_rows,
	
	// output lockstep
	output wire o_ready,
	
	// status
	output wire [ARRAY_ROWS-1:0] o_mem_full,
	output wire [ARRAY_ROWS-1:0] o_mem_empty,
	output wire o_busy,
	output wire o_done,
	
	// SA
	output wire [ARRAY_ROWS*DATA_W-1:0] o_data,
	output wire [ARRAY_ROWS-1:0] o_valid,
	output wire [ARRAY_ROWS-1:0] o_first,
	output wire [ARRAY_ROWS-1:0] o_last
);

	// K-counter
	// 1 bộ dùng chung cho tất cả active row
	reg [K_W-1:0] k_cnt, k_len_q;
	reg [ROW_W-1:0] active_rows_q;
	reg busy_q;
	reg done_q;
	
	// Lockstep
	// Mọi làn cùng k nên dùng chung bộ đếm k và bộ đếm đoạn; vị trí trong từ thì mỗi làn giữ riêng (feed_lane).
	reg [K_W-1:0] row_left_q, row_len_q;
	reg [POS_W-1:0] skip_pos_q;
	reg split_q;                      // window có nhiều đoạn
	wire row_end = split_q && (row_left_q == 1);
	wire [ARRAY_ROWS-1:0] lane_ready;
	reg all_ready;
	wire rd_fire_all;
	
	integer r;
	
	always @(*) begin
		all_ready = 1'b1;
		
		for(r = 0; r < ARRAY_ROWS; r = r + 1) begin
			if((r < active_rows_q) && !lane_ready[r]) begin
				all_ready = 1'b0;
			end
		end
	end
	
	assign o_ready = busy_q & all_ready;
	assign rd_fire_all = busy_q & all_ready & i_feed_step;
	
	assign o_busy = busy_q;
	assign o_done = done_q;
	
	wire start = i_start_tile && !busy_q && (i_k_len != {K_W{1'b0}}) && (i_active_rows != {ROW_W{1'b0}}) && (i_active_rows <= ARRAY_ROWS);
	
	// Tile control
	always @(posedge i_clk or posedge i_reset) begin
		if(i_reset) begin
			busy_q <= 1'b0;
			done_q <= 1'b0;
			k_cnt <= {K_W{1'b0}};
			k_len_q <= {K_W{1'b0}};
			row_left_q <= {K_W{1'b0}};
			row_len_q <= {K_W{1'b0}};
			skip_pos_q <= {POS_W{1'b0}};
			split_q <= 1'b0;
			active_rows_q <= {ROW_W{1'b0}};
		end else begin
			// done chỉ pulse 1 cycle
			done_q <= 1'b0;
			
			// Bắt đầu tile mới
			if(start) begin
				busy_q <= 1'b1;
				k_cnt <= {K_W{1'b0}};
				k_len_q <= i_k_len;
				row_left_q <= i_row_len;
				row_len_q <= i_row_len;
				skip_pos_q <= i_row_skip[POS_W-1:0];
				split_q <= (i_row_skip != 0);
				active_rows_q <= i_active_rows;
			end
			
			// Chỉ tăng k khi tất cả active FIFO thực sự đọc cùng nhau
			else if(rd_fire_all) begin
				row_left_q <= row_end ? row_len_q : row_left_q - 1'b1;
				if(k_cnt == k_len_q - 1'b1) begin
					busy_q <= 1'b0;
					done_q <= 1'b1;
				end else begin
					k_cnt <= k_cnt + 1'b1;
				end
			end
		end
	end
	
	// metadata
	wire first_raw, last_raw;
	
	assign first_raw = rd_fire_all && (k_cnt == {K_W{1'b0}});
	assign last_raw = rd_fire_all && (k_cnt == k_len_q - 1'b1);
	
	// FEED LANE
	genvar i;
	generate
		for(i = 0; i < ARRAY_ROWS; i = i + 1) begin: g_lane
			wire lane_rd_en;
			wire [POS_W-1:0] start_pos = i_base_addr[POS_W-1:0] + i*i_window_step[POS_W-1:0];
			
			assign lane_rd_en = rd_fire_all && (i < active_rows_q);
			
			feed_lane #(
				.DATA_W(DATA_W),
				.RD_BYTES(RD_BYTES),
				.DEPTH(DEPTH),
				.LANE_N(i)
			) u_lane(
				.clk(i_clk),
				.reset(i_reset),
				
				.i_idle(!busy_q),
				.i_start(start),
				.i_start_pos(start_pos),
				.i_seg_last(row_end),
				.i_seg_skip(skip_pos_q),
				.o_ready(lane_ready[i]),
				.i_first(first_raw | i_flush),
				.i_last(last_raw),
				
				.wr_en(i_wr_en[i]),
				.rd_en(lane_rd_en),
				.wr_data(i_wr_data[i*RD_BYTES*DATA_W +: RD_BYTES*DATA_W]),
				
				.mem_empty(o_mem_empty[i]),
				.mem_full(o_mem_full[i]),
				
				.o_valid(o_valid[i]),
				.o_first(o_first[i]),
				.o_last(o_last[i]),
				.o_data(o_data[i*DATA_W +: DATA_W])
			);
		end
	endgenerate

endmodule
`default_nettype wire
