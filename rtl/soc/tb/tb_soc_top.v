`timescale 1ns/1ps

// Bước 3: CPU làm chủ bus, chạy chương trình trong prog_soc_top.hex.
// Testbench chỉ cấp clock, reset rồi theo dõi bus bên trong soc_top. Transcript in mỗi chu kỳ một dòng.
module tb_soc_top;
	localparam [31:0] SRAM = 32'h2000_0000;
	localparam [31:0] CNN  = 32'h5000_0000;

	// =====================================================
	// 1. Mạch cần kiểm, clock, reset
	// =====================================================
	reg  HCLK, HRESETn;
	wire o_irq;

	soc_top #(
		.SRAM_PRELOAD("../../soc/tb/prog/prog_soc_top.hex")   // tính từ rtl/accel/cnn1d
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

	// =====================================================
	// 3. In từng chu kỳ và kiểm kết quả
	// =====================================================
	integer cycle = 1, writes = 0, bus_errors = 0, errors = 0;
	reg [8*17-1:0] addr_phase, data_phase;      // chữ để in và để xem trên dạng sóng

	always @(a_op or HADDR)  describe(a_op, HADDR, addr_phase);
	always @(d_op or d_addr) describe(d_op, d_addr, data_phase);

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
		$display("chu ky | pha dia chi       | pha du lieu       | HREADY HRESP | pha du lieu lam gi");
	end

	always @(posedge HCLK) if (HRESETn) begin
		cycle <= cycle + 1;
		$write("%5d  | %s | %s |   %b      %b   | ", cycle, addr_phase, data_phase, HREADY, HRESP);

		if (!HREADY && !HRESP) $write("chua xong, CPU phai cho");
		else if (HRESP) begin
			$write("bus bao loi o dia chi %h", d_addr);
			if (HREADY) bus_errors = bus_errors + 1;
			if (d_op != READ || d_addr !== 32'h3000_0000) begin
				$write("  SAI <<<<<< dia chi nay phai doc ghi duoc");
				errors = errors + 1;
			end
		end else case (d_op)
			FETCH: if (^HRDATA === 1'bx) $write("nap truoc vao o trong, CPU se bo");
			       else                  $write("CPU nhan lenh #%0d: %h", (d_addr - SRAM)/4 + 1, HRDATA);
			READ:  $write("CPU doc duoc %h", HRDATA);
			WRITE: begin
				$write("CPU ghi %h", HWDATA);
				writes = writes + 1;
				case (writes)
					1: check_write(SRAM + 32'h1000,   32'hFF04_0402);   // HW_ID
					2: check_write(CNN  + 32'h1_0000, 32'hFF04_0402);   // FMAP
					3: check_write(SRAM + 32'h1004,   32'h0000_0005);   // mcause = 5: lỗi khi đọc
					default: begin
						$write("  SAI <<<<<< chuong trinh chi ghi 3 lan");
						errors = errors + 1;
					end
				endcase
			end
		endcase
		$display("");

		if (cycle == 28) begin
			$display("");
			if (writes != 3 || bus_errors != 1)
				$display("KET QUA: FAIL, CPU ghi %0d lan (phai la 3), bus bao loi %0d lan (phai la 1)", writes, bus_errors);
			else if (errors != 0) $display("KET QUA: FAIL, %0d cho sai, tim chu SAI o tren", errors);
			else                  $display("KET QUA: PASS, CPU dieu khien duoc SRAM va wrapper");
			$finish;
		end
	end
endmodule