# common

Công cụ Python dùng chung cho `ml/`, `model/`, `host/` và RTL. Chạy ở gốc repo. Cần `numpy`; `plot.py` cần thêm `matplotlib`.

| File | Việc |
|---|---|
| `compare.py` | So số trung gian giữa bản C, golden, RTL và board; chỉ ra lớp sai đầu tiên và nguyên nhân có thể |
| `plot.py` | Vẽ hình kiểu bài báo |

## Gỡ lỗi

Mỗi nơi ghi đầu ra từng lớp vào cùng một thư mục, rồi `compare.py` so hai nguồn bất kỳ.

```bash
# 1. Bản C (biên dịch theo model/README.md): ghi cả golden và giá trị trước khi dịch bit. Luôn chạy bước này trước
./build/sim_ecg.exe ml/export/ecg_v1/golden --dump build/dbg

# 2. Nguồn cần kiểm, chọn một
EXPORT=../../../ml/export/ecg_v1 MODEL=ecg DUMP=../../../build/dbg LAYERS=2 rtl/accel/cnn1d/sim/run_tb.sh \
    --iverilog --param ARRAY_ROWS=6 --param ARRAY_COLS=5 tb_model_layers        # RTL; bỏ LAYERS để chạy hết
python host/ecg_layer_host.py COM4 --baud 1500000 --export ml/export/ecg_v1 --record rec101_93600 --beat 0 --dump build/dbg   # board

# 3. So
python -m common.compare build/dbg rtl --array 6x5
python -m common.compare build/dbg board --array 7x7
python -m common.compare build/dbg c --ref golden
```

- Cùng mẫu, cùng đoạn ở mọi nguồn. Bản C nhận tên đoạn và `--sample N`; RTL chạy `WINDOWS` mẫu đầu của đoạn đầu tiên.
- `--array` là mảng PE đã mô phỏng hoặc nạp board, để đoán hàng hay cột PE sai.
- Hàng, cột PE đếm từ 0. Lớp có pool ghép hai hàng: `tile row 2` ứng với hàng PE 4 và 5.
- Chỉ lớp sai **đầu tiên** được in chi tiết, vì các lớp sau nhận đầu vào đã sai. Muốn xem lớp khác: `--layer conv2`.

Gợi ý có hai loại:

| Dạng gợi ý | Cách tìm ra |
|---|---|
| `If rounding is missing ..., the output equals 100% of the wrong values` | Tính lại đầu ra từ giá trị trước khi dịch bit với lỗi giả định, rồi đếm số giá trị sai trùng khớp. Đáng tin hơn |
| `suspect ONE PE COLUMN`, `shifted by +1 position` | Nhìn hình dạng vùng sai. Chỉ là chỗ nên xem trước |

Lỗi đã thử: cột PE, hàng PE, làm tròn, shift, bias, pool, địa chỉ ghi, hàng đệm.
Không có gợi ý nào nghĩa là lỗi không thuộc các dạng này; khi đó xem `first mismatches` rồi mở sóng ở đúng ô đó.

## Vẽ hình

```python
from common import plot

plot.use_style("paper", lang="vi")             # khổ: column 3,5 in; paper 7,16 in; report 6,3 in. lang: vi | en
fig, ax = plot.panels("abc;dde", height=4.3)   # mỗi chữ một khung, chữ lặp lại là khung rộng hơn
plot.bars(ax["b"], ["3x3", "6x5"], {"Nạp": [745, 347], "Tính": [353, 100]}, stacked=True, totals=True)
plot.label(ax["b"], "Chu kỳ theo pha", "Mảng PE", "Nghìn chu kỳ")
ax["b"].legend()
plot.save(fig, "results/figures/chu_ky")       # chu_ky.pdf và chu_ky.png
```

| Hàm | Loại hình |
|---|---|
| `lines`, `spans` | Đường theo thời gian, huấn luyện, ROC; tô nền theo đoạn |
| `bars` | Cột nhóm hoặc cột chồng, đứng hoặc ngang |
| `dots` | Mỗi hàng một đối tượng, mỗi lần đo một chấm; dùng khi trục không bắt đầu từ 0 |
| `tradeoff` | Đánh đổi hai đại lượng, kèm đường Pareto |
| `paired` | Trước và sau của từng đối tượng |
| `spread` | Phân bố của từng nhóm |
| `confusion` | Ma trận nhầm lẫn |
| `timeline` | Giản đồ các pha theo chu kỳ |
| `note`, `limit` | Chữ cạnh điểm, đường ngưỡng |

- Hàm vẽ chỉ nhận khung và dữ liệu; đọc file ở script của từng báo cáo. Để script và số liệu cạnh hình thì sau này vẽ lại được.
- Tối đa bốn nhóm màu trong một khung. Nhiều hơn thì tách khung.
- Không dùng hai trục tung: hai đại lượng khác đơn vị thì vẽ hai khung.
- Chú thích đầy đủ đặt trong `\caption` của LaTeX, trên hình chỉ để tên khung ngắn.
