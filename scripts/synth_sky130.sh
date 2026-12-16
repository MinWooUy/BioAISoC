#!/usr/bin/env bash
# Mục đích: tổng hợp lõi CNN1D (conv1d_layer_top) sang cell sky130 bằng Yosys, in diện tích từng khối.
# Dùng:   SKY130_DIR=<thư mục thư viện> bash scripts/synth_sky130.sh R C
#   SKY130_DIR=C:/thu_vien/sky130 bash scripts/synth_sky130.sh 6 5
#   SRAM=macro SKY130_DIR=... bash scripts/synth_sky130.sh 4 4          # nối thẳng macro SRAM thật, để đo timing và làm layout
#   PERIOD_PS=10000 SKY130_DIR=... bash scripts/synth_sky130.sh 6 5     # đích 100 MHz, mặc định 20000 (50 MHz)
# Cần:    yosys; thư viện sky130_fd_sc_hd đã giải nén trong SKY130_DIR (đường dẫn kiểu D:/..., không dùng /d/...)
# Output: build/sky130/RxC/ (đổi thư mục gốc bằng biến OUT_DIR, đường dẫn tương đối so với gốc repo)
#         {yosys.log, netlist.v, bo_nho_sim.v, dien_tich.txt}
#         netlist.v    : netlist cell sky130, bộ nhớ lớn là hộp đen
#         bo_nho_sim.v : ruột của các hộp đen đó, chỉ dùng để mô phỏng netlist
#         Với SRAM=macro: netlist.v chứa thẳng macro SRAM (loại nào cho bộ nhớ nào: scripts/sky130/sram.txt), không có bo_nho_sim.v
# Mã thoát: 0 ổn, 1 lỗi tổng hợp hoặc có latch, 2 sai tham số
set -euo pipefail

if [ "$#" -ne 2 ] || [ -z "${SKY130_DIR:-}" ]; then
  echo "Dùng: SKY130_DIR=<thư mục thư viện> bash scripts/synth_sky130.sh R C" >&2
  exit 2
fi
R=$1
C=$2

# Đứng ở gốc repo để mọi đường dẫn đưa vào Yosys là tương đối (Yosys bản Windows không hiểu /d/...)
cd "$(dirname "$0")/.."
export PATH="/c/msys64/ucrt64/bin:$PATH"

LIB="$SKY130_DIR/sky130A/libs.ref/sky130_fd_sc_hd/lib/sky130_fd_sc_hd__tt_025C_1v80.lib"
OUT="${OUT_DIR:-build/sky130}/${R}x${C}"
mkdir -p "$OUT"
PERIOD_PS="${PERIOD_PS:-20000}"

# Cổng lái đầu vào và tải đầu ra (fF) giả định của mỗi khối. Có file này thì abc mới chèn buffer, chỉnh cỡ cổng.
echo "set_driving_cell sky130_fd_sc_hd__inv_2" > "$OUT/abc.constr"
echo "set_load 33.4" >> "$OUT/abc.constr"

# Yosys bản Windows không tự mở rộng dấu *, để bash làm
RTL=rtl/accel/cnn1d
FILES=$(echo $RTL/{arith,conv1d,core,feeder,mem,pe,post,psm}/*.v)

# Các khối giữ nguyên ranh giới để có diện tích riêng. Phần còn lại gộp vào conv1d_layer_top.
KHOI="*pe_top *partial_sum_manager *conv1d_ifmap_feeder_top *conv1d_weight_feeder_top"
KHOI="$KHOI *conv1d_post_process *fmap_writer *conv1d_layer_controller"

# lpflow: cell cho miền nguồn riêng, cần thêm chân nguồn. probe: cell đo thử. Cả hai không dùng cho thiết kế này.
TRANH="-dont_use *lpflow* -dont_use *probe*"

# Bộ nhớ từ 256 ô trở lên: mặc định tách ra module riêng rồi coi là hộp đen. SRAM=macro thì thay bằng macro thật.
# ramstyle là chỉ dẫn cho Quartus, Yosys hiểu nhầm thành yêu cầu loại RAM nên phải bỏ.
if [ "${SRAM:-hop_den}" = macro ]; then
  BO_NHO="
  setattr -unset ramstyle @bo_nho_lon
  memory_libmap -lib scripts/sky130/sram.txt -D FIFO @bo_nho_lon *ring_buffer/* %i
  memory_libmap -lib scripts/sky130/sram.txt @bo_nho_lon *ring_buffer/* %d
  techmap -autoproc -map scripts/sky130/sram_map.v t:\$__SRAM_*"
else
  BO_NHO="
  setattr -set submod \"macro\" @bo_nho_lon
  submod
  select *_macro
  write_verilog -noattr -selected $OUT/bo_nho_sim.v
  select -clear
  blackbox *_macro"
fi
SRAM_LIB="$SKY130_DIR/CF_SRAM_1024x32/lib/CF_SRAM_1024x32_tt_180V_25C.lib"
FIFO_LIB="$SKY130_DIR/sky130A/libs.ref/sky130_sram_macros/lib/sky130_sram_1kbyte_1rw1r_32x256_8_TT_1p8V_25C.lib"

yosys -l "$OUT/yosys.log" -p "
  read_liberty -lib $SRAM_LIB
  read_liberty -lib $FIFO_LIB
  read_verilog -DSYNTHESIS $FILES
  hierarchy -top conv1d_layer_top -chparam ARRAY_ROWS $R -chparam ARRAY_COLS $C
  synth -run begin:fine

  select -set bo_nho_lon t:\$mem_v2 r:SIZE>=256 %i
  $BO_NHO

  # Gộp các module nhỏ trước khi gọi abc: mỗi lần gọi abc phải đọc lại file .lib 12 MB
  setattr -mod -set keep_hierarchy 1 $KHOI
  flatten
  synth -run fine:

  # Kiểm trước khi đổi sang cell sky130: sau đó check không biết chân nào là đầu ra nên báo nhầm
  check -assert
  select -assert-none t:\$dlatch t:\$_DLATCH* t:\$mem_v2

  # opt_merge: flip-flop của sky130 reset mức thấp, dfflibmap thêm một cổng đảo cho từng flip-flop, gộp lại thành một
  dfflibmap -liberty $LIB $TRANH
  opt_merge
  abc -liberty $LIB $TRANH -D $PERIOD_PS -constr $OUT/abc.constr
  # Hằng số 0, 1 nối vào macro phải đi qua cell tie: lúc đi dây không nối thẳng vào nguồn được
  hilomap -hicell sky130_fd_sc_hd__conb_1 HI -locell sky130_fd_sc_hd__conb_1 LO
  opt_clean
  tee -o $OUT/dien_tich.txt stat -liberty $LIB -liberty $SRAM_LIB -liberty $FIFO_LIB
  write_verilog -noattr $OUT/netlist.v
" > /dev/null

echo "Mảng ${R}x${C}: diện tích (um2). Mặc định chưa gồm SRAM macro, SRAM=macro thì đã gồm"
grep -E "Chip area" "$OUT/dien_tich.txt"
