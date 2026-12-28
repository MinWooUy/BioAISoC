`default_nettype none

module cnn1d_ahbl_if#(
	parameter IFMAP_MEM_DEPTH = 4096,
	parameter WGT_MEM_DEPTH = 16384,
	parameter COUT_MAX = 64,
	parameter BIAS_DEPTH = 256,
	parameter ADDR_WIDTH = 18,
	parameter DATA_WIDTH = 32
)(
	input wire i_clk, i_reset,

	// Address
	input wire HSEL, // Bộ giải mã cấp SoC chọn vùng 0x5000_0000 (256 KB)
	input wire [ADDR_WIDTH - 1:0] HADDR, // Offset từng byte trong vùng 256 KB (0x0 ... 0x3_FFFF)
	input wire [1:0] HTRANS, // 00: IDLE, 01: BUSY, 10: NONSEQ, 11:SEQ
	input wire HWRITE, // 1: Ghi
	input wire [2:0] HSIZE, // Kích cỡ; 000: 8bit, 001: 16b, 010: 32b

	// Common
	input wire HREADY, // Trạng thái sẵn sàng toàn bus (từ mux HREADYOUT các slave)

	// Data
	input wire [DATA_WIDTH - 1:0] HWDATA, // Dữ liệu ghi đến sau pha địa chỉ đúng 1 chu kỳ
	
	output wire [DATA_WIDTH - 1:0] HRDATA, // Dữ liệu đọc trả về khi kết thúc pha dữ liệu
	output wire HREADYOUT, // 0: Kéo dài pha dữ liệu (wait-state); 1: hoàn tất giao dịch
	output wire HRESP,  // Luôn gán 1'b0 (OKAY); báo lỗi qua IRQ_STATUS.ACCESS_ERR

	// cnn1d_csr
	output wire o_csr_wr_en,
	output wire [7:0] o_csr_addr,
	output wire [DATA_WIDTH - 1:0] o_csr_wdata,
	input wire [DATA_WIDTH - 1:0] i_csr_rdata,
	output wire o_access_err,
	input wire i_busy,
	input wire i_swap, // o_x_swap | o_w_swap: bank đổi ở cuối chu kỳ này

	// cnn1d_byte_split
	output wire o_split_valid,
	output wire o_split_write,
	output wire [2:0] o_split_region,
	output wire [15:0] o_split_addr,
	output wire [1:0] o_split_size,
	output wire [DATA_WIDTH - 1:0] o_split_wdata,
	input wire i_split_done,
	input wire [DATA_WIDTH - 1:0] i_split_rdata
);
	assign HRESP = 1'b0;

	// Chôt stage 1 (address phase) - chỉ chốt khi HREADY = 1
	reg active_q;
	reg [ADDR_WIDTH-1:0] addr_q;
	reg write_q;
	reg [2:0] size_q;

	wire addr_valid = HSEL && HTRANS[1]; // 2'b10 (NONSEQ) hoặc 2'b11(SEQ)

	always @(posedge i_clk or posedge i_reset) begin
		if(i_reset)begin
			active_q <= 1'b0;
			addr_q <= {ADDR_WIDTH{1'b0}};
			write_q <= 1'b0;
			size_q <= 3'd0;
		end else if(HREADY) begin
			active_q <= addr_valid;
			if(addr_valid) begin
				addr_q <= HADDR;
				write_q <= HWRITE;
				size_q <= HSIZE;
			end
		end
	end

	// Giải mã vùng địa chỉ ở stage 2 từ addr_q
	// Tổng 18 bit addr_q, lấy 6 bit MSB -> Tính: 18-6 = 12
	// --> 0x0 ... 0x0_0000 1111 1111 1111
	wire is_csr = (addr_q[17:12] == 6'h00); // 0x0_0000 ... 0x0_0FFF
	wire is_bias = (addr_q[17:12] == 6'h01); // 0x0_1000 ... 0x0_1FFF
	wire is_shift = (addr_q[17:11] == 7'h04); // 0x0_2000 .. 0x0_27FF
	wire is_preshift = (addr_q[17:11] == 7'h05); // 0x0_2800 .. 0x0_2FFF
	wire is_gap = (addr_q[17:12] == 6'h03); // 0x0_3000 .. 0x0_3FFF
	wire is_fmap = (addr_q[17:16] == 2'b01); // 0x1_0000 .. 0x1_FFFF
	wire is_weight = (addr_q[17:16] == 2'b10);  // 0x2_0000 .. 0x2_FFFF
	wire is_mem = is_bias | is_shift | is_preshift | is_gap | is_fmap | is_weight;

	// Access guard
	wire is_defined = is_csr || is_mem;

	wire err_busy = i_busy && (is_bias || is_shift || is_preshift || is_gap || is_fmap);
	wire err_dir = (write_q && is_gap) || (!write_q && (is_bias || is_shift || is_preshift || is_weight));
	wire err_size_align = (size_q > 3'd2) || ((size_q == 3'd1) && addr_q[0]) || ((size_q == 3'd2) && (addr_q[1:0] != 2'b00)) || ((is_csr || is_bias) && (size_q != 3'd2)) || (is_gap && (size_q == 3'd0));
	
	wire [2:0] num_bytes = (size_q == 3'd2) ? 3'd4 : (size_q == 3'd1) ? 3'd2 : 3'd1;

	reg [15:0] mem_offset;
	reg [16:0] mem_limit;
	reg [2:0]  split_region;
	always @(*) begin
    	mem_offset   = 16'd0;
    	mem_limit    = 17'd0;
    	split_region = 3'd0;
    	if(is_bias) begin 
    		mem_offset = {4'd0, addr_q[11:0]}; 
    		mem_limit = 4 * BIAS_DEPTH;    
    		split_region = 3'd0; 
    	end
    	else if (is_shift) begin 
    		mem_offset = {5'd0, addr_q[10:0]}; 
    		mem_limit = COUT_MAX;          
    		split_region = 3'd1; 
    	end
    	else if (is_preshift) begin
    		mem_offset = {5'd0, addr_q[10:0]}; 
    		mem_limit = COUT_MAX;          
    		split_region = 3'd2; 
    	end
    	else if (is_gap) begin 
    		mem_offset = {4'd0, addr_q[11:0]}; 
    		mem_limit = 2 * COUT_MAX;      
    		split_region = 3'd3; 
    	end
    	else if (is_fmap) begin 
    		mem_offset = addr_q[15:0];         
    		mem_limit = IFMAP_MEM_DEPTH;   
    		split_region = 3'd4; 
    	end
    	else if (is_weight) begin 
    		mem_offset = addr_q[15:0];         
    		mem_limit = WGT_MEM_DEPTH;     
    		split_region = 3'd5; 
    	end
	end

	wire err_bounds = is_mem && (({1'b0, mem_offset} + {14'd0, num_bytes}) > mem_limit);

	wire acc_err = active_q && is_defined && (err_busy || err_dir || err_size_align || err_bounds);

	// Điều phối CSR / Byte split / Access guard ở pha dữ liệu
	wire valid_tx = active_q && !acc_err;
	wire csr_in_range = is_csr && (addr_q[11:8] == 4'd0); // Tránh wrap 0x0100 ... 0x0FFF vào 0x00 .. 0xFF
	wire mem_tx = valid_tx && is_mem;
	
	assign o_csr_wr_en = valid_tx && csr_in_range && write_q;
	assign o_csr_addr = addr_q[7:0];
	assign o_csr_wdata = HWDATA;
	assign o_access_err = active_q && acc_err;

	assign o_split_valid = mem_tx && !i_swap; // Đang đổi bank: chờ 1 chu kỳ để không truy cập bank cũ
	assign o_split_write = write_q;
	assign o_split_region = split_region;
	assign o_split_addr = mem_offset;
	assign o_split_size = size_q[1:0];
	assign o_split_wdata = HWDATA; 

	assign HREADYOUT = !mem_tx || (o_split_valid && i_split_done);
	assign HRDATA = (!valid_tx || write_q) ? 32'd0 : csr_in_range ? i_csr_rdata : is_mem ? i_split_rdata : 32'd0;
endmodule

`default_nettype wire