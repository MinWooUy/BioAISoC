`default_nettype none
// Note với phiên bản hiện tại:
// 
// Controller phải đảm bảo: 1 <= i_active_cols <= ARRAY_COLS và T_capture = active_cols
//
// Bias luôn vào PE qua chuỗi shadow và được cộng bằng accumulator. PSM chỉ chuyển dữ liệu, không cộng.
//
// i_stream = 0 (FC): preload và xả là hai lượt dịch riêng.
//   i_clr chốt số cột, i_preload_start nạp bias trong active_cols bước; i_drain_start xả trong active_cols bước.
//
// i_stream = 1 (conv): một lượt dịch ARRAY_COLS bước làm cả hai việc, bắt đầu bằng i_pass_start.
//   Cuối chuỗi (cột ARRAY_COLS-1) ra kết quả tile cũ, đầu chuỗi (cột 0) nhận bias của tile sắp vào mảng.
//   Lượt dịch có tile để xả thì i_drain_start bật cùng lúc; không có thì chỉ nạp bias.
//   Trong lúc dịch, mảng PE vẫn tính: accumulator đã lấy bias của nó từ trước.
//
// Mỗi cột đi qua hai nhịp, cột cuối trước, cột 0 sau cùng:
//   nhịp A: xin bias của cột
//   nhịp B: bias vừa về tới; chụp kết quả vào o_tile, dịch chuỗi shadow một bước
//
// Xả xong cột 0 --> o_tile_valid = 1, o_capture_done = xung 1 chu kỳ

module partial_sum_manager #(
	parameter ACC_W = 32,
	parameter ARRAY_ROWS = 3,
	parameter ARRAY_COLS = 3,
	parameter ROW_W = (ARRAY_ROWS <= 1) ? 1 : $clog2(ARRAY_ROWS + 1),
	parameter COL_W = (ARRAY_COLS <= 1) ? 1 : $clog2(ARRAY_COLS + 1)
)(
	input wire i_clk,
	input wire i_reset,
	
	// Control
	input wire i_clr,
	input wire i_drain_start,	// Xung: xả tile vừa tính xong (kích thước lấy ở i_active_rows/cols lúc này)
	input wire i_stream,		// 1: xả tile cũ và nạp bias tile sắp vào mảng trong cùng một lượt dịch
	input wire i_pass_start,	// Xung (i_stream = 1): bắt đầu một lượt dịch ARRAY_COLS bước
	output wire o_pass_tail,	// tile kế được vào mảng: lượt dịch sẽ xong trước khi PE đầu cần bias
	input wire i_preload_start, // Xung sau khi i_clr
	input wire i_preload_mode,	// 0: ZERO; 1: BIAS (phát chung cho mọi hàng)
	
	// Có ở mỗi chu kỳ sau o_bias_rd_en
	input wire [ACC_W-1:0] i_bias_rd_data,

	// Dynamic active tile size
	input wire [ROW_W-1:0] i_active_rows,
	input wire [COL_W-1:0] i_active_cols,
	
	// Mỗi hàng đưa vào 1 scan endpoint: scan_tap[row][active_cols-1]
	input wire [ARRAY_ROWS*ARRAY_COLS*ACC_W-1:0] i_scan_taps,

	// preload control
	output wire o_bias_rd_en, // Đọc bias RAM
	output wire o_preload_shift, // Shift preload data vào tile
	output wire [COL_W-1:0] o_bias_rd_idx, // Cột trong tile: ac-1...0
	output wire [ARRAY_ROWS*ACC_W-1:0] o_preload_vec, 

	// Tile result
	output reg [ARRAY_ROWS*ARRAY_COLS*ACC_W-1:0] o_tile,
	output reg o_tile_valid,
	output reg o_capture_done,
	output reg o_preload_done, // xung, sau lần dịch cuối

	// DRAIN (chiều đọc): stream mỗi lần dịch = 1 kênh x ARRAY_ROWS vị trí
	// Valid/ready: chuỗi shadow chỉ dịch khi được nhận (backpressure)
	input wire i_drain_ready,
	output wire o_drain_valid,
	output wire [COL_W-1:0] o_drain_idx,
	output wire [ARRAY_ROWS*ACC_W-1:0] o_drain_vec,
	output wire o_drain_shift	
);

	reg [COL_W-1:0] active_cols_q;	// số cột của tile đang preload
	reg pre_busy, pre_shift_q, pre_last_q;
	reg [COL_W-1:0] pre_idx;

	// Tile đang xả
	reg [ROW_W-1:0] drain_rows_q;
	reg [COL_W-1:0] drain_cols_q;
	reg out_q;					// lượt dịch này có tile để xả
	reg req_busy, shift_q;			// nhịp A còn cột phải xin; nhịp B đang có cột
	reg [COL_W-1:0] req_idx, shift_idx;	// cột ở nhịp A, cột ở nhịp B
	wire step_ready = i_drain_ready || !out_q;	// lượt chỉ nạp bias thì không phải chờ bên nhận
	wire drain_fire = shift_q && step_ready;
	wire req_fire = req_busy && (!shift_q || step_ready);

	assign o_bias_rd_en = (pre_busy | (req_fire & i_stream)) & i_preload_mode;
	assign o_bias_rd_idx = pre_busy ? (active_cols_q - 1'b1 - pre_idx) : req_idx;
	assign o_preload_shift = pre_shift_q;

	// Không nạp bias thì luôn bơm 0
	assign o_preload_vec = ((pre_shift_q || (shift_q && i_stream)) && i_preload_mode) ? {ARRAY_ROWS{i_bias_rd_data}} : {(ARRAY_ROWS*ACC_W){1'b0}};

	always @(posedge i_clk or posedge i_reset) begin
		if(i_reset) begin
			pre_busy <= 1'b0;
			pre_idx <= {COL_W{1'b0}};
			pre_shift_q <= 1'b0;
			pre_last_q <= 1'b0;
			o_preload_done <= 1'b0;
		end else begin
			pre_shift_q  <= pre_busy;
			pre_last_q <= pre_busy && (pre_idx == active_cols_q - 1'b1);
			o_preload_done <= pre_last_q;
			if(i_preload_start && !pre_busy) begin
				pre_busy <= 1'b1;
				pre_idx <= {COL_W{1'b0}};
			end else if(pre_busy) begin
				if(pre_idx == active_cols_q - 1'b1) pre_busy <= 1'b0;
				else pre_idx <= pre_idx + 1'b1;
			end
		end
	end

	// MUX scan endpoint
	wire [ARRAY_ROWS*ACC_W-1:0] scan_pe;
	
	scan_endpoint_mux #(
		.ACC_W(ACC_W),
		.ARRAY_ROWS(ARRAY_ROWS),
		.ARRAY_COLS(ARRAY_COLS),
		.COL_W(COL_W)
	) u_scan_endpoint_mux(
		.i_scan_taps(i_scan_taps),
		.i_active_cols(i_stream ? ARRAY_COLS[COL_W-1:0] : drain_cols_q),
		.o_scan_pe(scan_pe)
	);
	
	// Mỗi lần bắt tay = chụp vào o_tile + đẩy ra stream + dịch chuỗi đúng 1 lần.
	// o_drain_vec là tổng của mảng PE, đã có bias. Cột không dùng của tile lẻ không đưa ra stream.
	assign o_drain_valid = shift_q && out_q && (shift_idx < drain_cols_q);
	assign o_drain_idx = shift_idx;
	assign o_drain_vec = scan_pe;
	assign o_drain_shift = drain_fire;
	// Bias cột cuối cùng tới nơi 3 chu kỳ sau nhịp A của cột 1, vừa kịp phép nhân đầu tiên của tile kế
	assign o_pass_tail = !(req_busy && (req_idx > 1));

	integer r, c;
	
	always @(posedge i_clk or posedge i_reset) begin
		if(i_reset) begin
			active_cols_q <= {COL_W{1'b0}};
			drain_rows_q <= {ROW_W{1'b0}};
			drain_cols_q <= {COL_W{1'b0}};
			out_q <= 1'b0;
			req_busy <= 1'b0;
			shift_q <= 1'b0;
			req_idx <= {COL_W{1'b0}};
			shift_idx <= {COL_W{1'b0}};
			
			o_tile <= {(ARRAY_ROWS*ARRAY_COLS*ACC_W){1'b0}};
			o_tile_valid <= 1'b0;
			o_capture_done <= 1'b0;
		end else begin
			o_capture_done <= 1'b0;
			
			if(i_clr) active_cols_q <= i_active_cols;
			
			// Nhịp A
			if(i_drain_start || i_pass_start) begin
				req_busy <= 1'b1;
				req_idx <= (i_stream ? ARRAY_COLS[COL_W-1:0] : i_active_cols) - 1'b1;
				out_q <= i_drain_start;
				if(i_drain_start) begin
					drain_rows_q <= i_active_rows;
					drain_cols_q <= i_active_cols;
					o_tile <= {(ARRAY_ROWS*ARRAY_COLS*ACC_W){1'b0}};
					o_tile_valid <= 1'b0;
				end
			end else if(req_fire) begin
				if(req_idx == {COL_W{1'b0}}) req_busy <= 1'b0;
				else req_idx <= req_idx - 1'b1;
			end
			
			// Nhịp B
			if(req_fire) begin
				shift_q <= 1'b1;
				shift_idx <= req_idx;
			end else if(step_ready) begin
				shift_q <= 1'b0;
			end
			
			if(drain_fire) begin
				// Tất cả active row capture song song
				// Dùng chỉ số hằng (r, c) và so sánh cột: nếu ghi bằng chỉ số biến, bộ tổng hợp
				// coi cột có thể tràn sang hàng khác và thêm mux thừa.
				for(r = 0; r < ARRAY_ROWS; r = r + 1) begin
					for(c = 0; c < ARRAY_COLS; c = c + 1) begin
						if(out_q && (r < drain_rows_q) && (c < drain_cols_q) && (shift_idx == c))
							o_tile[(r*ARRAY_COLS + c)*ACC_W +: ACC_W] <= scan_pe[r*ACC_W +: ACC_W];
					end
				end
				
				// Cột cuối cùng
				if(out_q && shift_idx == {COL_W{1'b0}}) begin
					o_tile_valid <= 1'b1;
					o_capture_done <= 1'b1;
				end
			end
		end
	end

endmodule
`default_nettype wire
