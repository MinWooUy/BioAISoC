# results

Tóm tắt kết quả. Log chạy board nằm ở `results/hardware_logs/`, chỉ giữ trên máy (bị gitignore); file lớn (checkpoint, waveform, build) cũng vậy.

## Chạy trên DE10-Lite (14/12/2026)

RTL v2 (commit `e2a6cc9`), mảng 4×4, 50 MHz, UART 1 500 000 baud. Cùng một bitstream cho hai mạng, chỉ đổi trọng số và lệnh từ host.

| | ECG v1 | PPG v1 |
|---|---|---|
| Mẫu khớp golden từng bit | **380/380** nhịp | **384/384** cửa sổ |
| Chu kỳ mỗi mẫu (trùng mô phỏng RTL) | 114 939 | 85 623 |
| Thời gian tính | 2.30 ms | 1.71 ms |
| Thời gian cả truyền UART, trung bình | 0.10 s | 0.13 s |

Phép so dùng đầu ra cuối: logit và nhãn với ECG, số INT32 với PPG. Riêng nhịp đầu của bản ghi 101 so đủ 6 lớp, đều khớp:

| Lớp ECG | conv0 | conv1 | conv2 | conv3 | fc1 | fc2 | Tổng |
|---|---|---|---|---|---|---|---|
| Chu kỳ | 5 868 | 31 141 | 37 791 | 38 238 | 1 778 | 123 | 114 939 |

Bản build đã nạp (Quartus 18.1 Lite, 10M50DAF484C7G): 23 473 LE (47 %), 52 M9K, Fmax 54.88 MHz ở 85 °C, slack 1.78 ns.

**RTL hiện tại khác bản đã nạp.** Từ commit `0f012c0` (16/12/2026), bias của conv được cộng bằng accumulator của PE thay vì lúc xả. Bản này mới qua mô phỏng và build:

| 4×4, 50 MHz | Bản đã nạp | RTL hiện tại |
|---|---:|---:|
| Chu kỳ mỗi mẫu, ECG | 114 939 | 114 944 |
| Chu kỳ mỗi mẫu, PPG | 85 623 | 85 619 |
| LE | 23 473 | 23 303 |
| Fmax 85 °C (MHz) | 54.88 | 52.74 |

Chạy lại, cần bộ trọng số trong `ml/export/` (không nằm trong git):

```bash
python host/ecg_layer_host.py COM4 --baud 1500000 --export ml/export/ecg_v1 --all
python host/ecg_layer_host.py COM4 --baud 1500000 --model ppg --export ml/export/ppg_v1 --all
```

## Chất lượng mô hình INT8

| Mạng | Tập kiểm thử | Kết quả |
|---|---|---|
| ECG v1 | MIT-BIH DS2, 49 661 nhịp, khác bệnh nhân với tập huấn luyện | Accuracy 95.78 %; Macro-F1 83.94 % cho N, S, V; 62.96 % cho N, S, V, F |
| PPG v1 | PPG-DaLiA, LOSO 15 người, 46 824 cửa sổ | MAE 4.84 BPM sau hậu xử lý |

- ECG không nhận ra lớp F (F1 = 0), nên khi trích 83.94 % phải ghi rõ là 3 lớp. DS2 đã được xem qua nhiều lần huấn luyện, số này có thể hơi lạc quan.
- Độ chính xác host in ra khi chạy board chỉ tính trên vài đoạn golden, không thay cho bảng này.

## Chưa có

- Chưa chạy board: RTL từ commit `0f012c0`; các cỡ mảng khác 4×4.
- Chưa đo công suất trên board. Công suất ước lượng, build các cỡ mảng khác và số chu kỳ theo mô hình: [docs/model/perf_model.md](../docs/model/perf_model.md).
