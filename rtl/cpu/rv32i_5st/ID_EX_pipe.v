module ID_EX_pipe(
	input clk, reset, CLR,

	// From Datapath (D Stage)
	input [31:0] RD1D, RD2D, PCD, ImmExtD, PCPlus4D,
	input [4:0] RdD, Rs1D, Rs2D,
	
	// From Control Unit (D Stage)
	input wire[2:0] ALUControlD,
	input wire[1:0] ResultSrcD,
	input RegWriteD, MemWriteD, JumpD, BranchD, ALUSrcD,
	
	// To Datapath (E Stage)
	output reg[31:0] RD1E, RD2E, PCE, ImmExtE, PCPlus4E,
	output reg[4:0] RdE, Rs1E, Rs2E,
	
	// To Control signal (E Stage)
	output reg[2:0] ALUControlE,
	output reg[1:0] ResultSrcE,
	output reg RegWriteE, MemWriteE, JumpE, BranchE, ALUSrcE
); 
	always @(posedge clk or posedge reset)
		if(reset) begin
			// Reset datapath
			RD1E <= 32'b0;
			RD2E <= 32'b0;
			PCE <= 32'b0;
			RdE <= 5'b0;
			Rs1E <= 5'b0;
			Rs2E <= 5'b0;
			ImmExtE <= 32'b0;
			PCPlus4E <= 32'b0;
			
			// Reset control signal
			RegWriteE <= 1'b0;
			MemWriteE <= 1'b0;
			JumpE <= 1'b0;
			BranchE <= 1'b0;
			ALUSrcE <= 1'b0;
			ResultSrcE <= 2'b0;
			ALUControlE <= 3'b0;
		
		end else if(CLR) begin
			RD1E <= 32'b0;
			RD2E <= 32'b0;
			PCE <= 32'b0;
			RdE <= 5'b0;
			Rs1E <= 5'b0;
			Rs2E <= 5'b0;
			ImmExtE <= 32'b0;
			PCPlus4E <= 32'b0;
			
			// Reset control signal
			RegWriteE <= 1'b0;
			MemWriteE <= 1'b0;
			JumpE <= 1'b0;
			BranchE <= 1'b0;
			ALUSrcE <= 1'b0;
			ResultSrcE <= 2'b0;
			ALUControlE <= 3'b0;
			
		end else begin
			RD1E <= RD1D;
			RD2E <= RD2D;
			PCE <= PCD;
			RdE <= RdD;
			Rs1E <= Rs1D;
			Rs2E <= Rs2D;
			ImmExtE <= ImmExtD;
			PCPlus4E <= PCPlus4D;
			
			RegWriteE <= RegWriteD;
			MemWriteE <= MemWriteD;
			JumpE <= JumpD;
			BranchE <= BranchD;
			ALUSrcE <= ALUSrcD;
			ResultSrcE <= ResultSrcD;
			ALUControlE <= ALUControlD;
		end

endmodule
