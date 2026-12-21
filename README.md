# BioAISoC

SoC AI cho tín hiệu y sinh (ECG, PPG): CPU RISC-V, bus AXI và bộ tăng tốc CNN1D cấu hình được theo từng lớp.
Kèm mô hình tự huấn luyện và mô hình hiệu năng để chọn cấu hình phần cứng (DSE).

## Cây thư mục

| Thư mục | Nội dung |
|---|---|
| `rtl/accel/cnn1d/` | Bộ tăng tốc CNN1D, testbench, top cho DE10-Lite. Giao thức UART: [comm/README.md](rtl/accel/cnn1d/comm/README.md) |
| `rtl/cpu/rv32i_5st/` | CPU RISC-V 5 tầng pipeline |
| `host/` | Chương trình PC chạy mạng trên board qua UART |
| `ml/` | Huấn luyện, lượng tử hóa, xuất mô hình: [ml/README.md](ml/README.md) |
| `model/` | Bản C khớp từng bit, mô hình chu kỳ và DSE: [model/README.md](model/README.md) |
| `common/` | Gỡ lỗi (so bản C, RTL, board theo từng lớp) và vẽ hình: [common/README.md](common/README.md) |
| `scripts/` | Chạy mô hình hiệu năng, tổng hợp sky130, lấy dữ liệu |
| `docs/` | Đặc tả: [docs/README.md](docs/README.md) |
| `results/` | Kết quả chạy board và chất lượng mô hình: [results/README.md](results/README.md) |
| `config/`, `dse/`, `fpga/`, `sim/`, `sw/`, `rtl/{bus,common,mem,periph,soc}/` | Chưa có mã, README ghi dự định |

## Chạy nhanh

```bash
bash scripts/run_perf.sh                              # chọn cấu hình mảng PE
rtl/accel/cnn1d/sim/run_tb.sh all                     # 27 testbench (ModelSim; thêm --iverilog để dùng Icarus)
python host/ecg_layer_host.py COM4 --baud 1500000 --export ml/export/ecg_v1   # chạy trên DE10-Lite
python host/ecg_layer_host.py COM4 --baud 1500000 --export ml/export/ecg_v1 --all # chạy hết các nhịp
python host/ecg_layer_host.py COM4 --baud 1500000 --model ppg --export ml/export/ppg_v1 --all # chạy ppg

iverilog -g2001 -Wall -o /tmp/cnn1d_csr.vvp rtl/accel/cnn1d/wrapper/cnn1d_csr.v # Kiểm tra cú pháp và cảnh báo 1 module
tb/tb_cnn1d_csr.v && vvp /tmp/tb_csr.vvp # Chạy mô phỏng
vlib work; vlog rtl/accel/cnn1d/wrapper/cnn1d_csr.v rtl/accel/cnn1d/tb/tb_cnn1d_csr.v; vsim -do "add wave -r /*; run -all; wave zoom full" work.tb_cnn1d_csr # Xem sóng bằng model Sim -> tự nạp toàn bộ sóng, chạy xong toàn bộ test và zoom vừa màn hình

```

Nguồn gốc mã: [docs/origin.md](docs/origin.md).
