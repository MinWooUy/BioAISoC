"""Vẽ hình kiểu bài báo, dùng chung cho ml/, model/ và host/.

    from common import plot

    plot.use_style("paper", lang="vi")
    fig, ax = plot.panels("abc;dde", height=4.3)      # d rộng gấp đôi
    plot.bars(ax["b"], mang, {"Nạp": nap, "Tính": tinh}, stacked=True, totals=True)
    plot.label(ax["b"], "Chu kỳ theo pha", "Mảng PE", "Nghìn chu kỳ")
    plot.save(fig, "results/figures/chu_ky")          # chu_ky.pdf và chu_ky.png

Mỗi hàm vẽ nhận một khung `ax` và dữ liệu có sẵn. Không hàm nào đọc file hay tự mở hình, nên ghép được tùy ý.
series là dict {tên trong chú giải: giá trị}; màu, dấu và gạch lấy theo thứ tự trong dict.
"""
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np
from matplotlib.ticker import ScalarFormatter

INK, MUTED, GRID, SHADE, LINK = "#1A1A1A", "#5A6472", "#DFE3E8", "#EEF1F5", "#B9C2CE"
COLORS = ("#2B6CB0", "#D97706", "#1B9E8F", "#7C3AED")    # phân biệt được khi mù màu, tương phản >= 3:1 trên nền trắng
MARKERS = ("o", "s", "^", "D")
HATCHES = ("", "////", "....", "xxxx")                   # để phân biệt khi in đen trắng

# Khổ hình: bề rộng (inch), cỡ chữ (pt)
SIZES = {
    "column": (3.5, 7.5),      # một cột của bài báo IEEE
    "paper": (7.16, 7.5),      # hai cột
    "report": (6.3, 9.5),      # bề rộng chữ của báo cáo A4
}
style = {"width": 7.16, "lang": "vi"}


# ---------------------------------------------------------------- khung hình
def use_style(size: str = "paper", lang: str = "vi") -> None:
    """Gọi một lần trước khi vẽ. lang quyết định cách viết số: 1 097,5 (vi) hoặc 1,097.5 (en)."""
    width, font = SIZES[size]
    style.update(width=width, lang=lang)
    plt.rcParams.update({
        "font.family": "serif", "font.serif": ["Times New Roman", "Liberation Serif", "DejaVu Serif"],
        "mathtext.fontset": "stix", "text.color": INK,
        "font.size": font, "axes.labelsize": font, "axes.titlesize": font + 0.5,
        "legend.fontsize": font - 0.5, "xtick.labelsize": font - 0.5, "ytick.labelsize": font - 0.5,
        "axes.linewidth": 0.6, "axes.edgecolor": INK, "axes.axisbelow": True,
        "xtick.direction": "in", "ytick.direction": "in", "xtick.major.size": 2.5, "ytick.major.size": 2.5,
        "xtick.major.width": 0.5, "ytick.major.width": 0.5,
        "lines.linewidth": 1.0, "lines.markersize": 3.5, "hatch.linewidth": 0.4,
        "grid.color": GRID, "grid.linewidth": 0.5,
        "legend.frameon": False, "legend.handlelength": 1.6, "pdf.fonttype": 42,
    })


def number(value: float, digits: int = 0) -> str:
    text = f"{value:,.{digits}f}"
    if style["lang"] == "vi":
        text = text.replace(",", "\u00a0").replace(".", ",")
    return text.replace("-", "\u2212")


class AxisNumber(ScalarFormatter):
    """Số trên trục theo cùng cách viết với number()."""

    def __call__(self, value, pos=None):
        if abs(value) >= 1000 and float(value).is_integer():
            return number(value)
        text = super().__call__(value, pos)
        return text.replace(".", ",") if style["lang"] == "vi" else text


def panels(layout: str = "a", height: float = 2.2, width: float = None) -> tuple:
    """Chia khung theo chuỗi: mỗi chữ là một khung, chữ lặp lại là khung rộng hơn, ';' xuống hàng."""
    fig, axes = plt.subplot_mosaic(layout, figsize=(width or style["width"], height), layout="constrained")
    for ax in axes.values():
        ax.xaxis.set_major_formatter(AxisNumber())
        ax.yaxis.set_major_formatter(AxisNumber())
    return fig, axes


def label(ax, title: str = "", x: str = "", y: str = "", grid: str = "y") -> None:
    """Tên khung, tên trục (ghi kèm đơn vị) và lưới ("x", "y", "both" hoặc "" để bỏ)."""
    if len(ax.figure.axes) > 1 and title:
        title = f"({ax.get_label()}) {title}"
    ax.set_title(title, loc="left")
    ax.set_xlabel(x)
    ax.set_ylabel(y)
    if grid:
        ax.grid(axis=grid)


def save(fig, path: str) -> None:
    """Ghi PDF để chèn LaTeX và PNG 300 dpi để xem nhanh."""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    for kind in ("pdf", "png"):
        fig.savefig(path.with_name(f"{path.name}.{kind}"), dpi=300)
    plt.close(fig)


# ---------------------------------------------------------------- ghi chú trên hình
def note(ax, text: str, x: float, y: float, dx: float = 0, dy: float = 3, ha: str = "center", color: str = INK) -> None:
    """Chữ cạnh điểm (x, y), lệch (dx, dy) pt."""
    ax.annotate(text, (x, y), xytext=(dx, dy), textcoords="offset points", ha=ha, va="bottom" if dy >= 0 else "top",
                color=color)


def limit(ax, value: float, text: str) -> None:
    """Đường ngưỡng nằm ngang, chữ ở mép phải. Gọi sau khi đã đặt giới hạn trục."""
    ax.axhline(value, color=MUTED, linewidth=0.8, linestyle="--")
    note(ax, text, ax.get_xlim()[1], value, dx=-4, dy=2, ha="right", color=MUTED)


def spans(ax, parts: list) -> None:
    """Tô nền xen kẽ theo đoạn. parts = [(tên, đầu, cuối)]; tên xếp so le hai dòng để không chồng nhau."""
    for k, (name, start, end) in enumerate(parts):
        if k % 2 == 0:
            ax.axvspan(start, end, color=SHADE, linewidth=0, zorder=0)
        size = plt.rcParams["font.size"]
        ax.annotate(name, ((start + end) / 2, 1), xycoords=("data", "axes fraction"),
                    xytext=(0, -(1.1 + 1.1 * (k % 2)) * size), textcoords="offset points", ha="center", color=MUTED)


# ---------------------------------------------------------------- các loại hình
def lines(ax, x, series: dict, reference: str = None, markers: bool = False) -> None:
    """Đường: huấn luyện, nhịp tim, dạng sóng, ROC. reference: tên đường chuẩn, vẽ màu mực."""
    thin = 0.7 if len(x) > 1000 else 1.0
    others = [name for name in series if name != reference]
    for name, values in series.items():
        k = others.index(name) if name in others else 0
        color = INK if name == reference else COLORS[k]
        ax.plot(x, values, color=color, linewidth=thin, marker=MARKERS[k] if markers else None, label=name)


def bars(ax, names: list, series: dict, stacked: bool = False, totals: bool = False, digits: int = 0,
         horizontal: bool = False) -> None:
    """Cột nhóm, hoặc cột chồng khi stacked. totals: ghi giá trị ở đầu cột. horizontal: cột nằm ngang, đọc từ trên xuống."""
    position = np.arange(len(names))
    width = 0.62 if stacked else 0.78 / len(series)
    draw = ax.barh if horizontal else ax.bar
    base = np.zeros(len(names))
    for k, (name, values) in enumerate(series.items()):
        values = np.asarray(values, dtype=float)
        x = position if stacked else position + (k - (len(series) - 1) / 2) * width
        draw(x, values, width, base, color=COLORS[k], hatch=HATCHES[k], edgecolor="white", linewidth=0.6, label=name)
        if stacked:
            base = base + values
        if totals and not stacked:
            end_labels(ax, x, values, digits, horizontal)
    if totals and stacked:
        end_labels(ax, position, base, digits, horizontal)
    if horizontal:
        ax.set_yticks(position, names)
        ax.set_ylim(len(names) - 0.5, -0.5)
        ax.tick_params(axis="y", length=0)
    else:
        ax.set_xticks(position, names)
        ax.tick_params(axis="x", length=0)


def end_labels(ax, position, values, digits: int, horizontal: bool) -> None:
    """Ghi giá trị ở đầu từng cột của bars()."""
    for x, value in zip(position, values):
        if horizontal:
            ax.annotate(number(value, digits), (value, x), xytext=(3, 0), textcoords="offset points", va="center")
        else:
            note(ax, number(value, digits), x, value, dy=1 if value >= 0 else -2)


def dots(ax, rows: dict, color_of: dict = None) -> None:
    """Mỗi hàng một đối tượng, mỗi lần đo một chấm. Dùng khi trục không bắt đầu từ 0, vì cột khi đó gây hiểu sai.
    rows = {tên hàng: [giá trị, ...]}; color_of = {tên hàng: chỉ số màu}, mặc định 0."""
    for k, (name, values) in enumerate(rows.items()):
        color = (color_of or {}).get(name, 0)
        ax.plot(values, [k] * len(values), MARKERS[color], color=COLORS[color], markeredgecolor="white",
                markeredgewidth=0.4, markersize=5)
    ax.set_yticks(range(len(rows)), rows.keys())
    ax.set_ylim(len(rows) - 0.4, -0.6)


def pareto(x, y) -> np.ndarray:
    """Chỉ số các điểm không bị điểm nào tốt hơn ở cả hai trục (nhỏ hơn là tốt hơn), theo x tăng dần."""
    best, keep = np.inf, []
    for i in np.lexsort((y, x)):
        if y[i] < best:
            best = y[i]
            keep.append(i)
    return np.array(keep)


def tradeoff(ax, series: dict, front: bool = True) -> None:
    """Đánh đổi giữa hai đại lượng đều càng nhỏ càng tốt. series = {tên: (x, y)}; front: nối đường Pareto."""
    for k, (name, (x, y)) in enumerate(series.items()):
        x, y = np.asarray(x, dtype=float), np.asarray(y, dtype=float)
        if not front:
            ax.plot(x, y, MARKERS[k], color=COLORS[k], label=name)
            continue
        ax.scatter(x, y, s=8, color=LINK if len(series) == 1 else COLORS[k], alpha=1 if len(series) == 1 else 0.35,
                   linewidth=0)
        keep = pareto(x, y)
        ax.plot(x[keep], y[keep], color=COLORS[k], marker=MARKERS[k], label=name)


def paired(ax, names: list, series: dict) -> None:
    """Trước và sau của từng đối tượng, nối bằng một đoạn thẳng. series có đúng hai phần tử; "sau" lấy màu chính."""
    before, after = series.values()
    position = np.arange(len(names))
    ax.vlines(position, after, before, color=LINK, linewidth=1.2)
    for k, (name, values) in enumerate(series.items()):
        ax.plot(position, values, MARKERS[1 - k], color=COLORS[1 - k], label=name)
    ax.set_xticks(position, names)


def spread(ax, groups: dict) -> None:
    """Phân bố của từng nhóm: hộp 25-75 %, vạch trung vị, râu tới min và max; vẽ cả điểm khi nhóm có không quá 100."""
    values = [np.asarray(v, dtype=float) for v in groups.values()]
    position = np.arange(len(groups))
    ink = {"color": INK, "linewidth": 0.7}
    ax.boxplot(values, positions=position, widths=0.5, whis=(0, 100), patch_artist=True, capprops=ink, whiskerprops=ink,
               boxprops={"facecolor": SHADE, "edgecolor": INK, "linewidth": 0.7},
               medianprops={"color": COLORS[1], "linewidth": 1.4})
    jitter = np.random.default_rng(0)
    for k, group in enumerate(values):
        if len(group) <= 100:
            x = k + jitter.uniform(-0.17, 0.17, len(group))
            ax.plot(x, group, "o", color=COLORS[0], markersize=2, alpha=0.6, markeredgewidth=0)
    ax.set_xticks(position, groups.keys())
    ax.tick_params(axis="x", length=0)


def confusion(ax, matrix, names: list) -> None:
    """Ma trận nhầm lẫn: màu và số trên là tỉ lệ theo hàng (%), trong ngoặc là số mẫu."""
    matrix = np.asarray(matrix)
    rate = matrix / matrix.sum(axis=1, keepdims=True)
    ax.imshow(rate, cmap="Blues", vmin=0, vmax=1.15, aspect="auto")
    for (row, col), value in np.ndenumerate(rate):
        ax.text(col, row, f"{number(100 * value, 1)}\n({number(matrix[row, col])})", ha="center", va="center",
                color="white" if value > 0.7 else INK, fontsize="small", linespacing=1.05)
    ax.set_xticks(range(len(names)), names)
    ax.set_yticks(range(len(names)), names)
    ax.tick_params(length=0)


def timeline(ax, rows: dict, color_of: dict = None) -> None:
    """Giản đồ thời gian. rows = {tên hàng: [(đầu, dài), ...]}; color_of = {tên hàng: chỉ số màu}, mặc định 0."""
    for k, (name, parts) in enumerate(rows.items()):
        color = COLORS[(color_of or {}).get(name, 0)]
        ax.broken_barh(parts, (k - 0.32, 0.64), facecolor=color, edgecolor="white", linewidth=0.4)
    ax.set_yticks(range(len(rows)), rows.keys())
    ax.set_ylim(len(rows) - 0.4, -0.6)
    ax.tick_params(axis="y", length=0)
