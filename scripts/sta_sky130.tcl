# Mục đích: tìm tần số tối đa và đường trễ dài nhất của netlist sky130 (đầu ra của scripts/synth_sky130.sh) bằng OpenSTA.
# Dùng:   SKY130_DIR=D:/Tools/sky130 NETLIST_DIR=build/sky130_v1/6x5 sta -exit scripts/sta_sky130.tcl
#   PERIOD_NS=10   chu kỳ xung nhịp, mặc định 20 (50 MHz)
#   CORNER=ss      góc chậm 1.60 V 100 C; mặc định tt 1.80 V 25 C
# Cần:    OpenSTA; netlist.v và bo_nho_sim.v trong NETLIST_DIR
# Output: in ra màn hình; NETLIST_DIR/macro_sta.v là lớp vỏ nối mỗi bộ nhớ với macro CF_SRAM_1024x32
# Lưu ý:  chưa có dây nối, chưa có cây xung nhịp, nên lạc quan hơn sau layout.
#         Chỉ nối phần đọc và dữ liệu ghi của macro; địa chỉ ghi chưa được kiểm setup.

proc bien {ten mac_dinh} {
  if {[info exists ::env($ten)]} { return $::env($ten) }
  return $mac_dinh
}

# Viết lớp vỏ cho mọi bộ nhớ trong bo_nho_sim.v: một macro cho mỗi 32 bit độ rộng
proc viet_vo_macro {vao ra} {
  set f [open $vao r]; set noi_dung [read $f]; close $f
  set f [open $ra w]
  # Tách từng module trước: regexp của Tcl khớp dài nhất có thể, sẽ nuốt cả file nếu tìm một lượt
  foreach khoi [split [string map {endmodule \x01} $noi_dung] \x01] {
    if {![regexp {module\s+(\S+)\s*\(([^)]*)\);(.*)} $khoi tat_ca ten cong than]} { continue }
    array unset rong
    unset -nocomplain clk en dia_chi
    set dau_ra ""
    puts $f "module $ten ($cong);"
    foreach {dong huong cao cong_i} [regexp -all -inline {(input|output)\s+(?:\[(\d+):0\]\s*)?(\w+);} $than] {
      set rong($cong_i) [expr {$cao eq "" ? 1 : $cao + 1}]
      puts $f "  $huong \[[expr {$rong($cong_i) - 1}]:0\] $cong_i;"
      if {$huong eq "output"} { set dau_ra $cong_i }
    }
    # Tên cổng do Yosys giữ từ RTL: xung nhịp, cho phép đọc, địa chỉ đọc; n3 là dữ liệu ghi
    foreach c [array names rong] {
      if {[regexp {^(i_)?clk$} $c]}                  { set clk $c }
      if {[regexp {rd_en|do_rd} $c]}                 { set en $c }
      if {[regexp {rd_addr|rd_ptr} $c]}              { set dia_chi $c }
    }
    set w $rong($dau_ra)
    for {set i 0} {$i * 32 < $w} {incr i} {
      puts $f "  CF_SRAM_1024x32 u$i ("
      puts $f "    .CLKin($clk), .EN($en),"
      for {set b 0} {$b < 10 && $b < $rong($dia_chi)} {incr b} { puts $f "    .AD\[$b\]($dia_chi\[$b\])," }
      for {set b 0} {$b < 32 && $i*32 + $b < $w} {incr b} {
        puts $f "    .DI\[$b\](n3\[[expr {$i*32 + $b}]\]), .DO\[$b\]($dau_ra\[[expr {$i*32 + $b}]\]),"
      }
      # Chân thử và chân tắt phải nối 0: để lửng thì OpenSTA coi như bật nửa thời gian, công suất macro sai
      puts $f "    .TM(1'b0), .WLOFF(1'b0), .SM(1'b0), .R_WB(1'b1) );"
    }
    puts $f "endmodule\n"
  }
  close $f
}

set sky   [bien SKY130_DIR ""]
set dir   [bien NETLIST_DIR ""]
set T     [bien PERIOD_NS 20]
set goc   [bien CORNER tt]
if {$sky eq "" || $dir eq ""} { puts "Cần SKY130_DIR và NETLIST_DIR, xem đầu file"; exit 2 }

if {$goc eq "ss"} { set cell ss_100C_1v60; set sram ss_160V_100C } else { set cell tt_025C_1v80; set sram tt_180V_25C }
read_liberty $sky/sky130A/libs.ref/sky130_fd_sc_hd/lib/sky130_fd_sc_hd__$cell.lib
read_liberty $sky/CF_SRAM_1024x32/lib/CF_SRAM_1024x32_$sram.lib

viet_vo_macro $dir/bo_nho_sim.v $dir/macro_sta.v
read_verilog $dir/netlist.v
read_verilog $dir/macro_sta.v
link_design conv1d_layer_top

create_clock -name clk -period $T [get_ports i_clk]
set_false_path -from [get_ports i_reset]

puts "== Đường trễ dài nhất giữa hai thanh ghi, góc $goc, chu kỳ $T ns"
report_checks -path_delay max -from [all_registers -clock_pins] -fields {fanout slew cap} -digits 3
set slack [worst_slack -max]
puts "SLACK_NS $slack"
puts "FMAX_MHZ [format %.1f [expr {1000.0 / ($T - $slack)}]]"
report_check_types -max_slew -max_capacitance -violators
