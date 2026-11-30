module controlUnit(
	input wire[6:0] opcode,
	input wire[2:0] funct3,
	input funct7b5, /*Zero,*/
	
	output wire[2:0] ALUControl,
	output wire[1:0] ImmSrc, ResultSrc,
	output wire /*PCSrc,*/ MemWrite, ALUSrc, RegWrite, Jump, Branch
);
	wire[1:0] ALUOp;
	
	mainDecoder md(/*.Zero(Zero),*/ .Jump(Jump), .Branch(Branch), .opcode(opcode), /*.PCSrc(PCSrc),*/ .ResultSrc(ResultSrc), .MemWrite(MemWrite), .ALUSrc(ALUSrc), .RegWrite(RegWrite), .ImmSrc(ImmSrc), .ALUOp(ALUOp));
	ALUDecoder ad(.funct3(funct3), .funct7b5(funct7b5), .ALUControl(ALUControl), .ALUOp(ALUOp), .opb5(opcode[5]));
endmodule