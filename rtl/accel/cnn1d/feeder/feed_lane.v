`default_nettype none
module feed_lane#(
	parameter DATA_W = 8,
	parameter RD_BYTES = 1, // số phần tử trong một từ FIFO, DEPTH vẫn đếm theo phần tử
	parameter DEPTH = 256,
	parameter LANE_N = 0
)(
	input wire clk, reset,
	
	input wire wr_en, rd_en,
	input wire i_first, i_last,
	input wire i_new_word, // phần tử này nằm ở từ kế tiếp của FIFO (RD_BYTES = 1: luôn đúng)
	
	input wire [RD_BYTES*DATA_W-1:0] wr_data,
	
	output wire mem_empty, mem_full,
	output wire o_valid, o_first, o_last,
	output wire [DATA_W-1:0] o_data
);
	wire [RD_BYTES*DATA_W-1:0] fifo_rd_data;
	wire rd_fire;
	wire new_word = (RD_BYTES == 1) || i_new_word;

	// Giữa từ thì dữ liệu đã ở đầu ra FIFO, không cần FIFO còn dữ liệu
	assign rd_fire = rd_en & (~new_word | ~mem_empty);

	// FIFO
	ring_buffer #(
		.DATA_W(RD_BYTES*DATA_W),
		.DEPTH(DEPTH/RD_BYTES)
	) u_fifo (
		.clk(clk), .reset(reset),
		.wr_en(wr_en), .rd_en(rd_fire & new_word),
		.wr_data(wr_data),
		.mem_full(mem_full), .mem_empty(mem_empty),
		.rd_data(fifo_rd_data),
		.count()
	);

	// Vị trí phần tử trong từ đang ở đầu ra FIFO
	reg [$clog2(RD_BYTES):0] pos_q;
	always @(posedge clk) if(rd_fire) pos_q <= new_word ? 0 : pos_q + 1'b1;
	wire [RD_BYTES*DATA_W-1:0] word_shifted = (RD_BYTES == 1) ? fifo_rd_data : fifo_rd_data >> (pos_q*DATA_W);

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
