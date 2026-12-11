`timescale 1ns/1ps
// System test giao thuc LAYER (layer_cmd_controller): UART that -> giai lenh -> SRAM ping-pong
// -> conv1d_layer_top -> READ_FMAP qua UART. So tung byte voi mo hinh tham chieu trong tb
// (hop dong hw_contract.h: rsr half-up, shift <= 0 giu nguyen, ReLU luon bat, kep [0,127]).
//   Ca A: conv nhieu tile (out_len 10, cout 9: 4 x 3 tile o 3x3, 2 x 2 o 7x7; co tile khong day), khong pool.
//   Ca B: cung kich thuoc + MaxPool2 + pad_next = 1 (kiem hang pad = 0).
//   Ca C: FC out_int32 + argmax, dung w_base / b_base (CONFIG 16 byte).
// Mang cua board: sim/run_tb.sh --param ARRAY_ROWS=7 --param ARRAY_COLS=7 tb_ecg_accel_top
// Mac dinh 3x3 cho regression (ModelSim Starter: 7x7 mat khoang 18 phut).
module tb_ecg_accel_top #(parameter ARRAY_ROWS = 3, ARRAY_COLS = 3);
    localparam DIV = 8;                  // CLK_FREQ / BAUD_RATE (toi thieu 8; ModelSim Starter cham)
    localparam MAXP = 128;               // MAX_PAYLOAD
    localparam COUT_MAX = 16;

    reg clk = 1'b0, reset = 1'b1, uart_rx = 1'b1;
    wire uart_tx;
    always #5 clk = ~clk;

    ecg_accel_top #(
        .CLK_FREQ(1600000), .BAUD_RATE(200000), .MAX_PAYLOAD(MAXP), .RX_TIMEOUT_CLKS(400),
        .ARRAY_ROWS(ARRAY_ROWS), .ARRAY_COLS(ARRAY_COLS),
        .IFMAP_MEM_DEPTH(1024), .WGT_MEM_DEPTH(1024), .FEEDER_DEPTH(64), .COUT_MAX(COUT_MAX)
    ) dut (.clk(clk), .reset(reset), .uart_rx(uart_rx), .uart_tx(uart_tx));

    // ---------------- khung UART (giong host/ecg_layer_host.py) ----------------
    reg [7:0] req [0:255];
    reg [7:0] rsp [0:255];
    reg [7:0] seqno = 8'd0, rsp_cmd, rsp_seq;
    reg [15:0] rsp_len;
    integer errors = 0;

    function [15:0] crc_step;
        input [15:0] crc_in; input [7:0] d;
        integer b; reg [15:0] c;
        begin
            c = crc_in ^ {d, 8'h00};
            for (b = 0; b < 8; b = b + 1) c = c[15] ? ((c << 1) ^ 16'h1021) : (c << 1);
            crc_step = c;
        end
    endfunction

    task send_byte; input [7:0] d; integer i;
        begin
            @(negedge clk); uart_rx = 1'b0; repeat (DIV) @(negedge clk);
            for (i = 0; i < 8; i = i + 1) begin uart_rx = d[i]; repeat (DIV) @(negedge clk); end
            uart_rx = 1'b1; repeat (DIV) @(negedge clk);
        end
    endtask

    task get_byte; output [7:0] d; integer i;
        begin
            @(negedge uart_tx); repeat (DIV/2) @(posedge clk);
            if (uart_tx !== 1'b0) $fatal(1, "bad UART start bit");
            for (i = 0; i < 8; i = i + 1) begin repeat (DIV) @(posedge clk); d[i] = uart_tx; end
            repeat (DIV) @(posedge clk);
            if (uart_tx !== 1'b1) $fatal(1, "bad UART stop bit");
        end
    endtask

    task send_frame; input [7:0] cmd; input integer n; integer i; reg [15:0] c;
        begin
            c = crc_step(16'hffff, cmd); c = crc_step(c, seqno);
            c = crc_step(c, n[7:0]); c = crc_step(c, n[15:8]);
            for (i = 0; i < n; i = i + 1) c = crc_step(c, req[i]);
            send_byte(8'ha5); send_byte(8'h5a); send_byte(cmd); send_byte(seqno);
            send_byte(n[7:0]); send_byte(n[15:8]);
            for (i = 0; i < n; i = i + 1) send_byte(req[i]);
            send_byte(c[7:0]); send_byte(c[15:8]);
        end
    endtask

    task get_frame; integer i; reg [7:0] b, l0, l1, c0, c1; reg [15:0] c;
        begin
            get_byte(b); if (b !== 8'ha5) $fatal(1, "response SOF0=%02h", b);
            get_byte(b); if (b !== 8'h5a) $fatal(1, "response SOF1=%02h", b);
            get_byte(rsp_cmd); get_byte(rsp_seq); get_byte(l0); get_byte(l1);
            rsp_len = {l1, l0};
            if (rsp_len > MAXP) $fatal(1, "response too long: %0d", rsp_len);
            c = crc_step(16'hffff, rsp_cmd); c = crc_step(c, rsp_seq); c = crc_step(c, l0); c = crc_step(c, l1);
            for (i = 0; i < rsp_len; i = i + 1) begin get_byte(rsp[i]); c = crc_step(c, rsp[i]); end
            get_byte(c0); get_byte(c1);
            if ({c1, c0} !== c) $fatal(1, "response CRC got=%04h expected=%04h", {c1, c0}, c);
        end
    endtask

    // Gui lenh, cho dung loai phan hoi (0x80 ACK / 0x82 RESULT) va dung seq
    task exchange; input [7:0] cmd; input integer n; input [7:0] want;
        begin
            fork send_frame(cmd, n); get_frame; join
            if (rsp_cmd !== want || rsp_seq !== seqno)
                $fatal(1, "CMD %02h: response %02h seq %02h, expected %02h seq %02h (payload %02h %02h)",
                       cmd, rsp_cmd, rsp_seq, want, seqno, rsp[0], rsp[1]);
            seqno = seqno + 1'b1;
        end
    endtask

    // ---------------- du lieu va mo hinh tham chieu ----------------
    integer seed = 32'h5eed0001;
    reg signed [7:0]  xm [0:1023];      // input lop (channel-last, da dong goi theo window_step)
    reg signed [7:0]  wm [0:1023];      // weight [cout][k_len] (tinh tu dia chi w_base)
    reg signed [31:0] bm [0:COUT_MAX-1];
    reg signed [7:0]  sm [0:COUT_MAX-1];
    reg [7:0] fm [0:1023];              // fmap doc ve tu board

    function integer rsr;               // hw_rshift_round (hw_contract.h)
        input integer acc; input integer s;
        reg signed [63:0] a;
        begin
            a = acc;
            if (s <= 0) rsr = acc;
            else if (s >= 32) rsr = 0;
            else rsr = (a + (64'sd1 <<< (s - 1))) >>> s;
        end
    endfunction

    function integer acc_of; input integer t, c, step, klen, wbase;
        integer k; begin
            acc_of = bm[c];
            for (k = 0; k < klen; k = k + 1) acc_of = acc_of + xm[t*step + k] * wm[wbase + c*klen + k];
        end
    endfunction

    function integer q_of; input integer t, c, step, klen;
        integer v; begin
            v = rsr(acc_of(t, c, step, klen, 0), sm[c]);
            q_of = (v < 0) ? 0 : (v > 127) ? 127 : v;
        end
    endfunction

    task fill_random; input integer nx, nw, nc, wbase;
        integer i; begin
            for (i = 0; i < nx; i = i + 1) xm[i] = $random(seed) % 31;
            for (i = 0; i < nw; i = i + 1) wm[wbase + i] = $random(seed) % 31;
            for (i = 0; i < nc; i = i + 1) begin
                bm[i] = $random(seed) % 400;
                sm[i] = (i == 0) ? 0 : 3 + (i % 7);     // co kenh shift 0 (bao hoa) .. 9
            end
        end
    endtask

    // ---------------- nap tensor qua UART ----------------
    task write_tensor; input [7:0] cmd; input integer base, n; input integer src_x;
        integer off, len, i; begin
            off = 0;
            while (off < n) begin
                len = (n - off > 64) ? 64 : n - off;
                req[0] = (base + off) & 255; req[1] = (base + off) >> 8;
                for (i = 0; i < len; i = i + 1) req[2+i] = src_x ? xm[off+i] : wm[base+off+i];
                exchange(cmd, len + 2, 8'h80);
                off = off + len;
            end
        end
    endtask

    task write_bias_shift; input integer bbase, nc;
        integer i; begin
            req[0] = bbase & 255; req[1] = bbase >> 8;
            for (i = 0; i < nc; i = i + 1) begin
                req[2+4*i] = bm[i][7:0];   req[3+4*i] = bm[i][15:8];
                req[4+4*i] = bm[i][23:16]; req[5+4*i] = bm[i][31:24];
            end
            exchange(8'h0a, 2 + 4*nc, 8'h80);
            req[0] = 0; req[1] = 0;                       // shift theo kenh cua layer (0..cout-1)
            for (i = 0; i < nc; i = i + 1) req[2+i] = sm[i];
            exchange(8'h0b, 2 + nc, 8'h80);
        end
    endtask

    task configure; input integer out_len, cout, klen, step, pool, pad, flags, wbase, bbase, nbytes;
        begin
            req[0] = out_len; req[1] = out_len >> 8; req[2] = cout; req[3] = cout >> 8;
            req[4] = klen; req[5] = klen >> 8; req[6] = step; req[7] = step >> 8;
            req[8] = pool; req[9] = 0; req[10] = pad; req[11] = flags;
            req[12] = wbase; req[13] = wbase >> 8; req[14] = bbase; req[15] = bbase >> 8;
            exchange(8'h0d, nbytes, 8'h80);
        end
    endtask

    task run_layer; integer cyc;
        begin
            req[0] = 3; exchange(8'h0c, 1, 8'h80);        // swap x + w: tensor vua nap thanh bank doc
            exchange(8'h0e, 0, 8'h82);
            cyc = {rsp[4], rsp[3], rsp[2], rsp[1]};
            if (rsp_len !== 5 || rsp[0] !== 0) $fatal(1, "RUN status=%02h len=%0d", rsp[0], rsp_len);
            $display("[INFO] RUN xong sau %0d chu ky", cyc);
        end
    endtask

    task read_fmap; input integer n;
        integer off, len, i; begin
            off = 0;
            while (off < n) begin
                len = (n - off > 100) ? 100 : n - off;
                req[0] = off & 255; req[1] = off >> 8; req[2] = len;
                exchange(8'h10, 3, 8'h82);
                if (rsp_len !== len) $fatal(1, "READ_FMAP len=%0d expected %0d", rsp_len, len);
                for (i = 0; i < len; i = i + 1) fm[off+i] = rsp[i];
                off = off + len;
            end
        end
    endtask

    task check_byte; input integer addr, want; input [8*8-1:0] tag;
        begin
            if ($signed(fm[addr]) !== want) begin
                errors = errors + 1;
                if (errors < 20) $display("[FAIL] %0s fmap[%0d] got=%0d want=%0d", tag, addr, $signed(fm[addr]), want);
            end
        end
    endtask

    // ---------------- cac ca kiem ----------------
    localparam CIN = 2, KW = 3, KL = CIN*KW, STEP = CIN, T = 10, CO = 9;
    localparam NX = (T - 1)*STEP + KL;

    integer t, c, v0, v1, e0, n0, n127;
    integer best, bestv, raw;
    localparam NC = 5, KLC = 12, WB = 200, BB = 20;
    initial begin
        repeat (6) @(negedge clk); reset = 1'b0; repeat (6) @(negedge clk);

        // Ca A: conv nhieu tile, khong pool, khong pad
        fill_random(NX, CO*KL, CO, 0);
        write_tensor(8'h08, 0, NX, 1);
        write_tensor(8'h09, 0, CO*KL, 0);
        write_bias_shift(0, CO);
        configure(T, CO, KL, STEP, 0, 0, 0, 0, 0, 11);
        run_layer;
        read_fmap(T*CO);
        e0 = errors; n0 = 0; n127 = 0;
        for (t = 0; t < T; t = t + 1)
            for (c = 0; c < CO; c = c + 1) begin
                v0 = q_of(t, c, STEP, KL);
                if (v0 == 0) n0 = n0 + 1;
                if (v0 == 127) n127 = n127 + 1;
                check_byte(t*CO + c, v0, "A");
            end
        if (n0 + n127 == T*CO) $fatal(1, "du lieu ca A tam thuong: chi co 0 / 127");
        if (errors == e0) $display("[PASS] ca A: conv %0dx%0d, %0d byte khop tham chieu (%0d byte = 0, %0d = 127, con lai giua)",
                                   ARRAY_ROWS, ARRAY_COLS, T*CO, n0, n127);

        // Ca B: MaxPool2 + pad_next = 1 (output T/2 + 2 hang, hang dau va cuoi = 0)
        fill_random(NX, CO*KL, CO, 0);
        write_tensor(8'h08, 0, NX, 1);
        write_tensor(8'h09, 0, CO*KL, 0);
        write_bias_shift(0, CO);
        configure(T, CO, KL, STEP, 1, 1, 0, 0, 0, 11);
        run_layer;
        read_fmap((T/2 + 2)*CO);
        e0 = errors;
        for (c = 0; c < CO; c = c + 1) begin
            check_byte(c, 0, "B pad");
            check_byte((T/2 + 1)*CO + c, 0, "B pad");
        end
        for (t = 0; t < T/2; t = t + 1)
            for (c = 0; c < CO; c = c + 1) begin
                v0 = q_of(2*t, c, STEP, KL); v1 = q_of(2*t + 1, c, STEP, KL);
                check_byte((t + 1)*CO + c, (v0 > v1) ? v0 : v1, "B");
            end
        if (errors == e0) $display("[PASS] ca B: conv + MaxPool2 + pad_next=1 khop tham chieu");

        // Ca C: FC out_int32 + argmax, trong so o w_base = WB, bias o b_base = BB
        fill_random(KLC, NC*KLC, NC, WB);
        write_tensor(8'h08, 0, KLC, 1);
        write_tensor(8'h09, WB, NC*KLC, 0);
        write_bias_shift(BB, NC);
        configure(1, NC, KLC, KLC, 0, 0, 3, WB, BB, 16);
        run_layer;
        read_fmap(4*NC + 1);
        e0 = errors; best = 0; bestv = 0;
        for (c = 0; c < NC; c = c + 1) begin
            raw = acc_of(0, c, KLC, KLC, WB);
            if ($signed({fm[4*c+3], fm[4*c+2], fm[4*c+1], fm[4*c]}) !== raw) begin
                errors = errors + 1;
                $display("[FAIL] C int32[%0d] got=%0d want=%0d", c,
                         $signed({fm[4*c+3], fm[4*c+2], fm[4*c+1], fm[4*c]}), raw);
            end
            if (c == 0 || raw > bestv) begin best = c; bestv = raw; end
        end
        if (fm[4*NC] !== best) begin
            errors = errors + 1; $display("[FAIL] C argmax got=%0d want=%0d", fm[4*NC], best);
        end
        if (errors == e0) $display("[PASS] ca C: FC int32 + argmax (w_base/b_base) khop tham chieu");

        if (errors == 0) $display("[PASS] tb_ecg_accel_top %0dx%0d: UART -> layer -> READ_FMAP", ARRAY_ROWS, ARRAY_COLS);
        else $display("[FAIL] tb_ecg_accel_top: %0d loi", errors);
        $finish;
    end

    initial begin #400000000; $fatal(1, "TIMEOUT tb_ecg_accel_top"); end
endmodule
