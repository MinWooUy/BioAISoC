`timescale 1ns/1ps
// Chay TRON mot mo hinh (conv0..conv3, fc1, fc2) tren conv1d_layer_top va so voi golden sau MOI layer.
// Mo hinh bat ky (ECG, PPG): cau hinh layer, trong so va golden doc tu file hex trong thu muc +dir=...
//   MODEL=ppg WINDOWS=2 sim/run_tb.sh --iverilog --param ARRAY_ROWS=6 --param ARRAY_COLS=5 tb_model_layers
// run_tb.sh tu sinh thu muc vector bang model/scripts/gen_c_model.py --rtl-vectors.
// +layers=N: chi chay N layer dau. +dump=<thu muc>: ghi dau ra tung layer ra <thu muc>/s<mau>_l<layer>_out.hex,
// moi dong mot byte, de so bang common/compare.py.
// Chi dung cong ngoai cua conv1d_layer_top (cong doc debug + GAP), nen khong phu thuoc cau truc ben trong.
module tb_model_layers;
	parameter ARRAY_ROWS = 3;
	parameter ARRAY_COLS = 3;
	parameter COUT_MAX = 64;
	localparam CFG_HEAD = 4, CFG_STRIDE = 12, MAX_LAYERS = 8;

	reg clk = 0, reset = 1;
	always #5 clk = ~clk;

	reg x_wr_en = 0, x_swap = 0, w_wr_en = 0, w_swap = 0;
	reg [15:0] x_wr_addr = 0, w_wr_addr = 0;
	reg signed [7:0] x_wr_data = 0, w_wr_data = 0;
	reg bias_wr_en = 0, shift_wr_en = 0;
	reg [15:0] bias_wr_addr = 0, shift_wr_addr = 0;
	reg [31:0] bias_wr_data = 0;
	reg [7:0] shift_wr_data = 0;

	reg layer_start = 0;
	reg [15:0] out_len = 0, cout = 0, k_len = 0, window_step = 0, pad_next = 0;
	reg [15:0] row_len = 0, row_skip = 0;   // dilation: byte cua mot hang (Cin), so byte bo qua sau moi hang
	reg pool_en = 0, gap_en = 0;
	reg [3:0] flags = 0;
	reg [15:0] gap_rd_idx = 0, dbg_rd_addr = 0;
	reg dbg_rd_en = 0;
	wire [15:0] gap_rd_data;
	wire signed [7:0] dbg_rd_data;
	wire dbg_rd_valid, busy, done, err;

	conv1d_layer_top #(
		.DATA_W(8), .ACC_W(32), .COUT_MAX(COUT_MAX),
		.ARRAY_ROWS(ARRAY_ROWS), .ARRAY_COLS(ARRAY_COLS)
	) dut (
		.i_clk(clk), .i_reset(reset),
		.i_x_wr_en(x_wr_en), .i_x_wr_addr(x_wr_addr), .i_x_wr_data(x_wr_data), .i_x_swap(x_swap),
		.i_w_wr_en(w_wr_en), .i_w_wr_addr(w_wr_addr), .i_w_wr_data(w_wr_data), .i_w_swap(w_swap),
		.i_bias_wr_en(bias_wr_en), .i_bias_wr_addr(bias_wr_addr), .i_bias_wr_data(bias_wr_data),
		.i_shift_wr_en(shift_wr_en), .i_shift_wr_addr(shift_wr_addr), .i_shift_wr_data(shift_wr_data),
		.i_layer_start(layer_start), .i_out_len(out_len), .i_cout(cout), .i_k_len(k_len),
		.i_window_step(window_step), .i_pool_en(pool_en), .i_gap_en(gap_en), .i_pad_next(pad_next),
		.i_flags(flags), .i_relu_en(1'b1), .i_w_base(16'd0), .i_b_base(16'd0),
		.i_row_len(row_len), .i_row_skip(row_skip),
		.i_gap_rd_idx(gap_rd_idx), .o_gap_rd_data(gap_rd_data),
		.i_dbg_rd_en(dbg_rd_en), .i_dbg_rd_addr(dbg_rd_addr),
		.o_dbg_rd_data(dbg_rd_data), .o_dbg_rd_valid(dbg_rd_valid),
		.o_busy(busy), .o_done(done), .o_err(err),
		.o_cfg_err(), .o_ifmap_read_bank(), .o_wgt_read_bank()
	);

	// Vector (xem emit_rtl_vectors trong model/scripts/gen_c_model.py)
	reg [31:0] cfg  [0:CFG_HEAD + CFG_STRIDE*MAX_LAYERS - 1];
	reg [7:0]  wmem [0:65535];   // trong so moi layer noi tiep
	reg [31:0] bmem [0:1023];
	reg [7:0]  smem [0:1023];
	reg [7:0]  pmem [0:1023];
	reg [7:0]  xmem [0:65535];   // dau vao da pad, moi mau noi tiep
	reg [7:0]  amem [0:1023];
	reg [7:0]  emem [0:262143];  // golden moi layer, moi mau noi tiep
	reg [8*256-1:0] dir, dump_dir, dump_file;

	integer n_layers, n_windows, x_len, n_aux;
	integer i, win, layer, base, w_off, b_off, e_off, n_w, n_exp;
	integer errors, layer_errors, cyc0, cycles, cyc_window;
	integer dump, dump_fd;      // +dump: dump = 1, dump_fd la file dang ghi
	integer run_layers;         // +layers: so layer se chay (mac dinh n_layers)
	reg [7:0] got;

	task load_input;   // dau vao da pad cua mau win -> bank GHI, roi swap
		begin
			for (i = 0; i < x_len; i = i + 1) begin
				@(negedge clk); x_wr_en = 1; x_wr_addr = i; x_wr_data = xmem[win*x_len + i];
			end
			@(negedge clk); x_wr_en = 0; x_swap = 1;
			@(negedge clk); x_swap = 0;
		end
	endtask

	task load_layer;   // cau hinh + trong so + bias + shift + preshift cua mot layer
		begin
			base = CFG_HEAD + layer*CFG_STRIDE;
			out_len = cfg[base]; cout = cfg[base + 1]; k_len = cfg[base + 2]; window_step = cfg[base + 3];
			pool_en = cfg[base + 4]; gap_en = cfg[base + 5]; pad_next = cfg[base + 6]; flags = cfg[base + 7];
			n_w = cfg[base + 8]; n_exp = cfg[base + 9];
			row_len = cfg[base + 10]; row_skip = cfg[base + 11];
			for (i = 0; i < n_w; i = i + 1) begin
				@(negedge clk); w_wr_en = 1; w_wr_addr = i; w_wr_data = wmem[w_off + i];
			end
			@(negedge clk); w_wr_en = 0; w_swap = 1;
			@(negedge clk); w_swap = 0;
			for (i = 0; i < cout; i = i + 1) begin
				@(negedge clk);
				bias_wr_en = 1; bias_wr_addr = i; bias_wr_data = bmem[b_off + i];
				shift_wr_en = 1; shift_wr_addr = i; shift_wr_data = smem[b_off + i];
			end
			for (i = 0; i < cout; i = i + 1) begin   // preshift o dia chi COUT_MAX + kenh
				@(negedge clk); bias_wr_en = 0;
				shift_wr_en = 1; shift_wr_addr = COUT_MAX + i; shift_wr_data = pmem[b_off + i];
			end
			@(negedge clk); bias_wr_en = 0; shift_wr_en = 0;
			if (flags[3])   // gap_in: host ghi nhanh phu vao hang 2, sau phan GAP
				for (i = 0; i < n_aux; i = i + 1) begin
					@(negedge clk); x_wr_en = 1; x_wr_addr = 3*k_len - n_aux + i; x_wr_data = amem[win*n_aux + i];
				end
			@(negedge clk); x_wr_en = 0;
		end
	endtask

	task run_layer;
		begin
			cyc0 = $time / 10;
			@(negedge clk); layer_start = 1;
			@(negedge clk); layer_start = 0;
			wait (done);
			@(negedge clk);
			cycles = $time / 10 - cyc0;
			if (err) begin errors = errors + 1; $display("[FAIL] layer %0d: fmap_writer overrun", layer); end
		end
	endtask

	task read_output;   // byte thu i cua dau ra: GAP (u16 little-endian) hoac ifmap SRAM
		begin
			if (gap_en) begin
				gap_rd_idx = i / 2; #1;
				got = (i % 2) ? gap_rd_data[15:8] : gap_rd_data[7:0];
			end else begin
				@(negedge clk); dbg_rd_en = 1; dbg_rd_addr = i;
				@(negedge clk); dbg_rd_en = 0;
				while (!dbg_rd_valid) @(negedge clk);
				got = dbg_rd_data;
			end
		end
	endtask

	task check_layer;
		begin
			layer_errors = 0;
			if (dump) begin
				$sformat(dump_file, "%0s/s%03d_l%0d_out.hex", dump_dir, win, layer);
				dump_fd = $fopen(dump_file, "w");
				if (dump_fd == 0) begin $display("[FAIL] khong ghi duoc %0s", dump_file); $finish; end
			end
			for (i = 0; i < n_exp; i = i + 1) begin
				read_output;
				if (dump) $fdisplay(dump_fd, "%02x", got);
				if (got !== emem[e_off + i]) begin
					layer_errors = layer_errors + 1;
					if (layer_errors <= 5)
						$display("[FAIL] mau %0d layer %0d byte %0d: got=%0d want=%0d", win, layer, i, $signed(got), $signed(emem[e_off + i]));
				end
			end
			if (dump) $fclose(dump_fd);
			errors = errors + layer_errors;
			$display("mau %0d layer %0d: %7d chu ky, %0d/%0d byte khop golden", win, layer, cycles, n_exp - layer_errors, n_exp);
			$fflush;
		end
	endtask

	initial begin
		if (!$value$plusargs("dir=%s", dir)) dir = "sim/out/model";
		dump = $value$plusargs("dump=%s", dump_dir);
		$readmemh({dir, "/cfg.hex"}, cfg);
		$readmemh({dir, "/w.hex"}, wmem);
		$readmemh({dir, "/b.hex"}, bmem);
		$readmemh({dir, "/s.hex"}, smem);
		$readmemh({dir, "/p.hex"}, pmem);
		$readmemh({dir, "/x.hex"}, xmem);
		$readmemh({dir, "/aux_in.hex"}, amem);
		$readmemh({dir, "/exp.hex"}, emem);
		n_layers = cfg[0]; n_windows = cfg[1]; x_len = cfg[2]; n_aux = cfg[3];
		if (^cfg[0] === 1'bx) begin $display("[FAIL] khong doc duoc vector trong %0s", dir); $finish; end
		if (!$value$plusargs("layers=%d", run_layers) || run_layers > n_layers) run_layers = n_layers;
		errors = 0; e_off = 0;
		repeat (4) @(negedge clk);
		reset = 0;
		repeat (2) @(negedge clk);

		for (win = 0; win < n_windows; win = win + 1) begin
			w_off = 0; b_off = 0; cyc_window = 0;
			load_input;
			for (layer = 0; layer < run_layers; layer = layer + 1) begin
				load_layer;
				run_layer;
				check_layer;
				cyc_window = cyc_window + cycles;
				w_off = w_off + n_w; b_off = b_off + cout; e_off = e_off + n_exp;
			end
			for (layer = run_layers; layer < n_layers; layer = layer + 1)   // bo qua golden cua cac layer khong chay
				e_off = e_off + cfg[CFG_HEAD + layer*CFG_STRIDE + 9];
			$display("mau %0d: tong %0d chu ky", win, cyc_window);
		end

		if (errors == 0) $display("PASS tb_model_layers %0dx%0d: %0d mau x %0d layer khop golden", ARRAY_ROWS, ARRAY_COLS, n_windows, run_layers);
		else $display("[FAIL] tb_model_layers: %0d byte sai", errors);
		$finish;
	end
endmodule
