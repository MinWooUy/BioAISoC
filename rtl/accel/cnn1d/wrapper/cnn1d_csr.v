module cnn1d_csr #(
	parameter VERSION = 2,
	parameter ARRAY_ROWS = 4, ARRAY_COLS = 4,
	parameter IFMAP_MEM_DEPTH = 4096, WGT_MEM_DEPTH = 16384,
	parameter FEEDER_DEPTH = 1024,
	parameter COUT_MAX = 64,
	parameter BIAS_DEPTH = 256
)(
	// Wrapper, AHB-lite
	input wire i_clk, i_reset, // Xung nhip chung, reset bất đồng bộ tích cực cao

	input wire i_csr_wr_en, // Xung 1 chu kỳ cho phép ghi thanh ghi CSR

	input wire [7:0] i_csr_addr, // Offset byte 0x00..0xFF (Căn 4 byte)
	input wire [31:0] i_csr_wdata, // Dữ liệu ghi 32 bit từ pha dữ liệu bus
	output reg [31:0] o_csr_rdata,	// Dữ liệu đọc tổ hợp 32-bit (ô trống trả 32'd0)
	output wire o_cg_bypass, // Dùng debug cho clk gating

	input wire i_access_err, // Xung báo truy cập vùng nhớ sai quy tắc/lúc bận

	output wire o_busy, o_irq,

	// Core CNN1D
	output wire o_layer_start, // Xung 1 chu kỳ bắt đầu chạy 1 lớp
	output wire o_x_swap, o_w_swap, // Xung 1 chu kỳ đổi bank FMAP/WGT
	output wire [15:0] o_out_len, o_cout, o_k_len, // Kích thước đầu ra, số kênh, độ dài tích chập K
	output wire [15:0] o_window_step, o_pad_next, // Bước cửa sổ (s x Cin); Đệp lớp sau
	output wire o_pool_en, o_gap_en, // Cờ bật MaxPool2 và tích lũy GAP
	output wire [3:0]o_flags, // Cờ i32/am/rc/gin
	output wire o_relu_en, // cho phep kích hoạt

	output wire [15:0] o_w_base, o_b_base, // Địa chỉ gốc Weight trong bank ĐỌC và bias RAM

	output wire [15:0] o_row_len, o_row_skip, // Tham số dilation: Cin và (d-1) x Cin

	input wire i_core_busy, i_core_done, // Trạng thái bận và xung hoàn tất 1 chu kỳ
	input wire i_core_err, i_core_cfg_err, // Cờ tràn fmap_writer và cờ từ chối tile
	input wire i_ifmap_read_bank, // Bank đọc FMAP hiện tại (0=A, 1=B)
	input wire i_wgt_read_bank // Bank đọc WEIGHT hiện tại (0=A, 1=B)
);
	localparam RD_BYTES = (ARRAY_COLS <= 4 && ARRAY_ROWS <= 4) ? 4 : (ARRAY_COLS <= 8 && ARRAY_ROWS <= 8) ? 8 : 16;
	
	// Địa chỉ offset
	localparam [7:0] HW_ID = 8'h00;
	localparam [7:0] HW_MEM = 8'h04;
	localparam [7:0] HW_LIMIT = 8'h08;
	localparam [7:0] HW_BIAS = 8'h0C;

	localparam [7:0] CTRL = 8'h10;
	localparam [7:0] STATUS = 8'h14;
	localparam [7:0] IRQ_STATUS = 8'h18;
	localparam [7:0] IRQ_EN = 8'h1C;
	localparam [7:0] CYCLES = 8'h20;

	localparam [7:0] CFG_SHAPE = 8'h40;
	localparam [7:0] CFG_WINDOW = 8'h44;
	localparam [7:0] CFG_MODE = 8'h48;
	localparam [7:0] CFG_BASE = 8'h4C;
	localparam [7:0] CFG_DILATION = 8'h50;

	// Kích ReLU
	reg no_relu_q;
	assign o_relu_en = ~no_relu_q; // Bit 28 của CFG_MODE

	// Ghi cấu hình thanh ghi cho CNN1D 

	// Read Write
	reg [15:0] out_len_q, cout_q, k_len_q, window_step_q, pad_next_q, row_len_q, row_skip_q;
	reg [15:0] w_base_q, b_base_q;
	reg [3:0] flags_q;
	reg pool_en_q, gap_en_q, mode_rsv_bad_q; 

	reg [3:0] irq_mask_q;

	always @(posedge i_clk or posedge i_reset) begin : rw_cfg_reg
		if(i_reset) begin
			out_len_q <= 0;
			cout_q <= 0;
			k_len_q <= 0;
			window_step_q <= 0;
			pad_next_q <= 0;
			row_len_q <= 0;
			row_skip_q <= 0;

			w_base_q <= 0;
			b_base_q <= 0;

			flags_q <= 0;
			pool_en_q <= 0;
			gap_en_q <= 0;
			no_relu_q <= 0;

			mode_rsv_bad_q <= 1'b0;

			irq_mask_q <= 4'd0;
		end else begin
			if(i_csr_wr_en) begin
				case(i_csr_addr) 
					CFG_SHAPE: begin
						out_len_q <= i_csr_wdata[15:0];
						cout_q <= i_csr_wdata[31:16];
					end
					CFG_WINDOW: begin
						k_len_q <= i_csr_wdata[15:0];
						window_step_q <= i_csr_wdata[31:16];
					end
					CFG_MODE: begin
						pool_en_q <= |i_csr_wdata[7:0];
						gap_en_q <= |i_csr_wdata[15:8];
						pad_next_q <= {8'd0, i_csr_wdata[23:16]};
						flags_q <= i_csr_wdata[27:24]; // 4 bit: i32/am/rc/gin
						no_relu_q <= i_csr_wdata[28];
						mode_rsv_bad_q <= (|i_csr_wdata[7:1]) | (|i_csr_wdata[15:9]) | (|i_csr_wdata[31:29]);
					end
					CFG_BASE: begin
						w_base_q <= i_csr_wdata[15:0];
						b_base_q <= i_csr_wdata[31:16];
					end
					CFG_DILATION: begin
						row_len_q <= i_csr_wdata[15:0];
						row_skip_q <= i_csr_wdata[31:16];
					end

					IRQ_EN: begin
						irq_mask_q <= i_csr_wdata[3:0];
					end
				
					default : ;
				endcase
			end
		end
	end

	assign o_out_len = out_len_q;
	assign o_cout = cout_q;
	assign o_k_len = k_len_q;
	assign o_window_step = window_step_q;
	assign o_pool_en = pool_en_q;
	assign o_gap_en = gap_en_q;
	assign o_pad_next = pad_next_q;
	assign o_flags = flags_q;
	assign o_w_base = w_base_q;
	assign o_b_base = b_base_q;
	assign o_row_len = row_len_q;
	assign o_row_skip = row_skip_q;

	// Kiểm tra cấu hình tệ

	// 1. Tính số word FIFO cho cửa sổ dilation
	wire [15:0] cfg_addr_or = window_step_q | row_len_q | row_skip_q;
	reg [15:0] cfg_row_pad;

	integer b;
	always @(*) begin
		cfg_row_pad = RD_BYTES - 1;
		for(b = RD_BYTES/2; b > 0; b = b/2) begin
			if((cfg_addr_or & b) != 0) begin
				cfg_row_pad = 2 * RD_BYTES - 1 - b;
			end
		end
	end

	wire[15:0] cfg_row_words = (row_len_q + cfg_row_pad) / RD_BYTES;
	wire cfg_row_bad = (row_skip_q != 16'd0) && ((row_len_q == 16'd0) || (row_len_q > k_len_q) || ({16'd0, k_len_q} * cfg_row_words > {16'd0, row_len_q} * (FEEDER_DEPTH/4)));
	// 2. Không tràn SRAM Weight và Bias (mở rộng bit để không tràn phép cộng/nhân)
	wire cfg_base_bad = ({16'd0, w_base_q} + ({16'd0, cout_q} * {16'd0, k_len_q}) > WGT_MEM_DEPTH)
                 		|| ({1'b0,  b_base_q} + {1'b0, cout_q} > BIAS_DEPTH);

	// 3. Kiểm tra tổ hợp cờ (cf_i32, cf_am, cf_rc, cf_gin) và NO_RELU: GAP cộng byte không dấu nên lớp GAP phải bật ReLU
	wire cf_i32 = flags_q[0];
	wire cf_am  = flags_q[1];
	wire cf_rc  = flags_q[2];
	wire cf_gin = flags_q[3];

	wire cfg_flags_bad = mode_rsv_bad_q
                  || (cf_am  && !cf_i32)
                  || (cf_i32 &&  cf_rc)
                  || (gap_en_q && no_relu_q)
                  || (cf_gin && !cf_rc)
                  || ((cf_i32 || cf_rc) && (pool_en_q || gap_en_q || (pad_next_q != 16'd0)))
                  || (cf_i32 && ((out_len_q != 16'd1) || (({2'b00, cout_q, 2'b00} + 18'd1) > IFMAP_MEM_DEPTH)))
                  || (cf_rc  && ((out_len_q != 16'd3) || (ARRAY_ROWS < 3)));

	// 4. Tổng hợp cfg_bad (cộng thêm kiểm tra khác 0 / giới hạn & pool trên độ dài lẻ)
	wire cfg_bad = (out_len_q == 16'd0)
    	        || (cout_q    == 16'd0) || (cout_q > COUT_MAX)
        	    || (k_len_q   == 16'd0) || (k_len_q > FEEDER_DEPTH)
            	|| (window_step_q == 16'd0)
    	        || (pool_en_q && out_len_q[0])
       		    || cfg_row_bad
            	|| cfg_base_bad
            	|| cfg_flags_bad;

	// Read Only, Write-1-to-clear
	wire wr_ctrl = i_csr_wr_en && (i_csr_addr == CTRL);
	wire wr_irq = i_csr_wr_en && (i_csr_addr == IRQ_STATUS); 

	wire ctrl_start_req = wr_ctrl && i_csr_wdata[0];
	wire ctrl_busy_err = wr_ctrl && o_busy;
	wire start_fire = ctrl_start_req && !o_busy && !cfg_bad;
	wire cfg_err_pulse = ctrl_start_req && !o_busy && cfg_bad;

	wire [3:0] w1c_clr, evt_set;
	reg [3:0] irq_status_q;
	reg start_pending_q, x_swap_q, w_swap_q, cg_bypass_q;
	reg [31:0] cycles_q;

	assign evt_set = {i_access_err | ctrl_busy_err, cfg_err_pulse | i_core_cfg_err, i_core_err, i_core_done};
	assign w1c_clr = wr_irq ? i_csr_wdata[3:0] : 4'd0;

	always @(posedge i_clk or posedge i_reset) begin: ro_cfg_reg
		if(i_reset) begin
			start_pending_q <= 1'b0;
			w_swap_q <= 1'b0;
			x_swap_q <= 1'b0;
			cg_bypass_q <= 1'b0;
			cycles_q <= 32'd0;
			irq_status_q <= 4'd0;
		end else begin
			start_pending_q <= start_fire;
			x_swap_q <= wr_ctrl && !o_busy && i_csr_wdata[1];
			w_swap_q <= wr_ctrl && !o_busy && i_csr_wdata[2];
			irq_status_q <= (irq_status_q & ~w1c_clr) | evt_set;
			if(start_fire) begin
				cycles_q <= 32'd0;
			end else if(o_busy) begin
				cycles_q <= cycles_q + 32'd1;
			end

			if(wr_ctrl && !o_busy) begin
				cg_bypass_q <= i_csr_wdata[3];
			end
		end
	end

	assign o_layer_start = start_pending_q;
	assign o_busy = i_core_busy | start_pending_q; 
	assign o_x_swap = x_swap_q;
	assign o_w_swap = w_swap_q;

	assign o_irq = |(irq_status_q & irq_mask_q);
	assign o_cg_bypass = cg_bypass_q;
	
	// Read MUX
	localparam [7:0] HW_FEAT = 8'hFF; // bit 7: hỗ trợ NO_RELU

	always @(*) begin : csr_read_mux
    	case (i_csr_addr)
        	HW_ID: o_csr_rdata = {HW_FEAT, ARRAY_COLS[7:0], ARRAY_ROWS[7:0], VERSION[7:0]};
        	HW_MEM: o_csr_rdata = {WGT_MEM_DEPTH[15:0], IFMAP_MEM_DEPTH[15:0]};
        	HW_LIMIT: o_csr_rdata = {COUT_MAX[15:0], FEEDER_DEPTH[15:0]};
        	HW_BIAS: o_csr_rdata = {16'd0, BIAS_DEPTH[15:0]};

        	STATUS: o_csr_rdata = {29'd0, i_ifmap_read_bank, i_wgt_read_bank, o_busy};
        	IRQ_STATUS: o_csr_rdata = {28'd0, irq_status_q};
        	IRQ_EN: o_csr_rdata = {28'd0, irq_mask_q};
        	CYCLES: o_csr_rdata = cycles_q;

        	CFG_SHAPE: o_csr_rdata = {cout_q, out_len_q};
        	CFG_WINDOW: o_csr_rdata = {window_step_q, k_len_q};
        	CFG_MODE: o_csr_rdata = {3'd0, no_relu_q, flags_q, pad_next_q[7:0], 7'd0, gap_en_q, 7'd0, pool_en_q};
        	CFG_BASE: o_csr_rdata = {b_base_q, w_base_q};
        	CFG_DILATION: o_csr_rdata = {row_skip_q, row_len_q};

        	default: o_csr_rdata = 32'd0; // CTRL (WO) và ô trống đều trả 0
    	endcase
	end
endmodule