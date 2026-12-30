`default_nettype none

module soc_top#(
	parameter SRAM_PRELOAD = "" // file hex chứa chương trình CPU
)(
	input wire HCLK, HRESETn,
	output wire o_irq
);

	localparam [31:0] SRAM = 32'h2000_0000;

	// Bus AHB giữa CPU và soc_bus
	wire [31:0] HADDR, HWDATA, HRDATA;
	wire [1:0] HTRANS;
	wire [2:0] HSIZE;
	wire [3:0] HPROT;
	wire HWRITE, HREADY, HRESP;
	wire pwrup, unblock;

	// CPU
	hazard3_cpu_1port #(
		.RESET_VECTOR(SRAM), // Lệnh đầu tiên nằm ở đầu SRAM
		.MTVEC_INIT (SRAM + 32'h100) // Nơi nhảy tới khi có lỗi
	) u_cpu(
		.clk(HCLK), .clk_always_on(HCLK), .rst_n(HRESETn),

		// bus AHB
		.haddr(HADDR), .hwrite(HWRITE), .htrans(HTRANS), .hsize(HSIZE), .hprot(HPROT),
		.hwdata(HWDATA), .hrdata(HRDATA), .hready(HREADY), .hresp(HRESP), .hexokay(1'b1),
		.hburst(), .hmastlock(), .hmaster(), .hexcl(),

		// Không dùng tiết kiệm điện: nối vòng
		.pwrup_req(pwrup), .pwrup_ack(pwrup), .unblock_out(unblock), .unblock_in(unblock), .clk_en(),

		// ngắt từ wrapper
		.fence_i_vld(), .fence_d_vld(), .fence_rdy(1'b1),
		.irq(o_irq), .soft_irq(1'b0), .timer_irq(1'b0),
		.mhartid_val(32'd0), .eco_version(4'd0),

		// Không dùng gỡ lỗi (DEBUG_SUPPORT = 0)
		.dbg_req_halt(1'b0), .dbg_req_halt_on_reset(1'b0), .dbg_req_resume(1'b0),
		.dbg_halted(), .dbg_running(),
		.dbg_data0_rdata(32'd0), .dbg_data0_wdata(), .dbg_data0_wen(),
		.dbg_instr_data(32'd0), .dbg_instr_data_vld(1'b0), .dbg_instr_data_rdy(),
		.dbg_instr_caught_exception(), .dbg_instr_caught_ebreak(),
		.dbg_sbus_addr(32'd0), .dbg_sbus_write(1'b0), .dbg_sbus_size(2'd0), .dbg_sbus_vld(1'b0),
		.dbg_sbus_wdata(32'd0), .dbg_sbus_rdy(), .dbg_sbus_err(), .dbg_sbus_rdata()
	);

	// Bus, SRAM, Wrapper CNN1D
	soc_bus #(
		.SRAM_PRELOAD(SRAM_PRELOAD)
	) u_bus(
		.HCLK(HCLK), .HRESETn(HRESETn),
		.HADDR  (HADDR), .HTRANS (HTRANS), .HWRITE(HWRITE), .HSIZE  (HSIZE), .HWDATA(HWDATA),
		.HRDATA(HRDATA), .HREADY (HREADY), .HRESP  (HRESP), .o_irq  (o_irq)
	);
endmodule

`default_nettype wire