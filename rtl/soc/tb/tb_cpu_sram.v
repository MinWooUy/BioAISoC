`timescale 1ns/1ps

module tb_cpu_sram;
	localparam [31:0] SRAM = 32'h2000_0000;

	reg HCLK, HRESETn;
	wire [31:0] HADDR, HWDATA, HRDATA;
	wire [1:0] HTRANS;
	wire [2:0] HSIZE;
	wire [3:0] HPROT; // HPROT[0] = 0: nạp lệnh, =1: đọc/ghi dữ liệu
	wire HWRITE, HREADY, HRESP;
	wire pwrup, unblock;

	hazard3_cpu_1port #(
		.RESET_VECTOR(SRAM), // Lệnh đầu tiên nằm ở đầu SRAM
		.MTVEC_INIT (SRAM + 32'h100) // Nơi nhảy tới khi có lỗi
	) u_cpu(
		.clk(HCLK), .clk_always_on(HCLK), .rst_n(HRESETn),

		// bus AHB
		.haddr(HADDR), .hwrite(HWRITE), .htrans(HTRANS), .hsize(HSIZE), .hprot(HPROT),
		.hwdata(HWDATA), .hrdata(HRDATA), .hready(HREADY), .hresp(HRESP), .hexokay(1'b1),
		.hburst(), .hmastlock(), .hmaster(), .hexcl(),

		// Không dùng tiết kiệm điện: nối vòng
		.pwrup_req(pwrup), .pwrup_ack(pwrup), .unblock_out(unblock), .unblock_in(unblock), .clk_en(),

		// Không dùng fence, ngắt
		.fence_i_vld(), .fence_d_vld(), .fence_rdy(1'b1),
		.irq(1'b0), .soft_irq(1'b0), .timer_irq(1'b0),
		.mhartid_val(32'd0), .eco_version(4'd0),

		// Không dùng gỡ lỗi (DEBUG_SUPPORT = 0)
		.dbg_req_halt(1'b0), .dbg_req_halt_on_reset(1'b0), .dbg_req_resume(1'b0),
		.dbg_halted(), .dbg_running(),
		.dbg_data0_rdata(32'd0), .dbg_data0_wdata(), .dbg_data0_wen(),
		.dbg_instr_data(32'd0), .dbg_instr_data_vld(1'b0), .dbg_instr_data_rdy(),
		.dbg_instr_caught_exception(), .dbg_instr_caught_ebreak(),
		.dbg_sbus_addr(32'd0), .dbg_sbus_write(1'b0), .dbg_sbus_size(2'd0), .dbg_sbus_vld(1'b0),
		.dbg_sbus_wdata(32'd0), .dbg_sbus_rdy(), .dbg_sbus_err(), .dbg_sbus_rdata()
	);

	ahb_sync_sram #(
		.DEPTH(16384),
		.PRELOAD_FILE("../../soc/tb/prog/prog_cpu_sram.hex") // Tính từ rtl/accel/cnn1d
	) u_sram(
		.clk(HCLK), .rst_n(HRESETn),
		.ahbls_hready_resp(HREADY), .ahbls_hready(HREADY), .ahbls_hresp(HRESP),
		.ahbls_haddr(HADDR), .ahbls_hwrite(HWRITE), .ahbls_htrans(HTRANS), .ahbls_hsize(HSIZE),
		.ahbls_hburst(3'b000), .ahbls_hprot(4'b0011), .ahbls_hmastlock(1'b0),
		.ahbls_hwdata(HWDATA), .ahbls_hrdata(HRDATA)
	);

	initial HCLK = 1'b0;
	always #10 HCLK = ~HCLK;

	initial begin
		HRESETn = 1'b0;
		repeat (3) @(posedge HCLK);
		#1 HRESETn = 1'b1;
	end

	// a_op: pha địa chỉ. Suy ra từ HTRANS, HWRITE, HPROT
	// d_op: pha dữ liệu. Là a_op của chu kỳ trước
	localparam [1:0] NONE = 0, FETCH = 1, READ = 2, WRITE = 3;
	wire [1:0] a_op = !HTRANS[1] ? NONE : HWRITE ? WRITE : HPROT[0] ? READ : FETCH;
	reg  [1:0]  d_op;
	reg  [31:0] d_addr;

	always @(posedge HCLK)
		if (!HRESETn) d_op <= NONE;
		else if (HREADY) begin
			d_op   <= a_op;
			d_addr <= HADDR;
		end
	
	// Ba tầng của Hazard3, READONLY
	wire x_valid = !u_cpu.core.d_starved; // Tầng X - đang có lệnh
	wire x_done = x_valid && !u_cpu.core.x_stall; // Lệnh ở tầng X rẽ sang M
	reg m_valid;
	reg [31:0] m_pc;

	always @(posedge HCLK) begin
		if(!HRESETn) m_valid <= 1'b0;
		else if(!u_cpu.core.m_stall) begin
			m_valid <= x_done;
			m_pc <= u_cpu.core.d_pc;
		end
	end

	integer cycle = 1, writes = 0, errors = 0;
	reg [8*17-1:0] addr_phase, data_phase;      // chữ để in và để xem trên dạng sóng

	always @(a_op or HADDR)  describe(a_op, HADDR, addr_phase);
	always @(d_op or d_addr) describe(d_op, d_addr, data_phase);

	reg[8*3 - 1:0] f_text, x_text, m_text; // Số thứ tự lệnh ở mỗi tầng

	always @(d_op or d_addr)
		stage(d_op == FETCH, d_addr, f_text);
	always @(x_valid or u_cpu.core.d_pc)
		stage(x_valid, u_cpu.core.d_pc, x_text);
	always @(m_valid or m_pc)
		stage(m_valid, m_pc, m_text);

	task stage;
		input valid;
		input [31:0] pc;
		output [8*3-1:0] text;
		if(valid) $sformat(text, "#%2d", (pc - SRAM)/4 + 1);
		else text = " - ";
	endtask

	task describe;
		input  [1:0]  op;
		input  [31:0] addr;
		output [8*17-1:0] text;
		case (op)
			FETCH:   $sformat(text, "NAP LENH %h", addr);
			READ:    $sformat(text, "DOC      %h", addr);
			WRITE:   $sformat(text, "GHI      %h", addr);
			default: text = "-                ";
		endcase
	endtask

	task check_write;             // so lần ghi hiện tại với địa chỉ và giá trị phải có
		input [31:0] addr, data;
		if (d_addr === addr && HWDATA === data) $write("  DUNG");
		else begin
			$write("  SAI <<<<<< phai ghi %h vao %h", data, addr);
			errors = errors + 1;
		end
	endtask

	initial begin
		$display("");
		$display("chu ky | pha dia chi       | pha du lieu       | HREADY HRESP |  F  |  X  |  M  | pha du lieu lam gi");	
	end

	always @(posedge HCLK) if (HRESETn) begin
		cycle <= cycle + 1;
		$write("%5d  | %s | %s |   %b      %b   | %s | %s | %s | ", cycle, addr_phase, data_phase, HREADY, HRESP, f_text, x_text, m_text);		
		if (HREADY) case (d_op)
			FETCH: if (^HRDATA === 1'bx) $write("nap truoc qua cuoi chuong trinh, CPU se bo");
			       else                  $write("CPU nhan lenh #%0d: %h", (d_addr - SRAM)/4 + 1, HRDATA);
			READ:  $write("CPU doc duoc %h", HRDATA);
			WRITE: begin
				$write("CPU ghi %h", HWDATA);
				writes = writes + 1;
				case (writes)
					1: check_write(SRAM + 32'h1000, 32'h1234_5678);
					2: check_write(SRAM + 32'h1004, 32'h1234_5679);
					default: $write("  SAI <<<<<< chuong trinh chi ghi 2 lan");
				endcase
			end
		endcase
		$display("");

		// SRAM không tự kiểm 16 bit cao của địa chỉ, nên testbench kiểm thay
		if (HRESP || (a_op != NONE && HADDR[31:16] !== SRAM[31:16])) begin
			$display("       ^ SAI <<<<<< bus bao loi hoac dia chi nam ngoai SRAM");
			errors = errors + 1;
		end

		if (cycle == 18) begin      // đủ để chương trình chạy xong và đứng ở lệnh #8
			$display("");
			if (writes != 2)      $display("KET QUA: FAIL, CPU ghi %0d lan, phai la 2", writes);
			else if (errors != 0) $display("KET QUA: FAIL, %0d cho sai, tim chu SAI o tren", errors);
			else                  $display("KET QUA: PASS, CPU chay dung chuong trinh");
			$finish;
		end
	end
endmodule