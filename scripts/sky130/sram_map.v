// Mục đích: thay mỗi ô nhớ mà memory_libmap chọn bằng một SRAM macro thật. Dùng bởi scripts/synth_sky130.sh, SRAM=macro.

// ifmap, trọng số, bias: macro một cổng, ghi được ưu tiên
module \$__SRAM_1024x32_ (
	input wire PORT_R_CLK, PORT_R_RD_EN,
	input wire [9:0] PORT_R_ADDR,
	output wire [31:0] PORT_R_RD_DATA,
	input wire PORT_W_CLK,
	input wire [3:0] PORT_W_WR_EN,
	input wire [9:0] PORT_W_ADDR,
	input wire [31:0] PORT_W_WR_DATA
);
	wire ghi = |PORT_W_WR_EN;

	CF_SRAM_1024x32 u_sram (
		.CLKin(PORT_R_CLK),
		.EN(ghi | PORT_R_RD_EN),
		.R_WB(~ghi),
		.AD(ghi ? PORT_W_ADDR : PORT_R_ADDR),
		.DI(PORT_W_WR_DATA),
		.BEN({{8{PORT_W_WR_EN[3]}}, {8{PORT_W_WR_EN[2]}}, {8{PORT_W_WR_EN[1]}}, {8{PORT_W_WR_EN[0]}}}),
		.DO(PORT_R_RD_DATA),
		.TM(1'b0), .SM(1'b0), .WLBI(1'b0), .WLOFF(1'b0),
		.ScanInCC(1'b0), .ScanInDL(1'b0), .ScanInDR(1'b0), .ScanOutCC(),
		.vpwrac(1'b1), .vpwrpc(1'b1)   // không dùng công tắc nguồn bên trong macro: nối lên 1
	);
endmodule

// FIFO: cổng 0 chỉ ghi, cổng 1 chỉ đọc
module \$__SRAM_256x32_2P_ (
	input wire PORT_R_CLK, PORT_R_RD_EN,
	input wire [7:0] PORT_R_ADDR,
	output wire [31:0] PORT_R_RD_DATA,
	input wire PORT_W_CLK,
	input wire [3:0] PORT_W_WR_EN,
	input wire [7:0] PORT_W_ADDR,
	input wire [31:0] PORT_W_WR_DATA
);
	wire [31:0] dout;

	sky130_sram_1kbyte_1rw1r_32x256_8 u_sram (
		.clk0(PORT_W_CLK), .csb0(~|PORT_W_WR_EN), .web0(1'b0),
		.wmask0(PORT_W_WR_EN), .addr0(PORT_W_ADDR), .din0(PORT_W_WR_DATA), .dout0(),
		.clk1(PORT_R_CLK), .csb1(~PORT_R_RD_EN), .addr1(PORT_R_ADDR), .dout1(dout)
	);

	// Macro này chỉ giữ dữ liệu trong chu kỳ ngay sau khi đọc, còn feed_lane đọc một từ rồi dùng nhiều chu kỳ. Phải tự giữ.
	reg vua_doc;
	reg [31:0] giu;
	assign PORT_R_RD_DATA = vua_doc ? dout : giu;
	always @(posedge PORT_R_CLK) begin
		vua_doc <= PORT_R_RD_EN;
		if (vua_doc) giu <= dout;
	end
endmodule
