`timescale 1ns/1ps
// FC1 + FC2 cua CNN Lite tren conv1d_layer_top (dung lai mang PE), so voi golden tung bit:
//   FC1: out_len 3, cout 32, K 68, co row_combine | gap_in  -> h (32 int8) o bank DOC [0..31]
//   FC2: out_len 1, cout 4,  K 32, co out_int32 | argmax    -> 4 logit int32 LE [0..15] + nhan [16]
// gap_mem va so kenh GAP duoc nap thang tu testbench (thay cho conv3) de chay nhanh.
// Vector: python scripts/rtl/gen_fc_hex.py (4 nhip N/S/V/F). Chay tu rtl/cnn1d.
// RESIDENT = 1: trong so FC1/FC2 nap MOT LAN vao cung bank o dia chi W1_BASE / W2_BASE, bias o
// B1_BASE / B2_BASE; moi nhip chi ghi lai shift va doi w_base / b_base trong cau hinh layer.
module tb_fc_layers;
	parameter ARRAY_ROWS = 3;
	parameter ARRAY_COLS = 3;
	parameter FIRST_BEAT = 0;   // chay tu nhip nay (0..3)
	parameter WATCH = 0;        // 1: in trang thai moi 5000 chu ky (go roi khi treo)
	parameter RESIDENT = 0;     // 1: trong so + bias thuong tru (w_base / b_base)
	localparam W1_BASE = RESIDENT ? 1000 : 0, W2_BASE = RESIDENT ? 4000 : 0;
	localparam B1_BASE = RESIDENT ? 100 : 0,  B2_BASE = RESIDENT ? 180 : 0;
	localparam NB = 4, COUT_MAX = 64;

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
	reg [3:0] flags = 0;
	reg [15:0] w_base = 0, b_base = 0;
	wire [15:0] gap_rd_data;
	wire busy, done, err;

	reg dbg_rd_en = 0;
	reg [15:0] dbg_rd_addr = 0;
	wire [7:0] dbg_rd_data;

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
		.i_flags(flags), .i_relu_en(1'b1), .i_w_base(w_base), .i_b_base(b_base),
		.i_gap_rd_idx(16'd0), .o_gap_rd_data(gap_rd_data),
		.i_dbg_rd_en(dbg_rd_en), .i_dbg_rd_addr(dbg_rd_addr), .o_dbg_rd_data(dbg_rd_data), .o_dbg_rd_valid(),
		.i_row_len(16'd0), .i_row_skip(16'd0),
		.o_busy(busy), .o_done(done), .o_err(err),
		.o_cfg_err(), .o_ifmap_read_bank(), .o_wgt_read_bank()
	);

	integer i, beat, errors, cyc0, cyc_fc1, cyc_fc2;
	// ------------------------------------------------------------------ monitor
	integer cyc = 0;
	always @(posedge clk) cyc <= cyc + 1;

	// Gia tri state cua cac FSM (khop localparam trong RTL)
	localparam T_LOAD_START = 3'd2,   /* S_LOAD_WAIT */ T_CORE_START = 3'd3, T_DONE = 3'd5;
	localparam C_LOAD = 3'd1, C_COMPUTE = 3'd2, C_DRAIN = 3'd3, C_DONE = 3'd4, C_PRE_KICK = 3'd5, C_PRE_WAIT = 3'd6;

	wire [2:0] tile_st = dut.u_tile.state_q;
	wire [2:0] core_st = dut.u_tile.u_compute_core.u_controller.state;

	integer layer;                 // layer dang chay (tb gan)
	integer in_tile;               // 1 giua t_start va t_commit
	integer tile_idx, tiles_seen, tiles_bad;
	integer tk, tru, tcu, n_wr;
	integer t_start, t_ldst, t_loaded, t_cload, t_ckick, t_cwait, t_ccomp, t_cdrain, t_cdone;
	integer t_post, t_postv, t_wstart, t_wdone, t_commit;
	integer t_xs0, t_xs1; // fsm
	integer t_lstart, t_gpack, t_gswap, t_run, t_pred, t_fin, t_ldone; // mốc cấp layer
	integer lbeat; // nhịp layer dang chạy

	initial begin
		in_tile = 0; tile_idx = 0; tiles_seen = 0; tiles_bad = 0; n_wr = 0;
	end

	task clear_stamps;
		begin
			t_xs0 = -1; t_xs1 = -1;
			t_start = -1; t_ldst = -1; t_loaded = -1; t_cload = -1; t_ckick = -1; t_cwait = -1; t_ccomp = -1;
			t_cdrain = -1; t_cdone = -1; t_post = -1; t_postv = -1; t_wstart = -1; t_wdone = -1; t_commit = -1;
			n_wr = 0;
		end
	endtask

	// moc phai tang dan va du 13 moc; sai thi tinh vao tiles_bad
	function ordered;
		input integer dummy;
		reg common;
		begin
			common = (t_start >= 0) && (t_ldst >= t_start) && (t_loaded >= t_ldst) && (t_cload >= t_loaded) && (t_ckick >= t_cload) &&
						(t_cwait >= t_ckick) && (t_ccomp >= t_cwait) && (t_cdrain >= t_ccomp) && (t_cdone >= t_cdrain) && (t_post >= t_ccomp) && (t_postv >= t_post) &&
						(t_xs0 >= t_postv) && (t_xs1 >= t_xs0);

			if(layer == 5) begin
				ordered = common && (t_wstart < 0) && (t_commit >= t_xs1) && (n_wr == 0);
			end else begin
				ordered = common && (t_wstart >= t_xs1) && (t_wdone >= t_wstart) && (t_commit >= t_wdone) && (n_wr > 0);
			end
		end
	endfunction

	always @(posedge clk) begin
		if (!reset) begin
			// bat dau o: xoa moc, ghi K, ru, cu cua o
			if (dut.ctrl_tile_start) begin
				clear_stamps;
				in_tile = 1;
				t_start = cyc;
				tk = dut.ctrl_k_len; tru = dut.ctrl_rows; tcu = dut.ctrl_cols;
			end
			if (in_tile) begin
				if(t_xs0 < 0 && dut.xs != 3'd0) t_xs0 = cyc;
				if(t_xs1 < 0 && (dut.comb_fire || dut.xs_done)) t_xs1 = cyc;
				if (t_ldst   < 0 && tile_st == T_LOAD_START) t_ldst   = cyc;
				if (t_loaded < 0 && tile_st == T_CORE_START) t_loaded = cyc;
				if (t_cload  < 0 && core_st == C_LOAD)       t_cload  = cyc;
				if (t_ckick  < 0 && core_st == C_PRE_KICK)   t_ckick  = cyc;
				if (t_cwait  < 0 && core_st == C_PRE_WAIT)   t_cwait  = cyc;
				if (t_ccomp  < 0 && core_st == C_COMPUTE)    t_ccomp  = cyc;
				if (t_cdrain < 0 && core_st == C_DRAIN)      t_cdrain = cyc;
				if (t_cdone  < 0 && core_st == C_DONE)       t_cdone  = cyc;
				if (t_post   < 0 && dut.u_tile.g_post.post_fire) t_post = cyc;
				if (t_postv  < 0 && dut.u_tile.o_post_valid)     t_postv = cyc;
				if (t_wstart < 0 && dut.writer_start)        t_wstart = cyc;
				if (t_wdone  < 0 && dut.writer_done)         t_wdone  = cyc;
				if (dut.wr_en_w || dut.gap_en_w)             n_wr = n_wr + 1;
				if (dut.tile_commit) begin
					t_commit = cyc;
					tiles_seen = tiles_seen + 1;
					if (!ordered(0)) begin
						tiles_bad = tiles_bad + 1;
						if (tiles_bad < 10) $display("[FAIL] layer %0d o %0d: moc khong du hoac khong tang dan", layer, tile_idx);
					end
					$display("TILE,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d",
						layer, tile_idx, tk, tru, tcu,
						t_start, t_ldst, t_loaded, t_cload, t_ckick, t_cwait, t_ccomp, t_cdrain, t_cdone,
						t_post, t_postv, t_wstart, t_wdone, t_commit, n_wr);
					$display("XS, %0d, %0d, %0d, %0d, %0d", layer, beat, tile_idx, t_xs0, t_xs1);
					tile_idx = tile_idx + 1;
					in_tile = 0;
				end
			end
		end
	end

	localparam L_RUN = 3'd2, L_FIN = 3'd3, L_GPACK = 3'd4, L_GSWAP = 3'd5, L_PRED = 3'd6;

	reg[2:0] lst_d = 3'd0;
	reg done_d = 1'b0;

	always @(posedge clk) begin
		if(!reset) begin
			if(layer_start) begin
				t_lstart = cyc;
				lbeat = beat;
				t_gpack = -1;
				t_gswap = -1;
				t_run = -1;
				t_pred = -1;
				t_fin = -1;
				t_ldone = -1;
			end

			if(dut.lstate != lst_d)
				case (dut.lstate)
					L_GPACK: t_gpack = cyc;
					L_GSWAP: t_gswap = cyc;
					L_RUN: t_run = cyc;
					L_PRED: t_pred = cyc;
					L_FIN: t_fin = cyc;
					default: ;
				endcase // dut.lstate
			
			if(done && !done_d) begin
				t_ldone = cyc;
				$display("LAYER_FC, %0d, %0d, %0d, %0d, %0d, %0d, %0d, %0d, %0d", layer, lbeat, t_lstart, t_gpack, t_gswap, t_run, t_pred, t_fin, t_ldone);
			end

			lst_d <= dut.lstate;
			done_d <= done;
		end
	end 

	reg [7:0]  w1 [0:2175];
	reg [31:0] b1 [0:31];
	reg [7:0]  so [0:31];
	reg [7:0]  sg [0:31];
	reg [7:0]  w2 [0:127];
	reg [31:0] b2 [0:3];
	reg [15:0] gmem [0:NB*64-1];
	reg [7:0]  rmem [0:NB*4-1];
	reg [7:0]  hmem [0:NB*32-1];
	reg [31:0] lmem [0:NB*4-1];
	reg [7:0]  pmem [0:NB-1];

	reg [31:0] got32;

	reg [7:0] rd_bank [0:127];   // dau bank DOC cua ifmap, doc qua cong debug sau moi layer
	task read_bank;
		for (i = 0; i < 128; i = i + 1) begin
			@(negedge clk); dbg_rd_en = 1; dbg_rd_addr = i;
			@(negedge clk); dbg_rd_en = 0; rd_bank[i] = dbg_rd_data;
		end
	endtask

	task write_weights; // [Cout][K] vao bank ghi tai dia chi base, [roi swap]
		input integer n;
		input integer which; // 1 = FC1, 2 = FC2
		input integer base;
		input integer do_swap;
		begin
			for (i = 0; i < n; i = i + 1) begin
				@(negedge clk); w_wr_en = 1; w_wr_addr = base + i; w_wr_data = (which == 1) ? w1[i] : w2[i];
			end
			@(negedge clk); w_wr_en = 0;
			if (do_swap) begin
				@(negedge clk); w_swap = 1;
				@(negedge clk); w_swap = 0;
			end
		end
	endtask

	task run_layer;
		input [15:0] l_out_len, l_cout, l_k;
		input [3:0] l_flags;
		output integer cycles;
		begin
			out_len = l_out_len; cout = l_cout; k_len = l_k; window_step = l_k;
			pool_en = 0; gap_en = 0; pad_next = 0; flags = l_flags;
			cyc0 = $time / 10;
			@(negedge clk); layer_start = 1;
			@(negedge clk); layer_start = 0;
			wait (done);
			@(negedge clk);
			cycles = $time / 10 - cyc0;
			if (err) begin errors = errors + 1; $display("[FAIL] fmap_writer overrun"); end
		end
	endtask

	initial begin
		$readmemh("sim/hex/fc_w1.hex", w1);   $readmemh("sim/hex/fc_b1.hex", b1);
		$readmemh("sim/hex/fc_so.hex", so);   $readmemh("sim/hex/fc_sg.hex", sg);
		$readmemh("sim/hex/fc_w2.hex", w2);   $readmemh("sim/hex/fc_b2.hex", b2);
		$readmemh("sim/hex/fc_gap.hex", gmem); $readmemh("sim/hex/fc_rr.hex", rmem);
		$readmemh("sim/hex/fc_h.hex", hmem);  $readmemh("sim/hex/fc_logits.hex", lmem);
		$readmemh("sim/hex/fc_pred.hex", pmem);
		errors = 0;

		$display("XS_HEADER,layer,beat,idx,t_xs0,t_xs1");
		$display("LAYER_FC_HEADER,layer,beat,t_lstart,t_gpack,t_gswap,t_run,t_pred,t_fin,t_ldone");
		$display("CONFIG,%0d,%0d", ARRAY_ROWS, ARRAY_COLS);

		repeat (4) @(negedge clk);
		reset = 0;
		repeat (2) @(negedge clk);
		dut.gap_cout_q = 64; // nhu sau conv3 (layer GAP 64 kenh)
		if (RESIDENT) begin
			// Nap mot lan: ca hai bo trong so vao CUNG bank roi swap; bias o hai vung rieng
			write_weights(32*68, 1, W1_BASE, 0);
			write_weights(4*32, 2, W2_BASE, 1);
			for (i = 0; i < 36; i = i + 1) begin
				@(negedge clk); bias_wr_en = 1;
				bias_wr_addr = (i < 32) ? B1_BASE + i : B2_BASE + i - 32;
				bias_wr_data = (i < 32) ? b1[i] : b2[i - 32];
			end
			@(negedge clk); bias_wr_en = 0;
		end

		for (beat = FIRST_BEAT; beat < NB; beat = beat + 1) begin
			// "conv3" vua xong: GAP 64 kenh; host ghi 4 byte RR vao hang 2 (dia chi 2*68 + 64)
			for (i = 0; i < 64; i = i + 1) dut.gap_mem[i] = gmem[beat*64 + i];
			for (i = 0; i < 4; i = i + 1) begin
				@(negedge clk); x_wr_en = 1; x_wr_addr = 200 + i; x_wr_data = rmem[beat*4 + i];
			end
			@(negedge clk); x_wr_en = 0;

			// ---- FC1 ----
			if (!RESIDENT) write_weights(32*68, 1, 0, 1);
			for (i = 0; i < 32; i = i + 1) begin
				@(negedge clk);
				bias_wr_en = !RESIDENT; bias_wr_addr = i; bias_wr_data = b1[i];
				shift_wr_en = 1; shift_wr_addr = i; shift_wr_data = so[i];
			end
			for (i = 0; i < 32; i = i + 1) begin
				@(negedge clk); bias_wr_en = 0;
				shift_wr_en = 1; shift_wr_addr = COUT_MAX + i; shift_wr_data = sg[i];
			end
			@(negedge clk); bias_wr_en = 0; shift_wr_en = 0;
			w_base = W1_BASE; b_base = B1_BASE;
			layer = 4; tile_idx = 0;
			run_layer(3, 32, 68, 4'b1100, cyc_fc1);
			read_bank;
			for (i = 0; i < 32; i = i + 1)
				if (rd_bank[i] !== hmem[beat*32 + i]) begin
					errors = errors + 1;
					if (errors < 20) $display("[FAIL] beat %0d h[%0d]: got=%0d want=%0d", beat, i, rd_bank[i], hmem[beat*32 + i]);
				end

			// ---- FC2 ----
			if (!RESIDENT) begin
				write_weights(4*32, 2, 0, 1);
				for (i = 0; i < 4; i = i + 1) begin
					@(negedge clk); bias_wr_en = 1; bias_wr_addr = i; bias_wr_data = b2[i];
				end
				@(negedge clk); bias_wr_en = 0;
			end
			w_base = W2_BASE; b_base = B2_BASE;
			layer = 5; tile_idx = 0;
			run_layer(1, 4, 32, 4'b0011, cyc_fc2);
			read_bank;
			for (i = 0; i < 4; i = i + 1) begin
				got32 = {rd_bank[4*i + 3], rd_bank[4*i + 2], rd_bank[4*i + 1], rd_bank[4*i]};
				if (got32 !== lmem[beat*4 + i]) begin
					errors = errors + 1;
					$display("[FAIL] beat %0d logit[%0d]: got=%0d want=%0d", beat, i, $signed(got32), $signed(lmem[beat*4 + i]));
				end
			end
			if (rd_bank[16] !== pmem[beat]) begin
				errors = errors + 1;
				$display("[FAIL] beat %0d pred: got=%0d want=%0d", beat, rd_bank[16], pmem[beat]);
			end
			$display("beat %0d: pred %0d (golden %0d), FC1 %0d chu ky, FC2 %0d chu ky", beat, rd_bank[16], pmem[beat], cyc_fc1, cyc_fc2);
		end

		if (errors == 0 && RESIDENT)
			$display("PASS tb_fc_layers %0dx%0d (trong so thuong tru, w_base/b_base): FC1 + FC2 + argmax khop golden %0d nhip",
			         ARRAY_ROWS, ARRAY_COLS, NB - FIRST_BEAT);
		else if (errors == 0)
			$display("PASS tb_fc_layers %0dx%0d: FC1 + FC2 + argmax khop golden %0d nhip", ARRAY_ROWS, ARRAY_COLS, NB - FIRST_BEAT);
		else $display("[FAIL] tb_fc_layers: %0d loi", errors);
		repeat(2) @(negedge clk);
		$finish;
	end

	always @(posedge clk)
		if (WATCH && ($time / 10) % 5000 == 0)
			$display("[watch] t=%0d beat=%0d lstate=%0d xs=%0d ctrl=%0d tile=%0d commit_pending=%0d busy=%0d",
				$time / 10, beat, dut.lstate, dut.xs, dut.ctrl_dbg, dut.u_tile.state_q, dut.commit_pending, busy);

	initial begin
		#20000000;
		$display("[FAIL] tb_fc_layers: timeout");
		$finish;
	end
endmodule
