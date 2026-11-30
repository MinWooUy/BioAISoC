module mux2to1_32Bit (
	input selec,
	input wire[31:0] A, B,
	output wire[31:0] result
);
	genvar i;
	generate 
		for(i = 0; i < 32; i = i + 1) begin:loopmx
			mux2to1 m(.selec(selec), .A(A[i]), .B(B[i]), .result(result[i]));
		end
	endgenerate
endmodule
