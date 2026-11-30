module HazardUnit(
	// Forwarding
	input wire [4:0] Rs1E, Rs2E, RdM, RdW, 
	input RegWriteM, RegWriteW,
	output reg[1:0] ForwardAE, ForwardBE,

	// Stalling
	input wire[4:0] Rs1D, Rs2D, RdE,
	input ResultSrcE_0,
	output reg StallF, StallD, FlushE,
	
	// Control hazards
	input PCSrcE,
	output reg FlushD
);
	reg lwStall;
	// always@(*): Khối mạch tổ hợp.
	// Ex: ngay giữa chu kỳ xung CLK, nếu có thay đổi đột ngột thì đầu ra cũng thay đổi theo.

	always @(*) begin
		// Forwarding (Data Hazard Solve)
		if(((Rs1E == RdM) && RegWriteM) && (Rs1E != 5'b0)) begin
			ForwardAE = 2'b10;
		end else if (((Rs1E == RdW) && RegWriteW) && (Rs1E != 5'b0)) begin
			ForwardAE = 2'b01;
		end else begin 
			ForwardAE = 2'b00;
		end
		
		if(((Rs2E == RdM) && RegWriteM) && (Rs2E != 5'b0)) begin
			ForwardBE = 2'b10;
		end else if (((Rs2E == RdW) && RegWriteW) && (Rs2E != 5'b0)) begin
			ForwardBE = 2'b01;
		end else begin 
			ForwardBE = 2'b00;
		end
		
		// Stalling (RAW Hazard Solve)
		lwStall = ((Rs1D == RdE) || (Rs2D == RdE)) && ResultSrcE_0; // all instruction dependent lw instruction -> Stall
		StallF = lwStall;
		StallD = lwStall;
		FlushE = lwStall | PCSrcE;
		
		// control hazard
		FlushD = PCSrcE;
	end
endmodule
