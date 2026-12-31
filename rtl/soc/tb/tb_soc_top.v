`timescale 1ns/1ps

// CPU làm chủ bus, chạy chương trình PROG. Giá trị phải nằm trong file.S
module tb_soc_top;
	parameter PROG = "../../soc/tb/prog/prog_soc_top.hex";
	localparam [31:0] SRAM = 32'h2000_0000;

	// =====================================================
	// 1. Mạch cần kiểm, clock, reset
	// =====================================================
	reg  HCLK, HRESETn;
	wire o_irq;

	soc_top #(
		.SRAM_PRELOAD(PROG)   // tính từ rtl/accel/cnn1d
	) dut (
		.HCLK(HCLK), .HRESETn(HRESETn), .o_irq(o_irq)
	);

	initial HCLK = 1'b0;
	always #10 HCLK = ~HCLK;

	initial begin
		HRESETn = 1'b0;
		repeat (3) @(posedge HCLK);
		#1 HRESETn = 1'b1;
	end

	// =====================================================
	// 2. Nhìn vào bus bên trong soc_top
	// =====================================================
	wire [31:0] HADDR  = dut.HADDR;
	wire [31:0] HWDATA = dut.HWDATA;
	wire [31:0] HRDATA = dut.HRDATA;
	wire        HREADY = dut.HREADY;
	wire        HRESP  = dut.HRESP;

	// a_op: việc ở pha địa chỉ. d_op: việc ở pha dữ liệu, là a_op của lệnh bus trước
	localparam [1:0] NONE = 0, FETCH = 1, READ = 2, WRITE = 3;
	wire [1:0] a_op = !dut.HTRANS[1] ? NONE : dut.HWRITE ? WRITE : dut.HPROT[0] ? READ : FETCH;
	reg  [1:0]  d_op;
	reg  [31:0] d_addr;

	always @(posedge HCLK)
		if (!HRESETn) d_op <= NONE;
		else if (HREADY) begin
			d_op   <= a_op;
			d_addr <= HADDR;
		end

	// Ba tầng của Hazard3, READONLY
	wire x_valid = !dut.u_cpu.core.d_starved; // Tầng X - đang có lệnh
	wire x_done = x_valid && !dut.u_cpu.core.x_stall; // Lệnh ở tầng X rẽ sang M
	reg m_valid;
	reg [31:0] m_pc;

	always @(posedge HCLK) begin
		if(!HRESETn) m_valid <= 1'b0;
		else if(!dut.u_cpu.core.m_stall) begin
			m_valid <= x_done;
			m_pc <= dut.u_cpu.core.d_pc;
		end
	end

	// =====================================================
	// 3. In từng chu kỳ và kiểm kết quả
	// =====================================================
	integer cycle = 1, errors = 0;
	integer after = 0; // Số chu kỳ đã chạy thêm sau khi so hết bảng

	// Bảng mong đội: mỗi dòng gồm địa chỉ và giá trị, địa chỉ 0 là hết bảng
	reg [31:0] image [0:16384]; // Bản sao của file hex
	integer row = 32'h2000/4;
	initial $readmemh(PROG, image);
	wire [31:0] want_addr = image[row];
	wire [31:0] want_data = image[row + 1];

	reg [8*17-1:0] addr_phase, data_phase;      // chữ để in và để xem trên dạng sóng

	always @(a_op or HADDR)  describe(a_op, HADDR, addr_phase);
	always @(d_op or d_addr) describe(d_op, d_addr, data_phase);

	reg[8*3 - 1:0] f_text, x_text, m_text; // Số thứ tự lệnh ở mỗi tầng

	always @(d_op or d_addr)
		stage(d_op == FETCH, d_addr, f_text);
	always @(x_valid or dut.u_cpu.core.d_pc)
		stage(x_valid, dut.u_cpu.core.d_pc, x_text);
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
		if(d_addr === want_addr && HWDATA === want_addr) begin
			$write("	DUNG");
			row = row + 2;
		end else if(d_addr === want_addr || d_addr[31:16] == SRAM[31:16]) begin
			if(want_addr == 0) $write("	SAI <<<<<<<<< bang mong doi da het");
			else $write("	SAI <<<<<<<<<< phai ghi %h vao %h", want_data, want_addr);
			errors = errors + 1;
			if(want_addr != 0) row = row + 2;
		end
	endtask

	initial begin
		$display("");
		$display("chu ky | pha dia chi       | pha du lieu       | HREADY HRESP |  F  |  X  |  M  | pha du lieu lam gi");	
	end

	always @(posedge HCLK) if (HRESETn) begin
		cycle <= cycle + 1;
		$write("%5d  | %s | %s |   %b      %b   | %s | %s | %s | ", cycle, addr_phase, data_phase, HREADY, HRESP, f_text, x_text, m_text);		

		if (!HREADY && !HRESP) $write("chua xong, CPU phai cho");
		else if (HRESP) begin
			$write("bus bao loi o dia chi %h", d_addr);
		end else case (d_op)
			FETCH: if (^HRDATA === 1'bx) $write("nap truoc vao o trong, CPU se bo");
			       else                  $write("CPU nhan lenh #%0d: %h", (d_addr - SRAM)/4 + 1, HRDATA);
			READ:  $write("CPU doc duoc %h", HRDATA);
			WRITE: begin
				$write("CPU ghi %h", HWDATA);
				check_write;
			end
		endcase
		$display("");

		if (want_addr === 0) after = after + 1;
		if (after == 10 || cycle == 2000 || ^want_addr === 1'bx) begin
			$display("");
			if(^want_addr === 1'bx) 
				$display("KET QUA: FAIL, file hex khong co bang mong doi o 0x2000_0000");
			else if(after < 10)
				$display("KET QUA: FAIL, CPU chua ghi %h vào %h", want_data, want_addr);
			else if(o_irq)
				$display("KET QUA: FAIL, o_irq van bang 1");
			else if(errors != 0)
				$display("KET QUA: FAIL, %0d cho sai, tim chu SAI o tren", errors);
			else 
				$display("KET QUA: PASS, CPU ghi dung %0d dong cua bang mong doi", (row - 32'h2000/4)/2);
			$finish;
		end
	end
endmodule