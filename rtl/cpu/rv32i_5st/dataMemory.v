module dataMemory(
	input wire[31:0] A, WD,
	input WE, CLK,
	output wire[31:0] RD
);
	reg[31:0] RAM[63:0];
	
	assign RD = RAM[A[31:2]];
	
	always @(posedge CLK)
		if(WE)
			RAM[A[31:2]] <= WD;
endmodule
