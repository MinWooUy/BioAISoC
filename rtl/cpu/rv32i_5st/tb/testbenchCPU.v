module testbenchCPU();
    reg clk;
    reg reset;

    pipelineCPU_top uut(
        .clk(clk),
        .reset(reset)
    );

    // Khởi động lại hệ thống trước khi chạy
    initial begin
		clk = 0; reset = 1; #22; reset = 0;
    end
	 
	 always begin
		clk = 1; #5; clk = 0; #5;
	 end

    // Kết quả ở mỗi xung CLK xuong
    always @(negedge clk) begin
        if (uut.dp.MemWriteM) begin // Cứ hễ CPU đòi ghi vào bộ nhớ là kiểm tra
            
            // Nếu ghi đúng số 25 vào ô nhớ 100 -> PASS
            if (uut.dp.ALUResultM === 32'd100 && uut.dp.WriteDataM === 32'd25) begin
                $display("==================================================");
                $display("   [PASS] CPU PIPELINED RISC - V TEST PASSED   ");
                $display("==================================================");
                $stop;
            end 
            // Bỏ qua bước ghi số 7 vào ô nhớ 96
            else if (uut.dp.ALUResultM !== 32'd96) begin
                $display("==================================================");
                $display("   [FAIL] CPU PIPELINED RISC - V TEST FAILED   ");
                $display("==================================================");
                $stop;
            end
        end
    end
endmodule