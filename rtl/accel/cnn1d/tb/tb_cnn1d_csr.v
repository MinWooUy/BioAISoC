`timescale 1ns/1ps

module tb_cnn1d_csr;
    // Parameters (match 4x4 DE10-Lite / sky130A config)
    localparam VERSION         = 2;
    localparam ARRAY_ROWS      = 4;
    localparam ARRAY_COLS      = 4;
    localparam IFMAP_MEM_DEPTH = 4096;
    localparam WGT_MEM_DEPTH   = 16384;
    localparam FEEDER_DEPTH    = 1024;
    localparam COUT_MAX        = 64;
    localparam BIAS_DEPTH      = 256;

    // CSR offsets
    localparam [7:0] ADDR_HW_ID        = 8'h00;
    localparam [7:0] ADDR_HW_MEM       = 8'h04;
    localparam [7:0] ADDR_HW_LIMIT     = 8'h08;
    localparam [7:0] ADDR_HW_BIAS      = 8'h0C;
    localparam [7:0] ADDR_CTRL         = 8'h10;
    localparam [7:0] ADDR_STATUS       = 8'h14;
    localparam [7:0] ADDR_IRQ_STATUS   = 8'h18;
    localparam [7:0] ADDR_IRQ_EN       = 8'h1C;
    localparam [7:0] ADDR_CYCLES       = 8'h20;
    localparam [7:0] ADDR_CFG_SHAPE    = 8'h40;
    localparam [7:0] ADDR_CFG_WINDOW   = 8'h44;
    localparam [7:0] ADDR_CFG_MODE     = 8'h48;
    localparam [7:0] ADDR_CFG_BASE     = 8'h4C;
    localparam [7:0] ADDR_CFG_DILATION = 8'h50;

    // DUT signals
    reg         i_clk;
    reg         i_reset;
    reg         i_csr_wr_en;
    reg  [7:0]  i_csr_addr;
    reg  [31:0] i_csr_wdata;
    wire [31:0] o_csr_rdata;
    wire        o_cg_bypass;
    reg         i_access_err;
    wire        o_busy;
    wire        o_irq;

    wire        o_layer_start;
    wire        o_x_swap;
    wire        o_w_swap;
    wire [15:0] o_out_len, o_cout, o_k_len;
    wire [15:0] o_window_step, o_pad_next;
    wire        o_pool_en, o_gap_en;
    wire [3:0]  o_flags;
    wire        o_relu_en;
    wire [15:0] o_w_base, o_b_base;
    wire [15:0] o_row_len, o_row_skip;

    reg         i_core_busy;
    reg         i_core_done;
    reg         i_core_err;
    reg         i_core_cfg_err;
    reg         i_ifmap_read_bank;
    reg         i_wgt_read_bank;

    // Instantiate DUT
    cnn1d_csr #(
        .VERSION        (VERSION),
        .ARRAY_ROWS     (ARRAY_ROWS),
        .ARRAY_COLS     (ARRAY_COLS),
        .IFMAP_MEM_DEPTH(IFMAP_MEM_DEPTH),
        .WGT_MEM_DEPTH  (WGT_MEM_DEPTH),
        .FEEDER_DEPTH   (FEEDER_DEPTH),
        .COUT_MAX       (COUT_MAX),
        .BIAS_DEPTH     (BIAS_DEPTH)
    ) dut (
        .i_clk            (i_clk),
        .i_reset          (i_reset),
        .i_csr_wr_en      (i_csr_wr_en),
        .i_csr_addr       (i_csr_addr),
        .i_csr_wdata      (i_csr_wdata),
        .o_csr_rdata      (o_csr_rdata),
        .o_cg_bypass      (o_cg_bypass),
        .i_access_err     (i_access_err),
        .o_busy           (o_busy),
        .o_irq            (o_irq),
        .o_layer_start    (o_layer_start),
        .o_x_swap         (o_x_swap),
        .o_w_swap         (o_w_swap),
        .o_out_len        (o_out_len),
        .o_cout           (o_cout),
        .o_k_len          (o_k_len),
        .o_window_step    (o_window_step),
        .o_pad_next       (o_pad_next),
        .o_pool_en        (o_pool_en),
        .o_gap_en         (o_gap_en),
        .o_flags          (o_flags),
        .o_relu_en        (o_relu_en),
        .o_w_base         (o_w_base),
        .o_b_base         (o_b_base),
        .o_row_len        (o_row_len),
        .o_row_skip       (o_row_skip),
        .i_core_busy      (i_core_busy),
        .i_core_done      (i_core_done),
        .i_core_err       (i_core_err),
        .i_core_cfg_err   (i_core_cfg_err),
        .i_ifmap_read_bank(i_ifmap_read_bank),
        .i_wgt_read_bank  (i_wgt_read_bank)
    );

    // 50 MHz clock (20 ns period)
    initial i_clk = 1'b0;
    always #10 i_clk = ~i_clk;

    // Scoreboard
    integer pass_cnt = 0;
    integer fail_cnt = 0;

    task check32;
        input [31:0] got;
        input [31:0] exp;
        input [8*48-1:0] name;
        begin
            if (got === exp) begin
                pass_cnt = pass_cnt + 1;
            end else begin
                fail_cnt = fail_cnt + 1;
                $display("[FAIL] %0s: got=0x%08h, exp=0x%08h (t=%0t)", name, got, exp, $time);
            end
        end
    endtask

    task csr_write;
        input [7:0]  addr;
        input [31:0] data;
        begin
            @(negedge i_clk);
            i_csr_wr_en = 1'b1;
            i_csr_addr  = addr;
            i_csr_wdata = data;
            @(posedge i_clk);
            #1;
            i_csr_wr_en = 1'b0;
        end
    endtask

    task csr_read;
        input  [7:0]  addr;
        output [31:0] data;
        begin
            i_csr_addr = addr;
            #1;
            data = o_csr_rdata;
        end
    endtask

    reg [31:0] rdata;
    integer k;

    initial begin
        // Dump VCD waveform
        $dumpfile("tb_cnn1d_csr.vcd");
        $dumpvars(0, tb_cnn1d_csr);

        // Init inputs
        i_reset           = 1'b0;
        i_csr_wr_en       = 1'b0;
        i_csr_addr        = 8'h00;
        i_csr_wdata       = 32'd0;
        i_access_err      = 1'b0;
        i_core_busy       = 1'b0;
        i_core_done       = 1'b0;
        i_core_err        = 1'b0;
        i_core_cfg_err    = 1'b0;
        i_ifmap_read_bank = 1'b0;
        i_wgt_read_bank   = 1'b0;

        // ============================================================
        // T1: Async reset (even while clk=0) & HW_* RO constants
        // ============================================================
        #3;
        i_reset = 1'b1;
        #4; // still before first posedge clk (t=10)
        check32({31'd0, o_relu_en},   32'd1, "T1_async_rst_relu_en");
        check32({31'd0, o_busy},      32'd0, "T1_async_rst_busy");
        check32({31'd0, o_irq},       32'd0, "T1_async_rst_irq");
        @(posedge i_clk);
        @(negedge i_clk);
        i_reset = 1'b0;

        csr_read(ADDR_HW_ID,    rdata); check32(rdata, 32'hFF04_0402, "T1_HW_ID");
        csr_read(ADDR_HW_MEM,   rdata); check32(rdata, 32'h4000_1000, "T1_HW_MEM");
        csr_read(ADDR_HW_LIMIT, rdata); check32(rdata, 32'h0040_0400, "T1_HW_LIMIT");
        csr_read(ADDR_HW_BIAS,  rdata); check32(rdata, 32'h0000_0100, "T1_HW_BIAS");
        csr_read(ADDR_CTRL,     rdata); check32(rdata, 32'h0000_0000, "T1_CTRL_WO_rd0");
        csr_read(8'hFC,         rdata); check32(rdata, 32'h0000_0000, "T1_unmapped_rd0");

        // ============================================================
        // T2: Write/Readback CFG_* (ECG v1 conv0) & check Core ports
        // ============================================================
        csr_write(ADDR_CFG_SHAPE,    32'h0010_0168); // cout=16, out_len=360
        csr_write(ADDR_CFG_WINDOW,   32'h0001_0007); // step=1, k_len=7
        csr_write(ADDR_CFG_MODE,     32'h0002_0001); // flags=0, pad=2, gap=0, pool=1
        csr_write(ADDR_CFG_BASE,     32'h0000_0000);
        csr_write(ADDR_CFG_DILATION, 32'h0000_0000);

        csr_read(ADDR_CFG_SHAPE,  rdata); check32(rdata, 32'h0010_0168, "T2_CFG_SHAPE_rd");
        csr_read(ADDR_CFG_WINDOW, rdata); check32(rdata, 32'h0001_0007, "T2_CFG_WINDOW_rd");
        csr_read(ADDR_CFG_MODE,   rdata); check32(rdata, 32'h0002_0001, "T2_CFG_MODE_rd");
        check32({16'd0, o_out_len},     32'd360, "T2_o_out_len");
        check32({16'd0, o_cout},        32'd16,  "T2_o_cout");
        check32({16'd0, o_k_len},       32'd7,   "T2_o_k_len");
        check32({16'd0, o_window_step}, 32'd1,   "T2_o_window_step");
        check32({16'd0, o_pad_next},    32'd2,   "T2_o_pad_next");
        check32({31'd0, o_pool_en},     32'd1,   "T2_o_pool_en");
        check32({31'd0, o_gap_en},      32'd0,   "T2_o_gap_en");
        check32({31'd0, o_relu_en},     32'd1,   "T2_o_relu_en_on");

        // ============================================================
        // T3: NO_RELU bit (CFG_MODE[28])
        // ============================================================
        csr_write(ADDR_CFG_MODE, 32'h1002_0001); // NO_RELU=1
        check32({31'd0, o_relu_en}, 32'd0, "T3_NO_RELU_off");
        csr_read(ADDR_CFG_MODE, rdata); check32(rdata, 32'h1002_0001, "T3_CFG_MODE_rd");
        csr_write(ADDR_CFG_MODE, 32'h0002_0001); // restore NO_RELU=0
        check32({31'd0, o_relu_en}, 32'd1, "T3_NO_RELU_on");

        // ============================================================
        // T4: START -> start_pending_q (no BUSY blind spot) & CYCLES=10
        // ============================================================
        csr_write(ADDR_IRQ_EN, 32'h0000_0001); // enable DONE IRQ
        csr_write(ADDR_CTRL,   32'h0000_0001); // START (T0->T1)
        // Right after posedge T0->T1: i_core_busy is still 0, but o_busy & o_layer_start MUST be 1!
        check32({31'd0, o_layer_start}, 32'd1, "T4_start_pulse_T1");
        check32({31'd0, o_busy},        32'd1, "T4_busy_no_blindspot_T1");
        csr_read(ADDR_STATUS, rdata); check32(rdata, 32'h0000_0001, "T4_STATUS_busy_T1");

        // Core latches START on next posedge (T1->T2) and raises i_core_busy for 9 cycles
        @(negedge i_clk);
        i_core_busy = 1'b1;
        @(posedge i_clk); #1;
        check32({31'd0, o_layer_start}, 32'd0, "T4_start_self_clear_T2");

        // Wait 9 more cycles (1 cycle start_pending_q + 9 cycles i_core_busy = 10 cycles total)
        for (k = 0; k < 9; k = k + 1) @(posedge i_clk);
        @(negedge i_clk);
        i_core_busy = 1'b0;
        i_core_done = 1'b1;
        @(posedge i_clk); #1;
        i_core_done = 1'b0;

        check32({31'd0, o_busy}, 32'd0, "T4_busy_cleared");
        check32({31'd0, o_irq},  32'd1, "T4_irq_done_high");
        csr_read(ADDR_CYCLES,     rdata); check32(rdata, 32'd10, "T4_CYCLES_exact_10");
        csr_read(ADDR_IRQ_STATUS, rdata); check32(rdata, 32'h0000_0001, "T4_IRQ_STATUS_done");

        // Clear DONE via W1C
        csr_write(ADDR_IRQ_STATUS, 32'h0000_0001);
        csr_read(ADDR_IRQ_STATUS, rdata); check32(rdata, 32'h0000_0000, "T4_W1C_cleared");
        check32({31'd0, o_irq}, 32'd0, "T4_irq_low_after_w1c");

        // ============================================================
        // T5: SWAP pulses, CG_BYPASS, and STATUS bank bits
        // ============================================================
        csr_write(ADDR_CTRL, 32'h0000_000E); // CG_BYPASS=1, W_SWAP=1, X_SWAP=1
        check32({31'd0, o_x_swap},    32'd1, "T5_x_swap_pulse");
        check32({31'd0, o_w_swap},    32'd1, "T5_w_swap_pulse");
        check32({31'd0, o_cg_bypass}, 32'd1, "T5_cg_bypass_set");
        @(posedge i_clk); #1;
        check32({31'd0, o_x_swap},    32'd0, "T5_x_swap_cleared");
        check32({31'd0, o_w_swap},    32'd0, "T5_w_swap_cleared");
        check32({31'd0, o_cg_bypass}, 32'd1, "T5_cg_bypass_held");

        i_ifmap_read_bank = 1'b1;
        i_wgt_read_bank   = 1'b0;
        csr_read(ADDR_STATUS, rdata); check32(rdata, 32'h0000_0004, "T5_STATUS_xbank1");
        i_ifmap_read_bank = 1'b0;
        i_wgt_read_bank   = 1'b1;
        csr_read(ADDR_STATUS, rdata); check32(rdata, 32'h0000_0002, "T5_STATUS_wbank1");

        // ============================================================
        // T6: Busy guard on CTRL -> ACC_ERR, while CFG_* still writable
        // ============================================================
        @(negedge i_clk); i_core_busy = 1'b1;
        @(posedge i_clk); #1;
        csr_write(ADDR_CTRL, 32'h0000_0007); // illegal while busy
        check32({31'd0, o_layer_start}, 32'd0, "T6_ctrl_blocked_start");
        check32({31'd0, o_x_swap},      32'd0, "T6_ctrl_blocked_xswap");
        check32({31'd0, o_cg_bypass},   32'd1, "T6_ctrl_blocked_cg_bypass"); // still 1 from T5
        csr_read(ADDR_IRQ_STATUS, rdata); check32(rdata, 32'h0000_0008, "T6_ACC_ERR_set");

        // CFG_* write while busy is allowed
        csr_write(ADDR_CFG_SHAPE, 32'h0020_00B4);
        csr_read(ADDR_CFG_SHAPE, rdata); check32(rdata, 32'h0020_00B4, "T6_CFG_write_while_busy");

        @(negedge i_clk); i_core_busy = 1'b0;
        @(posedge i_clk); #1;
        csr_write(ADDR_IRQ_STATUS, 32'h0000_0008); // clear ACC_ERR

        // ============================================================
        // T7: W1C simultaneous event priority (set beats clear!)
        // ============================================================
        @(negedge i_clk);
        i_core_done = 1'b1;
        i_csr_wr_en = 1'b1;
        i_csr_addr  = ADDR_IRQ_STATUS;
        i_csr_wdata = 32'h0000_0001; // try to clear bit 0 on same cycle done arrives
        @(posedge i_clk); #1;
        i_core_done = 1'b0;
        i_csr_wr_en = 1'b0;
        csr_read(ADDR_IRQ_STATUS, rdata); check32(rdata, 32'h0000_0001, "T7_W1C_set_beats_clr");
        csr_write(ADDR_IRQ_STATUS, 32'h0000_000F); // clear all

        // ============================================================
        // T8: cfg_bad negative tests -> CFG_ERR set, o_layer_start = 0
        // ============================================================
        // 8a: pool on odd out_len (out_len=359, pool=1)
        csr_write(ADDR_CFG_SHAPE,  32'h0010_0167);
        csr_write(ADDR_CFG_WINDOW, 32'h0001_0007);
        csr_write(ADDR_CFG_MODE,   32'h0000_0001);
        csr_write(ADDR_CFG_BASE,   32'h0000_0000);
        csr_write(ADDR_CTRL,       32'h0000_0001);
        check32({31'd0, o_layer_start}, 32'd0, "T8a_odd_pool_blocked");
        csr_read(ADDR_IRQ_STATUS, rdata); check32(rdata, 32'h0000_0004, "T8a_CFG_ERR_set");
        csr_write(ADDR_IRQ_STATUS, 32'h0000_0004);

        // 8b: reserved flags[7:5] != 0 (bit 29 set)
        csr_write(ADDR_CFG_SHAPE, 32'h0010_0168);
        csr_write(ADDR_CFG_MODE,  32'h2000_0000);
        csr_write(ADDR_CTRL,      32'h0000_0001);
        check32({31'd0, o_layer_start}, 32'd0, "T8b_rsv_flag_blocked");
        csr_read(ADDR_IRQ_STATUS, rdata); check32(rdata, 32'h0000_0004, "T8b_CFG_ERR_set");
        csr_write(ADDR_IRQ_STATUS, 32'h0000_0004);

        // 8c: weight SRAM overflow (w_base=16000, cout=64, k_len=10 -> 16640 > 16384)
        csr_write(ADDR_CFG_SHAPE,  32'h0040_0010);
        csr_write(ADDR_CFG_WINDOW, 32'h0001_000A);
        csr_write(ADDR_CFG_MODE,   32'h0000_0000);
        csr_write(ADDR_CFG_BASE,   32'h0000_3E80); // w_base=16000
        csr_write(ADDR_CTRL,       32'h0000_0001);
        check32({31'd0, o_layer_start}, 32'd0, "T8c_wgt_ovr_blocked");
        csr_read(ADDR_IRQ_STATUS, rdata); check32(rdata, 32'h0000_0004, "T8c_CFG_ERR_set");
        csr_write(ADDR_IRQ_STATUS, 32'h0000_0004);

        // 8d: GAP without ReLU (GAP memory adds unsigned bytes)
        csr_write(ADDR_CFG_SHAPE,  32'h0040_002D);
        csr_write(ADDR_CFG_WINDOW, 32'h0040_00C0);
        csr_write(ADDR_CFG_MODE,   32'h1000_0100); // NO_RELU=1, gap=1
        csr_write(ADDR_CFG_BASE,   32'h0000_0000);
        csr_write(ADDR_CTRL,       32'h0000_0001);
        check32({31'd0, o_layer_start}, 32'd0, "T8d_gap_no_relu_blocked");
        csr_read(ADDR_IRQ_STATUS, rdata); check32(rdata, 32'h0000_0004, "T8d_CFG_ERR_set");
        csr_write(ADDR_IRQ_STATUS, 32'h0000_0004);

        // 8e: same layer, NO_RELU without GAP is still allowed
        csr_write(ADDR_CFG_MODE,   32'h1000_0000);
        csr_write(ADDR_CTRL,       32'h0000_0001);
        check32({31'd0, o_layer_start}, 32'd1, "T8e_no_relu_start");
        csr_read(ADDR_IRQ_STATUS, rdata); check32(rdata, 32'h0000_0000, "T8e_no_CFG_ERR");
        @(posedge i_clk); #1;

        // ============================================================
        // T9: Real model layers PASS (PPG v1 conv3 d=8 & ECG v1 fc1)
        // ============================================================
        // 9a: PPG v1 conv3 (d=8)
        csr_write(ADDR_CFG_SHAPE,    32'h0040_0020);
        csr_write(ADDR_CFG_WINDOW,   32'h0030_0090);
        csr_write(ADDR_CFG_MODE,     32'h0000_0100);
        csr_write(ADDR_CFG_BASE,     32'h0060_0000);
        csr_write(ADDR_CFG_DILATION, 32'h0150_0030);
        csr_write(ADDR_CTRL,         32'h0000_0001);
        check32({31'd0, o_layer_start}, 32'd1, "T9a_PPG_conv3_d8_start");
        @(posedge i_clk); #1;

        // 9b: ECG v1 fc1 (row_combine + gap_in)
        csr_write(ADDR_CFG_SHAPE,    32'h0020_0003);
        csr_write(ADDR_CFG_WINDOW,   32'h0044_0044);
        csr_write(ADDR_CFG_MODE,     32'h0C00_0000);
        csr_write(ADDR_CFG_BASE,     32'h00B0_2270);
        csr_write(ADDR_CFG_DILATION, 32'h0000_0000);
        csr_write(ADDR_CTRL,         32'h0000_0001);
        check32({31'd0, o_layer_start}, 32'd1, "T9b_ECG_fc1_start");
        @(posedge i_clk); #1;

        // 9c: CG_BYPASS follows every accepted CTRL write, START included
        csr_write(ADDR_CTRL, 32'h0000_0009); // START + CG_BYPASS
        check32({31'd0, o_layer_start}, 32'd1, "T9c_start_with_bypass");
        check32({31'd0, o_cg_bypass},   32'd1, "T9c_cg_bypass_set_by_start");
        @(posedge i_clk); #1;
        csr_write(ADDR_CTRL, 32'h0000_0001); // plain START clears it
        check32({31'd0, o_layer_start}, 32'd1, "T9c_plain_start");
        check32({31'd0, o_cg_bypass},   32'd0, "T9c_cg_bypass_cleared_by_start");
        @(posedge i_clk); #1;

        // Summary
        $display("=============================================");
        $display("tb_cnn1d_csr: PASS=%0d, FAIL=%0d", pass_cnt, fail_cnt);
        if (fail_cnt == 0)
            $display("RESULT: ALL TESTS PASSED");
        else
            $display("RESULT: FAILED");
        $display("=============================================");
        $finish;
    end
endmodule
