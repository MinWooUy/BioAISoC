module PC(
	input wire[31:0] PCNext,
	input CLK, reset, EN,
	output reg[31:0] PC
);

	always @(posedge CLK or posedge reset) begin
		if(reset) PC <= 32'b0;
		else if(EN) PC <= PCNext;
	end
	
endmodule
