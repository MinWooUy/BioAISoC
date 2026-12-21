module cnn1d_byte_split#(
	parameter COUT_MAX = 64
	)(
	input wire i_clk, i_reset,

	// AHB-lite
	input wire i_req_valid, // Giữ mức 1 suốt pha dữ liệu cho đến khi o_done = 1

	input wire i_req_write, // 1: ghi, 0: đọc
	input wire [2:0] i_req_region, // Mã vùng nhớ 0->5.
	input wire [15:0] i_req_addr, // Địa chỉ byte offset trong vùng (đã trừ base vùng)

	input wire [1:0] i_req_size, // 2'b00: 1byte | 2'b01: 2byte | 2'b10: 4 byte
	input wire [31:0] i_req_wdata, // Dữ liệu ghi 32-bit từ HWDATA

	output wire o_done,
	output reg [31:0] o_rdata, // Dữ liệu đọc 32-bit ở đúng chu kỳ o_done = 1

	// Core CNN1D
	input wire i_dbg_rd_valid, 
	input wire [7:0] i_dbg_rd_data,
	output wire o_dbg_rd_en,
	output wire [15:0] o_dbg_rd_addr,

	// Cổng ghi bank GHI của FMAP
	output wire o_x_wr_en, 
	output wire [15:0] o_x_wr_addr,
	output wire [7:0] o_x_wr_data,

	// Cổng ghi bank GHI của WEIGHT
	output wire o_w_wr_en,
	output wire [15:0] o_w_wr_addr,
	output wire [7:0] o_w_wr_data,

	// Cổng ghi bank GHI của BIAS
	output wire o_bias_wr_en,
	output wire [15:0] o_bias_wr_addr,
	output wire [31:0] o_bias_wr_data,

	// Cổng ghi bank GHI của SHIFT
	output wire o_shift_wr_en,
	output wire [15:0] o_shift_wr_addr,
	output wire [7:0] o_shift_wr_data,

	// Cổng ghi bank GHI của GAP
	input wire [15:0] i_gap_rd_data,
	output wire [15:0] o_gap_rd_idx
);
	localparam [15:0] LP_COUT_MAX = COUT_MAX;
	// Vùng địa chỉ
	localparam REG_BIAS = 3'd0;
	localparam REG_SHIFT = 3'd1;
	localparam REG_PRESHIFT = 3'd2;
	localparam REG_GAP = 3'd3;
	localparam REG_FMAP = 3'd4;
	localparam REG_WEIGHT = 3'd5;

	// Kích cỡ dữ liệu
	localparam BYTE = 2'd0;
	localparam HEX = 2'd1;
	localparam WORD = 2'd2;

	// Đổi i_req_size sang số byte
	wire [2:0] num_bytes = (i_req_size == WORD) ? 3'd4 : (i_req_size == HEX) ? 3'd2 : 3'd1;

	// Kiểm tra xem là dữ liệu ghi vào thuộc vùng nào
	wire is_bias_wr = i_req_valid &&  i_req_write && (i_req_region == REG_BIAS);
	wire is_byte_wr = i_req_valid &&  i_req_write && ((i_req_region == REG_SHIFT) || (i_req_region == REG_PRESHIFT) || (i_req_region == REG_FMAP)  || (i_req_region == REG_WEIGHT));
	wire is_gap_rd = i_req_valid && !i_req_write && (i_req_region == REG_GAP);
	wire is_fmap_rd = i_req_valid && !i_req_write && (i_req_region == REG_FMAP);

	// Xác định nhịp cuối theo 4 mode
	reg [2:0] last_beat;
	always @(*) begin
		if(is_bias_wr) begin
			last_beat = 3'd0;
		end else if(is_byte_wr) begin
			last_beat = num_bytes - 3'd1;
		end else if(is_gap_rd) begin
			last_beat = (i_req_size == WORD) ? 3'd1 : 3'd0;
		end else if(is_fmap_rd) begin
			last_beat = num_bytes;
		end else begin
			last_beat = 3'd0;
		end
	end

	// Bộ đếm nhịp beat_q và tín hiệu kế thúc o_done
	reg[2:0] beat_q;
	assign o_done = i_req_valid && (beat_q == last_beat);

	always @(posedge i_clk or posedge i_reset) begin
		if(i_reset) begin
			beat_q <= 3'd0;
		end else if(!i_req_valid || o_done) begin
			beat_q <= 3'd0;
		end else begin
			beat_q <= beat_q + 3'd1;
		end
	end

	// Tính byte lane và bóc 1 byte
	wire[1:0] wr_lane = i_req_addr[1:0] + beat_q[1:0];

	reg[7:0] wr_byte;
	always @(*) begin
		case(wr_lane) 
			0: wr_byte = i_req_wdata[7:0];
			1: wr_byte = i_req_wdata[15:8];
			2: wr_byte = i_req_wdata[23:16];
			3: wr_byte = i_req_wdata[31:24];
		endcase
	end

	// Tính địa chỉ byte theo từng nhịp beat_q
	wire[15:0] byte_addr = i_req_addr + {13'd0, beat_q};

	// BIAS (32-bit thẳng, dịch địa chỉ >> 2)
	assign o_bias_wr_en = is_bias_wr;
	assign o_bias_wr_addr = {2'b00, i_req_addr[15:2]};
	assign o_bias_wr_data = i_req_wdata;

	// FMAP (8bit)
	assign o_x_wr_en = i_req_valid && i_req_write && (i_req_region == REG_FMAP);
	assign o_x_wr_addr = byte_addr;
	assign o_x_wr_data = wr_byte;

	// WEIGHT (8bit)
	assign o_w_wr_en = i_req_valid && i_req_write && (i_req_region == REG_WEIGHT);
	assign o_w_wr_addr = byte_addr;
	assign o_w_wr_data = wr_byte;

	// SHIFT & PRESHIFT (dùng chung cổng 8 bit; PRESHIFT cộng thêm COUT_MAX)
	wire is_shift_wr = i_req_valid && i_req_write && (i_req_region == REG_SHIFT);
	wire is_preshift_wr = i_req_valid && i_req_write && (i_req_region == REG_PRESHIFT);
	assign o_shift_wr_en = is_shift_wr || is_preshift_wr;
	assign o_shift_wr_addr = is_preshift_wr ? (byte_addr + LP_COUT_MAX) : byte_addr;
	assign o_shift_wr_data = wr_byte;

	// Đọc dữ liệu (GAP, FMAP)

	// Phát yêu cầu đọc sang Core
	assign o_gap_rd_idx = {1'b0, i_req_addr[15:1]} + {13'd0, beat_q}; // (addr >> 1) + beat_q
	assign o_dbg_rd_en = is_fmap_rd && (beat_q < num_bytes); // phát dúng N lần: 0... N-1
	assign o_dbg_rd_addr = byte_addr;

	// Lane của byte FMAP vừa trả về (trễ 1 chu kỳ nên ứng với beat_q - 1)
	wire [1:0] rd_lane = i_req_addr[1:0] + (beat_q[1:0] - 2'd1);

	// Thanh ghi rdata_q gom các mảnh trước (xóa về 0 sau mỗi giao dịch cho sạch)
	reg[31:0] rdata_q;
	always @(posedge i_clk or posedge i_reset) begin
		if(i_reset) begin
			rdata_q <= 32'd0;
		end else if(!i_req_valid || o_done) begin
			rdata_q <= 32'd0;
		end else if(is_gap_rd && (beat_q == 3'd0)) begin
			rdata_q[15:0] <= i_gap_rd_data;
		end else if(is_fmap_rd && i_dbg_rd_valid && (beat_q != 3'd0)) begin
			case(rd_lane)
				2'd0: rdata_q[7:0] <= i_dbg_rd_data;
				2'd1: rdata_q[15:8] <= i_dbg_rd_data;
				2'd2: rdata_q[23:16] <= i_dbg_rd_data;
				2'd3: rdata_q[31:24] <= i_dbg_rd_data;
			endcase
		end
	end

	// Ghép mảnh cuối tổ hợp trực tiếp ra o_rdata ở chu kỳ o_done = 1
	always @(*) begin
		o_rdata = rdata_q;
		if(is_gap_rd) begin
			if(i_req_size == WORD) begin
				o_rdata = {i_gap_rd_data, rdata_q[15:0]};
			end else if(i_req_addr[1]) begin
				o_rdata = {i_gap_rd_data,16'd0}; // lh tại addr[1] = 1 --> nửa cao
			end else begin
				o_rdata = {16'd0, i_gap_rd_data}; // lh tại addr[1] = 0 --> nửa thấp
			end
		end else if(is_fmap_rd && i_dbg_rd_valid) begin
			case(rd_lane)
				2'd0: o_rdata[7:0] = i_dbg_rd_data;
           		2'd1: o_rdata[15:8]  = i_dbg_rd_data;
           		2'd2: o_rdata[23:16] = i_dbg_rd_data;
           		2'd3: o_rdata[31:24] = i_dbg_rd_data;
			endcase
		end
	end
endmodule