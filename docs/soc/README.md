# docs/soc — đưa CPU và bus vào BioAISoC

Lộ trình ghép CPU **Hazard3** và bus **AHB-Lite** với bộ tăng tốc CNN1D, bắt đầu **sau khi `cnn1d_wrapper` xong**,
kèm danh mục tài liệu tham khảo trong `ref/`.

Đã chốt từ trước (16/12/2026): CPU `hazard3_cpu_1port`, bus AHB-Lite, một SRAM chung cho lệnh và dữ liệu,
CNN1D Wrapper ở `0x5000_0000` (cửa sổ 256 KB), lỗi truy cập báo qua `IRQ_STATUS.ACCESS_ERR`, `HRESP` luôn bằng 0.
Đặc tả wrapper: `report/spec_rtl/Spec_1..4` (không commit).

## 1. Tài liệu tham khảo (`ref/`)

`ref/` không commit (đã thêm vào `.gitignore`): tài liệu của Arm không được phát hành lại,
nên giữ cả thư mục ngoài repo cho đồng bộ. Tải lại bằng lệnh ở cuối mục.

| File | Nội dung | Phiên bản | Trang | Giấy phép | Đọc khi |
|---|---|---|---:|---|---|
| `hazard3_v1.1.1.pdf` | Hazard3 Design Guide and Reference Manual | v1.1.1 (12/03/2026) | 86 | Apache-2.0 | Chương 2 (cấu hình, tích hợp), 3 (hành vi bus), 4 (CSR, ngắt) |
| `IHI0033C_amba_ahb_protocol_spec.pdf` | AMBA AHB Protocol Specification (AHB5 + AHB-Lite) | IHI 0033C | 104 | Arm AMBA Licence: dùng, chép để phát triển; **không phát hành lại** | Viết và kiểm `cnn1d_ahbl_if` |
| `IHI0024E_amba_apb_architecture_spec.pdf` | AMBA APB Protocol Specification | IHI 0024E | 48 | Như trên | Chỉ khi dùng cầu AHB → APB cho ngoại vi |
| `riscv-spec-20191213.pdf` | RISC-V Unprivileged ISA (RV32I, M, A, C, Zicsr, Zifencei) | 20191213 | 238 | CC BY 4.0 | Viết firmware, đọc mã máy |
| `riscv-privileged-20211203.pdf` | RISC-V Privileged Architecture (Machine ISA) | v1.12 | 155 | CC BY 4.0 | Ngắt, `mtvec`, `mie`, `wfi` |
| `riscv-debug-0.13.2.pdf` | RISC-V External Debug Support | 0.13.2 | 94 | CC BY 4.0 | Chỉ khi bật `DEBUG_SUPPORT` và có mạch nạp JTAG |

Các phiên bản RISC-V trên là đúng bản mà manual Hazard3 v1.1.1 dẫn tới (mục 1.2 "List of RISC-V Specifications").
Nguồn mã đối chiếu khi viết tài liệu này:

| Nguồn | Phiên bản | Giấy phép | Dùng gì |
|---|---|---|---|
| github.com/Wren6991/Hazard3, nhánh `stable` | tag `v1.1.1`, commit `8af9929` | Apache-2.0 | `hdl/` (lõi CPU), `example_soc/soc/` (SoC mẫu) |
| github.com/Wren6991/libfpga (submodule của Hazard3) | commit `9d50e12` | WTFPL | `busfabric/` (bộ chia, bộ phân xử, cầu APB), `mem/ahb_sync_sram.v`, `peris/uart/` |

Tải lại:

```bash
cd docs/soc/ref
curl -LO https://github.com/Wren6991/Hazard3/releases/download/v1.1.1/hazard3.pdf && mv hazard3.pdf hazard3_v1.1.1.pdf
curl -LO https://github.com/riscv/riscv-isa-manual/releases/download/Ratified-IMAFDQC/riscv-spec-20191213.pdf
curl -LO https://github.com/riscv/riscv-isa-manual/releases/download/Priv-v1.12/riscv-privileged-20211203.pdf
curl -L -o riscv-debug-0.13.2.pdf https://riscv.org/wp-content/uploads/2024/12/riscv-debug-release.pdf
curl -L -o IHI0033C_amba_ahb_protocol_spec.pdf https://documentation-service.arm.com/static/6141bf0d674a052ae36ca811
curl -L -o IHI0024E_amba_apb_architecture_spec.pdf https://documentation-service.arm.com/static/63fe2c1356ea36189d4e79f3
```

## 2. Điều kiện bắt đầu

Chỉ ghép CPU khi wrapper đã đứng được một mình, để lỗi nào xuất hiện sau đó chắc chắn nằm ở phần mới:

- `cnn1d_ahbl_if`, `icg_cell`, `cnn1d_wrapper` viết xong theo Spec 3, 4.
- `tb_cnn1d_wrapper` (BFM AHB-Lite) qua đủ 5 nhóm ca kiểm của Spec 4, kể cả một nhịp ECG trọn 6 lớp khớp golden.
- `conv1d_layer_top` không đổi.

## 3. Lộ trình

| Giai đoạn | Việc | Xong khi |
|---|---|---|
| **1. Đem mã về, chạy CPU một mình** | Chép mã nguồn (xem D1); cài toolchain (D7); testbench nhỏ: `hazard3_cpu_1port` + `ahb_sync_sram` nạp sẵn chương trình (`PRELOAD_FILE`) | Một chương trình C ghi chữ ký ra địa chỉ cố định, testbench đọc đúng |
| | Tổng hợp thử CPU + SRAM riêng trên 10M50 | Có số LE, M9K, Fmax thật của cấu hình đã chọn (hiện **chưa có**) |
| **2. `soc_top` trong mô phỏng** | Ghép CPU → `ahbl_splitter` → ROM, SRAM, ngoại vi, CNN1D Wrapper theo bản đồ địa chỉ; nối ngắt | Đọc `HW_ID` của wrapper từ C ra đúng giá trị |
| | Firmware C chạy một nhịp ECG theo luồng Spec 4 mục 3 (nạp trọng số, 6 lớp, `wfi` chờ ngắt) | 4 logit và nhãn khớp golden `ecg_v1`; ghi lại số chu kỳ cả nhịp, so với 114 939 của đường UART |
| **3. Nạp chương trình, đưa dữ liệu vào, ra kết quả** | Theo D4; UART để in kết quả (D5) | Từ PC gửi một nhịp, nhận lại nhãn qua UART trong mô phỏng |
| **4. Lên DE10-Lite** | Project Quartus mới cho `soc_top`, cùng 50 MHz | Chạy lại bộ 380 nhịp như lần đo trên board trước: khớp golden, ghi LE, M9K, Fmax, thời gian mỗi nhịp |
| **5. Chuyển cho PD chính thức** | ICG thật, SRAM macro sky130 | Theo kế hoạch ASIC (đang tạm dừng) |

Giai đoạn 1 làm song song với wrapper được: không đụng vào file nào của wrapper.

### 3.1. Nối wrapper vào bộ chia của libfpga

`ahbl_splitter` không phát `HSEL`: nó ép `HTRANS` của các cổng không được chọn về IDLE. Wrapper nhận như sau:

| Chân wrapper (Spec 3) | Nối với cổng `dst_*` của `ahbl_splitter` |
|---|---|
| `HSEL` | `1'b1` (bộ chia đã lọc bằng `HTRANS`) |
| `HADDR[17:0]` | `dst_haddr[17:0]` |
| `HTRANS`, `HWRITE`, `HSIZE`, `HWDATA` | cùng tên |
| `HREADY` (vào) | `dst_hready` |
| `HREADYOUT` (ra) | `dst_hready_resp` |
| `HRESP` | `dst_hresp` (luôn 0) |
| `HRDATA` | `dst_hrdata` |
| `o_irq` | `irq[0]` của Hazard3 |

Địa chỉ không thuộc vùng nào: bộ chia tự trả lỗi bus, CPU vào ngoại lệ. Truy cập sai bên trong wrapper vẫn chỉ bật `ACCESS_ERR`.

### 3.2. Phía Hazard3

- Cổng bus là AHB5, nhiều hơn AHB-Lite các chân `hexcl`, `hmaster`, `hexokay`. Một CPU thì làm như SoC mẫu: bỏ trống `hexcl`, `hmaster`, nối `hexokay = 1` (không có global monitor); bật hay tắt `EXTENSION_A` đều được (D2).
- `RESET_VECTOR` phải trỏ vào nơi có lệnh đầu tiên (ROM `0x0000_0000` hoặc SRAM, tùy D4). SoC mẫu dùng `0x0000_0040`.
- `RESET_REGFILE = 0` trên FPGA để tệp thanh ghi vào được M9K (manual mục 2.3).
- Không có mạch nạp JTAG thì đặt `DEBUG_SUPPORT = 0`: Hazard3 chỉ có DTM cho chân JTAG ngoài, ECP5 và Xilinx 7, không dùng được USB-Blaster của DE10-Lite.
- `clk_always_on` nối chung `clk`; `pwrup_ack` nối `pwrup_req`; `unblock_in` nối `unblock_out`; `fence_rdy = 1` (như SoC mẫu; ý nghĩa từng chân ở manual mục 2.5).

## 4. Điểm cần bạn quyết

| # | Điểm | Các lựa chọn | Số liệu để cân nhắc |
|---|---|---|---|
| D1 | Cách đưa mã về | (a) chép cố định vào `rtl/cpu/hazard3/`, `rtl/bus/ahbl/`, ghi commit nguồn vào `docs/origin.md`; (b) git submodule | (a) giống cách đã làm với `rv32i_5st`, Quartus và OpenLane đọc thẳng; (b) cập nhật dễ hơn nhưng clone phải `--recursive`. Cả hai phải giữ file giấy phép gốc |
| D2 | Cấu hình Hazard3 | RV32I / IMC / IMAC; có Zba, Zbb, Zbs không; `MUL_FAST` | Firmware chỉ cần nhân chia ít (vòng lặp nạp dữ liệu); C (lệnh nén) giảm cỡ chương trình. Số LE từng cấu hình phải đo ở giai đoạn 1 |
| D3 | Dung lượng ROM, SRAM | Ví dụ ROM 4 KB + SRAM 64 KB | 10M50 có 182 khối M9K (1 KB mỗi khối), bản 4×4 dùng 52, còn 130. Trọng số ECG 23 408 B + 212 bias × 4 B ≈ 24,3 KB phải nằm trong bộ nhớ CPU đọc được. Chạy thêm PPG thì cộng thêm trọng số PPG |
| D4 | Cách nạp chương trình | (a) nhúng sẵn vào M9K lúc build; (b) Boot ROM có bootloader nhận chương trình qua UART rồi chép vào SRAM; (c) UART Bridge làm master thứ hai ghi thẳng SRAM khi CPU giữ reset (cần `ahbl_arbiter`) | Bạn chỉ có USB–TTL UART, không có mạch JTAG. (a) dễ nhất để chạy lần đầu, nhưng sửa firmware là build lại. (b) không cần master thứ hai. (c) dùng lại giao thức gói hiện có. Bảng địa chỉ 16/12 có nhắc UART Bridge nhưng mục quyết định chưa chốt |
| D5 | Ngoại vi bản đầu | Bảng 16/12 có Timer, GPIO, SPI, **chưa có UART** | Cần UART để nhận nhịp từ PC và in kết quả. libfpga có `uart_mini`, Hazard3 có `hazard3_riscv_timer`, cả hai là APB |
| D6 | Ngoại vi treo trên đâu | (a) cầu `ahbl_to_apb` + `apb_splitter` như SoC mẫu; (b) viết slave AHB-Lite riêng | (a) dùng lại nguyên khối đã chạy; tốn thêm một tầng cầu |
| D7 | Toolchain | (a) tự build `riscv-gnu-toolchain` (manual khuyên, cần Linux hoặc WSL); (b) bản dựng sẵn cho Windows | Máy hiện chưa có trình biên dịch RISC-V nào |
| D8 | Xung nhịp | Một miền 50 MHz cho cả SoC, hay tách miền CPU | Fmax RTL hiện tại 52,74 MHz ở 85 °C, chỉ dư 5 %. Thêm CPU vào cùng miền có thể kéo Fmax xuống dưới 50 MHz |

## 5. Rủi ro đã thấy

- **Fmax** (D8): biên 5 % hiện tại rất mỏng; phải có số ở giai đoạn 1 trước khi ghép.
- **Thời gian mô phỏng** cả SoC: CPU ghi 24 KB trọng số + 114 939 chu kỳ lõi mỗi nhịp. Cần đo ở giai đoạn 2; nếu quá chậm thì nạp sẵn trọng số vào SRAM của testbench.
- **Icarus Verilog** chưa thử với mã Hazard3. Hazard3 dùng Yosys/CXXRTL để mô phỏng; nếu iverilog không đọc được thì thử ModelSim đi kèm Quartus.
- **README cũ**: `rtl/bus/axi/README.md` và `rtl/periph/README.md` vẫn ghi AXI. Nên sửa khi đem mã về.
