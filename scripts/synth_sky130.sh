#!/usr/bin/env bash
# Mục đích: tổng hợp lõi CNN1D (conv1d_layer_top) sang cell sky130 bằng Yosys, in diện tích từng khối.
# Dùng:   SKY130_DIR=<thư mục thư viện> bash scripts/synth_sky130.sh R C
#   SKY130_DIR=D:/Tools/sky130 bash scripts/synth_sky130.sh 6 5
#   PERIOD_PS=10000 SKY130_DIR=... bash scripts/synth_sky130.sh 6 5     # đích 100 MHz, mặc định 20000 (50 MHz)
# Cần:    yosys; thư viện sky130_fd_sc_hd đã giải nén trong SKY130_DIR (đường dẫn kiểu D:/..., không dùng /d/...)
# Output: build/sky130/RxC/ (đổi thư mục gốc bằng biến OUT_DIR, đường dẫn tương đối so với gốc repo)
#         {yosys.log, netlist.v, bo_nho_sim.v, dien_tich.txt}
#         netlist.v    : netlist cell sky130, bộ nhớ lớn là hộp đen
#         bo_nho_sim.v : ruột của các hộp đen đó, chỉ dùng để mô phỏng netlist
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

yosys -l "$OUT/yosys.log" -p "
  read_verilog -DSYNTHESIS $FILES
  hierarchy -top conv1d_layer_top -chparam ARRAY_ROWS $R -chparam ARRAY_COLS $C
  synth -run begin:fine

  # Bộ nhớ từ 256 ô trở lên sẽ là SRAM macro: tách ra module riêng rồi coi là hộp đen
  select -set bo_nho_lon t:\$mem_v2 r:SIZE>=256 %i
  setattr -set submod \"macro\" @bo_nho_lon
  submod
  select *_macro
  write_verilog -noattr -selected $OUT/bo_nho_sim.v
  select -clear
  blackbox *_macro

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
  opt_clean
  tee -o $OUT/dien_tich.txt stat -liberty $LIB
  write_verilog -noattr $OUT/netlist.v
" > /dev/null

echo "Mảng ${R}x${C}: diện tích logic (um2), chưa gồm SRAM macro"
grep -E "Chip area" "$OUT/dien_tich.txt"
