#!/usr/bin/env bash

# Mục đích: build và chạy đánh giá PPA + quét DSE (model/perf/src/main_eval.cpp):
#           quét mảng 1x1..9x9 x tần số theo ràng buộc, chọn WINNER, in dashboard + chi tiết layer + SUMMARY.
#           Ràng buộc mặc định theo từng mạng và cách chọn: docs/model/perf_model.md mục 6.
# Dùng:   bash scripts/run_perf.sh [--format text|md|csv] [--tech fpga|sky130] [--freqs 25,50,100] [--lat-max MS]
#                                  [--objective smart|minpe|lat|fps|pwr|eeff|aeff] ...   (--help: đủ tùy chọn)
#   bash scripts/run_perf.sh                                 # in ra màn hình (text), FPGA MAX 10
#   MODEL=ppg bash scripts/run_perf.sh                       # mạng PPG (mặc định ecg)
#   bash scripts/run_perf.sh --tech sky130                   # ASIC sky130; ô chưa có số in "chua do"
#   bash scripts/run_perf.sh --format md  > build/perf_sweep.md
#   bash scripts/run_perf.sh --format csv > build/perf_sweep.csv   # CSV: bảng quét đủ ứng viên
# Build:  include model/{c_ref/include, perf/include, ecg/generated, common/include};
#         nguồn common/src/table_print.cpp, perf/src/{tile_planner, timing_model, analytical_model, main_eval}.cpp
# Output: build/eval_perf.exe (đổi bằng biến OUT=..., compiler bằng CXX=...)
# Mã thoát: 0 ổn, 1 lỗi build/chạy, 2 sai tham số

#-e: dừng ngay
#-u: dùng biến chưa khai báo là báo lỗi
#-o pipefail: lỗi giữa đường ống | không bị nuốt
set -euo pipefail # Gặp lỗi thì như trên

# Tìm thư mục gốc repo
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# Khai báo compiler và file exe tạm (cho phép biến đổi môi trường)
CXX="${CXX:-/c/msys64/ucrt64/bin/g++.exe}"

mkdir -p "$ROOT/build"
OUT="${OUT:-$ROOT/build/eval_perf.exe}"

# Đưa MSYS2 vào PATH để không bị lỗi thiếu DLL khi chạy trên Windows
export PATH="/c/msys64/ucrt64/bin:$PATH"

# Biên dịch
MODEL="${MODEL:-ecg}"
"$CXX" -Wall -Wextra -static \
  -DMODEL_KEY="\"$MODEL\"" \
  -I"$ROOT/model/c_ref/include" \
  -I"$ROOT/model/perf/include" \
  -I"$ROOT/model/$MODEL/generated" \
  -I"$ROOT/model/common/include" \
  "$ROOT/model/common/src/table_print.cpp" \
  "$ROOT/model/perf/src/tile_planner.cpp" \
  "$ROOT/model/perf/src/timing_model.cpp" \
  "$ROOT/model/perf/src/analytical_model.cpp" \
  "$ROOT/model/perf/src/main_eval.cpp" \
  -o "$OUT"

# Chạy
"$OUT" "$@"