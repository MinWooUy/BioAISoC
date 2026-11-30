# sim

- `unit/`: testbench từng khối mới (bus, ngoại vi).
- `accel/`: kiểm thử bộ tăng tốc ở mức SoC (testbench gốc của cnn1d vẫn ở `rtl/accel/cnn1d/tb`).
- `soc/`: kiểm thử toàn SoC (CPU chạy firmware điều khiển bộ tăng tốc).
- `vectors/`: hex/golden do script sinh, không sửa tay.
