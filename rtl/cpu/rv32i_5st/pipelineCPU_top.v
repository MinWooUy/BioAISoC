module pipelineCPU_top(
	input clk, reset
);
	wire[31:0] InstrD;
	wire[1:0] ImmSrcD, ResultSrcD;
	wire[2:0] ALUControlD;
	wire RegWriteD, MemWriteD, ALUSrcD, JumpD, BranchD;
	
	controlUnit CUnit(.opcode(InstrD[6:0]), .funct3(InstrD[14:12]), .funct7b5(InstrD[30]), .ALUControl(ALUControlD), .ImmSrc(ImmSrcD), .ResultSrc(ResultSrcD), .MemWrite(MemWriteD), .ALUSrc(ALUSrcD), .RegWrite(RegWriteD), .Jump(JumpD), .Branch(BranchD));
	datapath dp(.clk(clk), .reset(reset), .RegWriteD(RegWriteD), .MemWriteD(MemWriteD), .ALUSrcD(ALUSrcD), .JumpD(JumpD), .BranchD(BranchD), .ImmSrcD(ImmSrcD), .ResultSrcD(ResultSrcD), .ALUControlD(ALUControlD), .InstrD(InstrD), .DataAdr());

endmodule
