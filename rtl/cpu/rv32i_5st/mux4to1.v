module mux4to1(
	input wire[1:0] selec,
	input in0,
	input in1,
	input in2,
	input in3,
	output out
);
	wire s1, s0;
	wire and0, and1, and2, and3;
	
	assign s1 = selec[1];
	assign s0 = selec[0];

	assign and0 = ~s1 & ~s0 & in0;
	assign and1 = ~s1 & s0 & in1;
	assign and2 = s1 & ~s0 & in2;
	assign and3 = s1 & s0 & in3;
	
	assign out = and0 | and1 | and2 | and3;
endmodule
