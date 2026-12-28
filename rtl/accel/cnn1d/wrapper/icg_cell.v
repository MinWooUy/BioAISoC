`default_nettype none

module icg_cell (
	input wire i_clk,
	input wire i_en, 
	input wire i_test_en,
	
	output wire o_gclock
);

`ifdef SYNTH_SKY130
	// ASIC: cell cắt xung có sẵn của sky130
	sky130_fd_sc_hd__dlclkp_4 u_icg (.CLK(i_clk), .GATE(i_en | i_test_en), .GCLK(o_gclock));
`elsif ALTERA_RESERVED_QIS
	// FPGA (Quartus tự định nghĩa macro này khi tổng hợp): không cắt xung để tránh lệch clock
	assign o_gclock = i_clk;
`else
	// Mô phỏng: latch mở khi clock = 0 nên enable đổi lúc clock = 1 không sinh xung ngắn
	reg en_latched;

	always @(*) begin
		if(!i_clk) begin
			en_latched = i_en | i_test_en;
		end
	end

	assign o_gclock = i_clk & en_latched;
`endif

endmodule

`default_nettype wire
