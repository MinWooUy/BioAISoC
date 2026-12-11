#!/usr/bin/env bash
# Mục đích: build và chạy model thời gian mới (tile planner + timing model), in kết quả từng layer.
# Dùng:   bash scripts/run_timing.sh [tùy chọn]
#   bash scripts/run_timing.sh                              # 7x7, profile RTL hiện tại, so với số đo
#   bash scripts/run_timing.sh --array 7x7,4x4,8x4 --detail # nhiều mảng, in 8 pha từng nhóm ô
#   bash scripts/run_timing.sh --sweep --array 3x3,4x4,6x8,7x7,8x4,4x8,8x8
#   bash scripts/run_timing.sh --sweep --bpc 4 --overlap --array 7x7,4x4,8x4   # thử RTL cải tiến
#   bash scripts/run_timing.sh --keys                       # liệt kê hệ số đổi được bằng --set
#   bash scripts/run_timing.sh --array 7x7 --detail --format md > build/timing_7x7.md   # bảng Markdown cho log
# Tùy chọn đầy đủ: xem đầu file model/test/run_timing.cpp
# Mã thoát: 0 ổn, 1 lỗi build/chạy, 2 sai tham số
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CXX="${CXX:-/c/msys64/ucrt64/bin/g++.exe}"
mkdir -p "$ROOT/build"
OUT="${OUT:-$ROOT/build/run_timing.exe}"

# MSYS2 phải có trong PATH, nếu không g++ thoát mã 1 mà không in lỗi
export PATH="/c/msys64/ucrt64/bin:$PATH"

"$CXX" -std=c++17 -Wall -Wextra -static \
  -I"$ROOT/model/c_ref/include" \
  -I"$ROOT/model/perf/include" \
  -I"$ROOT/model/ecg/generated" \
  -I"$ROOT/model/common/include" \
  "$ROOT/model/common/src/table_print.cpp" \
  "$ROOT/model/perf/src/tile_planner.cpp" \
  "$ROOT/model/perf/src/timing_model.cpp" \
  "$ROOT/model/perf/src/analytical_model.cpp" \
  "$ROOT/model/test/run_timing.cpp" \
  -o "$OUT"

"$OUT" "$@"
