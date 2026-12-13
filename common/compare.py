"""So số trung gian của hai nguồn (c, golden, rtl, board): chỉ ra lớp sai đầu tiên, vị trí sai và nguyên nhân có thể.

  python -m common.compare build/dbg rtl --array 6x5      RTL so với bản C
  python -m common.compare build/dbg c --ref golden       bản C so với golden
  python -m common.compare build/dbg rtl --layer conv2    in chi tiết lớp conv2 thay vì lớp sai đầu tiên

Cách ghi ra build/dbg: xem common/README.md. Cấu trúc file: xem model/common/include/debug.h.
Mã thoát: 0 khớp hết, 1 có chỗ lệch, 2 thiếu file.

compare_map và compare_gap cũng được host/ecg_layer_host.py dùng để báo lỗi khi chạy trên board.
"""
import argparse
import csv
import re
import sys
import textwrap
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np

F_OUT_INT32, F_ROW_COMBINE = 1, 4      # hw_contract.h
MIN_EXPLAINED = 0.9         # một giả thuyết chỉ được nêu khi giải thích được từ 90 % số phần tử sai


@dataclass
class Result:
    ok: bool
    summary: str
    details: list = field(default_factory=list)
    hints: list = field(default_factory=list)

    def lines(self) -> list:
        """Chi tiết và gợi ý, mỗi phần tử một dòng."""
        out = list(self.details)
        if self.hints:
            out.append("hints:")
        for hint in self.hints:
            for i, text in enumerate(textwrap.wrap(hint, 58)):
                out.append(("  - " if i == 0 else "    ") + text)
        return out


# ---------------------------------------------------------------- so một lớp
def map_hints(got, exp, bad, pad: int, tile_rows: int, array: tuple) -> list:
    """Đoán nguyên nhân từ hình dạng vùng sai. got, exp, bad: [vị trí][kênh]."""
    positions, channels = got.shape
    diff = got - exp
    bad_channels = np.where(bad.any(axis=0))[0]
    bad_positions = np.where(bad.any(axis=1))[0]
    hints = []
    if not got.any():
        hints.append("Output is ALL ZERO: fmap_writer wrote nothing, wrong bank read (no swap), or RUN did not really run.")
    else:
        for step in (1, -1, 2, -2):
            low, high = (step, positions) if step > 0 else (0, positions + step)
            if high > low and (got[low:high] == np.roll(exp, step, axis=0)[low:high]).mean() > 0.9:
                hints.append(f"Output MATCHES golden shifted by {step:+d} position(s) in t: wrong write address/order (out_pos, padding, pool).")
        if channels > 1:
            for step in (1, -1):
                if (got == np.roll(exp, step, axis=1)).mean() > 0.9:
                    hints.append(f"Output MATCHES golden shifted by {step:+d} channel(s): wrong column/channel index on write.")

    rows, cols = array
    if cols and 0 < len(bad_channels) < channels:
        columns = {int(c) % cols for c in bad_channels}
        if len(columns) == 1:
            hints.append(f"All errors in channels with c % {cols} == {columns.pop()}: suspect ONE PE COLUMN "
                         f"(its weights/bias/shift) of the {rows}x{cols} array.")
    inner = [int(t) - pad for t in bad_positions if pad <= t < positions - pad]
    if tile_rows > 1 and len(inner) > 1 and len({t % tile_rows for t in inner}) == 1:
        hints.append(f"All errors in tile row {inner[0] % tile_rows} of {tile_rows}: suspect ONE PE ROW (or the max branch of the pool pair).")
    if np.abs(diff[bad]).max() <= 1:
        hints.append("Only +-1 off: suspect rounding (rshift_round), shift off by one, or bias.")
    if (got[bad] == 0).mean() > 0.8:
        hints.append("Most wrong bytes are got=0 (expected non-zero): ReLU/clamp too aggressive, or the writer skipped those positions.")
    if pad and not inner:
        hints.append("Errors only in the padding: wrong number of pad rows (row_pad) or zero-fill.")
    return hints


def compare_map(name: str, got: bytes, exp: bytes, channels: int, pad: int = 0, tile_rows: int = 1,
                array: tuple = (0, 0), ref: str = "golden") -> Result:
    """So một feature map INT8 [vị trí][kênh]. tile_rows: số hàng đầu ra của một ô; array (0, 0): không biết mảng PE."""
    if len(got) != len(exp):
        return Result(False, f"[FAIL] {name}: received {len(got)} B, expected {len(exp)} B (wrong size)")
    got = np.frombuffer(got, np.int8).reshape(-1, channels).astype(np.int64)
    exp = np.frombuffer(exp, np.int8).reshape(-1, channels).astype(np.int64)
    positions = len(got)
    bad = got != exp
    n_bad = int(bad.sum())
    if n_bad == 0:
        return Result(True, f"[PASS] {got.size:,}/{got.size:,} B match {ref} "
                            f"({positions} x {channels}, {int((exp != 0).sum()):,} non-zero)")

    diff = got - exp
    lines = []
    per_channel = bad.sum(axis=0)
    bad_channels = [int(c) for c in np.where(per_channel > 0)[0]]
    if len(bad_channels) == channels:
        lines.append(f"by channel : EVERY channel has errors (min {int(per_channel.min())}, max {int(per_channel.max())} per channel)")
    else:
        some = ", ".join(f"c{c}:{int(per_channel[c])}" for c in bad_channels[:16]) + (" ..." if len(bad_channels) > 16 else "")
        good = [c for c in range(channels) if per_channel[c] == 0]
        lines.append(f"by channel : {len(bad_channels)}/{channels} channels have errors -> {some}")
        lines.append(f"             fully correct: {good if len(good) <= 16 else f'{len(good)} channels'}")

    bad_positions = np.where(bad.any(axis=1))[0]
    in_pad = int(bad[:pad].sum() + bad[positions - pad:].sum()) if pad else 0
    lines.append(f"by position: {len(bad_positions)}/{positions} positions have errors, first t={int(bad_positions[0])}, "
                 f"last t={int(bad_positions[-1])}{f', {in_pad} of them in the padding' if pad else ''}")
    lines.append("first mismatches:")
    first = np.argwhere(bad)
    for t, c in first[:6]:
        lines.append(f"  t={int(t):4d} c={int(c):3d}   got={int(got[t, c]):5d}  exp={int(exp[t, c]):5d}  diff={int(diff[t, c]):+d}")

    t, width = int(first[0][0]), min(channels, 16)
    lines.append(f"row t={t} (channels 0..{width - 1}):")
    lines.append("  got : " + " ".join(f"{int(v):4d}" for v in got[t, :width]))
    lines.append("  exp : " + " ".join(f"{int(v):4d}" for v in exp[t, :width]))
    lines.append("  diff: " + " ".join("   ^" if b else "    " for b in bad[t, :width]))

    summary = (f"[FAIL] {name}: {n_bad:,}/{got.size:,} B differ ({100.0 * n_bad / got.size:.1f}%), "
               f"{positions} positions x {channels} channels")
    return Result(False, summary, lines, map_hints(got, exp, bad, pad, tile_rows, array))


def compare_gap(got: bytes, exp: bytes, ref: str = "golden") -> Result:
    """So thanh ghi GAP (u16 mỗi kênh)."""
    got, exp = np.frombuffer(got, "<u2").astype(np.int64), np.frombuffer(exp, "<u2").astype(np.int64)
    if len(got) != len(exp):
        return Result(False, f"[FAIL] GAP: received {len(got)} channels, expected {len(exp)}")
    bad = np.where(got != exp)[0]
    if len(bad) == 0:
        return Result(True, f"[PASS] {len(exp)}/{len(exp)} GAP channels match {ref} (values {int(exp.min())}..{int(exp.max())})")
    diff = got - exp
    lines = [f"  c={int(c):3d}   got={int(got[c]):6d}  exp={int(exp[c]):6d}  diff={int(diff[c]):+d}" for c in bad[:8]]
    hints = []
    if not got.any():
        hints.append("GAP is all zero: writer GAP mode is not accumulating, or layer 3 did not run.")
    if len(set(diff[bad].tolist())) == 1:
        hints.append(f"Every wrong channel is off by the same constant ({int(diff[bad[0]]):+d}): suspect bias, or one position missing/extra.")
    if (np.abs(diff[bad]) <= np.maximum(1, exp[bad] // 100)).all():
        hints.append("Small error (<1%): a few input values from layer 2 -> layer 3 are wrong, not the accumulation itself.")
    return Result(False, f"[FAIL] GAP: {len(bad)}/{len(exp)} channels differ", lines, hints)


def compare_int32(got: bytes, exp: bytes, channels: int, ref: str = "golden") -> Result:
    """So đầu ra INT32 của lớp cuối, kèm byte argmax nếu có."""
    if len(got) != len(exp):
        return Result(False, f"[FAIL] INT32 output: received {len(got)} B, expected {len(exp)} B")
    if got == exp:
        return Result(True, f"[PASS] {channels}/{channels} INT32 outputs match {ref}")
    got32, exp32 = np.frombuffer(got[:4 * channels], "<i4"), np.frombuffer(exp[:4 * channels], "<i4")
    lines = [f"  c={c:3d}   got={int(g):11d}  exp={int(e):11d}" for c, (g, e) in enumerate(zip(got32, exp32)) if g != e]
    if got[4 * channels:] != exp[4 * channels:]:
        lines.append(f"  argmax got={got[-1]}  exp={exp[-1]}")
    return Result(False, f"[FAIL] INT32 output: {int((got32 != exp32).sum())}/{channels} values differ", lines)


# ---------------------------------------------------------------- thử giả thuyết bằng giá trị trước khi dịch bit
def requant(acc, shift, rounding: bool = True, low: int = 0):
    """Dịch phải làm tròn rồi kẹp về [low, 127], như hw_rshift_round + hw_relu_clamp_i8."""
    shift = np.clip(shift, 0, 31)
    half = np.where(shift > 0, 1 << np.maximum(shift - 1, 0), 0) if rounding else 0
    return np.clip((acc + half) >> shift, low, 127)


def finish(values, layer: dict, keep: str = "max") -> np.ndarray:
    """Từ giá trị đã dịch bit [vị trí][kênh] tới đầu ra của lớp: cộng GAP, hoặc pool rồi đệm hàng 0."""
    if layer["gap"]:
        return values.sum(axis=0, keepdims=True) & 0xFFFF      # thanh ghi GAP 16 bit
    if layer["pool"]:
        pairs = values[:len(values) // 2 * 2].reshape(-1, 2, layer["cout"])
        values = {"max": pairs.max(axis=1), "first": pairs[:, 0], "second": pairs[:, 1]}[keep]
    return np.pad(values, ((layer["pad_next"], layer["pad_next"]), (0, 0)))


def variants(acc, bias, shift, layer: dict) -> dict:
    """{lỗi giả định: đầu ra của lớp nếu phần cứng mắc đúng lỗi đó}."""
    no_bias = acc - bias
    sums = {
        "bias is missing": no_bias,
        "bias is added twice": acc + bias,
        "bias is taken from the next channel": no_bias + np.roll(bias, -1),
        "bias is taken from the previous channel": no_bias + np.roll(bias, 1),
    }
    if layer["flags"] & F_OUT_INT32:
        return sums

    out = {}
    for name, value in sums.items():
        out[name] = finish(requant(value, shift), layer)
    out["rounding is missing (plain >> shift)"] = finish(requant(acc, shift, rounding=False), layer)
    out["shift is too small by 1"] = finish(requant(acc, shift - 1), layer)
    out["shift is too large by 1"] = finish(requant(acc, shift + 1), layer)
    out["shift is taken from the next channel"] = finish(requant(acc, np.roll(shift, -1)), layer)
    out["shift is taken from the previous channel"] = finish(requant(acc, np.roll(shift, 1)), layer)
    out["ReLU is missing"] = finish(requant(acc, shift, low=-127), layer)
    if layer["pool"]:
        out["pool keeps the first row of each pair"] = finish(requant(acc, shift), layer, "first")
        out["pool keeps the second row of each pair"] = finish(requant(acc, shift), layer, "second")
    return out


def explain(got: np.ndarray, exp: np.ndarray, guesses: dict) -> list:
    """Các giả thuyết cho ra đúng giá trị sai đã đọc được, xếp theo mức khớp trên các kênh có lỗi."""
    bad = got != exp
    if not bad.any():
        return []
    channels = bad.any(axis=0)
    found = []
    for name, value in guesses.items():
        share = (value[bad] == got[bad]).mean()
        if share >= MIN_EXPLAINED:
            found.append(((value[:, channels] == got[:, channels]).mean(), share, name))
    found.sort(reverse=True)
    return [f"If {name}, the output equals {100 * share:.0f}% of the wrong values." for _, share, name in found[:2]]


# ---------------------------------------------------------------- đọc thư mục số trung gian
def read_layers(folder: Path) -> list:
    layers = []
    with open(folder / "layers.csv", encoding="utf-8") as f:
        for row in csv.DictReader(f):
            layers.append({key: value if key == "name" else int(value) for key, value in row.items()})
    return layers


def read_output(folder: Path, sample: int, layer: int) -> tuple:
    """(byte đầu ra, vị trí các byte không xác định). RTL ghi hex mỗi dòng một byte, 'xx' là X; nguồn khác ghi nhị phân."""
    stem = folder / f"s{sample:03d}_l{layer}_out"
    if stem.with_suffix(".bin").exists():
        return stem.with_suffix(".bin").read_bytes(), []
    if not stem.with_suffix(".hex").exists():
        return None, []
    data, unknown = bytearray(), []
    for i, word in enumerate(stem.with_suffix(".hex").read_text().lower().split()):
        if "x" in word or "z" in word:
            unknown.append(i)
            word = "0"
        data.append(int(word, 16))
    return bytes(data), unknown


def mark_unknown(result: Result, unknown: list, layer: dict, size: int) -> None:
    """Đổi kết quả thành FAIL và nêu chỗ có byte X."""
    result.ok = False
    result.summary = f"[FAIL] {layer['name']}: {len(unknown)}/{size:,} bytes are X (undefined), first at byte {unknown[0]}"
    result.hints.insert(0, "X bytes were never written, or written from an uninitialised register.")
    pad_bytes = layer["pad_next"] * layer["cout"]
    if pad_bytes and all(i < pad_bytes or i >= size - pad_bytes for i in unknown):
        result.hints.insert(1, "All X bytes are in the padding rows: the zero-fill did not cover them.")


def guess(folder: Path, sample: int, layer: dict, got: bytes, exp: bytes, kind: str) -> list:
    """Thử mọi giả thuyết trong variants() với giá trị acc do bản C ghi; rỗng nếu chưa có file acc."""
    index, channels = layer["layer"], layer["cout"]
    acc_file = folder / "c" / f"s{sample:03d}_l{index}_acc.bin"
    if not acc_file.exists():
        return []
    acc = np.fromfile(acc_file, "<i4").reshape(-1, channels).astype(np.int64)
    bias = np.fromfile(folder / f"l{index}_bias.bin", "<i4").astype(np.int64)
    shift = None
    if not layer["flags"] & F_OUT_INT32:
        shift = np.fromfile(folder / f"l{index}_shift.bin", np.int8).astype(np.int64)
    else:
        got, exp = got[:4 * channels], exp[:4 * channels]      # bỏ byte argmax ở cuối
    got = np.frombuffer(got, kind).reshape(-1, channels).astype(np.int64)
    exp = np.frombuffer(exp, kind).reshape(-1, channels).astype(np.int64)
    return explain(got, exp, variants(acc, bias, shift, layer))


def compare_layer(folder: Path, source: str, ref: str, sample: int, layer: dict, array: tuple) -> Result:
    """So đầu ra một lớp của source với ref; None nếu source không ghi lớp này."""
    index, channels = layer["layer"], layer["cout"]
    got, unknown = read_output(folder / source, sample, index)
    exp, _ = read_output(folder / ref, sample, index)
    if got is None or exp is None:
        return None

    if layer["gap"]:
        result, kind = compare_gap(got, exp, ref), "<u2"
    elif layer["flags"] & F_OUT_INT32:
        result, kind = compare_int32(got, exp, channels, ref), "<i4"
    else:
        rows = array[0] // 2 if layer["pool"] else array[0]
        rows = 1 if layer["flags"] & F_ROW_COMBINE else rows
        result, kind = compare_map(layer["name"], got, exp, channels, layer["pad_next"], rows, array, ref), "i1"
    if unknown:
        mark_unknown(result, unknown, layer, len(got))

    if not result.ok and len(got) == len(exp):
        result.hints = guess(folder, sample, layer, got, exp, kind) + result.hints
    return result


def parse_array(text: str) -> tuple:
    match = re.fullmatch(r"(\d+)x(\d+)", text)
    if not match:
        raise argparse.ArgumentTypeError("cần dạng RxC, ví dụ 6x5")
    return int(match.group(1)), int(match.group(2))


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("folder", type=Path, help="thư mục số trung gian, ví dụ build/dbg")
    ap.add_argument("source", help="nguồn cần kiểm: c, rtl hoặc board")
    ap.add_argument("--ref", default="c", help="nguồn làm chuẩn: c (mặc định) hoặc golden")
    ap.add_argument("--array", type=parse_array, default=(0, 0), help="mảng PE, để đoán hàng hay cột PE sai")
    ap.add_argument("--layer", help="in chi tiết lớp này thay vì lớp sai đầu tiên")
    args = ap.parse_args()

    samples = sorted({int(path.name[1:4]) for path in (args.folder / args.source).glob("s*_l*_out.*")})
    if not samples or not (args.folder / "layers.csv").exists():
        print(f"{args.folder}: no layers.csv or no output of '{args.source}'", file=sys.stderr)
        return 2

    layers = read_layers(args.folder)
    first_wrong = None
    for sample in samples:
        for layer in layers:
            result = compare_layer(args.folder, args.source, args.ref, sample, layer, args.array)
            if result is None:
                print(f"sample {sample} {layer['name']:<6} not available")
                continue
            print(f"sample {sample} {layer['name']:<6} {result.summary}")
            is_first = not result.ok and first_wrong is None
            if is_first:
                first_wrong = f"{layer['name']} (sample {sample})"
            if layer["name"] == args.layer or (is_first and args.layer is None):
                for line in result.lines():
                    print(f"      {line}")
    print("RESULT: PASS" if first_wrong is None else f"RESULT: FAIL, first wrong layer: {first_wrong}. Later layers may only inherit its errors.")
    return 0 if first_wrong is None else 1


if __name__ == "__main__":
    sys.exit(main())
