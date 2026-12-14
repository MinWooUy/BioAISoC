"""Sinh code C (và vector cho testbench RTL) từ weights.h của một mô hình ECG hoặc PPG.

  python model/scripts/gen_c_model.py                                        # ECG, ml/export/ecg_seminar
  python model/scripts/gen_c_model.py --export ml/export/ecg_v1              # ECG tự train
  python model/scripts/gen_c_model.py --model ppg                            # PPG, ml/export/ppg_v1 (có dilation)
  python model/scripts/gen_c_model.py --model ppg --rtl-vectors THU_MUC      # chỉ ghi vector cho tb_model_layers.v

Kích thước từng layer đọc từ các #define trong weights.h, nên mô hình khác kích thước không phải sửa file này.
"""
import argparse
import json
import re
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parent.parent.parent
N_CONV = 4
SHIFT_MAX = 31

# Phần khác nhau giữa hai mô hình: export mặc định, đơn vị mẫu trong tên file golden, tên mảng vào/ra
MODELS = {
    "ecg": dict(export="ecg_seminar", unit="beat", x="z_q", aux="rr_q", out="logits", pred="pred"),
    "ppg": dict(export="ppg_v1", unit="win", x="x_q", aux=None, out="out_i32", pred=None),
}


# ---------------------------------------------------------------- đọc weights.h
def parse_c_array(header: str, ctype: str, name: str) -> np.ndarray:
    m = re.search(rf"static\s+const\s+{ctype}\s+{name}\s*\[[^=]+\]\s*=\s*\{{(.*?)\}};", header, re.S)
    if m is None:
        raise RuntimeError(f"Không tìm thấy {name}")
    return np.array([int(v) for v in re.findall(r"-?\d+", m.group(1))], dtype=np.int64)


def parse_define(header: str, name: str, default: int = None) -> int:
    m = re.search(rf"#define\s+{name}\s+(-?\d+)", header)
    if m is not None:
        return int(m.group(1))
    if default is None:
        raise RuntimeError(f"Không tìm thấy #define {name}")
    return default


def same_pad(header: str, n: int) -> int:
    """Số hàng 0 ở mỗi đầu vào của conv n (đệm 'same')."""
    return parse_define(header, f"CONV{n}_DILATION", 1) * (parse_define(header, f"CONV{n}_K") // 2)


def window_length(header: str, model: str) -> int:
    if model == "ppg":
        return parse_define(header, "PPG_WIN_LEN")
    return 2 * parse_define(header, "WIN_HALF")


def load_conv_layers(header: str, win_len: int) -> list:
    """conv0..conv3: pool sau conv0..2, GAP ở conv3; pad_next là phần đệm mà layer sau cần."""
    layers = []
    out_len = win_len
    for n in range(N_CONV):
        cout = parse_define(header, f"CONV{n}_COUT")
        cin = parse_define(header, f"CONV{n}_CIN")
        kw = parse_define(header, f"CONV{n}_K")
        pool = parse_define(header, f"CONV{n}_POOL")
        is_last = n == N_CONV - 1
        pad_next = 0 if is_last else same_pad(header, n + 1)
        # [Cout][Cin][Kw] -> [Cout][Kw][Cin] -> phẳng [Cout * K]
        weight = parse_c_array(header, "int8_t", f"CONV{n}_W").reshape(cout, cin, kw)
        layers.append(dict(
            name=f"conv{n}", cout=cout, cin=cin, kw=kw, dilation=parse_define(header, f"CONV{n}_DILATION", 1),
            pool=pool, gap=int(is_last), pad_next=pad_next,
            out_len=out_len, flags="F_NONE", gap_ch=0, aux_ch=0,
            weight=weight.transpose(0, 2, 1).reshape(-1),
            bias=parse_c_array(header, "int32_t", f"CONV{n}_B"),
            shift=parse_c_array(header, "int8_t", f"CONV{n}_SHIFT"),
            preshift=None,
        ))
        if pool:
            out_len //= 2
    return layers


def load_fc_layers(header: str) -> list:
    """FC1 ghép nhánh GAP + nhánh phụ (RR); FC2 cho INT32 thô, có argmax khi là bài toán phân lớp."""
    n_hidden = parse_define(header, "FC1_OUT")
    n_gap = parse_define(header, "FC1_GAP_IN")
    n_aux = parse_define(header, "FC1_RR_IN")
    n_out = parse_define(header, "FC2_OUT")
    w_gap = parse_c_array(header, "int8_t", "FC1_WG").reshape(n_hidden, n_gap)
    w_aux = parse_c_array(header, "int8_t", "FC1_WR").reshape(n_hidden, n_aux)
    if parse_c_array(header, "int8_t", "FC1_SHIFT_R").any():
        raise ValueError("FC1_SHIFT_R phải bằng 0: row_combine cộng nhánh phụ không qua dịch bit")
    fc1 = dict(
        name="fc1", cout=n_hidden, cin=n_gap + n_aux, kw=1, dilation=1, pool=0, gap=0, pad_next=0, out_len=3,
        flags="F_ROW_COMBINE | F_GAP_IN", gap_ch=n_gap, aux_ch=n_aux,
        weight=np.concatenate([w_gap, w_aux], axis=1).reshape(-1),
        bias=parse_c_array(header, "int32_t", "FC1_B"),
        shift=parse_c_array(header, "int8_t", "FC1_SHIFT_OUT"),
        preshift=parse_c_array(header, "int8_t", "FC1_SHIFT_G"),
    )
    fc2 = dict(
        name="fc2", cout=n_out, cin=n_hidden, kw=1, dilation=1, pool=0, gap=0, pad_next=0, out_len=1,
        flags="F_OUT_INT32 | F_ARGMAX" if n_out > 1 else "F_OUT_INT32", gap_ch=0, aux_ch=0,
        weight=parse_c_array(header, "int8_t", "FC2_W"),
        bias=parse_c_array(header, "int32_t", "FC2_B"),
        shift=None,
        preshift=None,
    )
    return [fc1, fc2]


def load_model(weights_h: Path, model: str) -> list:
    header = weights_h.read_text(encoding="utf-8")
    layers = load_conv_layers(header, window_length(header, model)) + load_fc_layers(header)
    for layer in layers:
        layer["k_len"] = layer["kw"] * layer["cin"]
        # Hợp đồng hw_contract.h: shift/preshift trong [0, 31], không có shift âm
        for key in ("shift", "preshift"):
            arr = layer[key]
            if arr is not None and (arr.min() < 0 or arr.max() > SHIFT_MAX):
                raise ValueError(f"{layer['name']}: {key} ngoài [0, {SHIFT_MAX}] (min={arr.min()}, max={arr.max()})")
    return layers


# ---------------------------------------------------------------- xuất code C
def fmt_c_array(ctype: str, name: str, arr: np.ndarray, per_line: int = 16) -> str:
    vals = [str(int(v)) for v in arr.reshape(-1)]
    lines = [", ".join(vals[i:i + per_line]) for i in range(0, len(vals), per_line)]
    body = ",\n    ".join(lines)
    return f"static const {ctype} {name}[{len(vals)}] = {{\n    {body}\n}};\n"


def emit_c_files(layers: list, out_dir: Path, model_tag: str) -> None:
    out_dir.mkdir(parents=True, exist_ok=True)
    tag = model_tag.upper()

    w_lines = [f"#ifndef {tag}_WEIGHTS_H", f"#define {tag}_WEIGHTS_H", "#include <stdint.h>\n"]
    for layer in layers:
        p = layer["name"].upper()
        w_lines.append(fmt_c_array("int8_t", f"{p}_W", layer["weight"]))
        w_lines.append(fmt_c_array("int32_t", f"{p}_B", layer["bias"]))
        if layer["shift"] is not None:
            w_lines.append(fmt_c_array("int8_t", f"{p}_SHIFT", layer["shift"]))
        if layer["preshift"] is not None:
            w_lines.append(fmt_c_array("int8_t", f"{p}_PRESHIFT", layer["preshift"]))
    w_lines.append(f"#endif /* {tag}_WEIGHTS_H */")
    (out_dir / "model_weights.h").write_text("\n".join(w_lines), encoding="utf-8")

    g_lines = [
        f"#ifndef {tag}_GRAPH_H",
        f"#define {tag}_GRAPH_H",
        '#include "hw_contract.h"',
        '#include "model_weights.h"\n',
        f"#define MODEL_NUM_LAYERS {len(layers)}\n",
        "static const LayerConfig MODEL_LAYERS[MODEL_NUM_LAYERS] = {",
    ]
    for layer in layers:
        p = layer["name"].upper()
        shift_ptr = f"{p}_SHIFT" if layer["shift"] is not None else "NULL"
        preshift_ptr = f"{p}_PRESHIFT" if layer["preshift"] is not None else "NULL"
        g_lines.append(
            f'    {{ "{layer["name"]}", {layer["out_len"]}, {layer["cout"]}, {layer["cin"]}, {layer["kw"]}, {layer["dilation"]}, '
            f'{layer["k_len"]}, {layer["pool"]}, {layer["gap"]}, {layer["pad_next"]}, {layer["flags"]}, '
            f'{layer["gap_ch"]}, {layer["aux_ch"]}, {p}_W, {p}_B, {shift_ptr}, {preshift_ptr} }},'
        )
    g_lines.append("};\n")
    g_lines.append(f"#endif /* {tag}_GRAPH_H */")
    (out_dir / "model_graph.h").write_text("\n".join(g_lines), encoding="utf-8")


# ---------------------------------------------------------------- xuất vector cho RTL (tb_model_layers.v)
FLAG_BITS = {"F_NONE": 0, "F_OUT_INT32": 1, "F_ARGMAX": 2, "F_ROW_COMBINE": 4, "F_GAP_IN": 8}


def write_hex(path: Path, values, bits: int) -> None:
    digits = bits // 4
    mask = (1 << bits) - 1
    lines = [f"{int(v) & mask:0{digits}x}" for v in np.asarray(values).reshape(-1)]
    path.write_text("\n".join(lines) + "\n", encoding="ascii")


def pad_channel_last(fmap: np.ndarray, pad: int) -> np.ndarray:
    """[C][L] -> X[t][c] có thêm pad hàng 0 ở hai đầu, trải phẳng như trong ifmap SRAM."""
    return np.pad(fmap.T, ((pad, pad), (0, 0))).reshape(-1)


def golden_array(golden_dir: Path, segment: str, unit: str, name: str, info: dict) -> np.ndarray:
    meta = info["arrays"][f"{unit}_{name}"]
    return np.fromfile(golden_dir / meta["file"], dtype=meta["dtype"]).reshape(meta["shape"])


def layer_expected(layer: dict, n: int, window: int, golden: dict) -> np.ndarray:
    """Các byte mà RTL phải có sau layer n (cùng bố trí với ifmap SRAM; GAP: u16 little-endian)."""
    if n < N_CONV - 1:
        return pad_channel_last(golden[f"pool{n}"][window], layer["pad_next"])
    if n == N_CONV - 1:
        return np.frombuffer(golden["gap"][window].astype("<u2").tobytes(), dtype=np.uint8)
    if layer["name"] == "fc1":
        return golden["fc1"][window]
    out = np.frombuffer(np.atleast_1d(golden["out"][window]).astype("<i4").tobytes(), dtype=np.uint8)
    if "F_ARGMAX" in layer["flags"]:
        out = np.append(out, golden["pred"][window])
    return out


def emit_rtl_vectors(layers: list, golden_dir: Path, names: dict, out_dir: Path, segment: str, n_windows: int) -> str:
    """Ghi cfg/w/b/s/p (trọng số) và x/aux_in/exp (n_windows mẫu đầu của một đoạn golden) dạng hex."""
    manifest = json.loads((golden_dir / "manifest.json").read_text(encoding="utf-8"))
    by_name = {seg["name"]: seg for seg in manifest["segments"]}
    segment = segment or manifest["segments"][0]["name"]
    if segment not in by_name:
        raise SystemExit(f"không có đoạn golden {segment}; các đoạn: {', '.join(by_name)}")
    info = by_name[segment]

    golden = {}
    for name in ("pool0", "pool1", "pool2", "gap", "fc1"):
        golden[name] = golden_array(golden_dir, segment, names["unit"], name, info)
    golden["x"] = golden_array(golden_dir, segment, names["unit"], names["x"], info)
    golden["out"] = golden_array(golden_dir, segment, names["unit"], names["out"], info)
    n_windows = min(n_windows, len(golden["x"]))
    n_aux = layers[N_CONV]["aux_ch"]
    aux = np.zeros((n_windows, n_aux), dtype=np.int8)
    if names["aux"]:
        aux = golden_array(golden_dir, segment, names["unit"], names["aux"], info)[:n_windows]
    if names["pred"]:
        golden["pred"] = golden_array(golden_dir, segment, names["unit"], names["pred"], info)

    first = layers[0]
    x_all, exp_all = [], []
    for window in range(n_windows):
        x = golden["x"][window].reshape(first["cin"], first["out_len"])
        x_all.append(pad_channel_last(x, first["dilation"] * (first["kw"] // 2)))
        for n, layer in enumerate(layers):
            exp_all.append(layer_expected(layer, n, window, golden))

    # cfg: 4 từ đầu, rồi mỗi layer 12 từ
    cfg = [len(layers), n_windows, len(x_all[0]), n_aux]
    for n, layer in enumerate(layers):
        flags = sum(FLAG_BITS[f.strip()] for f in layer["flags"].split("|"))
        cfg += [layer["out_len"], layer["cout"], layer["k_len"], layer["cin"], layer["pool"], layer["gap"],
                layer["pad_next"], flags, len(layer["weight"]), len(exp_all[n]),
                layer["cin"], (layer["dilation"] - 1) * layer["cin"]]   # row_len, row_skip

    weights, biases, shifts, preshifts = [], [], [], []
    for layer in layers:
        zeros = np.zeros(layer["cout"], dtype=np.int64)
        weights.append(layer["weight"])
        biases.append(layer["bias"])
        shifts.append(zeros if layer["shift"] is None else layer["shift"])
        preshifts.append(zeros if layer["preshift"] is None else layer["preshift"])

    out_dir.mkdir(parents=True, exist_ok=True)
    write_hex(out_dir / "cfg.hex", cfg, 32)
    write_hex(out_dir / "w.hex", np.concatenate(weights), 8)
    write_hex(out_dir / "b.hex", np.concatenate(biases), 32)
    write_hex(out_dir / "s.hex", np.concatenate(shifts), 8)
    write_hex(out_dir / "p.hex", np.concatenate(preshifts), 8)
    write_hex(out_dir / "x.hex", np.concatenate(x_all), 8)
    write_hex(out_dir / "aux_in.hex", aux, 8)   # "aux.hex" là tên thiết bị cấm trên Windows
    write_hex(out_dir / "exp.hex", np.concatenate(exp_all), 8)
    return f"{segment}, {n_windows} windows"


# ---------------------------------------------------------------- dòng lệnh
def main() -> None:
    ap = argparse.ArgumentParser(description="Sinh model/<mô hình>/generated/ từ <export>/weights.h")
    ap.add_argument("--model", choices=tuple(MODELS), default="ecg", help="mô hình (mặc định ecg)")
    ap.add_argument("--export", type=Path, default=None,
                    help="thư mục chứa weights.h và golden/ (mặc định ml/export/ecg_seminar hoặc ml/export/ppg_v1)")
    ap.add_argument("--rtl-vectors", type=Path, default=None, metavar="THU_MUC",
                    help="ghi vector hex cho tb_model_layers.v vào THU_MUC, không sinh code C")
    ap.add_argument("--segment", default=None, help="đoạn golden cho --rtl-vectors (mặc định đoạn đầu)")
    ap.add_argument("--windows", type=int, default=1, help="số mẫu đầu đoạn cho --rtl-vectors (mặc định 1)")
    args = ap.parse_args()

    names = MODELS[args.model]
    export_dir = args.export if args.export is not None else ROOT / "ml" / "export" / names["export"]
    weights_h = export_dir / "weights.h"
    if not weights_h.is_file():
        raise SystemExit(f"không thấy {weights_h} (chạy scripts/fetch_seminar_export.sh hoặc đặt --export)")
    layers = load_model(weights_h, args.model)

    if args.rtl_vectors is not None:
        what = emit_rtl_vectors(layers, export_dir / "golden", names, args.rtl_vectors, args.segment, args.windows)
        print(f"Wrote RTL vectors ({what}) to {args.rtl_vectors}")
        return
    out_dir = ROOT / "model" / args.model / "generated"
    emit_c_files(layers, out_dir, args.model)
    print(f"Generated {out_dir.relative_to(ROOT).as_posix()}/model_weights.h and model_graph.h from {weights_h}")


if __name__ == "__main__":
    main()
