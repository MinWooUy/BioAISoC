`timescale 1ns/1ps

// Testbench cua cnn1d_wrapper: moi truy cap deu di qua bus AHB-Lite.
//   sim/run_tb.sh --iverilog tb_cnn1d_wrapper               # nhom G1..G5, lop nho, khoang 1 phut
//   MODEL=ppg sim/run_tb.sh tb_cnn1d_wrapper                # tron mot mang, so golden sau moi lop (cham)
// Lop nho duoc so voi mo hinh tham chieu viet ngay trong file (task ref_model).
module tb_cnn1d_wrapper;
    parameter ARRAY_ROWS = 4;
    parameter ARRAY_COLS = 4;

    localparam COUT_MAX = 64;

    // Regions
    localparam [17:0] BIAS     = 18'h0_1000;
    localparam [17:0] SHIFT    = 18'h0_2000;
    localparam [17:0] PRESHIFT = 18'h0_2800;
    localparam [17:0] GAP      = 18'h0_3000;
    localparam [17:0] FMAP     = 18'h1_0000;
    localparam [17:0] WEIGHT   = 18'h2_0000;

    // CSR
    localparam [17:0] HW_ID        = 18'h00;
    localparam [17:0] HW_MEM       = 18'h04;
    localparam [17:0] HW_LIMIT     = 18'h08;
    localparam [17:0] HW_BIAS      = 18'h0C;
    localparam [17:0] CTRL         = 18'h10;
    localparam [17:0] STATUS       = 18'h14;
    localparam [17:0] IRQ_STATUS   = 18'h18;
    localparam [17:0] IRQ_EN       = 18'h1C;
    localparam [17:0] CYCLES       = 18'h20;
    localparam [17:0] CFG_SHAPE    = 18'h40;
    localparam [17:0] CFG_WINDOW   = 18'h44;
    localparam [17:0] CFG_MODE     = 18'h48;
    localparam [17:0] CFG_BASE     = 18'h4C;
    localparam [17:0] CFG_DILATION = 18'h50;

    localparam [31:0] START = 32'h1, FMAP_SWAP = 32'h2, WEIGHT_SWAP = 32'h4, CG_BYPASS = 32'h8;
    localparam [31:0] DONE = 32'h1, CFG_ERR = 32'h4, ACCESS_ERR = 32'h8;

    localparam [2:0] SZ8 = 3'd0, SZ16 = 3'd1, SZ32 = 3'd2;

    // =====================================================
    // DUT
    // =====================================================
    reg         HCLK, HRESETn;
    reg         HSEL;
    reg  [17:0] HADDR;
    reg  [1:0]  HTRANS;
    reg         HWRITE;
    reg  [2:0]  HSIZE;
    reg  [31:0] HWDATA;
    wire [31:0] HRDATA;
    wire        HREADYOUT, HRESP, o_irq;

    cnn1d_wrapper #(
        .ARRAY_ROWS(ARRAY_ROWS), .ARRAY_COLS(ARRAY_COLS)
    ) dut (
        .HCLK(HCLK), .HRESETn(HRESETn),
        .HSEL(HSEL), .HADDR(HADDR), .HTRANS(HTRANS), .HWRITE(HWRITE), .HSIZE(HSIZE),
        .HREADY(HREADYOUT), .HWDATA(HWDATA),   // mot slave duy nhat tren bus
        .HRDATA(HRDATA), .HREADYOUT(HREADYOUT), .HRESP(HRESP),
        .o_irq(o_irq)
    );

    initial HCLK = 1'b0;
    always #10 HCLK = ~HCLK;

    integer core_edges = 0;
    always @(posedge dut.core_clk) core_edges = core_edges + 1;

    // =====================================================
    // Check
    // =====================================================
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
                if (fail_cnt <= 40)
                    $display("[FAIL] %0s: got=0x%08h, exp=0x%08h (t=%0t)", name, got, exp, $time);
            end
        end
    endtask

    integer hresp_bad = 0;
    always @(posedge HCLK) if (HRESETn && HRESP !== 1'b0) hresp_bad = hresp_bad + 1;

    task finish_tb;
        begin
            check32(hresp_bad, 0, "hresp_always_okay");
            $display("=============================================");
            $display("tb_cnn1d_wrapper %0dx%0d: PASS=%0d, FAIL=%0d", ARRAY_ROWS, ARRAY_COLS, pass_cnt, fail_cnt);
            if (fail_cnt == 0) $display("RESULT: ALL TESTS PASSED");
            else               $display("RESULT: FAILED");
            $display("=============================================");
            $finish;
        end
    endtask

    // =====================================================
    // AHB-Lite BFM
    // =====================================================
    // ahb_tx: dat pha dia chi, cho HREADYOUT, roi tra ve khi pha du lieu bat dau. Goi lien tiep thi
    // cac lenh chong pha (khong co IDLE). Du lieu doc cua lenh TRUOC duoc lay va so trong lenh sau.
    reg        dp_check;          // lenh dang o pha du lieu can so HRDATA
    reg [31:0] dp_exp, dp_mask;
    reg [8*48-1:0] dp_name;
    reg [31:0] rdata;
    integer    wait_cnt;

    task wait_ready;
        reg ready;
        begin
            ready = 1'b0; wait_cnt = 0;
            while (!ready) begin
                @(negedge HCLK);
                ready = HREADYOUT;
                wait_cnt = wait_cnt + 1;
                if (wait_cnt > 100) begin
                    check32(0, 1, "bus_timeout");
                    finish_tb;
                end
            end
            rdata = HRDATA;
            if (dp_check) check32(HRDATA & dp_mask, dp_exp & dp_mask, dp_name);
            @(posedge HCLK); #1;
            dp_check = 1'b0;
        end
    endtask

    task ahb_tx;
        input [17:0] addr;
        input        wr;
        input [2:0]  size;
        input [31:0] data;
        begin
            HSEL = 1'b1; HTRANS = 2'b10; HADDR = addr; HWRITE = wr; HSIZE = size;
            wait_ready;
            HSEL = 1'b0; HTRANS = 2'b00;
            HWDATA = data;
        end
    endtask

    task ahb_write;               // lenh sau noi tiep ngay, khong cho ghi xong
        input [17:0] addr;
        input [31:0] data;
        input [2:0]  size;
        ahb_tx(addr, 1'b1, size, data);
    endtask

    task ahb_read;                // cho doc xong, ket qua o rdata
        input [17:0] addr;
        input [2:0]  size;
        begin
            ahb_tx(addr, 1'b0, size, 32'd0);
            wait_ready;
        end
    endtask

    task ahb_read_check;          // doc noi tiep: so o pha du lieu, theo dung lan byte
        input [17:0] addr;
        input [2:0]  size;
        input [31:0] exp;         // tu 32 bit chua dia chi do
        input [8*48-1:0] name;
        begin
            ahb_tx(addr, 1'b0, size, 32'd0);
            dp_mask  = (size == SZ32) ? 32'hFFFF_FFFF : (size == SZ16) ? (32'hFFFF << (8*addr[1:0])) : (32'hFF << (8*addr[1:0]));
            dp_exp   = exp;
            dp_name  = name;
            dp_check = 1'b1;
        end
    endtask

    task csr_wr; input [17:0] addr; input [31:0] data; ahb_write(addr, data, SZ32); endtask

    task csr_check;
        input [17:0] addr;
        input [31:0] exp;
        input [8*48-1:0] name;
        begin ahb_read_check(addr, SZ32, exp, name); wait_ready; end
    endtask

    task idle; input integer n; repeat (n) wait_ready; endtask

    // =====================================================
    // Mot lop nho: cau hinh, du lieu va mo hinh tham chieu
    // =====================================================
    integer out_len, cout, k_len, step, pad_next, row_len, row_skip, w_base, b_base;
    reg       pool, gap, no_relu;
    reg [3:0] flags;              // {gap_in, row_combine, argmax, out_int32}

    reg signed [7:0]  x   [0:4095];
    reg signed [7:0]  w   [0:16383];
    reg signed [31:0] bia [0:255];
    reg [7:0]         sh  [0:COUT_MAX+3];
    reg [7:0]         psh [0:COUT_MAX+3];
    reg [7:0]         exp_out [0:4095];
    integer n_ref, seed, i, j, t, c, k;

    function signed [63:0] rsr;   // dich phai co lam tron
        input signed [63:0] v;
        input integer s;
        rsr = (s > 0) ? ((v + (64'sd1 <<< (s - 1))) >>> s) : v;
    endfunction

    function signed [63:0] dot;   // tich vo huong cua so t voi trong so kenh c, ke ca dilation
        input integer t, c;
        integer k;
        begin
            dot = 0;
            for (k = 0; k < k_len; k = k + 1)
                dot = dot + x[t*step + k + (k/row_len)*row_skip] * w[c*k_len + k];
        end
    endfunction

    function [7:0] quant;
        input signed [63:0] v;
        input relu;
        quant = (v > 127) ? 8'd127 : (relu && v < 0) ? 8'd0 : (v < -127) ? -8'sd127 : v[7:0];
    endfunction

    reg signed [63:0] acc, best;
    reg [7:0] q0, q1;
    task ref_model;
        begin
            for (i = 0; i < 4096; i = i + 1) exp_out[i] = 8'd0;
            best = 0;
            for (c = 0; c < cout; c = c + 1) begin
                if (flags[0]) begin                 // FC cuoi: int32 tho + argmax
                    acc = dot(0, c) + bia[c];
                    for (j = 0; j < 4; j = j + 1) exp_out[4*c + j] = acc[8*j +: 8];
                    if (c == 0 || acc > best) begin best = acc; exp_out[4*cout] = c; end
                end else if (flags[2]) begin        // FC1: ghep 3 hang, dung PRESHIFT
                    acc = rsr((dot(1, c) <<< 7) + dot(0, c), psh[c]) + dot(2, c) + bia[c];
                    exp_out[c] = quant(rsr(acc, sh[c]), 1'b1);
                end else if (gap) begin             // tong u16 theo kenh
                    acc = 0;
                    for (t = 0; t < out_len; t = t + 1) acc = acc + quant(rsr(dot(t, c) + bia[c], sh[c]), 1'b1);
                    exp_out[2*c] = acc[7:0]; exp_out[2*c + 1] = acc[15:8];
                end else begin                      // conv, co the kem MaxPool2 va dem
                    for (t = 0; t < out_len; t = t + (pool ? 2 : 1)) begin
                        q0 = quant(rsr(dot(t, c) + bia[c], sh[c]), !no_relu);
                        if (pool) begin
                            q1 = quant(rsr(dot(t + 1, c) + bia[c], sh[c]), !no_relu);
                            if ($signed(q1) > $signed(q0)) q0 = q1;
                        end
                        exp_out[((pool ? t/2 : t) + pad_next)*cout + c] = q0;
                    end
                end
            end
            n_ref = flags[0] ? 4*cout + 1 : flags[2] ? cout : gap ? 2*cout
                  : ((pool ? out_len/2 : out_len) + 2*pad_next)*cout;
        end
    endtask

    task set_layer;               // conv thuong; nhom goi sua them co truoc khi nap
        input integer i_out_len, i_cout, i_k_len, i_step;
        begin
            out_len = i_out_len; cout = i_cout; k_len = i_k_len; step = i_step;
            pool = 0; gap = 0; no_relu = 0; flags = 0; pad_next = 0;
            row_len = i_step; row_skip = 0; w_base = 8; b_base = 5;
        end
    endtask

    task random_weights;
        for (i = 0; i < cout*k_len + 4; i = i + 1) w[i] = $random(seed);
    endtask

    task random_layer;            // gia tri dau vao, trong so, bias, shift
        begin
            for (i = 0; i < 4096; i = i + 1) x[i] = $random(seed);
            random_weights;
            for (i = 0; i < cout + 4; i = i + 1) begin
                bia[i] = $signed($random(seed)) >>> 19;
                sh[i]  = 6 + i % 4;
                psh[i] = 3 + i % 5;
            end
        end
    endtask

    task load_weights;            // vao bank GHI, chua doi bank
        for (i = 0; i < cout*k_len; i = i + 4)
            ahb_write(WEIGHT + w_base + i, {w[i+3], w[i+2], w[i+1], w[i]}, SZ32);
    endtask

    task load_fmap;
        integer n;
        begin
            n = (out_len - 1)*step + k_len + ((k_len - 1)/row_len)*row_skip;
            for (i = 0; i < n; i = i + 4) ahb_write(FMAP + i, {x[i+3], x[i+2], x[i+1], x[i]}, SZ32);
        end
    endtask

    task load_quant;              // BIAS 32 bit; SHIFT 8 bit; PRESHIFT 16 bit (de thu du cac co)
        begin
            for (i = 0; i < cout; i = i + 1) ahb_write(BIAS + 4*(b_base + i), bia[i], SZ32);
            for (i = 0; i < cout; i = i + 1) ahb_write(SHIFT + i, {4{sh[i]}}, SZ8);
            for (i = 0; i < cout; i = i + 2) ahb_write(PRESHIFT + i, {2{psh[i+1], psh[i]}}, SZ16);
        end
    endtask

    task load_cfg;
        begin
            csr_wr(CFG_SHAPE,    {cout[15:0], out_len[15:0]});
            csr_wr(CFG_WINDOW,   {step[15:0], k_len[15:0]});
            csr_wr(CFG_MODE,     {3'd0, no_relu, flags, pad_next[7:0], 7'd0, gap, 7'd0, pool});
            csr_wr(CFG_BASE,     {b_base[15:0], w_base[15:0]});
            csr_wr(CFG_DILATION, {row_skip[15:0], row_len[15:0]});
        end
    endtask

    integer done_limit = 5000;    // so chu ky cho toi da mot lop
    task wait_done;               // cho ngat, IRQ_STATUS chi duoc co DONE, roi xoa
        input [8*48-1:0] name;
        integer n;
        begin
            n = 0;
            while (!o_irq && n < done_limit) begin @(posedge HCLK); #1; n = n + 1; end
            if (!o_irq) begin check32(0, 1, {name, "_timeout"}); finish_tb; end
            csr_check(IRQ_STATUS, DONE, {name, "_done"});
            csr_wr(IRQ_STATUS, 32'hF);
            idle(2);
            check32({31'd0, o_irq}, 32'd0, {name, "_irq_clr"});
        end
    endtask

    task check_output;            // dau ra (bank DOC cua FMAP, hoac GAP) so voi exp_out
        input [8*48-1:0] name;
        begin
            for (i = 0; i < n_ref; i = i + 1)
                if (gap) begin
                    if (i % 2 == 0) ahb_read_check(GAP + i, SZ16, {2{exp_out[i+1], exp_out[i]}}, name);
                end else
                    ahb_read_check(FMAP + i, SZ8, {4{exp_out[i]}}, name);
            for (i = 0; i + 3 < n_ref; i = i + 4)
                ahb_read_check((gap ? GAP : FMAP) + i, SZ32, {exp_out[i+3], exp_out[i+2], exp_out[i+1], exp_out[i]}, {name, "_w32"});
            wait_ready;
        end
    endtask

    task run_layer;               // nap du, chay, so ket qua
        input [8*48-1:0] name;
        begin
            random_layer;
            load_fmap;    csr_wr(CTRL, FMAP_SWAP);
            load_weights; csr_wr(CTRL, WEIGHT_SWAP);
            load_quant;
            load_cfg;     csr_wr(CTRL, START);
            idle(1);
            wait_done(name);
            ref_model;
            check_output(name);
        end
    endtask

    // =====================================================
    // Golden: tron mot mang, vector do gen_c_model.py sinh (xem tb_model_layers.v)
    // =====================================================
    localparam CFG_HEAD = 4, CFG_STRIDE = 12, MAX_LAYERS = 8;
    reg [31:0] g_cfg [0:CFG_HEAD + CFG_STRIDE*MAX_LAYERS - 1];
    reg [7:0]  g_w   [0:65535];
    reg [31:0] g_b   [0:1023];
    reg [7:0]  g_s   [0:1023];
    reg [7:0]  g_p   [0:1023];
    reg [7:0]  g_x   [0:65535];
    reg [7:0]  g_aux [0:1023];
    reg [7:0]  g_exp [0:262143];
    reg [8*256-1:0] dir;
    integer win, layer, base, n_w, n_exp, n_aux, w_off, b_off, e_off, run_layers, lcyc, total, want_cycles, bad;

    task run_golden;
        begin
            $readmemh({dir, "/cfg.hex"}, g_cfg);
            $readmemh({dir, "/w.hex"}, g_w);
            $readmemh({dir, "/b.hex"}, g_b);
            $readmemh({dir, "/s.hex"}, g_s);
            $readmemh({dir, "/p.hex"}, g_p);
            $readmemh({dir, "/x.hex"}, g_x);
            $readmemh({dir, "/aux_in.hex"}, g_aux);
            $readmemh({dir, "/exp.hex"}, g_exp);
            if (^g_cfg[0] === 1'bx) begin check32(0, 1, "golden_no_vector"); finish_tb; end
            if (!$value$plusargs("layers=%d", run_layers) || run_layers > g_cfg[0]) run_layers = g_cfg[0];
            n_aux = g_cfg[3];
            e_off = 0; done_limit = 400000;
            csr_wr(IRQ_EN, 32'hF);
            for (win = 0; win < g_cfg[1]; win = win + 1) begin
                w_off = 0; b_off = 0; total = 0;
                for (i = 0; i < g_cfg[2]; i = i + 1) ahb_write(FMAP + i, {4{g_x[win*g_cfg[2] + i]}}, SZ8);
                csr_wr(CTRL, FMAP_SWAP);
                for (layer = 0; layer < g_cfg[0]; layer = layer + 1) begin
                    base = CFG_HEAD + layer*CFG_STRIDE;
                    out_len = g_cfg[base];     cout = g_cfg[base+1]; k_len    = g_cfg[base+2];  step     = g_cfg[base+3];
                    pool    = g_cfg[base+4];   gap  = g_cfg[base+5]; pad_next = g_cfg[base+6];  flags    = g_cfg[base+7];
                    n_w     = g_cfg[base+8];   n_exp = g_cfg[base+9]; row_len = g_cfg[base+10]; row_skip = g_cfg[base+11];
                    no_relu = 0; w_base = 0; b_base = b_off;
                    if (layer < run_layers) begin
                        for (i = 0; i < n_w; i = i + 4)
                            ahb_write(WEIGHT + i, {g_w[w_off+i+3], g_w[w_off+i+2], g_w[w_off+i+1], g_w[w_off+i]}, SZ32);
                        csr_wr(CTRL, WEIGHT_SWAP);
                        for (i = 0; i < cout; i = i + 1) begin
                            ahb_write(BIAS + 4*(b_base + i), g_b[b_off + i], SZ32);
                            ahb_write(SHIFT + i,    {4{g_s[b_off + i]}}, SZ8);
                            ahb_write(PRESHIFT + i, {4{g_p[b_off + i]}}, SZ8);
                        end
                        if (flags[3])             // nhanh phu (vd RR) nam cuoi hang 2, sau phan GAP
                            for (i = 0; i < n_aux; i = i + 1)
                                ahb_write(FMAP + 3*k_len - n_aux + i, {4{g_aux[win*n_aux + i]}}, SZ8);
                        load_cfg;
                        csr_wr(CTRL, START);
                        idle(1);
                        wait_done("golden");
                        ahb_read(CYCLES, SZ32);
                        lcyc = rdata; total = total + lcyc;
                        bad = fail_cnt;
                        n_ref = n_exp;
                        for (i = 0; i < n_exp; i = i + 1) exp_out[i] = g_exp[e_off + i];
                        check_output("golden_out");
                        $display("mau %0d lop %0d: CYCLES %0d, %0d byte, %0s", win, layer, lcyc, n_exp,
                                 (fail_cnt == bad) ? "khop golden" : "SAI");
                        $fflush;
                    end
                    w_off = w_off + n_w; b_off = b_off + cout; e_off = e_off + n_exp;
                end
                $display("mau %0d: tong CYCLES %0d", win, total);
                if ($value$plusargs("cycles=%d", want_cycles)) check32(total, want_cycles, "golden_cycles");
            end
        end
    endtask

    // =====================================================
    // Kich ban
    // =====================================================
    reg [7:0]  shadow [0:255];
    reg [31:0] d;
    integer sz, edges, n;

    initial begin
        HRESETn = 1'b1; HSEL = 1'b0; HADDR = 0; HTRANS = 0; HWRITE = 0; HSIZE = SZ32; HWDATA = 0;
        dp_check = 1'b0; seed = 32'd2026;
        #3 HRESETn = 1'b0;
        repeat (3) @(posedge HCLK);
        #1 HRESETn = 1'b1;
        idle(2);

        if ($value$plusargs("dir=%s", dir)) begin
            run_golden;
            finish_tb;
        end

        // -------------------------------------------------
        // G1: nhan dang va ngat
        // -------------------------------------------------
        csr_check(HW_ID, {8'hFF, ARRAY_COLS[7:0], ARRAY_ROWS[7:0], 8'd2}, "G1_hw_id");
        csr_check(HW_MEM,     {16'd16384, 16'd4096}, "G1_hw_mem");
        csr_check(HW_LIMIT,   {16'd64, 16'd1024},    "G1_hw_limit");
        csr_check(HW_BIAS,    32'd256,               "G1_hw_bias");
        check32(dut.u_layer_top.ARRAY_ROWS, ARRAY_ROWS, "G1_core_rows");   // loi phai dung kich thuoc ma HW_ID bao
        check32(dut.u_layer_top.ARRAY_COLS, ARRAY_COLS, "G1_core_cols");
        csr_check(STATUS,     32'd0,                 "G1_status_rst");
        csr_check(IRQ_STATUS, 32'd0,                 "G1_irq_rst");
        ahb_write(GAP, 32'd0, SZ32); idle(2);                 // GAP chi doc -> ACCESS_ERR
        csr_check(IRQ_STATUS, ACCESS_ERR, "G1_access_err");
        check32({31'd0, o_irq}, 32'd0, "G1_irq_masked");
        csr_wr(IRQ_EN, 32'hF); idle(2);
        check32({31'd0, o_irq}, 32'd1, "G1_irq_on");
        csr_check(IRQ_EN, 32'hF, "G1_irq_en_rd");
        csr_wr(IRQ_STATUS, DONE); idle(2);                    // xoa nham bit: ngat phai con
        check32({31'd0, o_irq}, 32'd1, "G1_w1c_other_bit");
        csr_wr(IRQ_STATUS, ACCESS_ERR); idle(2);
        check32({31'd0, o_irq}, 32'd0, "G1_w1c");

        // -------------------------------------------------
        // G2: hon hop 8/16/32 bit, noi tiep khong IDLE, doi bank roi truy cap ngay
        // -------------------------------------------------
        for (i = 0; i < 256; i = i + 4) begin
            d = $random(seed);
            ahb_write(FMAP + i, d, SZ32);
            for (j = 0; j < 4; j = j + 1) shadow[i + j] = d[8*j +: 8];
        end
        for (n = 0; n < 300; n = n + 1) begin
            sz = $unsigned($random(seed)) % 3;
            i  = ($unsigned($random(seed)) % 256) & ~((1 << sz) - 1);
            d  = $random(seed);
            ahb_write(FMAP + i, d, sz);
            for (j = i; j < i + (1 << sz); j = j + 1) shadow[j] = d[8*(j%4) +: 8];
            if (n % 7 == 0) ahb_read_check(HW_BIAS, SZ32, 32'd256, "G2_csr_between");
        end
        csr_wr(CTRL, FMAP_SWAP);
        for (n = 0; n < 300; n = n + 1) begin                 // doc ngay sau khi doi bank
            sz = $unsigned($random(seed)) % 3;
            i  = (n == 0) ? 0 : ($unsigned($random(seed)) % 256) & ~((1 << sz) - 1);
            j  = i & ~3;
            ahb_read_check(FMAP + i, sz, {shadow[j+3], shadow[j+2], shadow[j+1], shadow[j]}, "G2_fmap_mixed");
        end
        idle(1);
        csr_check(STATUS, 32'h4, "G2_status_fmap_bank");      // moi doi bank FMAP mot lan
        // Doi bank roi GHI ngay: ca 4 byte vao bank GHI moi, bank DOC khong doi
        ahb_write(FMAP, 32'h1111_1111, SZ32); csr_wr(CTRL, FMAP_SWAP); idle(2);   // bank doc: 1111_1111
        ahb_write(FMAP, 32'h2222_2222, SZ32);
        csr_wr(CTRL, FMAP_SWAP);                                                  // bank doc: 2222_2222
        ahb_write(FMAP, 32'hAABB_CCDD, SZ32);
        ahb_read_check(FMAP, SZ32, 32'h2222_2222, "G2_swap_wr_rdbank");
        csr_wr(CTRL, FMAP_SWAP);
        ahb_read_check(FMAP, SZ32, 32'hAABB_CCDD, "G2_swap_wr_wrbank");
        idle(1);
        csr_check(IRQ_STATUS, 32'd0, "G2_no_err");

        // WEIGHT_SWAP roi ghi WEIGHT ngay: lop dang chay dung bo A, doi bank xong moi dung bo B
        set_layer(6, 5, 4, 2);
        random_layer;
        load_fmap;    csr_wr(CTRL, FMAP_SWAP);
        load_quant;   load_cfg;
        load_weights; ref_model;                              // bo A
        random_weights;
        csr_wr(CTRL, WEIGHT_SWAP);
        load_weights;                                         // bo B, cung dia chi, noi tiep ngay
        csr_wr(CTRL, START); idle(1);
        wait_done("G2_wgt_a"); check_output("G2_wgt_a");
        load_fmap;    csr_wr(CTRL, FMAP_SWAP);
        csr_wr(CTRL, WEIGHT_SWAP);
        csr_wr(CTRL, START); idle(1);
        wait_done("G2_wgt_b"); ref_model; check_output("G2_wgt_b");

        // -------------------------------------------------
        // G3: loi cau hinh va bao ve khi BUSY
        // -------------------------------------------------
        set_layer(0, 5, 4, 2);                                // out_len = 0
        load_cfg; csr_wr(CTRL, START); idle(2);
        csr_check(IRQ_STATUS, CFG_ERR, "G3_cfg_err");
        ahb_read(STATUS, SZ32);
        check32(rdata & 32'd1, 32'd0, "G3_cfg_err_not_busy");
        csr_wr(IRQ_STATUS, 32'hF);

        set_layer(60, 8, 4, 2);
        random_layer;
        load_fmap;    csr_wr(CTRL, FMAP_SWAP);
        load_weights; csr_wr(CTRL, WEIGHT_SWAP);
        load_quant;   load_cfg;
        csr_wr(IRQ_EN, DONE);
        csr_wr(CTRL, START);
        ahb_write(FMAP, 32'hDEAD_BEEF, SZ8);                  // ngay sau START; 1 byte de chi mat 1 chu ky
        idle(2); csr_check(IRQ_STATUS, ACCESS_ERR, "G3_busy_fmap_wr"); csr_wr(IRQ_STATUS, ACCESS_ERR);
        ahb_read_check(FMAP, SZ32, 32'd0, "G3_busy_fmap_rd0");
        idle(2); csr_check(IRQ_STATUS, ACCESS_ERR, "G3_busy_fmap_rd"); csr_wr(IRQ_STATUS, ACCESS_ERR);
        ahb_read_check(GAP, SZ32, 32'd0, "G3_busy_gap_rd0");
        idle(2); csr_check(IRQ_STATUS, ACCESS_ERR, "G3_busy_gap_rd"); csr_wr(IRQ_STATUS, ACCESS_ERR);
        csr_wr(CTRL, FMAP_SWAP | WEIGHT_SWAP);
        idle(2); csr_check(IRQ_STATUS, ACCESS_ERR, "G3_busy_ctrl"); csr_wr(IRQ_STATUS, ACCESS_ERR);
        ref_model;                                            // ket qua mong doi voi bo trong so cu
        random_weights; load_weights;                         // WEIGHT duoc phep ghi khi BUSY
        idle(2); csr_check(IRQ_STATUS, 32'd0, "G3_busy_wgt_ok");
        ahb_read(STATUS, SZ32);
        check32(rdata & 32'd1, 32'd1, "G3_still_busy");       // chung minh cac lenh tren deu roi vao luc BUSY
        wait_done("G3_layer"); check_output("G3_layer");
        load_fmap;    csr_wr(CTRL, FMAP_SWAP | WEIGHT_SWAP);
        csr_wr(CTRL, START); idle(1);
        wait_done("G3_next"); ref_model; check_output("G3_next");
        csr_wr(IRQ_EN, 32'hF);

        // -------------------------------------------------
        // G4: tung che do lop, so voi mo hinh tham chieu
        // -------------------------------------------------
        set_layer(9, 6, 6, 2);                                    run_layer("G4_conv");
        set_layer(9, 6, 6, 2); no_relu = 1;                       run_layer("G4_no_relu");
        set_layer(7, 5, 6, 2); row_skip = 2;                      run_layer("G4_dilation");
        set_layer(8, 5, 6, 2); pool = 1; pad_next = 2;            run_layer("G4_pool_pad");
        set_layer(9, 6, 6, 2); gap = 1;                           run_layer("G4_gap");
        if (ARRAY_ROWS >= 3) begin
            set_layer(3, 6, 8, 8); flags = 4'b0100;               run_layer("G4_fc_combine");
        end
        set_layer(1, 6, 8, 8); flags = 4'b0011;                   run_layer("G4_fc_int32");

        // -------------------------------------------------
        // G5: cat xung va reset bat dong bo
        // -------------------------------------------------
        idle(20); edges = core_edges; idle(50);
        check32(core_edges - edges, 32'd0, "G5_clk_stopped");
        csr_wr(CTRL, CG_BYPASS); idle(5); edges = core_edges; idle(50);
        check32(core_edges - edges, 32'd50, "G5_bypass_clk_runs");
        csr_wr(CTRL, 32'd0); idle(20); edges = core_edges; idle(50);
        check32(core_edges - edges, 32'd0, "G5_bypass_off");
        // Xung dang ngung: doi bank roi ghi ngay
        csr_wr(CTRL, FMAP_SWAP);
        ahb_write(FMAP, 32'h5A6B_7C8D, SZ32); idle(20);
        csr_wr(CTRL, FMAP_SWAP);
        ahb_read_check(FMAP, SZ32, 32'h5A6B_7C8D, "G5_swap_while_stopped"); idle(1);
        // Dua ca hai bank ve 1, cho xung ngung, roi reset: loi phai ve 0 ma khong can core_clk
        ahb_read(STATUS, SZ32);
        csr_wr(CTRL, (rdata[2] ? 32'd0 : FMAP_SWAP) | (rdata[1] ? 32'd0 : WEIGHT_SWAP)); idle(20);
        csr_check(STATUS, 32'h6, "G5_banks_before_rst"); idle(20);
        edges = core_edges;
        #4 HRESETn = 1'b0; #2;
        check32({30'd0, dut.ifmap_read_bank, dut.wgt_read_bank}, 32'd0, "G5_async_rst_banks");
        check32({31'd0, HREADYOUT}, 32'd1, "G5_rst_hreadyout");
        check32(core_edges - edges, 32'd0, "G5_rst_no_core_clk");
        repeat (3) @(posedge HCLK);
        #1 HRESETn = 1'b1; idle(2);
        csr_check(STATUS,     32'd0, "G5_status_after_rst");
        csr_check(IRQ_EN,     32'd0, "G5_irq_en_after_rst");
        csr_check(CFG_SHAPE,  32'd0, "G5_cfg_after_rst");
        csr_wr(IRQ_EN, 32'hF);
        set_layer(9, 6, 6, 2);                                    run_layer("G5_layer_after_rst");

        finish_tb;
    end
endmodule
