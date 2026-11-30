# config — nguồn thông số phần cứng duy nhất

Đặt ở đây các thông số dùng chung (Ru, Cu, K_max, độ rộng bit, f_clk, kích thước bộ nhớ...).
Mục tiêu: RTL (parameter/package), `model/c_ref/include/hw_contract.h` và
`model/perf/include/hw_presets.h` đều được sinh ra từ file ở đây, để DSE và RTL không lệch nhau.
Hiện chưa có generator: các giá trị vẫn nằm rời ở RTL và model/.
