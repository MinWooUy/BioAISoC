module mux4to1_32Bit(
	input wire[1:0] selec,
	input wire[31:0] in0, in1, in2, in3,
	output wire[31:0] out 
);

	genvar i;
	generate
		for(i = 0; i < 32; i = i + 1) begin: loopm
			mux4to1 m(.selec(selec), .in0(in0[i]), .in1(in1[i]), .in2(in2[i]), .in3(in3[i]), .out(out[i]));
		end
	endgenerate

endmodule
