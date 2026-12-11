import re
from pathlib import Path
import numpy as np

# Đọc model ECG từ <export>/weights.h (tái sử dụng ecg_layer_host.py)
def parse_c_array(header: str, ctype: str, name: str) -> np.ndarray:
    m = re.search(rf"static\s+const\s+{ctype}\s+{name}\s*\[[^=]+\]\s*=\s*\{{(.*?)\}};", header, re.S)
    if m is None:
        raise RuntimeError(f"Không tìm thấy {name}")
    return np.array([int(v) for v in re.findall(r"-?\d+", m.group(1))], dtype=np.int64)

def load_ecg_from_header(weights_h_path: Path):
    header = weights_h_path.read_text(encoding="utf-8")
    specs = [
        dict(name="conv0", cout=16, cin=1,  kw=7, pool=1, gap=0, pad_next=2, out_len=360, flags="F_NONE"),
        dict(name="conv1", cout=32, cin=16, kw=5, pool=1, gap=0, pad_next=1, out_len=180, flags="F_NONE"),
        dict(name="conv2", cout=64, cin=32, kw=3, pool=1, gap=0, pad_next=1, out_len=90,  flags="F_NONE"),
        dict(name="conv3", cout=64, cin=64, kw=3, pool=0, gap=1, pad_next=0, out_len=45,  flags="F_NONE"),
        dict(name="fc1",   cout=32, cin=68, kw=1, pool=0, gap=0, pad_next=0, out_len=3,
             flags="F_ROW_COMBINE | F_GAP_IN", gap_ch=64, aux_ch=4),
        dict(name="fc2",   cout=4,  cin=32, kw=1, pool=0, gap=0, pad_next=0, out_len=1,
             flags="F_OUT_INT32 | F_ARGMAX"),
    ]
    layers = []
    for n, L in enumerate(specs):
        L = dict(L, k_len=L["kw"] * L["cin"], gap_ch=L.get("gap_ch", 0), aux_ch=L.get("aux_ch", 0))
        if n < 4:
            # Transpose [Cout][Cin][Kw] -> [Cout][Kw][Cin] -> phẳng [Cout * K]
            w = parse_c_array(header, "int8_t", f"CONV{n}_W").reshape(L["cout"], L["cin"], L["kw"])
            L["weight"]   = w.transpose(0, 2, 1).reshape(-1)
            L["bias"]     = parse_c_array(header, "int32_t", f"CONV{n}_B")
            L["shift"]    = parse_c_array(header, "int8_t", f"CONV{n}_SHIFT")
            L["preshift"] = None
        elif n == 4:  # FC1: ghép WG (64) + WR (4)
            wg = parse_c_array(header, "int8_t", "FC1_WG").reshape(32, 64)
            wr = parse_c_array(header, "int8_t", "FC1_WR").reshape(32, 4)
            L["weight"]   = np.concatenate([wg, wr], axis=1).reshape(-1)
            L["bias"]     = parse_c_array(header, "int32_t", "FC1_B")
            L["shift"]    = parse_c_array(header, "int8_t", "FC1_SHIFT_OUT")
            L["preshift"] = parse_c_array(header, "int8_t", "FC1_SHIFT_G")
        else:         # FC2: INT32 out, không requant
            L["weight"]   = parse_c_array(header, "int8_t", "FC2_W")
            L["bias"]     = parse_c_array(header, "int32_t", "FC2_B")
            L["shift"]    = None
            L["preshift"] = None
        # Hợp đồng hw_contract.h: shift/preshift trong [0, 31], không có shift âm
        for key in ("shift", "preshift"):
            arr = L[key]
            if arr is not None and (arr.min() < 0 or arr.max() > 31):
                raise ValueError(f"{L['name']}: {key} ngoài [0, 31] (min={arr.min()}, max={arr.max()})")
        layers.append(L)
    return layers

# Xuất model_weights.h và model_graph.h (dùng chu cho cả ECG & PPG)
def fmt_c_array(ctype: str, name: str, arr: np.ndarray, per_line: int = 16) -> str:
  vals = [str(int(v)) for v in arr.reshape(-1)]
  lines = [", ".join(vals[i:i + per_line]) for i in range(0, len(vals), per_line)]
  body = ",\n    ".join(lines)
  return f"static const {ctype} {name}[{len(vals)}] = {{\n    {body}\n}};\n"

def emit_c_files(layers, out_dir: Path, model_tag: str):
    out_dir.mkdir(parents=True, exist_ok=True)

    # 2a. Ghi model_weights.h
    w_lines = [f"#ifndef {model_tag.upper()}_WEIGHTS_H", f"#define {model_tag.upper()}_WEIGHTS_H",
               "#include <stdint.h>\n"]
    for L in layers:
        p = L["name"].upper()
        w_lines.append(fmt_c_array("int8_t",  f"{p}_W", L["weight"]))
        w_lines.append(fmt_c_array("int32_t", f"{p}_B", L["bias"]))
        if L["shift"] is not None:
            w_lines.append(fmt_c_array("int8_t", f"{p}_SHIFT", L["shift"]))
        if L["preshift"] is not None:
            w_lines.append(fmt_c_array("int8_t", f"{p}_PRESHIFT", L["preshift"]))
    w_lines.append(f"#endif /* {model_tag.upper()}_WEIGHTS_H */")
    (out_dir / "model_weights.h").write_text("\n".join(w_lines), encoding="utf-8")

    # 2b. Ghi model_graph.h
    g_lines = [
        f"#ifndef {model_tag.upper()}_GRAPH_H",
        f"#define {model_tag.upper()}_GRAPH_H",
        '#include "hw_contract.h"',
        '#include "model_weights.h"\n',
        f"#define MODEL_NUM_LAYERS {len(layers)}\n",
        "static const LayerConfig MODEL_LAYERS[MODEL_NUM_LAYERS] = {"
    ]
    for L in layers:
        p = L["name"].upper()
        sh_ptr  = f"{p}_SHIFT"    if L["shift"]    is not None else "NULL"
        pre_ptr = f"{p}_PRESHIFT" if L["preshift"] is not None else "NULL"
        g_lines.append(
            f'    {{ "{L["name"]}", {L["out_len"]}, {L["cout"]}, {L["cin"]}, {L["kw"]}, {L["k_len"]}, '
            f'{L["pool"]}, {L["gap"]}, {L["pad_next"]}, {L["flags"]}, '
            f'{L["gap_ch"]}, {L["aux_ch"]}, {p}_W, {p}_B, {sh_ptr}, {pre_ptr} }},'
        )
    g_lines.append("};\n")
    g_lines.append(f"#endif /* {model_tag.upper()}_GRAPH_H */")
    (out_dir / "model_graph.h").write_text("\n".join(g_lines), encoding="utf-8")

if __name__ == "__main__":
    import argparse
    ROOT = Path(__file__).resolve().parent.parent.parent

    # Thư mục export chứa weights.h (mặc định: bộ W1 của nhóm môn học, lấy bằng scripts/fetch_seminar_export.sh).
    # Khi có model tự train: xuất cùng định dạng vào ml/export/<tên>/ rồi chạy với --export ml/export/<tên>.
    ap = argparse.ArgumentParser(description="Sinh model/ecg/generated/ từ <export>/weights.h")
    ap.add_argument("--export", type=Path, default=ROOT / "ml" / "export" / "ecg_seminar",
                    help="thư mục export chứa weights.h (mặc định ml/export/ecg_seminar)")
    args = ap.parse_args()
    weights_h = args.export / "weights.h"
    if not weights_h.is_file():
        raise SystemExit(f"không thấy {weights_h} (chạy scripts/fetch_seminar_export.sh hoặc đặt --export)")

    ecg_layers = load_ecg_from_header(weights_h)
    emit_c_files(ecg_layers, ROOT / "model" / "ecg" / "generated", "ecg")
    print(f"Generated model/ecg/generated/model_weights.h and model_graph.h from {weights_h}")