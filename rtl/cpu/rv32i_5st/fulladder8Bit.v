module fulladder8Bit(
	input wire[7:0] A, B,
	input cin, 
	output cout,
	output wire[7:0] Sum
);
	wire c0, c1, c2, c3, c4, c5, c6;
	fulladder FA0(.a(A[0]), .b(B[0]), .c_in(cin), .c_out(c0), .sum(Sum[0]));
	fulladder FA1(.a(A[1]), .b(B[1]), .c_in(c0), .c_out(c1), .sum(Sum[1]));
	fulladder FA2(.a(A[2]), .b(B[2]), .c_in(c1), .c_out(c2), .sum(Sum[2]));
	fulladder FA3(.a(A[3]), .b(B[3]), .c_in(c2), .c_out(c3), .sum(Sum[3]));
	fulladder FA4(.a(A[4]), .b(B[4]), .c_in(c3), .c_out(c4), .sum(Sum[4]));
	fulladder FA5(.a(A[5]), .b(B[5]), .c_in(c4), .c_out(c5), .sum(Sum[5]));
	fulladder FA6(.a(A[6]), .b(B[6]), .c_in(c5), .c_out(c6), .sum(Sum[6]));
	fulladder FA7(.a(A[7]), .b(B[7]), .c_in(c6), .c_out(cout), .sum(Sum[7]));
endmodule
