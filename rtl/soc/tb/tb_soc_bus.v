`timescale 1ns/1ps

// Testbench của soc_bus: đóng vai CPU, chạy MỘT chương trình gồm các lệnh đọc/ghi gửi liên tiếp nhau.
//
// Bus AHB-Lite là pipeline 2 tầng:
//     chu kỳ      1          2          3
//     pha địa chỉ lệnh 1     lệnh 2     lệnh 3      <- gửi địa chỉ, đọc hay ghi
//     pha dữ liệu            lệnh 1     lệnh 2      <- truyền dữ liệu của lệnh trước đó
// HREADY = 0: lệnh ở pha dữ liệu chưa xong, cả hai tầng đứng yên.
//
// Transcript in mỗi chu kỳ một dòng, đúng theo hình trên. Trên dạng sóng, xem addr_phase và data_phase
// (để kiểu ASCII) sẽ thấy ngay lệnh nào đang ở pha nào.
module tb_soc_bus;
	localparam [31:0] SRAM = 32'h2000_0000;
	localparam [31:0] CNN  = 32'h5000_0000;

	// Loại lệnh. BAD = đọc địa chỉ không có khối nào, bus phải báo lỗi
	localparam [1:0] IDLE = 0, WRITE = 1, READ = 2, BAD = 3;
	localparam [2:0] BYTE = 0, WORD = 2;

	// =====================================================
	// 1. Chương trình
	// =====================================================
	// Lệnh số i nằm ở phần tử i của các mảng. Ô không dùng là IDLE.
	reg [1:0]      op   [0:31];
	reg [2:0]      size [0:31];
	reg [31:0]     addr [0:31];
	reg [31:0]     data [0:31];    // WRITE: dữ liệu ghi. READ: giá trị phải đọc được
	reg [8*44-1:0] note [0:31];
	integer n, i;

	task cmd;
		input [1:0]      t_op;
		input [2:0]      t_size;
		input [31:0]     t_addr, t_data;
		input [8*44-1:0] t_note;
		begin
			n = n + 1;
			op[n] = t_op; size[n] = t_size; addr[n] = t_addr; data[n] = t_data; note[n] = t_note;
		end
	endtask

	initial begin
		for (i = 0; i < 32; i = i + 1) begin
			op[i] = IDLE; size[i] = WORD; addr[i] = 0; data[i] = 0; note[i] = "";
		end
		n = 0;

		// --- SRAM
		cmd(WRITE, WORD, SRAM,               32'h1122_3344, "ghi ca tu 32 bit");
		cmd(READ,  WORD, SRAM,               32'h1122_3344, "doc ngay o vua ghi");
		cmd(WRITE, BYTE, SRAM + 1,           32'h0000_AA00, "chi ghi byte so 1");
		cmd(READ,  WORD, SRAM,               32'h1122_AA44, "3 byte con lai phai giu nguyen");
		cmd(WRITE, WORD, SRAM + 32'hFFFC,    32'hCAFE_0001, "o cuoi cung cua SRAM 64 KB");
		cmd(WRITE, WORD, SRAM + 32'h8000,    32'hCAFE_0002, "o dau cua nua sau");
		cmd(READ,  WORD, SRAM + 32'hFFFC,    32'hCAFE_0001, "doc lai o cuoi");
		cmd(READ,  WORD, SRAM,               32'h1122_AA44, "van con: SRAM du 64 KB, khong ghi de nhau");

		// --- Đổi vùng, bus nghỉ
		cmd(READ,  WORD, CNN,                32'hFF04_0402, "HW_ID: doi tu SRAM sang CNN");
		cmd(IDLE,  WORD, 0,                  0,             "bus nghi mot nhip");

		// --- Wrapper bắt bus chờ
		cmd(WRITE, WORD, CNN + 32'h1_0000,   32'h5566_7788, "FMAP: ghi tung byte nen bus phai cho");
		cmd(WRITE, WORD, SRAM + 4,           32'h99AA_BBCC, "SRAM phai doi lenh FMAP xong");
		cmd(READ,  WORD, SRAM + 4,           32'h99AA_BBCC, "du lieu khong bi lan voi lenh FMAP");
		cmd(WRITE, BYTE, CNN + 32'h1_0001,   32'h0000_EE00, "FMAP: chi ghi byte so 1, khong phai cho");
		cmd(WRITE, WORD, CNN + 32'h10,       32'h0000_0002, "CTRL: doi bank FMAP de doc lai");
		cmd(READ,  WORD, CNN + 32'h1_0000,   32'h5566_EE88, "doc FMAP, bus lai phai cho");

		// --- Địa chỉ trống, sát mép hai vùng
		cmd(BAD,   WORD, SRAM + 32'h1_0000,  0,             "ngay sau o cuoi cua SRAM");
		cmd(BAD,   WORD, CNN + 32'h4_0000,   0,             "ngay sau vung CNN, hai loi lien tiep");
		cmd(READ,  WORD, CNN,                32'hFF04_0402, "sau loi bus van chay dung");

		// --- Ngắt
		cmd(WRITE, WORD, CNN + 32'h1C,       32'h0000_0008, "IRQ_EN: cho phep ngat ACCESS_ERR");
		cmd(READ,  WORD, CNN + 32'h18,       32'h0000_0000, "IRQ_STATUS: chua co ngat, o_irq = 0");
		cmd(WRITE, WORD, CNN + 32'h3000,     32'h0000_0000, "ghi vung GAP chi doc: gay ngat");
		cmd(READ,  WORD, CNN + 32'h18,       32'h0000_0008, "IRQ_STATUS: da co ngat, o_irq = 1");
	end

	// =====================================================
	// 2. Mạch cần kiểm
	// =====================================================
	reg         HCLK, HRESETn;
	wire [31:0] HADDR, HWDATA, HRDATA;
	wire [1:0]  HTRANS;
	wire [2:0]  HSIZE;
	wire        HWRITE, HREADY, HRESP, o_irq;

	soc_bus dut (
		.HCLK(HCLK), .HRESETn(HRESETn),
		.HADDR(HADDR), .HTRANS(HTRANS), .HWRITE(HWRITE), .HSIZE(HSIZE), .HWDATA(HWDATA),
		.HRDATA(HRDATA), .HREADY(HREADY), .HRESP(HRESP), .o_irq(o_irq)
	);

	initial HCLK = 1'b0;
	always #10 HCLK = ~HCLK;

	initial begin
		HRESETn = 1'b0;
		repeat (3) @(posedge HCLK);
		#1 HRESETn = 1'b1;
	end

	// =====================================================
	// 3. Pipeline của CPU giả
	// =====================================================
	integer a;     // số thứ tự lệnh đang ở pha địa chỉ
	integer d;     // số thứ tự lệnh đang ở pha dữ liệu

	always @(posedge HCLK)
		if (!HRESETn) begin
			a <= 0;
			d <= 0;
		end else if (HREADY) begin
			d <= a;                          // lệnh ở pha địa chỉ sang pha dữ liệu
			a <= (a <= n) ? a + 1 : a;       // lệnh kế tiếp vào pha địa chỉ
		end

	// Pha địa chỉ
	assign HTRANS = (op[a] == IDLE) ? 2'b00 : 2'b10;
	assign HWRITE = (op[a] == WRITE);
	assign HSIZE  = size[a];
	assign HADDR  = addr[a];
	// Pha dữ liệu
	assign HWDATA = (op[d] == WRITE) ? data[d] : 32'd0;

	// =====================================================
	// 4. In từng chu kỳ và kiểm kết quả
	// =====================================================
	integer cycle = 1, errors = 0;
	integer used = 1;                           // số chu kỳ lệnh d đã ở pha dữ liệu
	reg     ok;
	reg [8*16-1:0] addr_phase, data_phase;      // chữ để in và để xem trên dạng sóng

	always @(a) describe(a, addr_phase);
	always @(d) describe(d, data_phase);

	task describe;
		input  integer k;
		output [8*16-1:0] text;
		case (op[k])
			WRITE:   $sformat(text, "#%2d GHI %h", k, addr[k]);
			READ:    $sformat(text, "#%2d DOC %h", k, addr[k]);
			BAD:     $sformat(text, "#%2d DOC %h", k, addr[k]);
			default: if (k >= 1 && k <= n) $sformat(text, "#%2d NGHI        ", k);
			         else                  text = "-               ";
		endcase
	endtask

	always @(posedge HCLK) if (HRESETn) begin
		cycle <= cycle + 1;
		$write("%5d  | %s | %s |   %b      %b     %b   | ", cycle, addr_phase, data_phase, HREADY, HRESP, o_irq);

		if (op[d] == IDLE)
			$display("");
		else if (!HREADY) begin
			if (HRESP) $display("#%2d bus bao loi, chu ky 1/2", d);
			else       $display("#%2d chua xong, hai pha dung yen", d);
			used = used + 1;
		end else begin
			case (op[d])
				WRITE:   ok = (HRESP === 1'b0);
				READ:    ok = (HRESP === 1'b0) && (HRDATA === data[d]);
				default: ok = (HRESP === 1'b1) && (used == 2);    // chuẩn AHB: báo lỗi đúng 2 chu kỳ
			endcase
			// Lệnh đọc IRQ_STATUS: chân o_irq phải khớp với thanh ghi
			if (addr[d] == CNN + 32'h18 && o_irq !== (data[d] != 0)) begin
				ok = 1'b0;
				$write("chan o_irq khong khop IRQ_STATUS: ");
			end

			if (ok) $write("#%2d DUNG, ", d);
			else    $write("#%2d SAI <<<<<<, ", d);
			case (op[d])
				WRITE:   $display("da ghi %h, mat %0d chu ky", HWDATA, used);
				READ:    $display("doc duoc %h, phai la %h, mat %0d chu ky", HRDATA, data[d], used);
				default: $display("bus bao loi, chu ky %0d/2", used);
			endcase
			if (!ok) errors = errors + 1;
			used = 1;
		end

		// Cả hai khối phải nhìn thấy cùng một HREADY của bus
		if (dut.u_sram.ahbls_hready !== HREADY || dut.u_cnn1d.HREADY !== HREADY) begin
			$display("       ^ SAI <<<<<< chan HREADY cua SRAM hoac wrapper khong noi vao HREADY cua bus");
			errors = errors + 1;
		end

		if ((d == n && HREADY) || cycle == 200) begin
			$display("");
			if (d != n)           $display("KET QUA: bus bi treo o lenh #%2d", d);
			else if (errors != 0) $display("KET QUA: FAIL, %0d cho sai, tim chu SAI o tren", errors);
			else                  $display("KET QUA: PASS, %0d lenh trong %0d chu ky", n, cycle);
			$finish;
		end
	end

	// Bảng chương trình, in trước khi chạy
	initial begin
		#1;
		$display("");
		$display("CHUONG TRINH");
		for (i = 1; i <= n; i = i + 1)
			case (op[i])
				WRITE:   $display("  #%2d GHI %h <- %h  %0s", i, addr[i], data[i], note[i]);
				READ:    $display("  #%2d DOC %h -> %h  %0s", i, addr[i], data[i], note[i]);
				BAD:     $display("  #%2d DOC %h -> bao loi   %0s", i, addr[i], note[i]);
				default: $display("  #%2d NGHI                       %0s", i, note[i]);
			endcase
		$display("");
		$display("TUNG CHU KY");
		$display("chu ky | pha dia chi      | pha du lieu      | HREADY HRESP o_irq | pha du lieu lam gi");
	end
endmodule
