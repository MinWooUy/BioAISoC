`timescale 1ns/1ps

module tb_cnn1d_ahbl_if;
    localparam IFMAP_MEM_DEPTH = 4096;
    localparam WGT_MEM_DEPTH   = 16384;
    localparam COUT_MAX        = 64;
    localparam BIAS_DEPTH      = 256;

    // AHB-Lite HTRANS / HSIZE encodings
    localparam [1:0] HTRANS_IDLE   = 2'b00;
    localparam [1:0] HTRANS_BUSY   = 2'b01;
    localparam [1:0] HTRANS_NONSEQ = 2'b10;
    localparam [1:0] HTRANS_SEQ    = 2'b11;
    localparam [2:0] HSIZE_8       = 3'd0;
    localparam [2:0] HSIZE_16      = 3'd1;
    localparam [2:0] HSIZE_32      = 3'd2;
    localparam [2:0] HSIZE_64      = 3'd3;

    // Signals
    reg         i_clk, i_reset;
    reg         HSEL;
    reg  [17:0] HADDR;
    reg  [1:0]  HTRANS;
    reg         HWRITE;
    reg  [2:0]  HSIZE;
    reg         ext_hready_n; // 1 = simulate another slave stalling HREADY
    wire        HREADY;
    reg  [31:0] HWDATA;
    wire [31:0] HRDATA;
    wire        HREADYOUT;
    wire        HRESP;

    wire        o_csr_wr_en;
    wire [7:0]  o_csr_addr;
    wire [31:0] o_csr_wdata;
    reg  [31:0] i_csr_rdata;
    wire        o_access_err;
    reg         i_busy;
    reg         i_swap;

    wire        o_split_valid;
    wire        o_split_write;
    wire [2:0]  o_split_region;
    wire [15:0] o_split_addr;
    wire [1:0]  o_split_size;
    wire [31:0] o_split_wdata;
    reg         i_split_done;
    reg  [31:0] i_split_rdata;

    assign HREADY = ext_hready_n ? 1'b0 : HREADYOUT;

    cnn1d_ahbl_if #(
        .IFMAP_MEM_DEPTH(IFMAP_MEM_DEPTH),
        .WGT_MEM_DEPTH  (WGT_MEM_DEPTH),
        .COUT_MAX       (COUT_MAX),
        .BIAS_DEPTH     (BIAS_DEPTH)
    ) dut (
        .i_clk          (i_clk),
        .i_reset        (i_reset),
        .HSEL           (HSEL),
        .HADDR          (HADDR),
        .HTRANS         (HTRANS),
        .HWRITE         (HWRITE),
        .HSIZE          (HSIZE),
        .HREADY         (HREADY),
        .HWDATA         (HWDATA),
        .HRDATA         (HRDATA),
        .HREADYOUT      (HREADYOUT),
        .HRESP          (HRESP),
        .o_csr_wr_en    (o_csr_wr_en),
        .o_csr_addr     (o_csr_addr),
        .o_csr_wdata    (o_csr_wdata),
        .i_csr_rdata    (i_csr_rdata),
        .o_access_err   (o_access_err),
        .i_busy         (i_busy),
        .i_swap         (i_swap),
        .o_split_valid  (o_split_valid),
        .o_split_write  (o_split_write),
        .o_split_region (o_split_region),
        .o_split_addr   (o_split_addr),
        .o_split_size   (o_split_size),
        .o_split_wdata  (o_split_wdata),
        .i_split_done   (i_split_done),
        .i_split_rdata  (i_split_rdata)
    );

    initial i_clk = 1'b0;
    always #10 i_clk = ~i_clk;

    integer pass_cnt = 0;
    integer fail_cnt = 0;

    task check32;
        input [31:0] got;
        input [31:0] exp;
        input [8*48-1:0] name;
        begin
            if (got === exp) pass_cnt = pass_cnt + 1;
            else begin
                fail_cnt = fail_cnt + 1;
                $display("[FAIL] %0s: got=0x%08h, exp=0x%08h (t=%0t)", name, got, exp, $time);
            end
        end
    endtask

    // Issue 1 single AHB-Lite Address Phase -> move to Data Phase (leaves bus IDLE during Data Phase)
    task ahb_addr_phase;
        input [17:0] addr;
        input        wr;
        input [2:0]  sz;
        begin
            HSEL   = 1'b1;
            HADDR  = addr;
            HTRANS = HTRANS_NONSEQ;
            HWRITE = wr;
            HSIZE  = sz;
            @(posedge i_clk); #1;
            // Clear address phase for next cycle
            HSEL   = 1'b0;
            HTRANS = HTRANS_IDLE;
        end
    endtask

    // Helper: check a single-cycle error transaction
    // i_split_done = 0 here: a rejected access must not wait for byte_split
    task expect_err;
        input [17:0] addr;
        input        wr;
        input [2:0]  sz;
        input [8*48-1:0] name;
        begin
            i_split_done = 1'b0;
            ahb_addr_phase(addr, wr, sz);
            check32({31'd0, o_access_err},  32'd1, {name, "_acc"});
            check32({31'd0, o_split_valid}, 32'd0, {name, "_split"});
            check32({31'd0, o_csr_wr_en},   32'd0, {name, "_csr"});
            check32({31'd0, HREADYOUT},     32'd1, {name, "_rdy"});
            check32({31'd0, HRESP},         32'd0, {name, "_resp"});
            check32(HRDATA,                 32'd0, {name, "_rdata"});
            @(posedge i_clk); #1;
            check32({31'd0, o_access_err},  32'd0, {name, "_pulse"}); // exactly 1 cycle
            i_split_done = 1'b1;
        end
    endtask

    // Helper: check a legal memory access with 1 wait-state
    task expect_ok;
        input [17:0] addr;
        input        wr;
        input [2:0]  sz;
        input [2:0]  region;
        input [15:0] offset;
        input [8*48-1:0] name;
        begin
            i_split_done = 1'b0;
            ahb_addr_phase(addr, wr, sz);
            HWDATA = {14'h2A5B, addr}; #1; // differs for every address
            check32({31'd0, o_split_valid},  32'd1,             {name, "_valid"});
            check32({31'd0, o_access_err},   32'd0,             {name, "_noerr"});
            check32({31'd0, o_csr_wr_en},    32'd0,             {name, "_nocsr"});
            check32({31'd0, o_split_write},  {31'd0, wr},       {name, "_write"});
            check32({30'd0, o_split_size},   {29'd0, sz},       {name, "_size"});
            check32({29'd0, o_split_region}, {29'd0, region},   {name, "_region"});
            check32({16'd0, o_split_addr},   {16'd0, offset},   {name, "_addr"});
            if (wr) check32(o_split_wdata,   {14'h2A5B, addr},  {name, "_wdata"});
            check32({31'd0, HREADYOUT},      32'd0,             {name, "_wait"});
            @(posedge i_clk); #1;
            i_split_done = 1'b1; #1;
            check32({31'd0, HREADYOUT},      32'd1,             {name, "_done"});
            check32(HRDATA, wr ? 32'd0 : i_split_rdata,         {name, "_rdata"});
            @(posedge i_clk); #1;
            check32({31'd0, o_split_valid},  32'd0,             {name, "_end"});
        end
    endtask

    // Helper: put an address phase on the bus without advancing the clock
    task bus_put;
        input        sel;
        input [1:0]  trans;
        input [17:0] addr;
        input        wr;
        begin
            HSEL = sel; HTRANS = trans; HADDR = addr; HWRITE = wr; HSIZE = HSIZE_32;
        end
    endtask

    // Helper: byte_split needs n wait-states, the access must stay unchanged meanwhile
    task split_wait;
        input integer n;
        input [2:0]   region;
        input [15:0]  offset;
        input [8*48-1:0] name;
        begin
            i_split_done = 1'b0; #1;
            repeat (n) begin
                check32({31'd0, HREADYOUT},      32'd0,           {name, "_wait"});
                check32({31'd0, o_split_valid},  32'd1,           {name, "_valid"});
                check32({29'd0, o_split_region}, {29'd0, region}, {name, "_region"});
                check32({16'd0, o_split_addr},   {16'd0, offset}, {name, "_addr"});
                @(posedge i_clk); #1;
            end
            i_split_done = 1'b1; #1;
            check32({31'd0, HREADYOUT}, 32'd1, {name, "_done"});
        end
    endtask

    initial begin
        $dumpfile("tb_cnn1d_ahbl_if.vcd");
        $dumpvars(0, tb_cnn1d_ahbl_if);

        i_reset       = 1'b0;
        HSEL          = 1'b0;
        HADDR         = 18'd0;
        HTRANS        = HTRANS_IDLE;
        HWRITE        = 1'b0;
        HSIZE         = HSIZE_32;
        ext_hready_n  = 1'b0;
        HWDATA        = 32'd0;
        i_csr_rdata   = 32'hFF04_0402;
        i_busy        = 1'b0;
        i_swap        = 1'b0;
        i_split_done  = 1'b1;
        i_split_rdata = 32'h1122_3344;

        // T1: Async reset while clk=0
        #3; i_reset = 1'b1; #4;
        check32({31'd0, HREADYOUT},     32'd1, "T1_rst_hreadyout");
        check32({31'd0, HRESP},         32'd0, "T1_rst_hresp");
        check32({31'd0, o_csr_wr_en},   32'd0, "T1_rst_csr_wr");
        check32({31'd0, o_split_valid}, 32'd0, "T1_rst_split_v");
        check32({31'd0, o_access_err},  32'd0, "T1_rst_acc_err");
        @(posedge i_clk); @(negedge i_clk); i_reset = 1'b0; @(posedge i_clk); #1;

        // T2: CSR 32-bit Write & Read (0 wait-state)
        ahb_addr_phase(18'h0_0040, 1'b1, HSIZE_32);
        HWDATA = 32'h0010_0168; #1;
        check32({31'd0, o_csr_wr_en},   32'd1,          "T2_csr_wr_en");
        check32({24'd0, o_csr_addr},    32'h0000_0040,  "T2_csr_addr");
        check32(o_csr_wdata,            32'h0010_0168,  "T2_csr_wdata");
        check32({31'd0, HREADYOUT},     32'd1,          "T2_csr_wr_rdy");
        @(posedge i_clk); #1;

        ahb_addr_phase(18'h0_0000, 1'b0, HSIZE_32);
        check32({31'd0, o_csr_wr_en},   32'd0,          "T2_csr_rd_nowr");
        check32(HRDATA,                 32'hFF04_0402,  "T2_csr_rd_data");
        check32({31'd0, HREADYOUT},     32'd1,          "T2_csr_rd_rdy");
        @(posedge i_clk); #1;

        // T3: Address Decoder for all 6 memory regions
        ahb_addr_phase(18'h0_100C, 1'b1, HSIZE_32); // BIAS
        check32({29'd0, o_split_region}, 32'd0, "T3_dec_bias_reg");
        check32({16'd0, o_split_addr},   32'h000C, "T3_dec_bias_off");
        @(posedge i_clk); #1;

        ahb_addr_phase(18'h0_2005, 1'b1, HSIZE_8);  // SHIFT
        check32({29'd0, o_split_region}, 32'd1, "T3_dec_shift_reg");
        check32({16'd0, o_split_addr},   32'h0005, "T3_dec_shift_off");
        @(posedge i_clk); #1;

        ahb_addr_phase(18'h0_2807, 1'b1, HSIZE_8);  // PRESHIFT
        check32({29'd0, o_split_region}, 32'd2, "T3_dec_preshift_reg");
        check32({16'd0, o_split_addr},   32'h0007, "T3_dec_preshift_off");
        @(posedge i_clk); #1;

        ahb_addr_phase(18'h0_3004, 1'b0, HSIZE_32); // GAP
        check32({29'd0, o_split_region}, 32'd3, "T3_dec_gap_reg");
        check32({16'd0, o_split_addr},   32'h0004, "T3_dec_gap_off");
        check32(HRDATA,                  32'h1122_3344, "T3_dec_gap_rdata");
        @(posedge i_clk); #1;

        ahb_addr_phase(18'h1_0010, 1'b1, HSIZE_32); // FMAP
        check32({29'd0, o_split_region}, 32'd4, "T3_dec_fmap_reg");
        check32({16'd0, o_split_addr},   32'h0010, "T3_dec_fmap_off");
        @(posedge i_clk); #1;

        ahb_addr_phase(18'h2_0100, 1'b1, HSIZE_32); // WEIGHT
        check32({29'd0, o_split_region}, 32'd5, "T3_dec_wgt_reg");
        check32({16'd0, o_split_addr},   32'h0100, "T3_dec_wgt_off");
        @(posedge i_clk); #1;

        // T4: Multi-cycle wait-state + back-to-back address held on bus!
        i_split_done = 1'b0;
        // Cycle 0: Addr phase of tx1 (WEIGHT @ 0x2_0020)
        HSEL = 1'b1; HADDR = 18'h2_0020; HTRANS = HTRANS_NONSEQ; HWRITE = 1'b1; HSIZE = HSIZE_32;
        @(posedge i_clk); #1;
        // Cycle 1: Data phase of tx1 (stalled!), Master puts tx2 (CSR read @ 0x0_0000) on HADDR
        HSEL = 1'b1; HADDR = 18'h0_0000; HTRANS = HTRANS_NONSEQ; HWRITE = 1'b0; HSIZE = HSIZE_32;
        HWDATA = 32'hAAAA_BBBB; #1;
        check32({31'd0, o_split_valid}, 32'd1, "T4_wait_split_v");
        check32({31'd0, HREADYOUT},     32'd0, "T4_wait_hready0_c1");
        @(posedge i_clk); #1;
        // Cycle 2: still stalled -> addr_q MUST still be 0x2_0020 (NOT tx2!)
        check32({16'd0, o_split_addr},  32'h0020, "T4_wait_addr_held");
        check32({31'd0, HREADYOUT},     32'd0,    "T4_wait_hready0_c2");
        // Cycle 3: byte_split finishes -> HREADYOUT=1 -> tx2 latched at posedge!
        i_split_done = 1'b1; #1;
        check32({31'd0, HREADYOUT},     32'd1, "T4_wait_hready1_c3");
        @(posedge i_clk); #1;
        // Cycle 4: now Data phase of tx2 (CSR read)!
        HSEL = 1'b0; HTRANS = HTRANS_IDLE; #1;
        check32(HRDATA, 32'hFF04_0402, "T4_b2b_tx2_csr_rd");
        check32({31'd0, o_split_valid}, 32'd0, "T4_b2b_tx2_nosplit");
        @(posedge i_clk); #1;

        // T5: External slave stall (HREADY=0 while HSEL=1) -> must NOT latch!
        ext_hready_n = 1'b1;
        HSEL = 1'b1; HADDR = 18'h0_0040; HTRANS = HTRANS_NONSEQ; HWRITE = 1'b1; HSIZE = HSIZE_32;
        @(posedge i_clk); #1;
        check32({31'd0, o_csr_wr_en}, 32'd0, "T5_ext_stall_no_latch");
        @(posedge i_clk); #1;
        check32({31'd0, o_csr_wr_en}, 32'd0, "T5_ext_stall_still_no_latch");
        // Stall released: the held command is accepted exactly once
        ext_hready_n = 1'b0;
        @(posedge i_clk); #1;
        HSEL = 1'b0; HTRANS = HTRANS_IDLE;
        check32({31'd0, o_csr_wr_en}, 32'd1, "T5_release_csr_wr");
        check32({24'd0, o_csr_addr},  32'h40, "T5_release_csr_addr");
        @(posedge i_clk); #1;
        check32({31'd0, o_csr_wr_en}, 32'd0, "T5_release_once");

        // T6a: Busy guard (i_busy=1 blocks FMAP/BIAS/GAP, allows WEIGHT & CSR)
        i_busy = 1'b1;
        expect_err(18'h1_0000, 1'b1, HSIZE_32, "T6a_busy_fmap_err");
        expect_err(18'h0_1000, 1'b1, HSIZE_32, "T6a_busy_bias_err");
        expect_err(18'h0_3000, 1'b0, HSIZE_32, "T6a_busy_gap_err");
        // WEIGHT allowed while busy!
        ahb_addr_phase(18'h2_0000, 1'b1, HSIZE_32);
        check32({31'd0, o_access_err},  32'd0, "T6a_busy_wgt_ok");
        check32({31'd0, o_split_valid}, 32'd1, "T6a_busy_wgt_valid");
        @(posedge i_clk); #1;
        // CSR allowed while busy!
        ahb_addr_phase(18'h0_0040, 1'b1, HSIZE_32);
        check32({31'd0, o_access_err},  32'd0, "T6a_busy_csr_ok");
        check32({31'd0, o_csr_wr_en},   32'd1, "T6a_busy_csr_wr");
        @(posedge i_clk); #1;
        i_busy = 1'b0;

        // T6b: Direction guard (RO / WO)
        expect_err(18'h0_3000, 1'b1, HSIZE_32, "T6b_wr_gap_ro_err");
        expect_err(18'h0_1000, 1'b0, HSIZE_32, "T6b_rd_bias_wo_err");
        expect_err(18'h2_0000, 1'b0, HSIZE_32, "T6b_rd_wgt_wo_err");

        // T6c: Size & alignment guard
        expect_err(18'h0_0000, 1'b0, HSIZE_8,  "T6c_csr_8b_err");
        expect_err(18'h0_1000, 1'b1, HSIZE_16, "T6c_bias_16b_err");
        expect_err(18'h0_3000, 1'b0, HSIZE_8,  "T6c_gap_8b_err");
        expect_err(18'h1_0001, 1'b1, HSIZE_16, "T6c_unalign_16b_err");
        expect_err(18'h1_0002, 1'b1, HSIZE_32, "T6c_unalign_32b_err");
        expect_err(18'h1_0000, 1'b1, HSIZE_64, "T6c_size64_err");

        // T6d: Bounds guard
        expect_err(18'h0_1400, 1'b1, HSIZE_32, "T6d_bias_oob");       // 1024 >= 4*256
        expect_err(18'h0_2040, 1'b1, HSIZE_8,  "T6d_shift_oob");      // 64 >= 64
        expect_err(18'h0_3080, 1'b0, HSIZE_16, "T6d_gap_oob");        // 128 >= 2*64
        expect_err(18'h1_0FFE, 1'b1, HSIZE_32, "T6d_fmap_oob");       // 4094+4 > 4096
        expect_err(18'h2_4000, 1'b1, HSIZE_8,  "T6d_wgt_oob");        // 16384 >= 16384

        // T7: Unmapped region (0x3_0000) -> no error, no split, HRDATA=0, HREADYOUT=1
        ahb_addr_phase(18'h3_0000, 1'b0, HSIZE_32);
        check32({31'd0, o_access_err},  32'd0, "T7_unmap_noerr");
        check32({31'd0, o_split_valid}, 32'd0, "T7_unmap_nosplit");
        check32({31'd0, HREADYOUT},     32'd1, "T7_unmap_rdy1");
        check32(HRDATA,                 32'd0, "T7_unmap_rd0");
        @(posedge i_clk); #1;

        // T8: CSR hole 0x100..0xFFF -> write ignored (no wrap into 0x00..0xFF), read 0, no error
        ahb_addr_phase(18'h0_0110, 1'b1, HSIZE_32); // would alias CTRL
        check32({31'd0, o_csr_wr_en},   32'd0, "T8_hole_no_csr_wr");
        check32({31'd0, o_access_err},  32'd0, "T8_hole_wr_noerr");
        check32({31'd0, HREADYOUT},     32'd1, "T8_hole_wr_rdy");
        @(posedge i_clk); #1;
        ahb_addr_phase(18'h0_0F40, 1'b1, HSIZE_32); // would alias CFG_SHAPE
        check32({31'd0, o_csr_wr_en},   32'd0, "T8_hole_top_no_csr_wr");
        @(posedge i_clk); #1;
        ahb_addr_phase(18'h0_0100, 1'b0, HSIZE_32);
        check32(HRDATA,                 32'd0, "T8_hole_rd0");
        @(posedge i_clk); #1;

        // T9: memory access in the swap cycle waits until the bank has changed
        ahb_addr_phase(18'h1_0010, 1'b1, HSIZE_32);
        i_swap = 1'b1; #1; // i_split_done stays 1: HREADYOUT must still be 0
        check32({31'd0, o_split_valid}, 32'd0, "T9_swap_split_held");
        check32({31'd0, HREADYOUT},     32'd0, "T9_swap_wait");
        check32({31'd0, o_access_err},  32'd0, "T9_swap_noerr");
        @(posedge i_clk); #1;
        i_swap = 1'b0; #1;
        check32({31'd0, o_split_valid}, 32'd1, "T9_after_swap_valid");
        check32({16'd0, o_split_addr},  32'h0010, "T9_after_swap_addr");
        check32({31'd0, HREADYOUT},     32'd1, "T9_after_swap_rdy");
        @(posedge i_clk); #1;
        // CSR and rejected accesses do not wait for the swap
        ahb_addr_phase(18'h0_0040, 1'b1, HSIZE_32);
        i_swap = 1'b1; #1;
        check32({31'd0, o_csr_wr_en},   32'd1, "T9_swap_csr_wr");
        check32({31'd0, HREADYOUT},     32'd1, "T9_swap_csr_rdy");
        @(posedge i_clk); #1;
        expect_err(18'h2_4000, 1'b1, HSIZE_8, "T9_swap_err_nowait");
        i_swap = 1'b0;

        // T10: last legal address of every region, every legal size
        expect_ok(18'h0_1000, 1'b1, HSIZE_32, 3'd0, 16'h0000, "T10_bias_first");
        expect_ok(18'h0_13FC, 1'b1, HSIZE_32, 3'd0, 16'h03FC, "T10_bias_last");
        expect_ok(18'h0_203F, 1'b1, HSIZE_8,  3'd1, 16'h003F, "T10_shift_last8");
        expect_ok(18'h0_203E, 1'b1, HSIZE_16, 3'd1, 16'h003E, "T10_shift_last16");
        expect_ok(18'h0_203C, 1'b1, HSIZE_32, 3'd1, 16'h003C, "T10_shift_last32");
        expect_ok(18'h0_283F, 1'b1, HSIZE_8,  3'd2, 16'h003F, "T10_preshift_last8");
        expect_ok(18'h0_283E, 1'b1, HSIZE_16, 3'd2, 16'h003E, "T10_preshift_last16");
        expect_ok(18'h0_283C, 1'b1, HSIZE_32, 3'd2, 16'h003C, "T10_preshift_last32");
        expect_ok(18'h0_307E, 1'b0, HSIZE_16, 3'd3, 16'h007E, "T10_gap_last16");
        expect_ok(18'h0_307C, 1'b0, HSIZE_32, 3'd3, 16'h007C, "T10_gap_last32");
        expect_ok(18'h1_0FFF, 1'b1, HSIZE_8,  3'd4, 16'h0FFF, "T10_fmap_wr_last8");
        expect_ok(18'h1_0FFE, 1'b1, HSIZE_16, 3'd4, 16'h0FFE, "T10_fmap_wr_last16");
        expect_ok(18'h1_0FFC, 1'b1, HSIZE_32, 3'd4, 16'h0FFC, "T10_fmap_wr_last32");
        expect_ok(18'h1_0FFF, 1'b0, HSIZE_8,  3'd4, 16'h0FFF, "T10_fmap_rd_last8");
        expect_ok(18'h1_0FFE, 1'b0, HSIZE_16, 3'd4, 16'h0FFE, "T10_fmap_rd_last16");
        expect_ok(18'h1_0FFC, 1'b0, HSIZE_32, 3'd4, 16'h0FFC, "T10_fmap_rd_last32");
        expect_ok(18'h2_3FFF, 1'b1, HSIZE_8,  3'd5, 16'h3FFF, "T10_wgt_last8");
        expect_ok(18'h2_3FFE, 1'b1, HSIZE_16, 3'd5, 16'h3FFE, "T10_wgt_last16");
        expect_ok(18'h2_3FFC, 1'b1, HSIZE_32, 3'd5, 16'h3FFC, "T10_wgt_last32");

        // T11: guards not covered by T6
        i_busy = 1'b1;
        expect_err(18'h0_2000, 1'b1, HSIZE_8,  "T11_busy_shift");
        expect_err(18'h0_2800, 1'b1, HSIZE_8,  "T11_busy_preshift");
        expect_err(18'h1_0000, 1'b0, HSIZE_32, "T11_busy_fmap_rd");
        ahb_addr_phase(18'h0_0014, 1'b0, HSIZE_32); // STATUS stays readable
        check32(HRDATA,                32'hFF04_0402, "T11_busy_status_rd");
        check32({31'd0, o_access_err}, 32'd0,         "T11_busy_status_noerr");
        @(posedge i_clk); #1;
        i_busy = 1'b0;
        expect_err(18'h0_2000, 1'b0, HSIZE_8,  "T11_rd_shift_wo");
        expect_err(18'h0_2800, 1'b0, HSIZE_8,  "T11_rd_preshift_wo");
        expect_err(18'h0_0040, 1'b1, HSIZE_16, "T11_csr_wr_16b");
        expect_err(18'h0_0042, 1'b1, HSIZE_32, "T11_csr_unalign");
        expect_err(18'h0_2840, 1'b1, HSIZE_8,  "T11_preshift_oob");
        expect_err(18'h1_1000, 1'b0, HSIZE_32, "T11_fmap_oob");
        expect_err(18'h2_FFFC, 1'b1, HSIZE_32, "T11_wgt_top_oob");
        ahb_addr_phase(18'h0_4000, 1'b1, HSIZE_32); // unmapped write is ignored
        check32({31'd0, o_csr_wr_en},   32'd0, "T11_unmap_wr_nocsr");
        check32({31'd0, o_split_valid}, 32'd0, "T11_unmap_wr_nosplit");
        check32({31'd0, o_access_err},  32'd0, "T11_unmap_wr_noerr");
        @(posedge i_clk); #1;

        // T12: only HSEL=1 with NONSEQ/SEQ starts an access
        bus_put(1'b0, HTRANS_NONSEQ, 18'h0_0040, 1'b1); @(posedge i_clk); #1;
        check32({31'd0, o_csr_wr_en}, 32'd0, "T12_not_selected");
        bus_put(1'b1, HTRANS_IDLE,   18'h0_0040, 1'b1); @(posedge i_clk); #1;
        check32({31'd0, o_csr_wr_en}, 32'd0, "T12_idle");
        bus_put(1'b1, HTRANS_BUSY,   18'h0_0040, 1'b1); @(posedge i_clk); #1;
        check32({31'd0, o_csr_wr_en}, 32'd0, "T12_busy");
        bus_put(1'b1, HTRANS_SEQ,    18'h0_0044, 1'b1); @(posedge i_clk); #1;
        check32({31'd0, o_csr_wr_en}, 32'd1, "T12_seq");
        check32({24'd0, o_csr_addr},  32'h44, "T12_seq_addr");
        bus_put(1'b0, HTRANS_IDLE,   18'h0_0000, 1'b0); @(posedge i_clk); #1;

        // T13: WEIGHT write (3 waits) -> STATUS read -> FMAP read (4 waits) -> CFG_SHAPE write, no IDLE
        bus_put(1'b1, HTRANS_NONSEQ, 18'h2_0040, 1'b1); @(posedge i_clk); #1;
        HWDATA = 32'hC0DE_0001;
        bus_put(1'b1, HTRANS_NONSEQ, 18'h0_0014, 1'b0);
        split_wait(3, 3'd5, 16'h0040, "T13_wgt");
        check32(o_split_wdata,          32'hC0DE_0001, "T13_wgt_wdata");
        check32({31'd0, o_split_write}, 32'd1,         "T13_wgt_write");
        @(posedge i_clk); #1;
        i_split_done = 1'b0;
        bus_put(1'b1, HTRANS_NONSEQ, 18'h1_0020, 1'b0); #1;
        check32(HRDATA,                 32'hFF04_0402, "T13_status_rdata");
        check32({24'd0, o_csr_addr},    32'h14,        "T13_status_addr");
        check32({31'd0, HREADYOUT},     32'd1,         "T13_status_rdy");
        check32({31'd0, o_split_valid}, 32'd0,         "T13_status_nosplit");
        @(posedge i_clk); #1;
        bus_put(1'b1, HTRANS_NONSEQ, 18'h0_0040, 1'b1);
        split_wait(4, 3'd4, 16'h0020, "T13_fmap");
        check32(HRDATA,                 32'h1122_3344, "T13_fmap_rdata");
        check32({31'd0, o_split_write}, 32'd0,         "T13_fmap_read");
        check32({31'd0, o_csr_wr_en},   32'd0,         "T13_fmap_nocsr");
        @(posedge i_clk); #1;
        i_split_done = 1'b0;
        HWDATA = 32'h0010_0168;
        bus_put(1'b0, HTRANS_IDLE, 18'h0_0000, 1'b0); #1;
        check32({31'd0, o_csr_wr_en},   32'd1,         "T13_cfg_wr");
        check32({24'd0, o_csr_addr},    32'h40,        "T13_cfg_addr");
        check32(o_csr_wdata,            32'h0010_0168, "T13_cfg_wdata");
        check32({31'd0, HREADYOUT},     32'd1,         "T13_cfg_rdy");
        check32(HRDATA,                 32'd0,         "T13_cfg_wr_rdata0");
        @(posedge i_clk); #1;
        check32({31'd0, o_csr_wr_en},   32'd0,         "T13_cfg_once");
        i_split_done = 1'b1;

        $display("=============================================");
        $display("tb_cnn1d_ahbl_if: PASS=%0d, FAIL=%0d", pass_cnt, fail_cnt);
        if (fail_cnt == 0)
            $display("RESULT: ALL TESTS PASSED");
        else
            $display("RESULT: FAILED");
        $display("=============================================");
        $finish;
    end
endmodule
