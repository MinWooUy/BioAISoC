`default_nettype none
// Khối này sẽ là SRAM n bank buffer
// 
// Bọc 2 khối tensor_sram --> double buffer
// 
// read_bank = 0
// Bank0 --> Accelerator đọc
// Bank1 <-- Loader ghi dữ liệu mới
//
//	Swap
// read_bank = 1
// Bank1 --> Accelerator đọc
// Bank0 <-- loader ghi dữ liệu mới vào
//
// Logic: 		write_bank = ~read_bank
module tensor_pingpong_buffer#(
	parameter DATA_W = 8,
	parameter WORD = 1,   // số phần tử trong một hàng, xem tensor_sram
	parameter RD_WORDS = (WORD <= 4) ? 1 : WORD/4,   // số từ đọc riêng được trong một hàng, mỗi từ tối đa 4 phần tử
	parameter DEPTH = 1024,
	parameter ADDR_W = (DEPTH <= 1) ? 1 : $clog2(DEPTH)
)(
	input wire i_clk,
	input wire i_reset,
	
	// bank control
	input wire i_swap,
	
	// write side
	input wire [WORD-1:0] i_wr_en,
	input wire [ADDR_W-1:0] i_wr_addr,
	input wire signed [WORD*DATA_W-1:0] i_wr_data,
	
	// read side
	input wire [RD_WORDS-1:0] i_rd_en,
	input wire [ADDR_W-1:0] i_rd_addr,
	
	output wire signed[WORD*DATA_W-1:0] o_rd_data,
	output wire o_rd_valid,

	// Debug / STATUS
	output wire o_read_bank,
	output wire o_write_bank
);

	localparam PART = WORD/RD_WORDS;   // số phần tử trong một từ

	// Bank ownership
	//
	// 0: 
	// 	READ bank0
	// 	WRITE bank1
	// 1:
	// 	READ bank1
	//		WRITE bank0
	reg read_bank_q;
	
	always @(posedge i_clk or posedge i_reset) begin
		if(i_reset) begin
			read_bank_q <= 1'b0;
		end else begin
			if(i_swap) begin
				read_bank_q <= ~read_bank_q;
			end
		end
	end
	
	assign o_read_bank = read_bank_q;
	assign o_write_bank = ~read_bank_q;
	
	// Một hàng chia thành RD_WORDS từ, mỗi từ một cặp SRAM riêng: lần đọc nào không cần một từ thì SRAM của từ đó đứng yên.
	//
	// READ RESPONSE MUX
	// Không mux theo read_bank_q hiện tại.
	// SRAM có read latency, nên bank ownership có thể đã swap trước khi response cũ quay về
	// Dùng rd_valid của từng SRAM để biết response đến từ bank nào
	wire [RD_WORDS-1:0] word_valid;
	assign o_rd_valid = |word_valid;
	
	genvar w;
	generate
		for(w = 0; w < RD_WORDS; w = w + 1) begin: g_word
			wire [PART-1:0] wr_en = i_wr_en[w*PART +: PART];
			wire signed [PART*DATA_W-1:0] wr_data = i_wr_data[w*PART*DATA_W +: PART*DATA_W];
			wire signed [PART*DATA_W-1:0] bank0_rd_data, bank1_rd_data;
			wire bank0_rd_valid, bank1_rd_valid;
			
			// SRAM bank 0
			tensor_sram #(
				.DATA_W(DATA_W),
				.WORD(PART),
				.DEPTH(DEPTH),
				.ADDR_W(ADDR_W)
			) u_bank0(
				.i_clk(i_clk), .i_reset(i_reset),
				.i_wr_en((read_bank_q == 1'b1) ? wr_en : {PART{1'b0}}),
				.i_wr_addr(i_wr_addr),
				.i_wr_data(wr_data),
				.i_rd_en(i_rd_en[w] && (read_bank_q == 1'b0)),
				.i_rd_addr(i_rd_addr),
				
				.o_rd_data(bank0_rd_data),
				.o_rd_valid(bank0_rd_valid)
			);
			
			// SRAM bank 1
			tensor_sram #(
				.DATA_W(DATA_W),
				.WORD(PART),
				.DEPTH(DEPTH),
				.ADDR_W(ADDR_W)
			) u_bank1(
				.i_clk(i_clk), .i_reset(i_reset),
				.i_wr_en((read_bank_q == 1'b0) ? wr_en : {PART{1'b0}}),
				.i_wr_addr(i_wr_addr),
				.i_wr_data(wr_data),
				.i_rd_en(i_rd_en[w] && (read_bank_q == 1'b1)),
				.i_rd_addr(i_rd_addr),
				
				.o_rd_data(bank1_rd_data),
				.o_rd_valid(bank1_rd_valid)
			);
			
			assign word_valid[w] = bank0_rd_valid | bank1_rd_valid;
			assign o_rd_data[w*PART*DATA_W +: PART*DATA_W] = bank0_rd_valid ? bank0_rd_data : bank1_rd_valid ? bank1_rd_data : {PART*DATA_W{1'b0}};
		end
	endgenerate
endmodule
`default_nettype wire
