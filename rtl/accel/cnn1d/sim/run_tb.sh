#!/usr/bin/env bash
# Chạy testbench bằng ModelSim (Intel FPGA Edition), không cần mở Quartus.
# Hướng dẫn đầy đủ: docs/sim-flow.md
#
#   sim/run_tb.sh tb_conv1d_tile_top        # chạy 1 testbench (chế độ dòng lệnh)
#   sim/run_tb.sh ring_buffer               # tên module cũng được: tự tìm tb/tb_ring_buffer.v
#   sim/run_tb.sh all                       # chạy mọi testbench trong tb/ (regression)
#   sim/run_tb.sh --wave tb_ring_buffer     # chạy và ghi mọi tín hiệu vào sim/out/<tb>.wlf
#   sim/run_tb.sh --gui  tb_ring_buffer     # mở ModelSim GUI, thêm mọi tín hiệu vào cửa sổ wave
#   sim/run_tb.sh --param ARRAY_ROWS=7 --param ARRAY_COLS=7 tb_conv1d_tile_top
#   MODEL=ppg WINDOWS=2 sim/run_tb.sh --iverilog tb_model_layers   # trọn một mạng (ecg | ppg), không nằm trong all
#   EXPORT=../../../ml/export/ppg_v0 MODEL=ppg sim/run_tb.sh --iverilog tb_model_layers   # bộ trọng số khác bộ mặc định
#   MODEL=ppg CYCLES=85613 sim/run_tb.sh tb_cnn1d_wrapper   # trọn mạng qua bus AHB, kiểm cả tổng CYCLES; bỏ MODEL thì chỉ chạy lớp nhỏ
#   DUMP=../../../build/dbg LAYERS=2 MODEL=ecg sim/run_tb.sh --iverilog tb_model_layers     # ghi đầu ra từng lớp để so bằng common/compare.py; chỉ chạy 2 lớp đầu
#
# Mã thoát: 0 khi mọi testbench PASS, 1 khi có testbench lỗi hoặc FAIL.
# Đổi đường dẫn ModelSim bằng biến MODELSIM nếu cài chỗ khác.
set -euo pipefail
cd "$(dirname "$0")/.."

# MSIM=${MODELSIM:-/c/intelFPGA_lite/18.1/modelsim_ase/win32aloem}
# OUT=sim/out
# MODE=batch
# GENERIC_ARGS=()

SIM=${SIM:-modelsim} # modelsim | iverilog
MSIM=${MODELSIM:-/c/intelFPGA_lite/18.1/modelsim_ase/win32aloem}
IVERILOG=${IVERILOG:-/c/msys64/ucrt64/bin/iverilog}
VVP=${VVP:-/c/msys64/ucrt64/bin/vvp}
OUT=sim/out
MODE=batch
PARAM_LIST=()

while [ "$#" -gt 0 ]; do
	case "$1" in
		--iverilog) SIM=iverilog; shift;;
		--wave) MODE=wave; shift ;;
		--gui)  MODE=gui;  shift ;;
		--param)
			[ "$#" -ge 2 ] || { echo "--param cần NAME=VALUE" >&2; exit 2; }
			case "$2" in
				*=*) PARAM_LIST+=("$2"); shift 2 ;;
				*) echo "--param cần NAME=VALUE" >&2; exit 2 ;;
			esac
			;;
		*) break ;;
	esac
done

mkdir -p "$OUT"
if [ "$SIM" = modelsim ]; then
	[ -d "$OUT/work" ] || "$MSIM/vlib" "$OUT/work" > /dev/null
else
	export PATH="/c/msys64/ucrt64/bin:$PATH"
fi

# Nhận tên testbench, tên module, hoặc đường dẫn file (.v)
resolve_tb() {
	local name
	name=$(basename "$1" .v)
	if [ -f "tb/$name.v" ]; then echo "$name"
	elif [ -f "tb/tb_$name.v" ]; then echo "tb_$name"
	else echo "Không tìm thấy testbench cho '$1' (cần tb/$name.v hoặc tb/tb_$name.v)" >&2; return 1
	fi
}

compile() {
	local tb=$1
	if [ "$SIM" = iverilog ]; then
		local pflags=() p
		for p in "${PARAM_LIST[@]}"; do pflags+=("-P" "$tb.$p"); done
		if ! "$IVERILOG" -g2012 -s "$tb" "${pflags[@]}" -o "$OUT/$tb.vvp" -f filelist.f "tb/$tb.v" > "$OUT/$tb.iverilog.log" 2>&1; then
			echo "$tb: LỖI BIÊN DỊCH (log: $OUT/$tb.iverilog.log)"
			head -5 "$OUT/$tb.iverilog.log"
			return 1
		fi
	else
		if ! "$MSIM/vlog" -quiet -work "$OUT/work" -f filelist.f "tb/$tb.v" > "$OUT/$tb.vlog.log"; then
			echo "$tb: LỖI BIÊN DỊCH (log: $OUT/$tb.vlog.log)"
			grep -E '\*\* Error' "$OUT/$tb.vlog.log" | head -5
			return 1
		fi
	fi
}

# Plusargs riêng của từng testbench (sinh input trước khi chạy nếu cần), đặt vào mảng TB_ARGS.
tb_args() {
	TB_ARGS=()
	case "$1" in
		tb_post_process)
			"${PYTHON:-python}" sim/gen_post_vectors.py "$OUT/post_vectors.txt" > /dev/null || return 1
			TB_ARGS+=("+vectors=$OUT/post_vectors.txt") ;;
		tb_model_layers | tb_cnn1d_wrapper)
			# Wrapper: không đặt MODEL thì chỉ chạy các nhóm lớp nhỏ, không cần vector
			[ "$1" = tb_cnn1d_wrapper ] && [ -z "${MODEL:-}" ] && return 0
			local model=${MODEL:-ppg} export_dir=()
			[ -n "${EXPORT:-}" ] && export_dir=(--export "$EXPORT")
			"${PYTHON:-python}" ../../../model/scripts/gen_c_model.py --model "$model" "${export_dir[@]}" \
				--rtl-vectors "$OUT/$model" --windows "${WINDOWS:-1}" > /dev/null || return 1
			TB_ARGS+=("+dir=$OUT/$model")
			[ -n "${LAYERS:-}" ] && TB_ARGS+=("+layers=$LAYERS")
			[ -n "${CYCLES:-}" ] && TB_ARGS+=("+cycles=$CYCLES")
			if [ -n "${DUMP:-}" ]; then mkdir -p "$DUMP/rtl"; TB_ARGS+=("+dump=$DUMP/rtl"); fi ;;
	esac
}

run_one() {
	local tb=$1 do_cmd="run -all; quit -f"
	compile "$tb" || return 1
	tb_args "$tb" || { echo "$tb: LỖI SINH INPUT"; return 1; }
	[ "$MODE" = wave ] && do_cmd="log -r /*; run -all; quit -f"
	if [ "$SIM" = iverilog ]; then
		if ! "$VVP" "$OUT/$tb.vvp" "${TB_ARGS[@]}" > "$OUT/$tb.log" 2>&1; then
			echo "$tb: LỖI MÔ PHỎNG (log: $OUT/$tb.log)"
			tail -5 "$OUT/$tb.log"
			return 1
		fi
	else
		local gflags=() p
		for p in "${PARAM_LIST[@]}"; do gflags+=("-g$p"); done
		if ! "$MSIM/vsim" -c -lib "$OUT/work" -l "$OUT/$tb.log" -wlf "$OUT/$tb.wlf" \
			"${gflags[@]}" -do "$do_cmd" "$tb" "${TB_ARGS[@]}" > /dev/null; then
			echo "$tb: LỖI MÔ PHỎNG (log: $OUT/$tb.log)"
			grep -E '\*\* (Error|Fatal)' "$OUT/$tb.log" | head -5
			return 1
		fi
	fi
	local pass fails fatal
	pass=$(grep -c 'PASS' "$OUT/$tb.log" || true)
	fails=$(grep -c -E '\[FAIL\]|FAIL:|FAILED|TIMEOUT|ERROR' "$OUT/$tb.log" || true)
	# vsim -c vẫn thoát mã 0 khi testbench gọi $fatal/$error: phải đọc log
	fatal=$(grep -c -E '^# \*\* (Fatal|Error)' "$OUT/$tb.log" || true)
	echo "$tb: PASS=$pass FAIL=$fails FATAL=$fatal (log: $OUT/$tb.log)"
	[ "$fatal" -gt 0 ] && grep -E '^# \*\* (Fatal|Error)' "$OUT/$tb.log" | head -3
	[ "$pass" -eq 0 ] && echo "  không có dòng PASS nào: coi là lỗi"
	[ "$MODE" = wave ] && echo "  waveform: $MSIM/vsim -view $OUT/$tb.wlf"
	[ "$fails" -eq 0 ] && [ "$fatal" -eq 0 ] && [ "$pass" -gt 0 ]
}

run_gui() {
	local tb=$1 gflags=() p
	[ "$SIM" = modelsim ] || { echo "--gui chỉ hỗ trợ ModelSim"; return 1; }
	compile "$tb" || return 1
	tb_args "$tb" || return 1
	for p in "${PARAM_LIST[@]}"; do gflags+=("-g$p"); done
	echo "$tb: mở ModelSim GUI (đóng cửa sổ để quay lại terminal)"
	"$MSIM/vsim" -gui -lib "$OUT/work" -wlf "$OUT/$tb.wlf" \
		"${gflags[@]}" -do "log -r /*; add wave -r /*; run -all; wave zoom full" "$tb" "${TB_ARGS[@]}"
}

target="${1:?Cần tên testbench, ví dụ: sim/run_tb.sh tb_conv1d_tile_top}"

if [ "$target" = all ]; then
	[ "$MODE" = gui ] && { echo "--gui chỉ chạy được với 1 testbench"; exit 1; }
	failed=0
	for f in tb/*.v; do
		tb=$(basename "$f" .v)
		# Chạy trọn một mạng mất hàng chục phút nên chỉ chạy khi gọi đúng tên
		if [ "$tb" = tb_model_layers ]; then echo "$tb: không nằm trong all, chạy riêng khi cần"; continue; fi
		run_one "$tb" || failed=$((failed + 1))
	done
	echo "----"
	if [ "$failed" -eq 0 ]; then echo "REGRESSION: tất cả PASS"; else echo "REGRESSION: $failed testbench lỗi"; exit 1; fi
else
	tb=$(resolve_tb "$target")
	if [ "$MODE" = gui ]; then run_gui "$tb"; else run_one "$tb"; fi
fi
