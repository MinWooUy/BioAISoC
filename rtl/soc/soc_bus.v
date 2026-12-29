`default_nettype none

module soc_bus #(
	parameter SRAM_PRELOAD = ""
)(
	input wire HCLK, HRESETn,
	input wire[31:0] HADDR,
	input wire[1:0] HTRANS,
	input wire HWRITE,
	input wire[2:0] HSIZE,
	input wire[31:0] HWDATA,

	output wire[31:0] HRDATA,
	output wire HRESP, HREADY,
	output wire o_irq
);
	wire [31:0] sram0_haddr, sram0_hwdata, sram0_hrdata;
	wire [2:0] sram0_hsize;
	wire [1:0] sram0_htrans;
	wire sram0_hwrite, sram0_hready, sram0_hready_resp, sram0_hresp;

	wire [31:0] cnn_haddr, cnn_hwdata, cnn_hrdata;
	wire [2:0] cnn_hsize;
	wire [1:0] cnn_htrans;
	wire cnn_hwrite, cnn_hready, cnn_hready_resp, cnn_hresp;

	// ahbl_splitter (bộ chia)
	ahbl_splitter #(
		.N_PORTS(2),
		.ADDR_MAP({32'h5000_0000, 32'h2000_0000}), // cnn1d , sram 64KB
		.ADDR_MASK({32'hFFFC_0000, 32'hFFFF_0000})
	)u_split(
		.clk(HCLK), .rst_n(HRESETn),
		
		.src_hready(HREADY), .src_hready_resp(HREADY), .src_hresp(HRESP),
		.src_haddr(HADDR), .src_hwrite(HWRITE), .src_htrans(HTRANS), .src_hsize(HSIZE),
		.src_hburst(3'b000), .src_hprot(4'b0011), .src_hmastlock(1'b0),
		.src_hwdata(HWDATA), .src_hrdata(HRDATA),
		.dst_hready({cnn_hready, sram0_hready}),
		.dst_hready_resp({cnn_hready_resp, sram0_hready_resp}),
		.dst_hresp({cnn_hresp, sram0_hresp}),
		.dst_haddr({cnn_haddr, sram0_haddr}),
		.dst_hwrite({cnn_hwrite, sram0_hwrite}),
		.dst_htrans({cnn_htrans, sram0_htrans}),
		.dst_hsize({cnn_hsize, sram0_hsize}),
		.dst_hwdata({cnn_hwdata, sram0_hwdata}),
		.dst_hrdata({cnn_hrdata, sram0_hrdata}),
		.dst_hburst(), .dst_hprot(), .dst_hmastlock()
	);

	// ahb_sync_sram: sram 64KB
	ahb_sync_sram #(
		.DEPTH(16384),
		.PRELOAD_FILE(SRAM_PRELOAD)
	) u_sram(
		// Globals
		.clk(HCLK),
		.rst_n(HRESETn),

		// AHB lite slave interface
		.ahbls_hready_resp(sram0_hready_resp),
		.ahbls_hready(sram0_hready),
		.ahbls_hresp(sram0_hresp),
		.ahbls_haddr(sram0_haddr),
		.ahbls_hwrite(sram0_hwrite),
		.ahbls_htrans(sram0_htrans),
		.ahbls_hsize(sram0_hsize),
		.ahbls_hburst(3'b000),
		.ahbls_hprot(4'b0011),
		.ahbls_hmastlock(1'b0),
		.ahbls_hwdata(sram0_hwdata),
		.ahbls_hrdata(sram0_hrdata)
	);

	// cnn1d_wrapper
	cnn1d_wrapper #(
		.VERSION(2),
		.ARRAY_ROWS(4), .ARRAY_COLS(4),
		.IFMAP_MEM_DEPTH(4096),
		.WGT_MEM_DEPTH(16384),
		.FEEDER_DEPTH(1024),
		.COUT_MAX(64),
		.DATA_W(8),
		.ACC_W(32),
		.BIAS_DEPTH(256)
	) u_cnn1d(
	// cnn1d_ahbl_if
		.HCLK(HCLK), .HRESETn(HRESETn),
		.HSEL(1'b1),
		.HADDR(cnn_haddr[17:0]),
		.HTRANS(cnn_htrans),
		.HWRITE(cnn_hwrite),
		.HSIZE(cnn_hsize),
		.HREADY(cnn_hready),
		.HWDATA(cnn_hwdata),
	
		.HRDATA(cnn_hrdata),
		.HREADYOUT(cnn_hready_resp), .HRESP(cnn_hresp),
		.o_irq(o_irq)
	);

endmodule

`default_nettype wire