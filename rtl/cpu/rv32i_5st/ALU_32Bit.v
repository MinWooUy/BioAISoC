module ALU_32Bit(
	input wire[31:0] a, b,
	input wire[2:0] ALUControl,
	
	output Zero,
	output wire[31:0] y
);
	wire[31:0] resultAnd, resultOr, resultAddSub, resultSub, resultMuxSrc, resultZero, resultSlt;
	wire r0,r1,r2,r3,r4, cout;
	
	assign resultAnd = a & b;
	assign resultOr = a | b;
	
	mux2to1_32Bit muxSrcA(.selec(ALUControl[0]), .A(b), .B(~b), .result(resultMuxSrc));
	fulladder32Bit add_Sub(.y(resultAddSub), .a(a), .b(resultMuxSrc), .cin(ALUControl[0]), .cout(cout));
	
	assign resultSlt = {31'b0, resultAddSub[31]};
	
	assign r0 = ~ALUControl[2] & ~ALUControl[1] & ~ALUControl[0]; // add - 000
	assign r1 = ~ALUControl[2] & ~ALUControl[1] & ALUControl[0];	// sub - 001
	assign r2 = ALUControl[2] & ~ALUControl[1] & ALUControl[0];	// slt - 101
	assign r3 = ~ALUControl[2] & ALUControl[1] & ALUControl[0]; // or - 011
	assign r4 = ~ALUControl[2] & ALUControl[1] & ~ALUControl[0]; // and - 010
	
	assign y = ({32{r0}}	& resultAddSub) | ({32{r1}} & resultAddSub) | ({32{r2}} & resultSlt) | ({32{r3}} & resultOr) | ({32{r4}} & resultAnd);
	
	assign Zero = ~(|y); // Or 32 bit y lại với nhau, nếu là 0 hết thì zero lên 1. 
endmodule
