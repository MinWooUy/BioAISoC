module registerFile(
	input wire[4:0] A1, A2, A3, 
	input wire[31:0] WD3,
	input WE3, CLK, reset,
	output wire[31:0] RD1, RD2
);

	reg[31:0] rf[31:0];
	integer i;
	
	// Nếu là thanh ghi x0 thì giá trị là 0
	// Nếu địa chỉ đọc trùng với địa chỉ cho phép ghi --> Internal Forwading
	// Đọc từ mảng thanh ghi bình thường.
	
	assign RD1 = (A1 == 5'b0) ? 32'b0 : (WE3 && (A1 == A3)) ? WD3 : rf[A1];
	assign RD2 = (A2 == 5'b0) ? 32'b0 : (WE3 && (A2 == A3)) ? WD3 : rf[A2];
	
	always @(posedge CLK) begin
		if(reset)
			for(i = 0; i < 32; i = i + 1) rf[i] <= 32'b0;
		else if(WE3 && (A3 != 5'b0)) begin		// Khong cho phep ghi vao x0
			rf[A3] <= WD3;
		end
	end

endmodule
