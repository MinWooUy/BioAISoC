module EX_MEM_pipe(
	input clk, reset,

	// From Datapath (E Stage)
	input wire[31:0] ALUResultE, WriteDataE, PCPlus4E,
	input wire[4:0] RdE,
	
	// From Control signal (E Stage)
	input wire[1:0] ResultSrcE,
	input MemWriteE, RegWriteE,
	
	// To Datapath (MEM Stage)
	output reg[31:0] ALUResultM, WriteDataM, PCPlus4M,
	output reg[4:0] RdM,
	
	// To Contro signal (MEM Stage)
	output reg[1:0] ResultSrcM,
	output reg RegWriteM, MemWriteM
);
	always @(posedge clk or posedge reset)
		if(reset) begin
			ALUResultM <= 32'b0; 
			WriteDataM <= 32'b0;
			PCPlus4M <= 32'b0;
			
			RdM <= 5'b0;
			
			ResultSrcM <= 2'b0;
			RegWriteM <= 1'b0;
			MemWriteM <= 1'b0;
		end else begin
			ALUResultM <= ALUResultE; 
			WriteDataM <= WriteDataE;
			PCPlus4M <= PCPlus4E;
			
			RdM <= RdE;
			
			ResultSrcM <= ResultSrcE;
			RegWriteM <= RegWriteE;
			MemWriteM <= MemWriteE;
		end
endmodule
