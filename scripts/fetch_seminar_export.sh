#!/usr/bin/env bash

# Mục đích: lấy bộ export ECG của nhóm môn học (W1: weights.h + vector golden) vào ml/export/ecg_seminar/
#           để chạy gen_c_model.py và c_ref. Dữ liệu này KHÔNG commit (gitignore ml/export/*/).
# Dùng:   SEMINAR_ROOT=<repo seminar> bash scripts/fetch_seminar_export.sh [--all]
#   mặc định: weights.h + golden/manifest.json + 17 file rec101_93600_beat_*.bin (~3,9 MB, đủ cho c_ref)
#   --all   : chép toàn bộ golden/ (8 đoạn, ~46 MB, cần cho host/ecg_layer_host.py)
# Nguồn:  <SEMINAR_ROOT>/export/ (sinh bằng scripts/export_c.py của repo seminar; .bin tái tạo được,
#         manifest có SHA-256). Model: 2026-10-15_581b4c74_final_A5_svdb_n25_lite_e3.
# Kiểm:   so SHA-256 từng file đã chép với manifest.
# Output: ml/export/ecg_seminar/{weights.h, golden/}
# Mã thoát: 0 ổn, 1 thiếu nguồn hoặc lệch SHA-256, 2 sai tham số

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DST="${DST:-$ROOT/ml/export/ecg_seminar}"

ALL=0
case "${1:-}" in
  "")    ;;
  --all) ALL=1 ;;
  *)     echo "tham số không hợp lệ: $1 (chỉ có --all)" >&2; exit 2 ;;
esac

if [ -z "${SEMINAR_ROOT:-}" ]; then
  echo "chưa đặt SEMINAR_ROOT (đường dẫn repo seminar, chứa export/weights.h)" >&2
  exit 1
fi
SRC="$SEMINAR_ROOT/export"
if [ ! -f "$SRC/weights.h" ] || [ ! -f "$SRC/golden/manifest.json" ]; then
  echo "không thấy $SRC/weights.h hoặc $SRC/golden/manifest.json" >&2
  exit 1
fi

mkdir -p "$DST/golden"
cp "$SRC/weights.h" "$DST/"
cp "$SRC/golden/manifest.json" "$DST/golden/"
if [ "$ALL" = 1 ]; then
  cp "$SRC"/golden/*.bin "$DST/golden/"
else
  cp "$SRC"/golden/rec101_93600_beat_*.bin "$DST/golden/"
fi

# So SHA-256 của các .bin đã chép với manifest
PYTHONUTF8=1 python - "$DST/golden" <<'EOF'
import hashlib, json, sys
from pathlib import Path
d = Path(sys.argv[1])
m = json.loads((d / "manifest.json").read_text(encoding="utf-8"))
want = {a["file"]: a["sha256"] for s in m["segments"] for a in s["arrays"].values()}
bad = n = 0
for f in sorted(d.glob("*.bin")):
    n += 1
    if want.get(f.name) != hashlib.sha256(f.read_bytes()).hexdigest():
        print("LỆCH SHA-256:", f.name); bad += 1
print(f"{n} file .bin, {bad} lệch; model {m['model']}")
sys.exit(1 if bad or n == 0 else 0)
EOF
echo "xong: $DST"
