module instructionMemory #(
	// Duong dan tuong doi theo thu muc chay mo phong (truoc day la duong dan tuyet doi D:/...)
	parameter INIT_FILE = "riscvtest.txt"
)(
	input wire[31:0] A,
	output wire[31:0] RD
);

	reg[31:0] RAM[63:0];

	initial begin
		$readmemh(INIT_FILE, RAM);
	end
	
	// Why is [31:2]? 
	// Because one of instruction is 4 byte, so next instruction must to (Ex:0x0 + 4 = 0x4).
	// Ex: machine code: 0x22334455 (RISC V)
	// 0x00 (0000_00|00)				0x00: 0x22 - 1 byte (LSB)
	//	0x01 (0000_01|01)				0x01: 0x33 - 1 byte
	//	0x02 (0000_10|10)				0x02: 0x44 - 1 byte
	//	0x03 (0000_11|11)				0x03: 0x55 - 1 byte (MSB)
	//
	// --> 4 byte so ignore the 2 bit LSB
	assign RD = RAM[A[31:2]];
endmodule
