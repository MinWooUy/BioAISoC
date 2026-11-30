module mux2to1(
	input selec,
	input A, B,
	output result
);
	wire and0, and1;
	
	assign and0 = A & ~selec;
	assign and1 = B & selec;
	
	assign result = and0 | and1;

endmodule
