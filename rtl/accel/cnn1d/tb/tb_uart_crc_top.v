`timescale 1ns/1ps
// Kiem duong truyen + bo giai lenh LAYER qua top that (ecg_accel_top), tap trung vao loi:
//   khung sai CRC / qua dai / cut ngang (timeout) / rac truoc SOF, lenh la, tham so sai,
//   sai trang thai, va dam bao loi KHONG gay ghi bo nho hay chay layer.
// Ket thuc bang mot job nho nap 2 manh (K = 16) de chung minh duong du lieu van dung sau loi.
// Ma NACK (layer_cmd_controller.v): 1 khung/CRC, 2 tham so sai, 3 sai trang thai, 4 lenh la.
module tb_uart_crc_top;
    localparam DIV = 16;
    localparam MAXP = 64;
    localparam ROWS = 3, COLS = 3, IFD = 64, WGD = 64, FEED = 16, COUTM = 4;

    reg clk = 1'b0, reset = 1'b1, uart_rx = 1'b1;
    wire uart_tx;
    always #5 clk = ~clk;

    ecg_accel_top #(
        .CLK_FREQ(1600000), .BAUD_RATE(100000), .MAX_PAYLOAD(MAXP), .RX_TIMEOUT_CLKS(800),
        .ARRAY_ROWS(ROWS), .ARRAY_COLS(COLS), .IFMAP_MEM_DEPTH(IFD), .WGT_MEM_DEPTH(WGD),
        .FEEDER_DEPTH(FEED), .COUT_MAX(COUTM)
    ) dut (.clk(clk), .reset(reset), .uart_rx(uart_rx), .uart_tx(uart_tx));

    // Dem tac dong phu: moi lan ghi bo nho va moi lan khoi dong layer
    integer writes = 0, starts = 0;
    always @(posedge clk) begin
        if (dut.u_core.x_wr_en || dut.u_core.w_wr_en || dut.u_core.bias_wr_en || dut.u_core.shift_wr_en)
            writes = writes + 1;
        if (dut.u_core.layer_start) starts = starts + 1;
    end

    reg [7:0] req [0:255];
    reg [7:0] rsp [0:255];
    reg [7:0] seqno = 8'hfd, rsp_cmd, rsp_seq;   // bat dau gan 255 de kiem seq quay vong
    reg [15:0] rsp_len;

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

    // corrupt = 1: dao 1 bit CRC; hdr_only = 1: chi gui SOF..LEN (dung cho kiem do dai)
    task send_frame; input [7:0] cmd; input integer n; input corrupt, hdr_only;
        integer i; reg [15:0] c;
        begin
            c = crc_step(16'hffff, cmd); c = crc_step(c, seqno);
            c = crc_step(c, n[7:0]); c = crc_step(c, n[15:8]);
            for (i = 0; i < n; i = i + 1) c = crc_step(c, req[i]);
            send_byte(8'ha5); send_byte(8'h5a); send_byte(cmd); send_byte(seqno);
            send_byte(n[7:0]); send_byte(n[15:8]);
            if (!hdr_only) begin
                for (i = 0; i < n; i = i + 1) send_byte(req[i]);
                send_byte(c[7:0] ^ {7'd0, corrupt}); send_byte(c[15:8]);
            end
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

    task xchg; input [7:0] cmd; input integer n; input corrupt, hdr_only; input [7:0] want;
        begin
            fork send_frame(cmd, n, corrupt, hdr_only); get_frame; join
            if (rsp_cmd !== want || rsp_seq !== seqno)
                $fatal(1, "CMD %02h: response %02h seq %02h, expected %02h seq %02h",
                       cmd, rsp_cmd, rsp_seq, want, seqno);
            repeat (DIV*2) @(negedge clk);
            seqno = seqno + 1'b1;
        end
    endtask

    task ok;   input [7:0] cmd; input integer n; begin xchg(cmd, n, 0, 0, 8'h80); end endtask
    task res;  input [7:0] cmd; input integer n; begin xchg(cmd, n, 0, 0, 8'h82); end endtask
    task nack; input [7:0] cmd; input integer n; input [7:0] code; input [8*32-1:0] what;
        begin
            xchg(cmd, n, 0, 0, 8'h81);
            if (rsp_len !== 2 || rsp[0] !== cmd || rsp[1] !== code)
                $fatal(1, "%0s: NACK [%02h,%02h] len %0d, expected [%02h,%02h]", what, rsp[0], rsp[1], rsp_len, cmd, code);
            $display("[PASS] %0s -> NACK %0d", what, code);
        end
    endtask

    task cfg11; input integer out_len, cout, klen, step, pool;
        begin
            req[0] = out_len; req[1] = 0; req[2] = cout; req[3] = 0; req[4] = klen; req[5] = 0;
            req[6] = step; req[7] = 0; req[8] = pool; req[9] = 0; req[10] = 0;
        end
    endtask

    // Tham chieu cho job cuoi: rsr half-up + ReLU + kep 127
    function integer post; input integer acc, s;
        integer v; begin
            v = (s <= 0) ? acc : ((acc + (1 << (s - 1))) >>> s);
            post = (v < 0) ? 0 : (v > 127) ? 127 : v;
        end
    endfunction

    integer i, j, w0, s0, dot, want;
    initial begin
        repeat (6) @(negedge clk); reset = 1'b0; repeat (6) @(negedge clk);

        // 1. RUN truoc khi CONFIG: sai trang thai, layer khong duoc chay
        nack(8'h0e, 0, 3, "RUN chua cau hinh");
        if (starts != 0) $fatal(1, "RUN chua cau hinh van khoi dong layer");

        // 2. Sai CRC: NACK 1, tra dung cmd + seq, khong ghi bo nho
        req[0] = 0; req[1] = 0; req[2] = 8'h63;
        xchg(8'h08, 3, 1, 0, 8'h81);
        if (rsp[0] !== 8'h08 || rsp[1] !== 1) $fatal(1, "sai CRC: NACK [%02h,%02h]", rsp[0], rsp[1]);
        if (writes != 0) $fatal(1, "khung sai CRC gay ghi bo nho");
        $display("[PASS] sai CRC -> NACK 1, khong ghi");

        // 3. Do dai > MAX_PAYLOAD: NACK 1 ngay sau byte LEN1
        xchg(8'h08, MAXP + 1, 0, 1, 8'h81);
        if (rsp[1] !== 1) $fatal(1, "qua dai: NACK code %0d", rsp[1]);
        $display("[PASS] khung qua dai -> NACK 1");

        // 4. Khung cut ngang: im lang qua RX_TIMEOUT, bo nhan quay ve tim SOF, khong phan hoi
        send_byte(8'ha5); send_byte(8'h5a); send_byte(8'h08); send_byte(seqno);
        repeat (2000) @(negedge clk);
        if (writes != 0) $fatal(1, "khung cut ngang gay ghi");

        // 5. Rac truoc SOF (co ca a5 le) roi INFO: van giai ma dung, kiem noi dung INFO
        send_byte(8'h11); send_byte(8'ha5); send_byte(8'h00); send_byte(8'h5a);
        res(8'h15, 0);
        if (rsp_len !== 22 || rsp[0] !== 2 || rsp[1] !== ROWS || rsp[2] !== COLS || rsp[3] !== 8'h7f)
            $fatal(1, "INFO dau sai: len %0d [%0d %0d %0d %02h]", rsp_len, rsp[0], rsp[1], rsp[2], rsp[3]);
        if ({rsp[7], rsp[6], rsp[5], rsp[4]} !== 1600000 || {rsp[11], rsp[10], rsp[9], rsp[8]} !== 100000 ||
            {rsp[13], rsp[12]} !== IFD || {rsp[15], rsp[14]} !== WGD || {rsp[17], rsp[16]} !== FEED ||
            {rsp[19], rsp[18]} !== COUTM || {rsp[21], rsp[20]} !== MAXP)
            $fatal(1, "INFO tham so khong khop top");
        $display("[PASS] cut ngang + rac truoc SOF -> bo nhan tu hoi phuc; INFO dung");

        // 6. Lenh la va tham so sai: khong tac dong phu
        nack(8'h7f, 0, 4, "lenh la 0x7f");
        req[0] = IFD; req[1] = 0; req[2] = 8'h2a;
        nack(8'h08, 3, 2, "WRITE_X vuot IFMAP");
        req[0] = WGD - 1; req[1] = 0; req[2] = 1; req[3] = 2;
        nack(8'h09, 4, 2, "WRITE_W vuot WGT");
        req[0] = 2*COUTM; req[1] = 0; req[2] = 1;
        nack(8'h0b, 3, 2, "WRITE_SHIFT vuot");
        req[0] = 0; req[1] = 0; req[2] = 1; req[3] = 2; req[4] = 3;
        nack(8'h0a, 5, 2, "WRITE_BIAS le byte");
        req[0] = 4;
        nack(8'h0c, 1, 2, "SWAP co la");
        if (writes != 0) $fatal(1, "lenh bi NACK van ghi bo nho (%0d)", writes);

        cfg11(4, COUTM + 1, 3, 1, 0);  nack(8'h0d, 11, 2, "CONFIG cout > COUT_MAX");
        cfg11(3, 1, 3, 1, 1);          nack(8'h0d, 11, 2, "CONFIG pool out_len le");
        cfg11(4, 1, FEED + 1, 1, 0);   nack(8'h0d, 11, 2, "CONFIG k_len > FEEDER");
        cfg11(1, 2, 3, 3, 0); req[11] = 2;
        nack(8'h0d, 12, 2, "CONFIG argmax thieu int32");
        cfg11(1, 2, 3, 3, 0); req[11] = 0; req[12] = WGD - 4; req[13] = 0; req[14] = 0; req[15] = 0;
        nack(8'h0d, 16, 2, "CONFIG w_base+cout*k > WGT");
        for (i = 11; i < 20; i = i + 1) req[i] = 0;
        cfg11(1, 1, 8, 2, 0); req[18] = 2;
        nack(8'h0d, 20, 2, "CONFIG row_skip ma row_len = 0");
        cfg11(1, 1, FEED, 1, 0); req[16] = 1; req[18] = 1;   // moi hang 1 byte chiem 1 tu FIFO, FIFO co FEED/4 tu
        nack(8'h0d, 20, 2, "CONFIG cua so khong vua FIFO");
        cfg11(1, 1, 12, 3, 0); req[16] = 3; req[18] = 3;     // 4 hang 3 byte, co hang bat dau giua tu nen chiem 2 tu
        nack(8'h0d, 20, 2, "CONFIG hang lech tu, khong vua FIFO");
        nack(8'h0e, 0, 3, "RUN sau CONFIG loi");
        // READ_FMAP sai tham so: RTL tra ma 3 (chu thich dau file ghi 2, xem log)
        req[0] = 0; req[1] = 0; req[2] = 0;
        nack(8'h10, 3, 3, "READ_FMAP len 0");
        if (starts != 0) $fatal(1, "layer bi khoi dong boi lenh loi");

        // 7. Job dung sau chuoi loi: 1 output, 1 kenh, K = 16, nap moi tensor 2 manh
        dot = 0;
        for (i = 0; i < 16; i = i + 1) dot = dot + (i - 8) * ((i % 3) - 1);
        w0 = 100; s0 = 1;
        for (j = 0; j < 2; j = j + 1) begin
            req[0] = j*8; req[1] = 0;
            for (i = 0; i < 8; i = i + 1) req[2+i] = j*8 + i - 8;
            ok(8'h08, 10);
            req[0] = j*8; req[1] = 0;
            for (i = 0; i < 8; i = i + 1) req[2+i] = ((j*8 + i) % 3) - 1;
            ok(8'h09, 10);
        end
        req[0] = 0; req[1] = 0; req[2] = w0; req[3] = 0; req[4] = 0; req[5] = 0;
        ok(8'h0a, 6);
        req[0] = 0; req[1] = 0; req[2] = s0;
        ok(8'h0b, 3);
        // Cua so vua khit FIFO 4 tu: 4 hang 4 byte thang tu; 4 hang 2 byte chi lech 0 hoac 2 byte nen moi hang 1 tu
        for (i = 11; i < 20; i = i + 1) req[i] = 0;
        cfg11(1, 1, 16, 4, 0); req[16] = 4; req[18] = 4;
        ok(8'h0d, 20);
        cfg11(1, 1, 8, 2, 0); req[16] = 2; req[18] = 2;
        ok(8'h0d, 20);
        cfg11(1, 1, 16, 16, 0);
        ok(8'h0d, 11);
        req[0] = 3;
        ok(8'h0c, 1);
        res(8'h0e, 0);
        if (rsp_len !== 5 || rsp[0] !== 0) $fatal(1, "RUN status %02h", rsp[0]);
        if (starts != 1) $fatal(1, "so lan khoi dong layer = %0d", starts);
        req[0] = 0; req[1] = 0; req[2] = 1;
        res(8'h10, 3);
        want = post(dot + w0, s0);
        if ($signed(rsp[0]) !== want) $fatal(1, "job K=16: got %0d want %0d", $signed(rsp[0]), want);
        $display("[PASS] job K=16 nap 2 manh sau chuoi loi: %0d (dot %0d + bias %0d, shift %0d)", want, dot, w0, s0);

        $display("[PASS] tb_uart_crc_top: duong truyen + giai lenh layer ben voi loi");
        $finish;
    end

    initial begin #100000000; $fatal(1, "TIMEOUT tb_uart_crc_top"); end
endmodule
