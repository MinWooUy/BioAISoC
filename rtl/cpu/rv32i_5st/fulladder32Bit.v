module fulladder32Bit(
	input wire[31:0] a,b,
	input cin,
	output cout,
	output wire[31:0] y
);
	wire c8, c16, c24;

	fulladder8Bit FA0(.A(a[7:0]), .B(b[7:0]), .cout(c8), .cin(cin), .Sum(y[7:0]));
	fulladder8Bit FA1(.A(a[15:8]), .B(b[15:8]), .cout(c16), .cin(c8), .Sum(y[15:8]));
	fulladder8Bit FA2(.A(a[23:16]), .B(b[23:16]), .cout(c24), .cin(c16), .Sum(y[23:16]));
	fulladder8Bit FA3(.A(a[31:24]), .B(b[31:24]), .cout(cout), .cin(c24), .Sum(y[31:24]));

endmodule
