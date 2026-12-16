# Mục đích: tìm tần số tối đa và đường trễ dài nhất của netlist sky130 bằng OpenSTA.
# Dùng:   SRAM=macro OUT_DIR=build/sky130_macro SKY130_DIR=C:/thu_vien/sky130 bash scripts/synth_sky130.sh 4 4
#         SKY130_DIR=C:/thu_vien/sky130 NETLIST_DIR=build/sky130_macro/4x4 sta -exit scripts/sta_sky130.tcl
#   PERIOD_NS=10   chu kỳ xung nhịp, mặc định 20 (50 MHz)
#   CORNER=ss      góc chậm 1.60 V 100 C, kiểm setup; mặc định tt 1.80 V 25 C
#   CORNER=ff      góc nhanh 1.95 V -40 C, kiểm hold
#   TAI=16         số chân tối đa trên một dây trước khi chèn buffer
# Cần:    OpenSTA; netlist.v tổng hợp với SRAM=macro
# Output: in ra màn hình
# Lưu ý:  chưa có dây nối, chưa có cây xung nhịp, nên lạc quan hơn sau layout.
#         Macro FIFO chỉ có .lib ở góc thường, nên ở góc chậm và nhanh trễ của FIFO bị tính như góc thường.

proc bien {ten mac_dinh} {
  if {[info exists ::env($ten)]} { return $::env($ten) }
  return $mac_dinh
}

# Yosys không chèn buffer cho dây kéo nhiều chân (reset, chân SRAM), nên sườn tín hiệu ở đó chậm tới hàng chục ns.
# Công cụ layout sẽ tự chèn. Ở đây làm bản đơn giản: dây có tải lớn hơn TAI được chia cho các buf_8, mỗi con TAI chân.
# Tải tính theo số chân; một chân SRAM nặng bằng khoảng 8 chân cổng thường. Trả về số buffer đã chèn.
set so_buffer 0
proc chen_buffer {TAI} {
  global so_buffer
  set truoc $so_buffer
  set day_dai [list]
  foreach net [get_nets -hierarchical *] {
    set chan [list]
    set tai 0
    foreach p [get_pins -of_objects $net] {
      if {[get_property $p direction] ne "input"} { continue }
      lappend chan $p
      if {[string match "*u_sram/*" [get_full_name $p]]} { incr tai 8 } else { incr tai 1 }
    }
    if {$tai > $TAI && ![string match "them_net_*" [get_full_name $net]]} { lappend day_dai $net $chan }
  }
  foreach {net chan} $day_dai {
    for {set i 0} {$i < [llength $chan]} {incr i $TAI} {
      incr so_buffer
      make_net them_net_$so_buffer
      make_instance them_buf_$so_buffer sky130_fd_sc_hd__buf_8
      connect_pin $net them_buf_$so_buffer/A
      connect_pin them_net_$so_buffer them_buf_$so_buffer/X
      foreach p [lrange $chan $i [expr {$i + $TAI - 1}]] {
        disconnect_pin $net $p
        connect_pin them_net_$so_buffer $p
      }
    }
  }
  return [expr {$so_buffer - $truoc}]
}

set sky   [bien SKY130_DIR ""]
set dir   [bien NETLIST_DIR ""]
set T     [bien PERIOD_NS 20]
set goc   [bien CORNER tt]
if {$sky eq "" || $dir eq ""} { puts "Cần SKY130_DIR và NETLIST_DIR, xem đầu file"; exit 2 }

switch $goc {
  ss      { set cell ss_100C_1v60; set sram ss_160V_100C }
  ff      { set cell ff_n40C_1v95; set sram ff_195V_n40C }
  default { set cell tt_025C_1v80; set sram tt_180V_25C }
}
read_liberty $sky/sky130A/libs.ref/sky130_fd_sc_hd/lib/sky130_fd_sc_hd__$cell.lib
read_liberty $sky/CF_SRAM_1024x32/lib/CF_SRAM_1024x32_$sram.lib
read_liberty $sky/sky130A/libs.ref/sky130_sram_macros/lib/sky130_sram_1kbyte_1rw1r_32x256_8_TT_1p8V_25C.lib

read_verilog $dir/netlist.v
link_design conv1d_layer_top

# Dây dài cần nhiều tầng buffer: lặp tới khi không còn dây nào quá tải
while {[chen_buffer [bien TAI 16]] > 0} {}
puts "Số buffer chèn thêm: $so_buffer"

create_clock -name clk -period $T [get_ports i_clk]
set_false_path -from [get_ports i_reset]

puts "== Đường trễ dài nhất giữa hai thanh ghi, góc $goc, chu kỳ $T ns"
report_checks -path_delay max -from [all_registers -clock_pins] -fields {fanout slew cap} -digits 3

# Macro FIFO ra dữ liệu sau sườn xuống, nên đường từ nó chỉ có nửa chu kỳ: quy đổi sang tần số riêng
set fifo [list]; set khac [list]
foreach chan [all_registers -clock_pins] {
  if {[string match "*u_fifo*u_sram/clk*" [get_full_name $chan]]} { lappend fifo $chan } else { lappend khac $chan }
}
set s_khac [get_property [lindex [find_timing_paths -path_delay max -from $khac] 0] slack]
set s_fifo [get_property [lindex [find_timing_paths -path_delay max -from $fifo] 0] slack]
set f_khac [expr {1000.0 / ($T - $s_khac)}]
set f_fifo [expr {1000.0 / ($T - 2 * $s_fifo)}]
puts "FMAX_MHZ [format "%.1f (từ thanh ghi, SRAM: %.1f; từ FIFO: %.1f)" [expr {min($f_khac, $f_fifo)}] $f_khac $f_fifo]"
puts "== Đường ngắn nhất giữa hai thanh ghi (hold)"
report_checks -path_delay min -from [all_registers -clock_pins] -digits 3
puts "HOLD_SLACK_NS [worst_slack -min]"
report_check_types -max_slew -max_capacitance -violators
