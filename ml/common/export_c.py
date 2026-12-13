"""Ghi tham số INT8 ra weights.h và vector golden ra golden/*.bin + manifest.json.

Định dạng này là giao diện với model/scripts/gen_c_model.py, model/c_ref, host/ và testbench RTL.
"""
import hashlib
from pathlib import Path

import numpy as np

from ml.common.cnn import N_CONV, NO_DILATION
from ml.common.train_utils import save_json


def c_values(array) -> str:
    """Mảng numpy (bao nhiêu chiều cũng được) -> khởi tạo C dạng { { 1, 2 }, { 3, 4 } }."""
    array = np.asarray(array)
    if array.ndim == 1:
        items = [str(int(v)) for v in array]
    else:
        items = [c_values(row) for row in array]
    return "{ " + ", ".join(items) + " }"


def c_array(ctype: str, name: str, array) -> str:
    dims = "".join([f"[{size}]" for size in np.asarray(array).shape])
    return f"static const {ctype} {name}{dims} = {c_values(array)};"


def conv_lines(params: dict) -> list:
    lines = []
    dilations = [int(d) for d in params.get("dilations", NO_DILATION)]
    for i in range(N_CONV):
        c_out, c_in, k_w = params[f"conv{i}_w"].shape
        lines += [
            f"#define CONV{i}_COUT {c_out}",
            f"#define CONV{i}_CIN {c_in}",
            f"#define CONV{i}_K {k_w}",
            f"#define CONV{i}_POOL {int(i < N_CONV - 1)}",
        ]
        if dilations[i] != 1:          # không có dòng này nghĩa là dilation = 1
            lines.append(f"#define CONV{i}_DILATION {dilations[i]}")
        lines += [
            c_array("int8_t", f"CONV{i}_W", params[f"conv{i}_w"]),
            c_array("int32_t", f"CONV{i}_B", params[f"conv{i}_b"]),
            c_array("int8_t", f"CONV{i}_SHIFT", params[f"conv{i}_shift"]),
        ]
    return lines


def fc_lines(params: dict, fc1_comment: str, fc2_comment: str) -> list:
    return [
        "",
        fc1_comment,
        f"#define FC1_OUT {params['fc1_wg'].shape[0]}",
        f"#define FC1_GAP_IN {params['fc1_wg'].shape[1]}",
        f"#define FC1_RR_IN {params['fc1_wr'].shape[1]}",
        c_array("int8_t", "FC1_WG", params["fc1_wg"]),
        c_array("int8_t", "FC1_WR", params["fc1_wr"]),
        c_array("int32_t", "FC1_B", params["fc1_b"]),
        c_array("int8_t", "FC1_SHIFT_G", params["fc1_shift_g"]),
        c_array("int8_t", "FC1_SHIFT_R", params["fc1_shift_r"]),
        c_array("int8_t", "FC1_SHIFT_OUT", params["fc1_shift_out"]),
        "",
        fc2_comment,
        f"#define FC2_OUT {params['fc2_w'].shape[0]}",
        c_array("int8_t", "FC2_W", params["fc2_w"]),
        c_array("int32_t", "FC2_B", params["fc2_b"]),
        "",
    ]


def write_weights_h(path: Path, guard: str, preamble: list, params: dict, fc1_comment: str, fc2_comment: str) -> None:
    """preamble: khối chú thích đầu file và các hằng số DSP riêng của từng mô hình."""
    comment, constants = preamble
    lines = comment + [f"#ifndef {guard}", f"#define {guard}", "#include <stdint.h>", ""] + constants
    lines += conv_lines(params) + fc_lines(params, fc1_comment, fc2_comment) + [f"#endif /* {guard} */", ""]
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\n".join(lines), encoding="utf-8")


def write_golden_segment(golden_dir: Path, segment: str, unit: str, arrays: dict) -> dict:
    """Ghi từng mảng ra <segment>_<unit>_<tên>.bin; trả phần "arrays" của manifest.

    arrays: {tên: (mảng, mô tả)}.
    """
    golden_dir.mkdir(parents=True, exist_ok=True)
    entries = {}
    for name, (array, meaning) in arrays.items():
        file_name = f"{segment}_{unit}_{name}.bin"
        raw = np.ascontiguousarray(array).tobytes()
        (golden_dir / file_name).write_bytes(raw)
        entries[f"{unit}_{name}"] = {
            "file": file_name, "dtype": str(array.dtype), "shape": list(array.shape),
            "meaning": meaning, "sha256": hashlib.sha256(raw).hexdigest(),
        }
    return entries


def write_manifest(golden_dir: Path, manifest: dict) -> None:
    save_json(manifest, golden_dir / "manifest.json")
