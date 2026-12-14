`timescale 1ns/1ps

module tb_conv1d_addr_gen;

    localparam ADDR_W = 16;
    localparam CFG_W  = 16;


    reg i_clk;
    reg i_reset;

    reg i_start;
    reg i_advance;

    reg [ADDR_W-1:0] i_base_addr;
    reg [CFG_W-1:0]  i_k_len;
    reg [ADDR_W-1:0] i_window_step;
    reg [CFG_W-1:0]  i_num_windows;


    wire [ADDR_W-1:0] o_addr;
    wire o_valid;

    wire o_k_first;
    wire o_k_last;

    wire o_window_first;
    wire o_window_last;

    wire o_busy;
    wire o_done;


    integer errors;

    // Cửa sổ chia đoạn (dilation) ngẫu nhiên, mỗi lần đọc 1 / 4 / 8 phần tử
    reg split_go = 1'b0;
    wire [2:0] split_done;
    wire [31:0] split_err_1, split_err_4, split_err_8;
    agu_split_check #(.RD_BYTES(1)) u_split_1(.i_go(split_go), .o_done(split_done[0]), .o_errors(split_err_1));
    agu_split_check #(.RD_BYTES(4)) u_split_4(.i_go(split_go), .o_done(split_done[1]), .o_errors(split_err_4));
    agu_split_check #(.RD_BYTES(8)) u_split_8(.i_go(split_go), .o_done(split_done[2]), .o_errors(split_err_8));


    // =====================================================
    // DUT
    // =====================================================

    conv1d_address_generating #(
        .ADDR_W(ADDR_W),
        .CFG_W(CFG_W)
    ) dut (
        .i_clk(i_clk),
        .i_reset(i_reset),

        .i_start(i_start),
        .i_advance(i_advance),

        .i_base_addr(i_base_addr),
        .i_k_len(i_k_len),
        .i_window_step(i_window_step),
        .i_num_windows(i_num_windows),
        .i_row_len(16'd0),
        .i_row_skip(16'd0),

        .o_addr(o_addr),
        .o_valid(o_valid),

        .o_k_first(o_k_first),
        .o_k_last(o_k_last),

        .o_window_first(o_window_first),
        .o_window_last(o_window_last),

        .o_busy(o_busy),
        .o_done(o_done)
    );


    // =====================================================
    // CLOCK
    // =====================================================

    initial begin

        i_clk = 0;

        forever #5
            i_clk = ~i_clk;

    end


    // =====================================================
    // RESET
    // =====================================================

    task reset_dut;

    begin

        i_reset = 1'b1;

        i_start   = 1'b0;
        i_advance = 1'b0;

        i_base_addr   = 0;
        i_k_len       = 0;
        i_window_step = 0;
        i_num_windows = 0;


        repeat(3)
            @(posedge i_clk);


        @(negedge i_clk);

        i_reset = 1'b0;

    end
    endtask


    // =====================================================
    // START AGU
    // =====================================================

    task start_agu;

        input integer base_addr;
        input integer k_len;
        input integer step;
        input integer num_windows;

    begin

        @(negedge i_clk);

        i_base_addr   = base_addr;
        i_k_len       = k_len;
        i_window_step = step;
        i_num_windows = num_windows;

        i_start = 1'b1;


        @(posedge i_clk);


        @(negedge i_clk);

        i_start = 1'b0;

    end
    endtask


    // =====================================================
    // CHECK CURRENT ADDRESS THEN ADVANCE
    // =====================================================

    task check_and_advance;

        input integer expected_addr;

    begin

        #1;

        if(o_valid !== 1'b1) begin

            $display(
                "[FAIL] valid=0 expected addr=%0d",
                expected_addr
            );

            errors = errors + 1;

        end


        if(o_addr !== expected_addr) begin

            $display(
                "[FAIL] addr=%0d expected=%0d",
                o_addr,
                expected_addr
            );

            errors = errors + 1;

        end
        else begin

            $display(
                "[PASS] addr=%0d",
                o_addr
            );

        end


        @(negedge i_clk);

        i_advance = 1'b1;


        @(posedge i_clk);


        @(negedge i_clk);

        i_advance = 1'b0;

    end
    endtask


    // =====================================================
    // MAIN
    // =====================================================

    initial begin

        errors = 0;

        reset_dut();


        // =================================================
        // TC1
        //
        // Cin=1
        // Kw=3
        // stride=1
        //
        // K=3
        // step=1
        //
        // windows:
        // 0 1 2
        // 1 2 3
        // 2 3 4
        // =================================================

        $display("");
        $display("======================================");
        $display(" TC1 : Cin=1 Kw=3 Stride=1");
        $display("======================================");


        start_agu(
            0,
            3,
            1,
            3
        );


        check_and_advance(0);
        check_and_advance(1);
        check_and_advance(2);

        check_and_advance(1);
        check_and_advance(2);
        check_and_advance(3);

        check_and_advance(2);
        check_and_advance(3);
        check_and_advance(4);


        // =================================================
        // TC2
        //
        // Cin=2
        // Kw=3
        //
        // K=6
        // step=2
        //
        // windows:
        //
        // 0 1 2 3 4 5
        // 2 3 4 5 6 7
        // 4 5 6 7 8 9
        // =================================================

        reset_dut();


        $display("");
        $display("======================================");
        $display(" TC2 : Cin=2 Kw=3 Stride=1");
        $display("======================================");


        start_agu(
            0,
            6,
            2,
            3
        );


        check_and_advance(0);
        check_and_advance(1);
        check_and_advance(2);
        check_and_advance(3);
        check_and_advance(4);
        check_and_advance(5);

        check_and_advance(2);
        check_and_advance(3);
        check_and_advance(4);
        check_and_advance(5);
        check_and_advance(6);
        check_and_advance(7);

        check_and_advance(4);
        check_and_advance(5);
        check_and_advance(6);
        check_and_advance(7);
        check_and_advance(8);
        check_and_advance(9);


        // =================================================
        // TC3
        //
        // stride=2
        // Cin=2
        //
        // step = 4
        // =================================================

        reset_dut();


        $display("");
        $display("======================================");
        $display(" TC3 : STRIDE=2 Cin=2");
        $display("======================================");


        start_agu(
            0,
            6,
            4,
            3
        );


        // window0
        check_and_advance(0);
        check_and_advance(1);
        check_and_advance(2);
        check_and_advance(3);
        check_and_advance(4);
        check_and_advance(5);


        // window1
        check_and_advance(4);
        check_and_advance(5);
        check_and_advance(6);
        check_and_advance(7);
        check_and_advance(8);
        check_and_advance(9);


        // window2
        check_and_advance(8);
        check_and_advance(9);
        check_and_advance(10);
        check_and_advance(11);
        check_and_advance(12);
        check_and_advance(13);


        // =================================================
        // TC4
        // BASE ADDRESS
        // =================================================

        reset_dut();


        $display("");
        $display("======================================");
        $display(" TC4 : BASE ADDRESS = 100");
        $display("======================================");


        start_agu(
            100,
            3,
            1,
            2
        );


        check_and_advance(100);
        check_and_advance(101);
        check_and_advance(102);

        check_and_advance(101);
        check_and_advance(102);
        check_and_advance(103);


        // =================================================
        // TC5
        // STALL TEST
        // =================================================

        reset_dut();


        $display("");
        $display("======================================");
        $display(" TC5 : STALL / HOLD ADDRESS");
        $display("======================================");


        start_agu(
            0,
            3,
            1,
            1
        );


        #1;

        if(o_addr !== 0) begin
            $display("[FAIL] initial addr");
            errors = errors + 1;
        end


        // Do NOT advance for 3 clocks
        repeat(3) begin

            @(posedge i_clk);

            #1;

            if(o_addr !== 0) begin

                $display(
                    "[FAIL] AGU moved during stall"
                );

                errors = errors + 1;

            end

            else begin

                $display(
                    "[PASS] stall holds addr=0"
                );

            end

        end


        check_and_advance(0);
        check_and_advance(1);
        check_and_advance(2);


        // =================================================
        // SUMMARY
        // =================================================

        $display("");
        $display("======================================");
        $display(" CONV1D AGU TEST SUMMARY");
        $display("======================================");


        split_go = 1'b1;
        wait(&split_done);
        errors = errors + split_err_1 + split_err_4 + split_err_8;

        if(errors == 0)
            $display(" RESULT : ALL TESTS PASSED");
        else
            $display(
                " RESULT : FAILED (%0d errors)",
                errors
            );


        $display("======================================");


        repeat(3)
            @(posedge i_clk);

        $finish;

    end


    // =====================================================
    // TIMEOUT
    // =====================================================

    initial begin

        #100000000;

        $display(
            "[TIMEOUT] conv1d_agu timeout"
        );

        $finish;

    end


endmodule


// Phần tử j của đoạn r trong window w phải được đọc ở base + w*step + r*(row_len + row_skip) + j,
// đúng thứ tự, không thiếu không thừa; một lần đọc không vượt quá cuối hàng SRAM hay cuối đoạn.
module agu_split_check #(parameter RD_BYTES = 1)(
    input wire i_go,
    output reg o_done,
    output reg [31:0] o_errors
);
    reg clk = 0, reset = 1, start = 0, adv = 0;
    always #5 clk = ~clk;
    reg [15:0] base = 0, k_len = 0, step = 0, nwin = 0, row_len = 0, row_skip = 0;
    wire [15:0] addr;
    wire valid, k_last;
    localparam WORDS = (RD_BYTES <= 4) ? 1 : RD_BYTES/4;
    wire [WORDS-1:0] words;
    reg [WORDS-1:0] want_words;
    conv1d_address_generating #(.RD_BYTES(RD_BYTES)) dut(
        .i_clk(clk), .i_reset(reset), .i_start(start), .i_advance(adv),
        .i_base_addr(base), .i_k_len(k_len), .i_window_step(step), .i_num_windows(nwin),
        .i_row_len(row_len), .i_row_skip(row_skip),
        .o_addr(addr), .o_words(words), .o_valid(valid), .o_k_last(k_last),
        .o_k_first(), .o_window_first(), .o_window_last(), .o_busy(), .o_done()
    );
    integer t, w, r, j, n, b, want, rows, len, skip, seed, reads;
    initial begin
        o_done = 0; o_errors = 0; seed = 7; reads = 0;
        wait(i_go);
        repeat (3) @(negedge clk);
        reset = 0;
        for (t = 0; t < 1000; t = t + 1) begin
            rows = 1 + $unsigned($random(seed)) % 9;
            len  = 1 + $unsigned($random(seed)) % 64;                      // Cin
            skip = ($unsigned($random(seed)) % 8) * len;                   // (d-1)*Cin, d = 1..8
            nwin = 1 + $unsigned($random(seed)) % 8;
            base = $unsigned($random(seed)) % 4096;
            k_len = rows*len; step = (1 + $unsigned($random(seed)) % 4)*len;
            row_skip = skip; row_len = skip ? len : 0;
            if (skip == 0) begin len = rows*len; rows = 1; end             // liền nhau: cả window là một đoạn
            @(negedge clk); start = 1;
            @(negedge clk); start = 0;
            for (w = 0; w < nwin; w = w + 1)
                for (r = 0; r < rows; r = r + 1)
                    for (j = 0; j < len; j = j + n) begin
                        want = (base + w*step + r*(len + skip) + j) & 16'hFFFF;
                        n = RD_BYTES - want % RD_BYTES;                             // tới cuối hàng SRAM
                        want_words = 0;                                             // từ nào có ít nhất một phần tử cần dùng
                        for (b = 0; b < n && j + b < len; b = b + 1) want_words[(want + b) % RD_BYTES * WORDS / RD_BYTES] = 1'b1;
                        while ($unsigned($random(seed)) % 4 == 0) @(negedge clk);   // SRAM bận
                        reads = reads + 1;
                        if (!valid || addr !== want[15:0] || words !== want_words ||
                            k_last !== (r == rows-1 && j + n >= len)) begin
                            o_errors = o_errors + 1;
                            if (o_errors < 5) $display("[FAIL] RD_BYTES=%0d t=%0d w=%0d r=%0d j=%0d addr=%0d", RD_BYTES, t, w, r, j, addr);
                        end
                        adv = 1; @(negedge clk); adv = 0;
                    end
            if (valid) begin o_errors = o_errors + 1; $display("[FAIL] RD_BYTES=%0d t=%0d: AGU con chay", RD_BYTES, t); end
        end
        if (o_errors == 0) $display("[PASS] RD_BYTES=%0d: 1000 cau hinh chia doan, %0d lan doc", RD_BYTES, reads);
        o_done = 1;
    end
endmodule
