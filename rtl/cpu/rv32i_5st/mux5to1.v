module mux5to1(
	input in0, in1, in2, in3, in4,
	input wire [2:0] selec,
	output y
);
	wire w0, w1, w2, w3, w4;
	assign w0 = in0 & ~selec[2] & ~selec[1] & ~selec[0];
	assign w1 = in1 & ~selec[2] & ~selec[1] & selec[0];
	assign w2 = in2 & ~selec[2] & selec[1] & ~selec[0];
	assign w3 = in3 & ~selec[2] & selec[1] & selec[0];
	assign w4 = in4 & selec[2] & ~selec[1] & ~selec[0];
	
	assign y = w0 | w1 | w2 | w3 | w4;
	
endmodule
