`default_nettype none
// start_tile + k_len
//
// Feeder tự:
// - rd_fire_all
// - k_cnt
// - first
// - last

//
// Controller
//			|
// 		Feeder_start --> IFMAP, Weight
//			|
// 		psm_clr --> PSM
// 		|
// 		|
// 		<--sa_tile_done -- SA
//			|
// 		drain_start --> PSM
// 		|
// 		<--capture_done --> PSM
// 		|
// 		|
//			Done

// Notice
// S_IDLE
//  |
//  | i_start = 1
//  v
//S_LOAD
//  | i_stream = 0: o_psm_clr, nạp bias vào PE rồi phát o_feeder_start
//  | i_stream = 1: vào thẳng S_COMPUTE
//  v
//S_COMPUTE
//  |
//  | o_drain_start  = 1 pulse: PSM tự xả
//  |   i_stream = 0: khi i_sa_tile_done = 1 và i_drain_free = 1
//  |   i_stream = 1: khi i_pass_out = 1, bộ phát tile trong conv1d_tile_top quyết định lúc dịch
//  |
//  +--> i_stream = 1 và còn tile (i_more): ở lại S_COMPUTE
//  |
//  | (i_issue = 1 lúc nào trong S_COMPUTE thì phát o_feeder_start lúc đó: tile sau
//  |  vào mảng không chờ tile trước tính xong. i_stream = 1 thì tile đầu cũng đi đường này)
//  v
//S_DRAIN
//  |
//  | i_psm_capture_done = 1
//  v
//S_DONE
//  | done = 1
//  |
//  | i_start = 0
//  v
//S_IDLE

module cnn_control_fsm (
	input wire i_clk,
	input wire i_reset,
	input wire i_start,
	
	// Completion
	input wire i_sa_tile_done,
	input wire i_psm_capture_done,
	input wire i_preload_done,
	
	// Chạy liên tiếp (conv): bỏ preload, bộ phát tile trong conv1d_tile_top quyết định lúc tile sau vào mảng
	input wire i_stream,
	input wire i_issue,		// xung: cho tile kế tiếp vào mảng
	input wire i_more,		// sau tile đang tính vẫn còn tile trong mảng hoặc đang chờ
	input wire i_drain_free,	// PSM và phần sau nó đã rảnh, được xả tile mới
	input wire i_pass_out,		// i_stream = 1: lượt dịch bắt đầu ở chu kỳ này có tile để xả
	output wire o_drain_start,	// PSM bắt đầu xả tile vừa tính xong
	
	// Feeder
	output reg o_feeder_start,
	
	// PSM
	output reg o_psm_clr,
	// PSM tự đếm sô lân dịch
	output reg o_preload_start,
	
	// status
	output reg busy,
	output reg done,
	
	output wire[2:0] state_dbg
);
	localparam S_IDLE = 3'd0;
	localparam S_LOAD = 3'd1;
	localparam S_COMPUTE = 3'd2;
	localparam S_DRAIN = 3'd3;
	localparam S_DONE = 3'd4;
	localparam S_PRE_KICK = 3'd5; // Phát xung preload_start cho PSM
	localparam S_PRE_WAIT = 3'd6; // Chờ PSM dịch xong ac lần
	
	reg[2:0] state;
	
	assign state_dbg = state;
	
	reg done_wait;	// tile đã tính xong nhưng phần sau chưa rảnh
	assign o_drain_start = (state == S_COMPUTE) && (i_stream ? i_pass_out : ((i_sa_tile_done || done_wait) && i_drain_free));
	
	always @(posedge i_clk or posedge i_reset) begin
		if(i_reset) begin
			state <= S_IDLE;
			done_wait <= 1'b0;
			
			o_feeder_start <= 1'b0;
			o_psm_clr <= 1'b0;
			o_preload_start <= 1'b0;

			busy <= 1'b0;
			done <= 1'b0;
		end else begin
			o_feeder_start <= 1'b0;
			o_psm_clr <= 1'b0;
			o_preload_start <= 1'b0;
			
			busy <= 1'b0;
			done <= 1'b0;
			
			case(state)
				S_IDLE: begin
					busy <= 1'b0;
					if(i_start) begin
						state <= S_LOAD;
						busy <= 1'b1;
					end
				end
				
				S_LOAD: begin
					busy <= 1'b1;
					if(i_stream) begin
						state <= S_COMPUTE;
					end else begin
						// psm_clr: PSM chốt active_cols của tile sắp preload
						o_psm_clr <= 1'b1;
						state <= S_PRE_KICK;
					end
				end

				S_PRE_KICK: begin
					busy <= 1'b1;
					o_preload_start <= 1'b1;
					state <= S_PRE_WAIT;
				end
				
				S_PRE_WAIT: begin
					busy <= 1'b1;
					// Shadow đã chứa giá trị khởi tạo thì mới cho feeder chạy
					if(i_preload_done)begin
						o_feeder_start <= 1'b1;
						state <= S_COMPUTE;
					end
				end

				S_COMPUTE: begin
					busy <= 1'b1;
					
					if(i_issue) o_feeder_start <= 1'b1;
					
					// Feeder + SA tự chạy bằng metadata
					if(o_drain_start) begin
						done_wait <= 1'b0;
						if(!(i_stream && i_more)) state <= S_DRAIN;
					end else if(i_sa_tile_done && !i_stream) begin
						done_wait <= 1'b1;
					end
				end
				
				S_DRAIN: begin
					busy <= 1'b1;
					
					if(i_psm_capture_done) begin
						state <= S_DONE;
					end
				end
				
				S_DONE: begin
					busy <= 1'b0;
					done <= 1'b1;
					
					if(!i_start) begin
						state <= S_IDLE;
					end
				end
				
				default: begin
					state <= S_IDLE;
				end
			endcase
		end
	end
endmodule
 
`default_nettype wire
