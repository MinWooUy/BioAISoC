`timescale 1ns/1ps
// Ghi moc thoi gian (chu ky) cua TUNG O trong mot layer conv chay lien tiep, va so golden sau moi layer.
//
// Nhieu o cung nam trong duong ong, nhung o di qua moi khau theo dung thu tu: su kien thu n cua
// mot khau thuoc ve o thu n. Monitor chi DOC tin hieu phan cung. Moi o in mot dong
//     TILE,<layer>,<idx>,<K>,<ru>,<cu>,<8 moc chu ky>
//
// Chay (Git Bash, trong thu muc RTL):
//   sim/run_tb.sh tb_tile_timing                                   # 7x7, chi conv0
//   sim/run_tb.sh --param LAST_LAYER=3 tb_tile_timing              # ca conv0..conv3
//   sim/run_tb.sh --param ARRAY_ROWS=3 --param ARRAY_COLS=3 tb_tile_timing
//
// Moc:
//   0 start   layer controller phat o                    4 post    hau xu ly bat dau
//   1 accept  khau nap nhan o                            5 postv   hau xu ly xong
//   2 feed    feeder bat dau phat o vao mang                6 wstart  fmap_writer nhan o
//   3 drain   ket qua o da o shadow, PSM bat dau xa          7 wdone   ghi xong
module tb_tile_timing;
	parameter ARRAY_ROWS = 7;
	parameter ARRAY_COLS = 7;
	parameter LAST_LAYER = 0;   // 0..3: chay den layer nay (3 = ca 4 layer, rat lau)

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
	reg pool_en = 0, gap_en = 0;
	reg [15:0] gap_rd_idx = 0;
	wire [15:0] gap_rd_data;
	wire busy, done, err;

	reg dbg_rd_en = 0;
	reg [15:0] dbg_rd_addr = 0;
	wire [7:0] dbg_rd_data;

	conv1d_layer_top #(
		.DATA_W(8), .ACC_W(32),
		.ARRAY_ROWS(ARRAY_ROWS), .ARRAY_COLS(ARRAY_COLS)
	) dut (
		.i_clk(clk), .i_reset(reset),
		.i_x_wr_en(x_wr_en), .i_x_wr_addr(x_wr_addr), .i_x_wr_data(x_wr_data), .i_x_swap(x_swap),
		.i_w_wr_en(w_wr_en), .i_w_wr_addr(w_wr_addr), .i_w_wr_data(w_wr_data), .i_w_swap(w_swap),
		.i_bias_wr_en(bias_wr_en), .i_bias_wr_addr(bias_wr_addr), .i_bias_wr_data(bias_wr_data),
		.i_shift_wr_en(shift_wr_en), .i_shift_wr_addr(shift_wr_addr), .i_shift_wr_data(shift_wr_data),
		.i_layer_start(layer_start), .i_out_len(out_len), .i_cout(cout), .i_k_len(k_len),
		.i_window_step(window_step), .i_pool_en(pool_en), .i_gap_en(gap_en), .i_pad_next(pad_next),
		.i_flags(4'd0), .i_relu_en(1'b1), .i_w_base(16'd0), .i_b_base(16'd0),
		.i_gap_rd_idx(gap_rd_idx), .o_gap_rd_data(gap_rd_data),
		.i_dbg_rd_en(dbg_rd_en), .i_dbg_rd_addr(dbg_rd_addr), .o_dbg_rd_data(dbg_rd_data), .o_dbg_rd_valid(),
		.i_row_len(16'd0), .i_row_skip(16'd0),
		.o_busy(busy), .o_done(done), .o_err(err),
		.o_cfg_err(), .o_ifmap_read_bank(), .o_wgt_read_bank()
	);

	// ------------------------------------------------------------------ monitor
	integer cyc = 0;
	always @(posedge clk) cyc <= cyc + 1;

	localparam N_EV = 8, MAX_TILES = 4096;
	integer layer;                           // layer dang chay (tb gan)
	integer t_ev [0:N_EV*MAX_TILES-1];       // t_ev[su_kien*MAX_TILES + o]
	integer n_ev [0:N_EV-1];
	integer tk [0:MAX_TILES-1], tru [0:MAX_TILES-1], tcu [0:MAX_TILES-1];
	integer tiles_bad, e, q;

	wire [N_EV-1:0] ev = {dut.writer_done, dut.writer_start, dut.u_tile.o_post_valid, dut.u_tile.g_post.post_fire,
	                      dut.tile_drain, dut.u_tile.core_feeder_start, dut.tile_accept, dut.ctrl_tile_start};

	task clear_stamps;
		for (e = 0; e < N_EV; e = e + 1) n_ev[e] = 0;
	endtask

	always @(posedge clk) if (!reset) begin
		if (dut.tile_accept) begin
			tk[n_ev[1]] = dut.ctrl_k_len; tru[n_ev[1]] = dut.ctrl_rows; tcu[n_ev[1]] = dut.ctrl_cols;
		end
		for (e = 0; e < N_EV; e = e + 1)
			if (ev[e]) begin t_ev[e*MAX_TILES + n_ev[e]] = cyc; n_ev[e] = n_ev[e] + 1; end
	end

	// Cuoi layer: in moc tung o; moi o phai du 8 moc va cac moc khong lui
	task report_tiles;
		input integer n;
		begin
			tiles_bad = 0;
			for (e = 0; e < N_EV; e = e + 1) if (n_ev[e] != n) tiles_bad = tiles_bad + 1;
			for (q = 0; q < n_ev[0]; q = q + 1) begin
				$write("TILE,%0d,%0d,%0d,%0d,%0d", layer, q, tk[q], tru[q], tcu[q]);
				for (e = 0; e < N_EV; e = e + 1) begin
					$write(",%0d", t_ev[e*MAX_TILES + q]);
					if (e > 0 && t_ev[e*MAX_TILES + q] < t_ev[(e-1)*MAX_TILES + q]) tiles_bad = tiles_bad + 1;
				end
				$write("\n");
			end
		end
	endtask

	// ------------------------------------------------------------------ kich thich + golden
	reg [7:0]  xmem  [0:511];
	reg [7:0]  wmem  [0:16383];
	reg [31:0] bmem  [0:63];
	reg [7:0]  smem  [0:63];
	reg [7:0]  emem  [0:4095];
	reg [15:0] gmem  [0:63];

	integer i, errors, nw, ne, cyc_start, cyc_total, layer_cycles, exp_tiles, rows_eff;
	integer n_cout;
	reg [7:0] got;
	reg match_board;

	task load_layer_params;
		input integer l;
		begin
			case (l)
				0: begin out_len = 360; cout = 16; k_len = 7;   window_step = 1;  pool_en = 1; gap_en = 0; pad_next = 2; nw = 112;   ne = 184*16; end
				1: begin out_len = 180; cout = 32; k_len = 80;  window_step = 16; pool_en = 1; gap_en = 0; pad_next = 1; nw = 2560;  ne = 92*32;  end
				2: begin out_len = 90;  cout = 64; k_len = 96;  window_step = 32; pool_en = 1; gap_en = 0; pad_next = 1; nw = 6144;  ne = 47*64;  end
				default: begin out_len = 45; cout = 64; k_len = 192; window_step = 64; pool_en = 0; gap_en = 1; pad_next = 0; nw = 12288; ne = 0; end
			endcase
		end
	endtask

	// So chu ky 7x7 cua conv0..conv3, tinh tu lich phat o, khong lay tu mo phong 7x7:
	//   phat o sau cach o truoc max(nap, K + 1, R + 2C), nap = max(tong hang SRAM cua ru cua so, cua cu kenh) + 6
	//   R + 2C: R + C de moi PE trao shadow, C de mot luot dich keo bias cua o sau vao
	//   o cuoi bat dau xa sau khi vao mang max(K + 1, R + 2C) + R + C chu ky, xa trong C buoc
	//   ca layer = luc o cuoi ghi xong + 2*pad_next*cout + 7; hang so 7 hieu chinh tu mo phong mang 6x5
	function integer board_cycles;
		input integer l;
		begin
			case (l)
				0: board_cycles = 3910;
				1: board_cycles = 12341;
				2: board_cycles = 14810;
				default: board_cycles = 13726;
			endcase
		end
	endfunction

	initial begin
		errors = 0; cyc_total = 0;
		layer = 0;
		clear_stamps;
		repeat (4) @(negedge clk);
		reset = 0;
		repeat (2) @(negedge clk);

		$display("TILE_HEADER,layer,idx,K,ru,cu,start,accept,feed,drain,post,postv,wstart,wdone");
		$display("CONFIG,%0d,%0d", ARRAY_ROWS, ARRAY_COLS);

		// input layer 0: 366 byte, vao bank ghi roi swap
		$readmemh("sim/hex/x0.hex", xmem);
		for (i = 0; i < 366; i = i + 1) begin
			@(negedge clk); x_wr_en = 1; x_wr_addr = i; x_wr_data = xmem[i];
		end
		@(negedge clk); x_wr_en = 0;
		@(negedge clk); x_swap = 1;
		@(negedge clk); x_swap = 0;

		for (layer = 0; layer <= LAST_LAYER; layer = layer + 1) begin
			load_layer_params(layer);
			case (layer)
				0: begin $readmemh("sim/hex/w0.hex", wmem); $readmemh("sim/hex/b0.hex", bmem); $readmemh("sim/hex/s0.hex", smem); $readmemh("sim/hex/exp0.hex", emem); end
				1: begin $readmemh("sim/hex/w1.hex", wmem); $readmemh("sim/hex/b1.hex", bmem); $readmemh("sim/hex/s1.hex", smem); $readmemh("sim/hex/exp1.hex", emem); end
				2: begin $readmemh("sim/hex/w2.hex", wmem); $readmemh("sim/hex/b2.hex", bmem); $readmemh("sim/hex/s2.hex", smem); $readmemh("sim/hex/exp2.hex", emem); end
				3: begin $readmemh("sim/hex/w3.hex", wmem); $readmemh("sim/hex/b3.hex", bmem); $readmemh("sim/hex/s3.hex", smem); $readmemh("sim/hex/gap.hex", gmem); end
			endcase
			n_cout = cout;

			// weight [Cout][K] -> bank ghi, swap
			for (i = 0; i < nw; i = i + 1) begin
				@(negedge clk); w_wr_en = 1; w_wr_addr = i; w_wr_data = wmem[i];
			end
			@(negedge clk); w_wr_en = 0;
			@(negedge clk); w_swap = 1;
			@(negedge clk); w_swap = 0;

			// bias + shift theo kenh
			for (i = 0; i < n_cout; i = i + 1) begin
				@(negedge clk);
				bias_wr_en = 1; bias_wr_addr = i; bias_wr_data = bmem[i];
				shift_wr_en = 1; shift_wr_addr = i; shift_wr_data = smem[i];
			end
			@(negedge clk); bias_wr_en = 0; shift_wr_en = 0;

			// chay layer; dem o de doi chieu voi cong thuc
			clear_stamps;
			cyc_start = $time / 10;
			@(negedge clk); layer_start = 1;
			@(negedge clk); layer_start = 0;
			wait (done);
			@(negedge clk);
			layer_cycles = $time / 10 - cyc_start;
			cyc_total = cyc_total + layer_cycles;
			$display("LAYER,%0d,%0d,%0d", layer, layer_cycles, n_ev[7]);
			$display("layer %0d xong sau %0d chu ky, %0d o, err=%0d", layer, layer_cycles, n_ev[7], err);
			if (err) begin errors = errors + 1; $display("[FAIL] layer %0d: err=1 (overrun)", layer); end

			// so o phai bang ceil(T / rows) * ceil(Cout / C)
			rows_eff = pool_en ? (ARRAY_ROWS & ~1) : ARRAY_ROWS;
			report_tiles(n_ev[7]);
			exp_tiles = ((out_len + rows_eff - 1) / rows_eff) * ((cout + ARRAY_COLS - 1) / ARRAY_COLS);
			if (n_ev[7] != exp_tiles) begin
				errors = errors + 1;
				$display("[FAIL] layer %0d: so o = %0d, cong thuc = %0d", layer, n_ev[7], exp_tiles);
			end else $display("[PASS] layer %0d: so o = %0d khop ceil(T/R)*ceil(Cout/C)", layer, n_ev[7]);
			if (tiles_bad != 0) begin errors = errors + 1; $display("[FAIL] layer %0d: thieu moc hoac moc lui", layer); end
			else $display("[PASS] layer %0d: %0d o deu du 8 moc, dung thu tu", layer, n_ev[7]);

			// 7x7: so chu ky phai trung cong thuc
			if (ARRAY_ROWS == 7 && ARRAY_COLS == 7) begin
				if (layer_cycles != board_cycles(layer)) begin
					errors = errors + 1;
					$display("[FAIL] layer %0d: %0d chu ky, cong thuc = %0d", layer, layer_cycles, board_cycles(layer));
				end else $display("[PASS] layer %0d: %0d chu ky trung cong thuc", layer, layer_cycles);
			end

			if (layer < 3) begin
				// output da swap sang bank DOC cua ifmap
				for (i = 0; i < ne; i = i + 1) begin
					@(negedge clk); dbg_rd_en = 1; dbg_rd_addr = i;
					@(negedge clk); dbg_rd_en = 0; got = dbg_rd_data;
					if (got !== emem[i]) begin
						errors = errors + 1;
						if (errors < 20)
							$display("[FAIL] layer %0d fmap[%0d] (t=%0d c=%0d): got=%0d want=%0d",
								layer, i, i / n_cout, i % n_cout, $signed(got), $signed(emem[i]));
					end
				end
				$display("layer %0d: so sanh %0d byte output (da pad)", layer, ne);
			end else begin
				for (i = 0; i < 64; i = i + 1) begin
					gap_rd_idx = i; #1;
					if (gap_rd_data !== gmem[i]) begin
						errors = errors + 1;
						if (errors < 20) $display("[FAIL] gap[%0d]: got=%0d want=%0d", i, gap_rd_data, gmem[i]);
					end
				end
				$display("layer 3: so sanh GAP 64 kenh");
			end
		end

		if (errors == 0) begin
			$display("[PASS] tb_tile_timing %0dx%0d: layer 0..%0d khop golden, tong %0d chu ky", ARRAY_ROWS, ARRAY_COLS, LAST_LAYER, cyc_total);
			$display("RESULT : ALL TESTS PASSED");
		end else begin
			$display("[FAIL] tb_tile_timing: %0d loi", errors);
			$display("RESULT : FAILED");
		end
		$finish;
	end

	initial begin
		#2000000000;
		$display("[FAIL] TIMEOUT");
		$finish;
	end
endmodule
