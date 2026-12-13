# Lỗi đã biết và việc cần tích hợp

Cập nhật 2026-12-13, đối chiếu với RTL trong repo.

## Đang mở

1. **Chạy nối tiếp nhiều lớp chưa nối vào top.** `top/cnn_pipeline_controller.v` và `mem/layer_config_ram.v` đã có
   testbench riêng nhưng chưa nối vào `layer_core.v`. Các lệnh `11`–`14` mới giữ chỗ, board trả NACK 4.
   Bộ cấu hình hiện chỉ lưu tham số của lớp conv; cần thêm `flags`, `w_base`, `b_base` mới chạy được FC1, FC2.
2. **UART chỉ nhận từng lệnh một.** `layer_cmd_controller` chỉ nhận gói khi rảnh và không có hàng đợi.
   Không gửi lệnh mới khi chưa có trả lời.

## Đã xử lý

| Vấn đề cũ | Hiện tại |
|---|---|
| Trọng số không vừa một bank 16 384 byte | Cả mô hình ECG (23 408 byte) nằm trên hai bank: conv3 một bank, các lớp còn lại một bank. Chọn vị trí bằng `w_base`, `b_base` |
| Chưa thử baud cao trên board | Board 7×7 chạy 1 500 000 baud ngày 2026-11-24: 1 306 nhịp của 8 đoạn ghi khớp golden từng bit |
| `tb_uart_crc_top` dùng tham số cũ | Đã chuyển sang `ecg_accel_top` và giao thức lớp, 18 phép kiểm đều đạt |
