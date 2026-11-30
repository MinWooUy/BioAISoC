module MEM_WB_pipe(
	input clk, reset,

	// From Datapath (Memory Stage)
	input wire[31:0] ALUResultM, ReadDataM, PCPlus4M,
	input wire[4:0] RdM,
	
	// From Control signal (Memory Stage)
	input RegWriteM,
	input wire[1:0] ResultSrcM,
	
	// To Datapath (Writeback Stage)
	output reg[31:0] ALUResultW, ReadDataW, PCPlus4W,
	output reg[4:0] RdW,
	
	// To Control signal (Writeback Stage)
	output reg[1:0] ResultSrcW,
	output reg RegWriteW
);
	always @(posedge clk or posedge reset)
		if(reset) begin
			ALUResultW <= 32'b0;
			ReadDataW <= 32'b0;
			PCPlus4W <= 32'b0;
			RdW <= 5'b0;
			
			ResultSrcW <= 2'b0;
			RegWriteW <= 1'b0;
		end else begin
			ALUResultW <= ALUResultM;
			ReadDataW <= ReadDataM;
			PCPlus4W <= PCPlus4M;
			RdW <= RdM;
			
			ResultSrcW <= ResultSrcM;
			RegWriteW <= RegWriteM;
		end

endmodule
