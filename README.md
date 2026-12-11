# BioAISoC

SoC AI cho tín hiệu y sinh (ECG, PPG): CPU RISC-V + bus AXI + bộ tăng tốc CNN1D,
kèm model tự huấn luyện và mô hình thời gian phần cứng để khám phá không gian thiết kế (DSE) và đánh giá PPA.

## Cây thư mục

```
config/            nguồn thông số phần cứng duy nhất (sinh RTL params, hw_contract.h, hw_presets.h)
rtl/
  accel/cnn1d/     bộ tăng tốc CNN1D (từ dự án môn học, giữ lịch sử)
  cpu/rv32i_5st/   CPU RISC-V 5 tầng pipeline
  bus/axi/         AXI4-Lite, AXI4 master/DMA, interconnect
  periph/          uart, timer, gpio
  mem/             SRAM/ROM
  common/          fifo, đồng bộ, package
  soc/             soc_top, giải mã địa chỉ
fpga/de10_lite/    top wrapper, ràng buộc cho board
sim/               unit/, accel/, soc/, vectors/
sw/                firmware: bsp/, drivers/, apps/
host/              công cụ PC qua UART
ml/                huấn luyện: ecg/, ppg/, quant/, export/
model/             c_ref/ (golden bit-exact), perf/ (tile planner + mô hình thời gian), common/ (debug.h, in bảng), test/
dse/               quét cấu hình, kết quả PPA
docs/              spec, memory map, quyết định thiết kế
results/           chỉ giữ tóm tắt
```

Nguồn gốc từng thư mục và các phụ thuộc còn treo: [docs/origin.md](docs/origin.md).
