module ALUDecoder(
	input wire[2:0] funct3,
	input wire[1:0] ALUOp,
	input opb5, funct7b5,
	
	output wire[2:0] ALUControl
);
	wire a = ALUOp[1], b = ALUOp[0], c = funct3[2], d = funct3[1], e = funct3[0], f = opb5, g = funct7b5; 
	
	// 32 67 72 88 d 33 34 35 36 37 38 39 40 41 42 43 44 45 46 47 48 49 50 51 52 53 54 55 56 57 58 59 60 61 62 63 73 74 75 76 89 90 91
	// A'B + AB'C'E'FG + AB'DE'
	assign ALUControl [0] = (~a & b) | (a & ~b & ~c & ~e & f & g) | (a & ~b & d & ~e);
	
	// 88 92 d 89 90 91 93 94 95
	// AB'CD
	assign ALUControl [1] = a & ~b & c & d;
	
	// 72 d 73 74 75
	// AB'C'DE'
	assign ALUControl [2] = a & ~b & ~c & d & ~e;
	
endmodule
