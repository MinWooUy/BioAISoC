`timescale 1ns/1ps

module tb_cnn1d_byte_split;
    localparam COUT_MAX = 64;

    localparam [2:0] REG_BIAS     = 3'd0;
    localparam [2:0] REG_SHIFT    = 3'd1;
    localparam [2:0] REG_PRESHIFT = 3'd2;
    localparam [2:0] REG_GAP      = 3'd3;
    localparam [2:0] REG_FMAP     = 3'd4;
    localparam [2:0] REG_WEIGHT   = 3'd5;

    localparam [1:0] SZ_BYTE = 2'd0;
    localparam [1:0] SZ_HALF = 2'd1;
    localparam [1:0] SZ_WORD = 2'd2;

    // DUT signals
    reg         i_clk, i_reset;
    reg         i_req_valid, i_req_write;
    reg  [2:0]  i_req_region;
    reg  [15:0] i_req_addr;
    reg  [1:0]  i_req_size;
    reg  [31:0] i_req_wdata;
    wire        o_done;
    wire [31:0] o_rdata;

    reg         i_dbg_rd_valid;
    reg  [7:0]  i_dbg_rd_data;
    wire        o_dbg_rd_en;
    wire [15:0] o_dbg_rd_addr;

    wire        o_x_wr_en;
    wire [15:0] o_x_wr_addr;
    wire [7:0]  o_x_wr_data;

    wire        o_w_wr_en;
    wire [15:0] o_w_wr_addr;
    wire [7:0]  o_w_wr_data;

    wire        o_bias_wr_en;
    wire [15:0] o_bias_wr_addr;
    wire [31:0] o_bias_wr_data;

    wire        o_shift_wr_en;
    wire [15:0] o_shift_wr_addr;
    wire [7:0]  o_shift_wr_data;

    wire [15:0] i_gap_rd_data;
    wire [15:0] o_gap_rd_idx;

    cnn1d_byte_split #(
        .COUT_MAX(COUT_MAX)
    ) dut (
        .i_clk           (i_clk),
        .i_reset         (i_reset),
        .i_req_valid     (i_req_valid),
        .i_req_write     (i_req_write),
        .i_req_region    (i_req_region),
        .i_req_addr      (i_req_addr),
        .i_req_size      (i_req_size),
        .i_req_wdata     (i_req_wdata),
        .o_done          (o_done),
        .o_rdata         (o_rdata),
        .i_dbg_rd_valid  (i_dbg_rd_valid),
        .i_dbg_rd_data   (i_dbg_rd_data),
        .o_dbg_rd_en     (o_dbg_rd_en),
        .o_dbg_rd_addr   (o_dbg_rd_addr),
        .o_x_wr_en       (o_x_wr_en),
        .o_x_wr_addr     (o_x_wr_addr),
        .o_x_wr_data     (o_x_wr_data),
        .o_w_wr_en       (o_w_wr_en),
        .o_w_wr_addr     (o_w_wr_addr),
        .o_w_wr_data     (o_w_wr_data),
        .o_bias_wr_en    (o_bias_wr_en),
        .o_bias_wr_addr  (o_bias_wr_addr),
        .o_bias_wr_data  (o_bias_wr_data),
        .o_shift_wr_en   (o_shift_wr_en),
        .o_shift_wr_addr (o_shift_wr_addr),
        .o_shift_wr_data (o_shift_wr_data),
        .i_gap_rd_data   (i_gap_rd_data),
        .o_gap_rd_idx    (o_gap_rd_idx)
    );

    // 50 MHz clock
    initial i_clk = 1'b0;
    always #10 i_clk = ~i_clk;

    // Behavioral Core Memories
    reg [31:0] bias_mem  [0:255];
    reg [7:0]  shift_mem [0:127];
    reg [7:0]  wgt_mem   [0:255];
    reg [7:0]  fmap_mem  [0:255];
    reg [15:0] gap_mem   [0:63];

    // Combinational GAP read (0-cycle latency)
    assign i_gap_rd_data = gap_mem[o_gap_rd_idx[5:0]];

    // Synchronous writes + 1-cycle FMAP debug read (exact model of tensor_sram)
    always @(posedge i_clk or posedge i_reset) begin
        if (i_reset) begin
            i_dbg_rd_valid <= 1'b0;
            i_dbg_rd_data  <= 8'd0;
        end else begin
            if (o_bias_wr_en)  bias_mem[o_bias_wr_addr[7:0]]   <= o_bias_wr_data;
            if (o_shift_wr_en) shift_mem[o_shift_wr_addr[6:0]] <= o_shift_wr_data;
            if (o_w_wr_en)     wgt_mem[o_w_wr_addr[7:0]]       <= o_w_wr_data;
            if (o_x_wr_en)     fmap_mem[o_x_wr_addr[7:0]]      <= o_x_wr_data;

            i_dbg_rd_valid <= o_dbg_rd_en;
            if (o_dbg_rd_en)
                i_dbg_rd_data <= fmap_mem[o_dbg_rd_addr[7:0]];
        end
    end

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

    // Execute one bus data-phase request; returns total cycles & rdata
    task do_req;
        input        wr;
        input [2:0]  region;
        input [15:0] addr;
        input [1:0]  size;
        input [31:0] wdata;
        input        keep_valid_next; // 1 = back-to-back (don't drop valid)
        output integer cycles;
        output [31:0]  rdata_out;
        begin
            cycles = 0;
            i_req_valid  = 1'b1;
            i_req_write  = wr;
            i_req_region = region;
            i_req_addr   = addr;
            i_req_size   = size;
            i_req_wdata  = wdata;
            #1;
            while (!o_done) begin
                cycles = cycles + 1;
                @(posedge i_clk);
                #1;
            end
            // Final cycle (o_done == 1)
            cycles    = cycles + 1;
            rdata_out = o_rdata;
            @(posedge i_clk);
            #1;
            if (!keep_valid_next) begin
                i_req_valid = 1'b0;
                #1;
            end
        end
    endtask

    integer cyc, i;
    reg [31:0] rd;

    initial begin
        $dumpfile("tb_cnn1d_byte_split.vcd");
        $dumpvars(0, tb_cnn1d_byte_split);

        for (i = 0; i < 256; i = i + 1) begin
            bias_mem[i] = 32'd0;
            wgt_mem[i]  = 8'd0;
            fmap_mem[i] = 8'd0;
        end
        for (i = 0; i < 128; i = i + 1) shift_mem[i] = 8'd0;
        for (i = 0; i < 64;  i = i + 1) gap_mem[i]   = 16'h1000 + i[15:0];
        gap_mem[2] = 16'h1122;
        gap_mem[3] = 16'h3344;

        i_reset      = 1'b0;
        i_req_valid  = 1'b0;
        i_req_write  = 1'b0;
        i_req_region = 3'd0;
        i_req_addr   = 16'd0;
        i_req_size   = 2'd0;
        i_req_wdata  = 32'd0;

        // T1: Async reset while clk=0 & idle safety
        #3; i_reset = 1'b1; #4;
        check32({31'd0, o_done},        32'd0, "T1_rst_done0");
        check32({31'd0, o_x_wr_en},     32'd0, "T1_rst_x_wr0");
        check32({31'd0, o_w_wr_en},     32'd0, "T1_rst_w_wr0");
        check32({31'd0, o_bias_wr_en},  32'd0, "T1_rst_bias_wr0");
        check32({31'd0, o_shift_wr_en}, 32'd0, "T1_rst_shift_wr0");
        check32({31'd0, o_dbg_rd_en},   32'd0, "T1_rst_dbg_rd0");
        @(posedge i_clk); @(negedge i_clk); i_reset = 1'b0; @(posedge i_clk); #1;

        // T2: BIAS 32-bit write @ 0x000C -> index 3 (0 wait-state = 1 cycle)
        do_req(1'b1, REG_BIAS, 16'h000C, SZ_WORD, 32'hFFFF_FE10, 1'b0, cyc, rd);
        check32(cyc,         32'd1,          "T2_bias_1cyc");
        check32(bias_mem[3], 32'hFFFF_FE10,  "T2_bias_data");

        // T3: WEIGHT 32-bit write @ 0x0010 -> 4 cycles (3 wait-states)
        do_req(1'b1, REG_WEIGHT, 16'h0010, SZ_WORD, 32'hDDCC_BBAA, 1'b0, cyc, rd);
        check32(cyc, 32'd4, "T3_wgt_sw_4cyc");
        check32({wgt_mem[19], wgt_mem[18], wgt_mem[17], wgt_mem[16]}, 32'hDDCC_BBAA, "T3_wgt_sw_data");

        // T4: FMAP unaligned 8-bit writes (lanes 0..3) & 16-bit write (lanes 2..3)
        do_req(1'b1, REG_FMAP, 16'h0000, SZ_BYTE, 32'h0000_0011, 1'b0, cyc, rd);
        check32(cyc, 32'd1, "T4_fmap_sb0_1cyc");
        do_req(1'b1, REG_FMAP, 16'h0001, SZ_BYTE, 32'h0000_2200, 1'b0, cyc, rd);
        check32(cyc, 32'd1, "T4_fmap_sb1_1cyc");
        do_req(1'b1, REG_FMAP, 16'h0002, SZ_BYTE, 32'h0033_0000, 1'b0, cyc, rd);
        check32(cyc, 32'd1, "T4_fmap_sb2_1cyc");
        do_req(1'b1, REG_FMAP, 16'h0003, SZ_BYTE, 32'h4400_0000, 1'b0, cyc, rd);
        check32(cyc, 32'd1, "T4_fmap_sb3_1cyc");
        check32({fmap_mem[3], fmap_mem[2], fmap_mem[1], fmap_mem[0]}, 32'h4433_2211, "T4_fmap_4lanes");

        do_req(1'b1, REG_FMAP, 16'h0006, SZ_HALF, 32'h8877_0000, 1'b0, cyc, rd);
        check32(cyc, 32'd2, "T4_fmap_sh_2cyc");
        check32({16'd0, fmap_mem[7], fmap_mem[6]}, 32'h0000_8877, "T4_fmap_sh_data");

        // T5: SHIFT (0..3) & PRESHIFT (+64 -> 66..67)
        do_req(1'b1, REG_SHIFT, 16'h0000, SZ_WORD, 32'h0403_0201, 1'b0, cyc, rd);
        check32(cyc, 32'd4, "T5_shift_4cyc");
        check32({shift_mem[3], shift_mem[2], shift_mem[1], shift_mem[0]}, 32'h0403_0201, "T5_shift_data");

        do_req(1'b1, REG_PRESHIFT, 16'h0002, SZ_HALF, 32'h0605_0000, 1'b0, cyc, rd);
        check32(cyc, 32'd2, "T5_preshift_2cyc");
        check32({16'd0, shift_mem[67], shift_mem[66]}, 32'h0000_0605, "T5_preshift_data");

        // T6: GAP reads (16-bit low, 16-bit high, 32-bit)
        do_req(1'b0, REG_GAP, 16'h0004, SZ_HALF, 32'd0, 1'b0, cyc, rd);
        check32(cyc, 32'd1,          "T6_gap_lh_lo_1cyc");
        check32(rd,  32'h0000_1122,  "T6_gap_lh_lo_data");

        do_req(1'b0, REG_GAP, 16'h0006, SZ_HALF, 32'd0, 1'b0, cyc, rd);
        check32(cyc, 32'd1,          "T6_gap_lh_hi_1cyc");
        check32(rd,  32'h3344_0000,  "T6_gap_lh_hi_data");

        do_req(1'b0, REG_GAP, 16'h0004, SZ_WORD, 32'd0, 1'b0, cyc, rd);
        check32(cyc, 32'd2,          "T6_gap_lw_2cyc");
        check32(rd,  32'h3344_1122,  "T6_gap_lw_data");

        // T7: FMAP reads with 1-cycle SRAM latency (8b, 16b, 32b)
        do_req(1'b0, REG_FMAP, 16'h0002, SZ_BYTE, 32'd0, 1'b0, cyc, rd);
        check32(cyc, 32'd2,          "T7_fmap_lb_2cyc");
        check32(rd,  32'h0033_0000,  "T7_fmap_lb_lane2");

        do_req(1'b0, REG_FMAP, 16'h0006, SZ_HALF, 32'd0, 1'b0, cyc, rd);
        check32(cyc, 32'd3,          "T7_fmap_lh_3cyc");
        check32(rd,  32'h8877_0000,  "T7_fmap_lh_lane23");

        do_req(1'b0, REG_FMAP, 16'h0000, SZ_WORD, 32'd0, 1'b0, cyc, rd);
        check32(cyc, 32'd5,          "T7_fmap_lw_5cyc");
        check32(rd,  32'h4433_2211,  "T7_fmap_lw_data");

        // T8: Back-to-back (zero idle cycle between transactions!)
        do_req(1'b1, REG_FMAP, 16'h0010, SZ_WORD, 32'hCAFE_BABE, 1'b1, cyc, rd);
        check32(cyc, 32'd4, "T8_b2b_wr_4cyc");
        do_req(1'b0, REG_FMAP, 16'h0010, SZ_WORD, 32'd0,         1'b1, cyc, rd);
        check32(cyc, 32'd5,          "T8_b2b_rd_5cyc");
        check32(rd,  32'hCAFE_BABE,  "T8_b2b_rd_data");
        do_req(1'b1, REG_BIAS, 16'h0010, SZ_WORD, 32'h1234_5678, 1'b0, cyc, rd);
        check32(cyc,         32'd1,          "T8_b2b_bias_1cyc");
        check32(bias_mem[4], 32'h1234_5678,  "T8_b2b_bias_data");

        $display("=============================================");
        $display("tb_cnn1d_byte_split: PASS=%0d, FAIL=%0d", pass_cnt, fail_cnt);
        if (fail_cnt == 0)
            $display("RESULT: ALL TESTS PASSED");
        else
            $display("RESULT: FAILED");
        $display("=============================================");
        $finish;
    end
endmodule
