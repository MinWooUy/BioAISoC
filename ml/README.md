# ml — huấn luyện model

- `data/`: dữ liệu gốc (gitignore, ghi cách tải trong README này khi có).
- `ecg/`, `ppg/`: huấn luyện và đánh giá theo từng nhóm tín hiệu.
- `quant/`: lượng tử hoá int8 khớp phần cứng.
- `export/<tên>/`: trọng số (`weights.h`) và vector golden (`golden/*.bin` + `manifest.json`) cho `model/` và
  `sim/vectors/`. Không commit (gitignore `ml/export/*/`), sinh lại được.
  - `ecg_seminar/`: W1 của nhóm môn học, baseline đã khớp board; lấy bằng `scripts/fetch_seminar_export.sh`.
  - Model tự train: xuất cùng định dạng vào thư mục riêng, trỏ bằng `gen_c_model.py --export` và đối số của `sim_ecg.exe`.

Phần này viết mới; không mang code huấn luyện/lượng tử hoá của nhóm môn học sang.
