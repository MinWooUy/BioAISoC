#!/usr/bin/env bash

# Mục đích: Chạy DSE theo mô hình thời gian với mảng SA.
# Input: model/c_ref/include, model/perf/include, model/ecg/generated, model/perf/src/*.cpp
# Output: eval_perf.exe
# Mã thoát: 0: ổn, 1: lỗi, 2: sai tham số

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

# 4. Biên dịch
"$CXX" -Wall -Wextra -static \
  -I"$ROOT/model/c_ref/include" \
  -I"$ROOT/model/perf/include" \
  -I"$ROOT/model/ecg/generated" \
  "$ROOT/model/perf/src/analytical_model.cpp" \
  "$ROOT/model/perf/src/main_eval.cpp" \
  -o "$OUT"

# 5. Chạy
"$OUT" "$@"