# rtl/soc

soc_top, giải mã địa chỉ, ghép CPU + bus + bộ tăng tốc. Bản đồ bộ nhớ sẽ ghi trong `docs/`.


**Biên dịch, chạy, xem sóng (tb_soc_top)**
```
C:\intelFPGA_lite\18.1\modelsim_ase\win32aloem\vlib sim/out/work

C:\intelFPGA_lite\18.1\modelsim_ase\win32aloem\vlog -work sim/out/work -f filelist.f -f ../../soc/filelist.f ../../soc/tb/tb_soc_top.v

C:\intelFPGA_lite\18.1\modelsim_ase\win32aloem\vsim -gui -lib sim/out/work -do "add wave dut/u_bus/u_split/*; run -all; wave zoom full" tb_soc_top
```

**Biên dịch, chạy, xem sóng (tb_cpu_sram)**
```
iverilog -g2012 -s tb_cpu_sram -o sim/out/tb_cpu_sram.vvp -f filelist.f -f ../../soc/filelist.f ../../soc/tb/tb_cpu_sram.v

vvp sim/out/tb_cpu_sram.vvp

iverilog -g2012 -s tb_cpu_sram -o sim/out/tb_cpu_sram.vvp -f filelist.f -f ../../soc/filelist.f ../../soc/tb/tb_cpu_sram.v && vvp sim/out/tb_cpu_sram.vvp
```