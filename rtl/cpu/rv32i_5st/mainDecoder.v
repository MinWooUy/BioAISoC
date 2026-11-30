module mainDecoder (
	//input Zero,
	input wire[6:0] opcode,
	output /*PCSrc,*/ MemWrite, ALUSrc, RegWrite, Jump, Branch,
	output wire[1:0] ImmSrc, ResultSrc, ALUOp
);
	//wire jump, branch;
	
	// OPCODE [Decimal]: 3(lw), 35(sw), 51(R-type), 99(beq), 19(I-type ALU), 111(jal)
	wire a, b, c, d, e, f, g;
	assign a = opcode[6], b = opcode[5], c = opcode[4], d = opcode[3], e = opcode[2], f = opcode[1], g = opcode[0];
	
	assign Jump = a & b & ~c & d & e & f & g;															// ABC'DEFG
	assign Branch = a & b & ~c & ~d & ~e & f & g; 													// ABC'D'E'FG
//	assign PCSrc = (branch & Zero) | jump;
	
	assign MemWrite = ~a & b & ~c & ~d & ~e & f & g;												// A'BC'D'E'FG
	
	// A'B'D'E'FG + A'CD'E'FG + ABC'DEFG
	assign RegWrite = (~a & ~b & ~d & ~e & f & g) | (~a & c & ~d & ~e & f & g) | (a & b & ~c & d & e & f & g);
	// A'C'D'E'FG + A'B'D'E'FG
	assign ALUSrc = (~a & ~c & ~d & ~e & f & g) | (~a & ~b & ~d & ~e & f & g);														
	
	assign ImmSrc[0] = (~a & b & ~d & ~e & f & g) | (a & b & ~c & d & e & f & g);			// A'BD'E'FG + ABC'DEFG
	assign ImmSrc[1] = (a & b & ~c & ~d & ~e & f & g) | (a & b & ~c & d & e & f & g);	// ABC'D'E'FG + ABC'DEFG
	
	assign ResultSrc[1] = a & b & ~c & d & e & f & g;												// ABC'DEFG
	assign ResultSrc[0] = ~a & ~c & ~d & ~e & f & g;												// A'C'D'E'FG
	
	assign ALUOp[0] = a & b & ~c & ~e & f & g; 														// ABC'D'E'FG
	assign ALUOp[1] = ~a & c & ~d & ~e & f & g; 														// A'CD'E'FG
endmodule
