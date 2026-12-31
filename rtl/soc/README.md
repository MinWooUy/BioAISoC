# rtl/soc

Ghép CPU Hazard3, bus AHB-Lite, SRAM và bộ tăng tốc CNN1D thành một SoC. Kế hoạch và tài liệu tham khảo: [docs/soc/README.md](../../docs/soc/README.md).

| File | Nội dung |
|---|---|
| `soc_top.v` | CPU Hazard3 (1 cổng bus) + `soc_bus` |
| `soc_bus.v` | Bộ chia bus + SRAM + `cnn1d_wrapper` |
| `filelist.f` | Danh sách file của SoC và Hazard3 |
| `tb/` | Testbench |
| `tb/prog/` | Chương trình cho CPU: `.S` và `.hex` cùng tên |

File tự viết nằm trong `rtl/soc/`. File máy sinh ra (`.o`, `.elf`, `.vvp`) nằm trong `rtl/accel/cnn1d/sim/out/`, xóa lúc nào cũng được.

## Cài đặt

**1. Công cụ**

| Công cụ | Dùng để | Cách cài |
|---|---|---|
| Icarus Verilog | Chạy testbench, xem transcript | Gói MSYS2 bên dưới |
| ModelSim Intel 18.1 | Xem dạng sóng | Đi kèm Quartus Prime Lite 18.1 |
| binutils RISC-V | Dịch assembly ra `.hex` | Gói MSYS2 bên dưới |

Trong cửa sổ MSYS2 UCRT64:
```
pacman -S mingw-w64-ucrt-x86_64-iverilog mingw-w64-ucrt-x86_64-riscv64-unknown-elf-binutils
```

**2. Biến PATH của Windows:** thêm hai thư mục sau (đổi lại nếu cài ở chỗ khác), rồi mở lại Command Prompt.
```
C:\msys64\ucrt64\bin
C:\intelFPGA_lite\18.1\modelsim_ase\win32aloem
```

**3. Mã nguồn Hazard3** là submodule. Sau khi clone, chạy ở thư mục gốc của repo:
```
git submodule update --init rtl/cpu/hazard3
git -C rtl/cpu/hazard3 submodule update --init example_soc/libfpga
```

## Chạy testbench

**Mọi lệnh từ đây trở xuống chạy trong `rtl/accel/cnn1d`**, vì đường dẫn trong `filelist.f` và file `.hex` tính từ đó. Thư mục `sim/out/` không có trong git, nên sau khi clone phải tạo một lần:
```
mkdir sim\out
```

| Testbench | Kiểm gì | CPU |
|---|---|---|
| `tb_cpu_sram` | CPU nạp lệnh, đọc, ghi SRAM. In cả ba tầng F, X, M | Thật |
| `tb_soc_bus` | Bộ chia bus, SRAM, wrapper, lỗi địa chỉ, chân ngắt | Testbench đóng vai CPU |
| `tb_soc_top` | Toàn bộ SoC | Thật |
| `tb_test1` | Chương trình tập `test1`: cộng, trừ rồi ghi SRAM | Thật |

Biên dịch rồi chạy, ví dụ `tb_cpu_sram`. Muốn chạy testbench khác thì thay mọi chỗ có `tb_cpu_sram`:
```
iverilog -g2012 -s tb_cpu_sram -o sim/out/tb_cpu_sram.vvp -f filelist.f -f ../../soc/filelist.f ../../soc/tb/tb_cpu_sram.v
vvp sim/out/tb_cpu_sram.vvp
```

Transcript in mỗi chu kỳ một dòng, cuối cùng là `KET QUA: PASS` hoặc `FAIL`. Khi FAIL, tìm chữ `SAI`. Cảnh báo `Not enough words in the file` vô hại: chương trình ngắn hơn SRAM.

## Xem dạng sóng

Tạo thư viện, chỉ cần một lần:
```
vlib sim/out/work
```

Biên dịch rồi mở ModelSim, ví dụ `tb_soc_top`:
```
vlog -work sim/out/work -f filelist.f -f ../../soc/filelist.f ../../soc/tb/tb_soc_top.v
vsim -gui -onfinish stop -lib sim/out/work -do "add wave -radix ascii addr_phase data_phase; add wave -hex H*; run -all; wave zoom full" tb_soc_top
```

`addr_phase` và `data_phase` hiện đúng chữ như trong transcript. Muốn xem thêm, gõ vào cửa sổ Transcript của ModelSim, rồi chạy lại bằng `restart -f; run -all`:

| Testbench | Lệnh | Xem gì |
|---|---|---|
| `tb_cpu_sram` | `add wave -radix ascii f_text x_text m_text` | Lệnh đang ở tầng F, X, M |
| `tb_soc_bus` | `add wave dut/u_split/*` | Bộ chia bus |
| `tb_soc_top` | `add wave dut/u_bus/u_split/*` | Bộ chia bus |

## Viết chương trình cho CPU

Mỗi chương trình mới có ba file cùng tên: `tb/prog/<tên>.S`, `tb/prog/<tên>.hex` và `tb/tb_<tên>.v`. Dưới đây lấy `test1` làm ví dụ. Hai file `prog_cpu_sram.hex` và `prog_soc_top.hex` có từ trước, là mã máy viết tay nên không có `.S`.

**1. Viết assembly** vào `rtl/soc/tb/prog/test1.S`. Chương trình bắt đầu ở nhãn `_start` và kết thúc bằng `j .`:
```
.globl _start
_start:
    lui  x5, 0x20001        # x5 = 0x2000_1000, nơi cất kết quả
    li   x6, 25
    sw   x6, 0(x5)
    j    .                  # dừng tại chỗ
```

Nếu cần xử lý lỗi hoặc ngắt, thêm đoạn này vào cuối file. CPU nhảy tới đây, ở `0x2000_0100`:
```
.section .trap, "ax"
    csrr x12, mcause        # nguyên nhân
    j    .
```

**2. Dịch ra hex:**
```
riscv64-unknown-elf-as -march=rv32i_zicsr -mabi=ilp32 ../../soc/tb/prog/test1.S -o sim/out/test1.o
riscv64-unknown-elf-ld -m elf32lriscv -Ttext=0x20000000 --section-start=.trap=0x20000100 sim/out/test1.o -o sim/out/test1.elf
riscv64-unknown-elf-objcopy -O verilog --verilog-data-width=4 --change-addresses=-0x20000000 sim/out/test1.elf ../../soc/tb/prog/test1.hex
```

- `as`: dịch từng lệnh thành mã máy. Không thêm `c` vào `-march`: testbench đánh số lệnh theo 4 byte, lệnh nén 16 bit làm số sai.
- `ld`: đặt chương trình ở `0x2000_0000`, đúng `RESET_VECTOR` của CPU, và hàm xử lý lỗi ở `0x2000_0100`, đúng `MTVEC_INIT`.
- `objcopy`: xuất ra định dạng mà `$readmemh` đọc được. Phải trừ `0x2000_0000` vì mảng SRAM trong mô phỏng bắt đầu từ phần tử 0. Lệnh này ghi đè file đích.

Xem mã máy cạnh từng lệnh:
```
riscv64-unknown-elf-objdump -d -M numeric sim/out/test1.elf
```

**3. Tạo testbench:** chép `tb/tb_cpu_sram.v` thành `tb/tb_test1.v` rồi sửa:

| Chỗ sửa | Thành |
|---|---|
| Tên module | `tb_test1` |
| `PRELOAD_FILE` | `"../../soc/tb/prog/test1.hex"` |
| Các dòng `check_write(...)` | Địa chỉ và giá trị chương trình phải ghi |
| `writes != 2` và `case (writes)` | Số lần ghi |
| `cycle == 18` | Số chu kỳ đủ để chương trình chạy xong |

**4. Chạy** như mục [Chạy testbench](#chạy-testbench), thay `tb_cpu_sram` bằng `tb_test1`.

## Cấu hình hiện tại

| Mục | Giá trị | Đặt ở |
|---|---|---|
| SRAM | `0x2000_0000`, 64 KB | `ADDR_MAP`, `ADDR_MASK`, `DEPTH` trong `soc_bus.v` |
| Wrapper CNN1D | `0x5000_0000`, 256 KB | `ADDR_MAP`, `ADDR_MASK` trong `soc_bus.v` |
| Địa chỉ khác | Bus báo lỗi | `ahbl_splitter` |
| Lệnh đầu tiên | `0x2000_0000` | `RESET_VECTOR` trong `soc_top.v` |
| Hàm xử lý lỗi và ngắt | `0x2000_0100` | `MTVEC_INIT` trong `soc_top.v` |
| Ngắt ngoài của CPU | `o_irq` của wrapper | `soc_top.v` |
| Mảng PE | 4×4 | `ARRAY_ROWS`, `ARRAY_COLS` trong `soc_bus.v` |

Đổi kích thước SRAM thì phải sửa cả `DEPTH` (số từ 32 bit) và `ADDR_MASK`.
