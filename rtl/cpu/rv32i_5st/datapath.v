module datapath(
	input clk, reset, RegWriteD, MemWriteD, ALUSrcD, JumpD, BranchD,
	input wire[1:0] ImmSrcD, ResultSrcD,
	input wire[2:0] ALUControlD,
	output wire[31:0] InstrD,
	output wire [31:0] DataAdr
	//output wire[31:0] result
);
	wire StallF, StallD, FlushD, FlushE;
	wire[1:0] ForwardAE, ForwardBE;

	// F
	wire[31:0] PCF, PCFNext, PCPlus4F, InstrF;
	
	// D
	wire[31:0] PCD, RD1D, RD2D, ImmExtD, PCPlus4D;
	
	// E
	wire[31:0] PCE, PCPlus4E, PCTargetE, ImmExtE, ALUResultE, SrcAE, SrcBE, WriteDataE, RD1E, RD2E;
	wire[4:0] Rs1E, Rs2E, RdE;
	wire[2:0] ALUControlE;
	wire[1:0] ResultSrcE;
	wire RegWriteE, MemWriteE, JumpE, BranchE, ALUSrcE, PCSrcE, ZeroE;
	
	// M
	wire[31:0] ALUResultM, WriteDataM, ReadDataM, PCPlus4M;
	wire[4:0] RdM;
	wire [1:0] ResultSrcM;
	wire RegWriteM, MemWriteM;
	
	// W
	wire[31:0] ALUResultW, WriteDataW, ReadDataW, PCPlus4W, ResultW;
	wire[4:0] RdW;
	wire [1:0] ResultSrcW;
	wire RegWriteW, MemWriteW;
	
	// Fetch Stage
	PC programCounter(.CLK(clk), .reset(reset), .PCNext(PCFNext), .PC(PCF), .EN(~StallF));
	instructionMemory imem(.A(PCF), .RD(InstrF));
	fulladder32Bit PCadd(.a(PCF), .b(32'b100), .y(PCPlus4F), .cin(1'b0), .cout());
	mux2to1_32Bit pcMux(.selec(PCSrcE), .A(PCPlus4F), .B(PCTargetE), .result(PCFNext));
	IF_ID_pipe IF_ID_p(.clk(clk), .reset(reset), .EN(~StallD), .CLR(FlushD), .rd_IMEM_F(InstrF), .PCF(PCF), .PCPlus4F(PCPlus4F), .rd_IMEM_D(InstrD), .PCD(PCD), .PCPlus4D(PCPlus4D));
	// Decode Stage
	registerFile regf(.A1(InstrD[19:15]), .A2(InstrD[24:20]), .A3(RdW), .CLK(clk), .reset(reset), .RD1(RD1D), .RD2(RD2D), .WE3(RegWriteW), .WD3(ResultW)); 
	extend ext(.ImmSrc(ImmSrcD), .ImmExt(ImmExtD), .Instr(InstrD[31:7]));
	ID_EX_pipe ID_EX_p(.clk(clk), .reset(reset), .CLR(FlushE), .RD1D(RD1D), .RD2D(RD2D), .PCD(PCD), .ImmExtD(ImmExtD), .PCPlus4D(PCPlus4D), .RdD(InstrD[11:7]), .Rs1D(InstrD[19:15]), .Rs2D(InstrD[24:20]), .ALUControlD(ALUControlD), .ResultSrcD(ResultSrcD), .RegWriteD(RegWriteD), .MemWriteD(MemWriteD), .JumpD(JumpD), .BranchD(BranchD), .ALUSrcD(ALUSrcD), .RD1E(RD1E), .RD2E(RD2E), .PCE(PCE), .ImmExtE(ImmExtE), .PCPlus4E(PCPlus4E), .RdE(RdE), .Rs1E(Rs1E), .Rs2E(Rs2E), .ALUControlE(ALUControlE), .ResultSrcE(ResultSrcE), .RegWriteE(RegWriteE), .MemWriteE(MemWriteE), .JumpE(JumpE), .BranchE(BranchE), .ALUSrcE(ALUSrcE));
	// Execute Stage
	assign PCSrcE = (ZeroE & BranchE) | JumpE;
	mux4to1_32Bit Forwarding_AE_Mux(.selec(ForwardAE), .in0(RD1E), .in1(ResultW), .in2(ALUResultM), .in3(), .out(SrcAE));
	mux4to1_32Bit Forwarding_BE_Mux(.selec(ForwardBE), .in0(RD2E), .in1(ResultW), .in2(ALUResultM), .in3(), .out(WriteDataE));
	mux2to1_32Bit extMux(.A(WriteDataE), .B(ImmExtE), .selec(ALUSrcE), .result(SrcBE));
	fulladder32Bit PCTargetAdd(.a(PCE), .b(ImmExtE), .y(PCTargetE), .cin(1'b0), .cout());
	ALU_32Bit alu(.a(SrcAE), .b(SrcBE), .ALUControl(ALUControlE), .Zero(ZeroE), .y(ALUResultE));
	EX_MEM_pipe EX_MEM_p(.clk(clk), .reset(reset), .ALUResultE(ALUResultE), .WriteDataE(WriteDataE), .PCPlus4E(PCPlus4E), .RdE(RdE), .ResultSrcE(ResultSrcE), .MemWriteE(MemWriteE), .RegWriteE(RegWriteE), .ALUResultM(ALUResultM), .WriteDataM(WriteDataM), .PCPlus4M(PCPlus4M), .RdM(RdM), .ResultSrcM(ResultSrcM), .RegWriteM(RegWriteM), .MemWriteM(MemWriteM));
	// Memory Stage
	dataMemory dmem(.A(ALUResultM), .RD(ReadDataM), .WD(WriteDataM), .WE(MemWriteM), .CLK(clk));
	MEM_WB_pipe MEM_WB_p(.clk(clk), .reset(reset), .ALUResultM(ALUResultM), .ReadDataM(ReadDataM), .PCPlus4M(PCPlus4M), .RdM(RdM), .RegWriteM(RegWriteM), .ResultSrcM(ResultSrcM), .ALUResultW(ALUResultW), .ReadDataW(ReadDataW), .PCPlus4W(PCPlus4W), .RdW(RdW), .ResultSrcW(ResultSrcW), .RegWriteW(RegWriteW));
	mux4to1_32Bit resultMux(.selec(ResultSrcW), .in0(ALUResultW), .in1(ReadDataW), .in2(PCPlus4W), .in3(32'bx), .out(ResultW));
	
	// Hazard Unit
	HazardUnit HUnit(.Rs1E(Rs1E), .Rs2E(Rs2E), .RdM(RdM), .RdW(RdW), .RegWriteM(RegWriteM), .RegWriteW(RegWriteW), .ForwardAE(ForwardAE), .ForwardBE(ForwardBE), .Rs1D(InstrD[19:15]), .Rs2D(InstrD[24:20]), .RdE(RdE), .ResultSrcE_0(ResultSrcE[0]), .StallF(StallF), .StallD(StallD), .FlushE(FlushE), .PCSrcE(PCSrcE), .FlushD(FlushD));
	
	assign DataAdr = ALUResultW; // Địa chỉ bộ nhớ cần ghi
	
endmodule
