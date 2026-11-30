module fulladder(
	input a, b, c_in,
	output sum, c_out
);
	wire w1;
	
	assign w1 = a ^ b;
	assign sum = w1 ^ c_in;
	
	assign c_out = (b & c_in) | (a & c_in) | (a & b);

endmodule
