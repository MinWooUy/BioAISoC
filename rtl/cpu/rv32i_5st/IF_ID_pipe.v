module IF_ID_pipe(
	input clk, reset, EN, CLR,
	input [31:0] rd_IMEM_F, PCF, PCPlus4F,
	output reg[31:0] rd_IMEM_D, PCD, PCPlus4D
);
	always @(posedge clk or posedge reset)
		if(reset) begin
			rd_IMEM_D <= 32'b0;
			PCD <= 32'b0;
			PCPlus4D <= 32'b0;
		end else if(CLR) begin
			rd_IMEM_D <= 32'b0;
         PCD       <= 32'b0;
         PCPlus4D  <= 32'b0;

		end else if(EN) begin
			rd_IMEM_D <= rd_IMEM_F;
			PCD <= PCF;
			PCPlus4D <= PCPlus4F;
		end
endmodule
