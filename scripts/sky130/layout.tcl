# Mục đích: layout lõi CNN1D trên sky130 bằng OpenROAD: xếp macro, đặt cell, cây xung nhịp, đi dây, trích trễ dây.
# Dùng (Linux, đứng ở gốc repo):
#   SKY130_DIR=/thu_vien/sky130 NETLIST_DIR=build/sky130_layout/4x4 openroad -exit scripts/sky130/layout.tcl
#   PERIOD_NS=30   chu kỳ xung nhịp đích, kiểm ở cả ba góc
#   MAT_DO=0.45    phần diện tích cell chiếm trong vùng logic
#   DEN=di_day     dừng sau bước nào: mat_bang, dat_cell, xung_nhip, di_day_tho, di_day (mặc định: chạy hết)
#   TU=xung_nhip   chạy tiếp từ file .odb của bước đó; TU=di_day DEN=di_day chỉ trích trễ dây và báo cáo lại
#   Nên chạy mỗi bước một lần gọi (TU=bước trước DEN=bước này): chạy liền một mạch thì OpenROAD bản 12/2024 dễ sập ở bước đi dây.
# Cần:    OpenROAD; netlist.v tổng hợp với SRAM=macro
# Output: NETLIST_DIR/layout/ : <bước>.odb, loi.def, loi.v, loi.spef, *.rpt
# Lưu ý:  macro FIFO chỉ có .lib ở góc thường (tt), nên ở góc chậm và nhanh trễ của FIFO bị tính như góc thường.

proc bien {ten mac_dinh} {
  if {[info exists ::env($ten)]} { return $::env($ten) }
  return $mac_dinh
}

set sky  [bien SKY130_DIR ""]
set dir  [bien NETLIST_DIR ""]
set T    [bien PERIOD_NS 30]
if {$sky eq "" || $dir eq ""} { puts "Cần SKY130_DIR và NETLIST_DIR, xem đầu file"; exit 2 }
set hd   $sky/sky130A/libs.ref/sky130_fd_sc_hd
set fifo $sky/sky130A/libs.ref/sky130_sram_macros
set cf   $sky/CF_SRAM_1024x32
set tech $sky/sky130A/libs.tech/librelane
set ra   $dir/layout
file mkdir $ra
set_thread_count [bien LUONG 6]

# ---------------------------------------------------------------- thư viện
# .lib của macro FIFO đòi sườn vào nhanh hơn 0,04 ns, không cell nào đạt. Nới lên mức chung của thư viện cell.
set f [open $fifo/lib/sky130_sram_1kbyte_1rw1r_32x256_8_TT_1p8V_25C.lib]
set noi_dung [read $f]
close $f
set f [open $ra/fifo.lib w]
puts $f [regsub -all {max_transition\s*: 0\.04} $noi_dung {max_transition : 0.75}]
close $f

define_corners tt ss ff
foreach {goc cell sram} {tt tt_025C_1v80 tt_180V_25C  ss ss_100C_1v60 ss_160V_100C  ff ff_n40C_1v95 ff_195V_n40C} {
  read_liberty -corner $goc $hd/lib/sky130_fd_sc_hd__$cell.lib
  read_liberty -corner $goc $cf/lib/CF_SRAM_1024x32_$sram.lib
  read_liberty -corner $goc $ra/fifo.lib
}

# ---------------------------------------------------------------- các bước
set buoc [list mat_bang dat_cell xung_nhip di_day_tho di_day]

proc mat_bang {} {
  uplevel #0 {
    read_lef $hd/techlef/sky130_fd_sc_hd__nom.tlef
    read_lef $hd/lef/sky130_fd_sc_hd.lef
    read_lef $hd/lef/sky130_ef_sc_hd.lef
    read_lef $cf/lef/CF_SRAM_1024x32.lef
    read_lef $fifo/lef/sky130_sram_1kbyte_1rw1r_32x256_8.lef
    read_verilog $dir/netlist.v
    link_design conv1d_layer_top
  }
  rang_buoc

  # Mặt bằng: hàng FIFO trọng số ở đáy, một hàng SRAM ngay trên nó, hàng FIFO ifmap ở đỉnh.
  # SRAM còn lại xếp hai cột hai bên, logic ở giữa.
  set K 50.0   ;# khe giữa các macro (um), chừa cho dây và buffer
  set FW 479.78; set FH 397.5
  set CW 387.87; set CH 306.775
  set duoi [list]; set tren [list]; set sram [list]; set dt_cell 0
  foreach inst [[ord::get_db_block] getInsts] {
    set master [$inst getMaster]
    if {![$master isBlock]} {
      set dt_cell [expr {$dt_cell + [$master getWidth] / 1000.0 * [$master getHeight] / 1000.0}]
      continue
    }
    set ten [$inst getName]
    if {[string match "sky130_sram*" [$master getName]]} {
      if {[string match "*wgt*" $ten]} { lappend duoi $ten } else { lappend tren $ten }
    } else {
      lappend sram $ten
    }
  }
  set duoi [lsort -dictionary $duoi]; set tren [lsort -dictionary $tren]
  set sram [lsort -dictionary -decreasing $sram]   ;# trọng số trước, nằm gần FIFO trọng số
  puts "Macro: [llength $duoi] FIFO trọng số, [llength $tren] FIFO ifmap, [llength $sram] SRAM. Cell: [format %.0f $dt_cell] um2"

  set so_cot [expr {max([llength $duoi], [llength $tren])}]
  set rong [expr {$so_cot * ($FW + $K) + $K}]
  set ngang [expr {int(($rong - 35) / ($CW + 35))}]
  set ben [expr {max(0, [llength $sram] - $ngang)}]
  set tang [expr {($ben + 1) / 2}]
  set giua_rong [expr {$rong - 2 * ($CW + 2 * $K)}]
  set cao_logic [expr {$dt_cell / [bien MAT_DO 0.45] / $giua_rong}]
  set cao_giua [expr {max($cao_logic, $tang * ($CH + $K))}]
  set y_sram [expr {2 * $K + $FH}]
  set y_giua [expr {$y_sram + $CH + $K}]
  set y_tren [expr {$y_giua + $cao_giua}]
  set cao [expr {$y_tren + $FH + $K}]
  puts "Khuôn: [format %.0f $rong] x [format %.0f $cao] um = [format %.2f [expr {$rong * $cao / 1e6}]] mm2"

  initialize_floorplan -die_area "0 0 $rong $cao" -core_area "10 10 [expr {$rong - 10}] [expr {$cao - 10}]" -site unithd
  set f [open $::tech/sky130_fd_sc_hd/tracks.info]
  while {[gets $f dong] >= 0} {
    lassign $dong lop chieu lech buoc_day
    if {$chieu eq "X"} { set lx $lech; set bx $buoc_day } else {
      make_tracks $lop -x_offset $lx -x_pitch $bx -y_offset $lech -y_pitch $buoc_day
    }
  }
  close $f

  set i 0
  foreach ten $duoi { dat_macro $ten [expr {$K + $i * ($FW + $K)}] $K; incr i }
  set i 0
  foreach ten $tren { dat_macro $ten [expr {$K + $i * ($FW + $K)}] $y_tren; incr i }
  set le [expr {($rong - $ngang * $CW) / ($ngang + 1)}]
  set i 0
  foreach ten $sram {
    if {$i < $ngang} {
      dat_macro $ten [expr {$le + $i * ($CW + $le)}] $y_sram
    } else {
      set j [expr {$i - $ngang}]
      set x [expr {$j % 2 ? $K : $rong - $K - $CW}]
      dat_macro $ten $x [expr {$y_giua + int($j / 2) * ($CH + $K)}]
    }
    incr i
  }

  # Cell chỉ nằm ở vùng giữa. Khe giữa các macro quá hẹp để có lưới nguồn, nên chỉ để đi dây.
  set H 12.0
  set x_trai [expr {$K + $CW + $H}]
  xoa_hang $x_trai [expr {$y_sram + $CH + $H}] [expr {$rong - $x_trai}] [expr {$y_tren - $H}]
  nguon
  bo_hang_goc
  tapcell -distance 13 -tapcell_master sky130_fd_sc_hd__tapvpwrvgnd_1 -endcap_master sky130_fd_sc_hd__decap_3
  global_connect
  place_pins -hor_layers met3 -ver_layers met2
}

# Tạo lại các hàng cell chỉ trong một hình chữ nhật (um), xóa phần còn lại
proc xoa_hang {x0 y0 x1 y1} {
  set khoi [ord::get_db_block]
  set site [[lindex [$khoi getRows] 0] getSite]
  set cu [list]
  foreach hang [$khoi getRows] {
    set o [$hang getBBox]
    lappend cu [list $hang [$o xMin] [$o xMax] [$o yMin] [$o yMax] [$hang getOrient]]
  }
  set n 0
  set cuoi [expr {[llength $cu] - 1}]
  for {set i 0} {$i <= $cuoi} {incr i} {
    lassign [lindex $cu $i] hang x x_phai y y_tren huong
    odb::dbRow_destroy $hang
    if {$i == 0 || $i == $cuoi} {
      # pdngen lấy khung bao các hàng cell làm vùng vẽ lưới nguồn: giữ tạm một đoạn ở hai góc để lưới phủ cả các macro.
      # bo_hang_goc xóa chúng sau khi vẽ lưới
      set so_site 240
      set x_moi [expr {$i == 0 ? $x : $x_phai - $so_site * 460}]
    } else {
      if {$y < $y0 * 1000 || $y_tren > $y1 * 1000} { continue }
      set x_moi [expr {$x + int(ceil(($x0 * 1000 - $x) / 460.0)) * 460}]
      set so_site [expr {int(($x1 * 1000 - $x_moi) / 460)}]
    }
    odb::dbRow_create $khoi "HANG_$n" $site $x_moi $y $huong "HORIZONTAL" $so_site 460
    incr n
  }
  puts "Giữ $n hàng cell"
}

# Lớp kim loại của một hình trong lưới nguồn; với via là lớp trên
proc lop_tren {h} {
  if {![$h isVia]} { return [[$h getTechLayer] getName] }
  set via [$h getBlockVia]
  if {$via eq "NULL"} { set via [$h getTechVia] }
  return [[$via getTopLayer] getName]
}

# Xóa hàng cell tạm ở góc khuôn (hàng đầu và hàng cuối) cùng kim loại nguồn của nó. Ray ở đó có thể không nối được
# tới lưới chính, nên cell nào bị đặt vào sẽ mất nguồn.
proc bo_hang_goc {} {
  set khoi [ord::get_db_block]
  set cac_hang [$khoi getRows]
  set xoa 0
  foreach hang [list [lindex $cac_hang 0] [lindex $cac_hang end]] {
    set o [$hang getBBox]
    set x0 [$o xMin]; set x1 [$o xMax]; set y0 [expr {[$o yMin] - 240}]; set y1 [expr {[$o yMax] + 240}]
    foreach ten {VPWR VGND} {
      foreach day [[$khoi findNet $ten] getSWires] {
        set met4 [list]
        foreach h [$day getWires] {
          if {[$h xMax] < $x0 || [$h xMin] > $x1 || [$h yMax] < $y0 || [$h yMin] > $y1} { continue }
          set lop [lop_tren $h]
          if {$lop eq "met5"} { continue }
          if {$lop eq "met4" && ![$h isVia]} { lappend met4 $h; continue }
          odb::dbSBox_destroy $h
          incr xoa
        }
        # Dải met4 không có via lên met5 thì chỉ nối với ray vừa xóa: xóa nốt
        foreach h $met4 {
          set noi 0
          foreach k [$day getWires] {
            if {![$k isVia] || [lop_tren $k] ne "met5"} { continue }
            if {[$k xMin] < [$h xMax] && [$k xMax] > [$h xMin] && [$k yMin] < [$h yMax] && [$k yMax] > [$h yMin]} { set noi 1 }
          }
          if {!$noi} { odb::dbSBox_destroy $h; incr xoa }
        }
      }
    }
    odb::dbRow_destroy $hang
  }
  puts "Xóa hai hàng ở góc khuôn và $xoa hình kim loại nguồn của chúng"
}

# Đặt góc dưới trái của macro. Không dùng place_macro vì LEF của CF_SRAM có gốc toạ độ ở giữa macro.
# Làm tròn theo lưới hàng cell để chân macro dễ nối.
proc dat_macro {ten x y} {
  set inst [[ord::get_db_block] findInst $ten]
  $inst setOrient R0
  $inst setLocation [expr {round($x / 0.46) * 460}] [expr {round($y / 2.72) * 2720}]
  $inst setPlacementStatus FIRM
}

# Lưới nguồn: met1 dọc hàng cell, met4 đứng, met5 ngang. Macro CF lộ nguồn ở met2, macro FIFO ở met4.
proc nguon {} {
  add_global_connection -net VPWR -pin_pattern {^(VPWR|VPB|vpwrm|vpwra|vpwrp|vpb|vccd1)$} -power
  add_global_connection -net VGND -pin_pattern {^(VGND|VNB|vgnd|vnb|vssd1)$} -ground
  global_connect
  set_voltage_domain -power VPWR -ground VGND
  define_pdn_grid -name cell -voltage_domains CORE -pins {met4 met5}
  add_pdn_stripe -grid cell -layer met1 -width 0.48 -followpins
  add_pdn_stripe -grid cell -layer met4 -width 1.6 -pitch 76.8 -offset 16.32
  add_pdn_stripe -grid cell -layer met5 -width 1.6 -pitch 76.59 -offset 16.65
  add_pdn_connect -grid cell -layers {met1 met4}
  add_pdn_connect -grid cell -layers {met4 met5}

  define_pdn_grid -name cf -macro -cells CF_SRAM_1024x32 -halo {2 2 2 2} -grid_over_pg_pins
  add_pdn_stripe -grid cf -layer met4 -width 1.6 -pitch 38.4 -offset 10
  add_pdn_connect -grid cf -layers {met2 met4}
  add_pdn_connect -grid cf -layers {met4 met5}

  define_pdn_grid -name fifo -macro -cells sky130_sram_1kbyte_1rw1r_32x256_8 -halo {2 2 2 2} -grid_over_boundary
  add_pdn_connect -grid fifo -layers {met4 met5}
  pdngen
}

# Ràng buộc chung cho mọi bước
proc rang_buoc {} {
  global T
  create_clock -name clk -period $T [get_ports i_clk]
  set_clock_uncertainty -setup 0.25 [get_clocks clk]
  set_clock_uncertainty -hold 0.1 [get_clocks clk]
  set vao [list]
  foreach p [all_inputs -no_clocks] { lappend vao $p }
  # Ngoài lõi được dùng 20 % chu kỳ ở mỗi phía; tín hiệu vào đổi sau sườn xung ít nhất 2,5 ns (bằng trễ cây xung nhịp)
  set_input_delay -max [expr {$T * 0.2}] -clock clk $vao
  set_input_delay -min 2.5 -clock clk $vao
  set_output_delay [expr {$T * 0.2}] -clock clk [all_outputs]
  set_driving_cell -lib_cell sky130_fd_sc_hd__inv_2 -pin Y $vao
  set_load 0.0334 [all_outputs]
  set_max_fanout 16 [current_design]
}

proc tre_day {} {
  set_wire_rc -signal -layer met2
  set_wire_rc -clock -layer met3
  set_dont_use {sky130_fd_sc_hd__lpflow_* sky130_fd_sc_hd__probe* sky130_fd_sc_hd__*_0}
  set_global_routing_layer_adjustment met1-met5 0.3   ;# chừa 30 % đường dây cho phần đi dây chi tiết
  set_routing_layers -signal met1-met5 -clock met3-met5
}

proc dat_cell {} {
  tre_day
  # Chừa quanh macro cho dây ra vào; buffer ban đầu của Yosys bỏ đi, để repair_design chèn lại theo vị trí thật
  set_macro_extension 2
  remove_buffers
  global_placement -density [bien DAT 0.55] -routability_driven -pad_left 1 -pad_right 1
  estimate_parasitics -placement
  repair_design -slew_margin 20 -cap_margin 20
  set_placement_padding -global -left 1 -right 1
  detailed_placement
  check_placement -verbose
}

proc xung_nhip {} {
  tre_day
  repair_clock_inverters
  clock_tree_synthesis -root_buf sky130_fd_sc_hd__clkbuf_16 \
    -buf_list {sky130_fd_sc_hd__clkbuf_4 sky130_fd_sc_hd__clkbuf_8 sky130_fd_sc_hd__clkbuf_16} \
    -sink_clustering_enable -sink_clustering_size 25 -sink_clustering_max_diameter 50 -balance_levels
  set_propagated_clock [all_clocks]
  estimate_parasitics -placement
  repair_clock_nets
  detailed_placement
  estimate_parasitics -placement
  repair_timing -setup
  # Dồn lại vị trí làm buffer xê dịch, nên sửa hold hai lượt.
  # Dự phòng 0,2 ns: trễ dây thật sau đi dây làm hold kém ước lượng ở bước này tới 0,14 ns, mà sau đó thì không chèn buffer được nữa
  foreach luot {1 2} {
    repair_timing -hold -hold_margin 0.2
    detailed_placement
    estimate_parasitics -placement
  }
  check_placement -verbose
}

proc di_day_tho {} {
  tre_day
  set_propagated_clock [all_clocks]
  # Mỗi khối con còn sót một dây hằng số zero_ không nối với chân nào, làm repair_antennas và bước đi dây chi tiết sập
  foreach net [[ord::get_db_block] getNets] {
    if {[$net getSigType] in {POWER GROUND} && [llength [$net getITerms]] == 0} { odb::dbNet_destroy $net }
  }
  global_route -guide_file $::ra/di_day.guide -congestion_iterations 50 -verbose
  # Dây dài gom điện tích lúc chế tạo, có thể hỏng cổng nối với nó: đưa dây lên lớp trên sớm (jumper) hoặc gắn diode xả
  repair_antennas sky130_fd_sc_hd__diode_2 -iterations 3
  # Lấp khe trống trước khi đi dây chi tiết. Nếu lấp sau, bộ đi dây không biết trong khe có cell:
  # nó cho dây li1 chạy qua đó, rồi ray nguồn li1 của cell lấp đè lên và chập với dây
  filler_placement {sky130_ef_sc_hd__decap_12 sky130_fd_sc_hd__decap_8 sky130_fd_sc_hd__decap_4 sky130_fd_sc_hd__fill_2 sky130_fd_sc_hd__fill_1}
  global_connect
  estimate_parasitics -global_routing
  check_placement -verbose
}

proc di_day {} {
  set_propagated_clock [all_clocks]
  detailed_route -output_drc $::ra/drc_di_day.rpt -output_maze $::ra/maze.log -droute_end_iter 64 -verbose 1
  write_db $::ra/di_day.odb   ;# bước này chạy hàng giờ: lưu ngay, trước khi làm tiếp
  check_antennas -report_file $::ra/antenna.rpt
}

proc bao_cao {} {
  global ra T tech
  set_propagated_clock [all_clocks]
  define_process_corner -ext_model_index 0 X
  extract_parasitics -ext_model_file $tech/rules.openrcx.sky130A.nom.spef_extractor
  write_spef $ra/loi.spef
  write_def $ra/loi.def
  read_spef $ra/loi.spef
  in_timing
  report_cts
  write_verilog $ra/loi.v   ;# để cuối: bản 12/2024 có lúc sập ở lệnh này, khi đó lấy netlist từ loi.def
}

# Slack xấu nhất (ns) của các đường bắt đầu từ danh sách chân cho trước. Đường đó ghi ra ra/duong_<góc>_<loại>.rpt.
# Phải đi qua file: with_output_to_variable và get_property của đường trễ làm bản OpenROAD 12/2024 sập.
proc slack_tu {goc loai chan} {
  set file $::ra/duong_${goc}_$loai.rpt
  report_checks -corner $goc -path_delay $loai -from $chan -digits 3 > $file
  set f [open $file]; set noi_dung [read $f]; close $f
  if {![regexp {(-?[0-9.]+)\s+slack} $noi_dung tat_ca slack]} { return 999 }
  return $slack
}

# In slack và tần số tối đa giữa các thanh ghi và macro, không tính đường ra vào chân lõi.
# Macro FIFO ra dữ liệu sau sườn xuống, nên đường từ nó chỉ có nửa chu kỳ và phải quy đổi riêng.
proc in_timing {} {
  global T
  set fifo [list]; set khac [list]
  foreach chan [all_registers -clock_pins] {
    if {[string match "*u_fifo*u_sram/clk*" [get_full_name $chan]]} { lappend fifo $chan } else { lappend khac $chan }
  }
  foreach goc {ss tt ff} {
    set s_khac [slack_tu $goc max $khac]
    set s_fifo [slack_tu $goc max $fifo]
    set h [slack_tu $goc min [concat $khac $fifo]]
    set f_khac [expr {1000.0 / ($T - $s_khac)}]
    set f_fifo [expr {1000.0 / ($T - 2 * $s_fifo)}]
    puts "GOC $goc: FMAX [format %.1f [expr {min($f_khac, $f_fifo)}]] MHz (từ thanh ghi, SRAM: [format %.1f $f_khac], từ FIFO: [format %.1f $f_fifo]), hold $h ns"
  }
  report_design_area
}

# ---------------------------------------------------------------- chạy
set tu  [bien TU ""]
set den [bien DEN di_day]
set bat_dau 0
if {$tu ne ""} {
  read_db $ra/$tu.odb
  rang_buoc
  set bat_dau [expr {[lsearch $buoc $tu] + 1}]
}
foreach b [lrange $buoc $bat_dau [lsearch $buoc $den]] {
  puts "=== $b, [clock format [clock seconds] -format %H:%M:%S]"
  $b
  write_db $ra/$b.odb
  if {$b ne "mat_bang" && $b ne "di_day"} { in_timing }
}
if {$den eq "di_day"} { bao_cao }
puts "=== xong, [clock format [clock seconds] -format %H:%M:%S]"
