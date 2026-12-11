#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d "${TMPDIR:-/tmp}/ecg-post-tests.XXXXXX")
trap 'rm -rf "$out"' EXIT
compiler=${IVERILOG:-iverilog}
runtime=${VVP:-vvp}
flags=(-g2012)
if [[ -n ${IVL_BASE:-} ]]; then flags+=(-B "$IVL_BASE"); fi
"${PYTHON:-python3}" sim/gen_post_vectors.py "$out/vectors.txt"
"$compiler" "${flags[@]}" -s tb_post_process -o "$out/post.vvp" -f filelist.f tb/tb_post_process.v
"$runtime" "$out/post.vvp" "+vectors=$out/vectors.txt"
"$compiler" "${flags[@]}" -s tb_conv1d_tile_top -o "$out/tile.vvp" -f filelist.f tb/tb_conv1d_tile_top.v
"$runtime" "$out/tile.vvp" > "$out/tile.log"
if grep -Eq '\[FAIL\]|FAILED|TIMEOUT' "$out/tile.log"; then cat "$out/tile.log"; exit 1; fi
grep 'ALL TESTS PASSED' "$out/tile.log"
