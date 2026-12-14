`default_nettype none
module feed_lane#(
	parameter DATA_W = 8,
	parameter RD_BYTES = 1, // số phần tử trong một từ FIFO (= một hàng SRAM), lũy thừa của 2. DEPTH vẫn đếm theo phần tử
	parameter DEPTH = 256,
	parameter LANE_N = 0,
	parameter POS_W = (RD_BYTES == 1) ? 1 : $clog2(RD_BYTES)
)(
	input wire clk, reset,
	
	input wire wr_en, rd_en,
	input wire i_first, i_last,

	// Vị trí trong từ, chỉ dùng khi RD_BYTES > 1. Mỗi làn một vị trí riêng vì cửa sổ của các làn lệch hàng khác nhau.
	input wire i_idle,                   // không có tile nào đang phát
	input wire i_start,                  // bắt đầu tile: phần tử đầu nằm ở i_start_pos, các phần tử trước nó bị bỏ qua
	input wire [POS_W-1:0] i_start_pos,
	input wire i_seg_last,               // phần tử này là cuối đoạn: phần tử kế nằm ở từ mới, cách i_seg_skip phần tử
	input wire [POS_W-1:0] i_seg_skip,
	
	input wire [RD_BYTES*DATA_W-1:0] wr_data,
	
	output wire o_ready,                 // có phần tử kế tiếp để phát
	output wire mem_empty, mem_full,
	output wire o_valid, o_first, o_last,
	output wire [DATA_W-1:0] o_data
);
	wire [RD_BYTES*DATA_W-1:0] fifo_rd_data;
	wire rd_fire;

	reg [POS_W-1:0] pos_q;   // vị trí của phần tử kế tiếp trong từ chứa nó
	reg new_word_q;          // phần tử kế tiếp nằm ở từ mới
	reg early_q;             // từ đầu của tile kế tiếp đã nằm sẵn ở đầu ra FIFO
	wire need_word = (RD_BYTES == 1) || (new_word_q && !early_q);

	// Cửa sổ lệch hàng có thể chiếm nhiều hơn DEPTH một từ. Lấy sẵn từ đầu ra khỏi FIFO lúc rảnh thì đủ chỗ, không bị kẹt.
	wire take_early = (RD_BYTES != 1) && i_idle && !early_q && !mem_empty;

	// Giữa từ thì dữ liệu đã ở đầu ra FIFO, không cần FIFO còn dữ liệu
	assign o_ready = ~need_word | ~mem_empty;
	assign rd_fire = rd_en & o_ready;

	always @(posedge clk or posedge reset) begin
		if(reset) begin
			pos_q <= {POS_W{1'b0}};
			new_word_q <= 1'b1;
			early_q <= 1'b0;
		end else begin
			if(take_early) early_q <= 1'b1;
			else if(rd_fire) early_q <= 1'b0;

			if(i_start) begin
				pos_q <= i_start_pos;
				new_word_q <= 1'b1;
			end else if(rd_fire) begin
				pos_q <= pos_q + 1'b1 + (i_seg_last ? i_seg_skip : {POS_W{1'b0}});
				new_word_q <= i_seg_last || (pos_q == RD_BYTES - 1);
			end
		end
	end

	// FIFO
	ring_buffer #(
		.DATA_W(RD_BYTES*DATA_W),
		.DEPTH(DEPTH/RD_BYTES)
	) u_fifo (
		.clk(clk), .reset(reset),
		.wr_en(wr_en), .rd_en((rd_fire & need_word) | take_early),
		.wr_data(wr_data),
		.mem_full(mem_full), .mem_empty(mem_empty),
		.rd_data(fifo_rd_data),
		.count()
	);

	// Chọn phần tử trong từ đang ở đầu ra FIFO
	reg [POS_W-1:0] sel_q;
	always @(posedge clk) if(rd_fire) sel_q <= pos_q;
	wire [RD_BYTES*DATA_W-1:0] word_shifted = (RD_BYTES == 1) ? fifo_rd_data : fifo_rd_data >> (sel_q*DATA_W);

	// pipeline control metadata
	reg fifo_rd_valid_q;
	reg fifo_first_q;
	reg fifo_last_q;
	
	always @(posedge clk or posedge reset) begin
		if(reset) begin
			fifo_rd_valid_q <= 1'b0;
			fifo_first_q <= 1'b0;
			fifo_last_q <= 1'b0;
		end else begin
			fifo_rd_valid_q <= rd_fire;
			fifo_first_q <= rd_fire & i_first;
			fifo_last_q <= rd_fire & i_last;
		end
	end
	
	// SKEWING
	feed_delay #(
		.DATA_W(DATA_W),
		.LANE_N(LANE_N)
	) u_skew (
		.clk(clk), .reset(reset),
		.i_valid(fifo_rd_valid_q), .i_first(fifo_first_q), .i_last(fifo_last_q),
		.i_data(word_shifted[DATA_W-1:0]),
		.o_valid(o_valid), .o_first(o_first), .o_last(o_last),
		.o_data(o_data)
	);
endmodule
`default_nettype wire
