# Development Log (Nhật ký tiến độ & Lỗi đã xử lý)

Ghi nhận các mốc hoàn thành, kết quả kiểm chứng và các lỗi kỹ thuật đã gặp trong quá trình phát triển hệ thống 2 nhánh (RTL/FPGA & PPA/SystemC).

---

## 2026-11-25 — Hoàn thành nền tảng Single Source of Truth & Bit-Exact C Reference (ECG)

### [Done] Các hạng mục đã hoàn thành
*   **Chốt Hardware Contract (`model/c_ref/include/hw_contract.h`):** Rút trích đầy đủ kiểu dữ liệu, layout `X[t][c]`, `[Cout][K]`, hàm làm tròn `hw_rshift_round`, `hw_relu_clamp_i8`, struct `LayerConfig`, `HwParams` và các cờ `F_*` từ `ecg_layer_host.py`.
*   **Xây dựng Python Generator (`model/scripts/gen_c_model.py`):** Tự động đọc `export/weights.h`, chuyển vị trọng số và sinh `model/ecg/generated/model_weights.h` + `model_graph.h` cho 6 layer (`conv0..conv3`, `fc1`, `fc2`).
*   **Xây dựng lõi C Reference (`model/c_ref/src/ops_ref.c`, `main.c`) & Debug Header (`model/c_ref/include/debug.h`):** Hỗ trợ bật/tắt kiểm chứng trung gian bằng cờ biên dịch `-DDBG`.
*   **Hoàn thiện tài liệu nền tảng:** Tạo `docs/hw_contract.md`, `docs/workflow_2_branches.md`, `docs/log.md`, và `model/README.md`.

### [Verified] Kết quả kiểm chứng trên ECG (`rec101_93600`, beat 0)
Lệnh chạy:
```bash
g++ -O2 -DDBG -Imodel/c_ref/include -Imodel/ecg/generated model/c_ref/src/ops_ref.c model/c_ref/src/main.c -o sim_ecg.exe
./sim_ecg.exe
```
Kết quả đạt **PASS 100% bit-exact**:
*   `[DBG] gap   : PASS (0/64 errors)`
*   `[DBG] fc1   : PASS (0/32 errors)`
*   `C_REF logits: [3495, 296, -4674, -4022]  prediction = 0`
*   `GOLD  logits: [3495, 296, -4674, -4022]  prediction = 0`

### [Bugs & Fixes] Các lỗi đã gặp và cách khắc phục
1.  **`FileNotFoundError: ..\..\export\weights.h` khi chạy `gen_c_model.py`:**
    *   *Nguyên nhân:* Dùng đường dẫn tương đối `Path("../../...")` bị tính theo thư mục đứng trên terminal (CWD).
    *   *Khắc phục:* Neo đường dẫn gốc theo vị trí file script: `ROOT = Path(__file__).resolve().parent.parent.parent`.
2.  **Lỗi biên dịch trên MinGW `g++` bản cũ (`-std=c++17` và `INT32_MIN`):**
    *   *Nguyên nhân:* Bản MinGW trên máy không hỗ trợ cờ `-std=c++17` và không tự mở macro `INT32_MIN` khi biên dịch C++.
    *   *Khắc phục:* Bỏ cờ `-std=c++17`; thay `INT32_MIN` trong `ops_ref.c` bằng hằng số `(-2147483647 - 1)`.
3.  **Bật debug không in log và lỗi không tìm thấy `dbg_check_gap`:**
    *   *Nguyên nhân:* Gõ nhầm cờ `-DBG` (định nghĩa macro `BG`) thay vì `-DDBG`, và tên hàm/khối `#ifdef` trong `debug.h` chưa khớp.
    *   *Khắc phục:* Dùng đúng cờ `-DDBG` và đồng bộ định nghĩa `dbg_check_gap` trong cùng khối `#ifdef DBG`.
4.  **`C_REF logits` ra giá trị rác ~7.6 triệu dù `gap` và `fc1` đều PASS:**
    *   *Nguyên nhân:* Trong `main.c`, truyền nhầm `gold_logits` vào tham số thứ 7 của `run_layer_ref(...)` thay vì `logits` (khiến mảng `logits` trên stack không bao giờ được ghi) và thiếu dấu `&` ở `pred`.
    *   *Khắc phục:* Sửa lời gọi thành `run_layer_ref(..., logits, &pred)`.

### [Next] Việc tiếp theo
*   [ ] **Nhánh 2 (Tầng 1):** Viết Analytical Profiler trong C/C++ đọc `MODEL_LAYERS[]` và `HwParams` để tính MACs, Tiling, Cycles ước lượng, Peak/Effective GOPs, PE Utilization (%) và kiểm tra fit SRAM.
*   [ ] **Nhánh 2 (Tầng 2):** Dựng mô hình SystemC/TLM và hiệu chuẩn Area/Power bằng số liệu Synthesis thực tế của phần cứng CNN1D.
*   [ ] **Mở rộng bài toán:** Thêm hàm Frontend cho **PPG** trong `gen_c_model.py` và kiểm chứng bit-exact trên `c_ref/`.