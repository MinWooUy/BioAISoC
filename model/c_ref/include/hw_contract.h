/*
  Quy ước phần cứng bộ tăng tốc CNN1D

  DATATYPE:
    - I/O FMap: int8_t
    - Weight: int8_t
    - Bias: int32_t
    - Shift/Preshift (theo Cout): int8_t
    - GAP output: uint16_t (Tổng tích lũy trức tiếp trên 64 kênh, chưa chia).
    - Logits (Khi bật cờ F_OUT_INT32): int32_t, kèm 1 byte uint8_t cho argmax

  MEMORY LAYOUT:
    - FMap: Channel-last x[t][c], đã được đệm sẵn 'pad_next' hàng 0 ở hai đầu cho layer tiếp theo
    - Weight: [Cout][K] với K = j x Cin + i (Chuyển vị từ [Cout][Cin][Kw] trong weights.h sang [Cout][Kw][Cin] rồi trải phẳng)
    - FC dùng chung mảng PE với CONV1D bằng cách đặng 'Kw = 1' và window_step = Cin.

  Bit - accurate Arithmetic
    - Requantization: Phần cứng không dùng hệ số nhân 'M' mà dùng dịch phải làm tròn theo từng kênh:
    - Activation & Clamp: Gộp ReLU và bão hòa trong đoạn [0, 127]
    - ArgMax: Khi hòa (tie), chọn chỉ số nhỏ nhất
    - FC1 đặc biệt (F_ROW_COMBINE | F_GAP_IN): Tính riêng nhánh GAP(acc_g), dịch phải bằng preshift,
        sau đó cộng với nhánh RR (acc_r) và bias, rồi dịch phải bằng shift và clamp [0, 127]

  CONFIG FLAGS:
    - F_OUT_INT32 (0x1), F_ARGMAX(0x2), F_ROW_COMBINE(0x4), F_GAP_IN(0x8)
*/

#ifndef HW_CONTRACT_H

#define HW_CONTRACT_H

#include <stdint.h>
#include <stdbool.h>

#define F_NONE 0x00u        // Xuất INT32, không Requant/ReLU
#define F_OUT_INT32 0x01u   // Ghi thêm 1 byte argmax sau mảng logits
#define F_ARGMAX 0x02u      // Gộp 3 hàng PE (GAP_lo, GAP_hi, AUX/RR)
#define F_ROW_COMBINE 0x04u // Đọc đầu vào từ thanh ghi GAP on-chip
#define F_GAP_IN 0x08u

/*
  Làm tròn kiểu Round Half Up

  static: Giới hạn phạm vi dùng của hàm chỉ trong tệp mã nguồn - tránh xung đột
  inline : Gợi ý trình biên dịch chèn trực tiếp mã máy của hàm vào nơi gọi thay vì tạo lời gọi hàm -> Tăng tốc độ thực thi
  1LL : LL - Long long (64 bit). Đảm bảo số 1 tránh tràn bit khi S lớn.

  Step 1:
    1 << (S - 1) = 2^(S-1)
  Step 2:
    acc + (step 1)
  Step 3:
    step2 >> s

  Chỉ thực hiện dịch bit và làm tròn khi số bit dịch > 0
  - scale (s): Thám số thu nhỏ ACC
  - acc: Giá trị tích lũy (INT32) -
*/
static inline int64_t hw_rshift_round(int64_t acc, int8_t s)
{
  if (s > 0)
  {
    return (acc + (1LL << (s - 1))) >> s;
  }

  return acc;
}

static inline int8_t hw_relu_clamp_i8(int64_t val)
{
  if (val < 0)
    return 0;
  if (val > 127)
    return 127;
  return (int8_t)val;
}

/*
  LAYER CONFIG (Dùng chung 2 nhánh: 1/ C/SystemC - Mô hình đánh giá hiệu năng. 2/ FPGA)
    - FMap Layout: Channel-last X[t][c], đã pad sẵn 2 đầu
    - Weight layout: [Cout][K] với K = Kw * cin (j * cin + i)
*/

typedef struct
{
  const char *name;

  // Tham số hình học & Thanh ghi CMD_CONFIG
  uint16_t out_len; // Số vị trí đầu vào trước pool/row_combine
  uint16_t cout;    // Số kênh đầu ra
  uint16_t cin;     // Số kênh đầu vào (window_step)
  uint16_t kw;      // Kích thước kernel (FC có Kw = 1)
  uint16_t k_len;   // Kw * Cin
  uint8_t pool;     // 1: MaxPool stride 2; 0: Không pool
  uint8_t gap;      // 1: Tích lũy GAP (uint16_t); 0: không
  uint8_t pad_next; // Số hàng 0 đệm ở mỗi đầu vào layer sau
  uint8_t flags;    // Bitmask F_* ở trên

  // Tham số cho F_ROW_COMBINE (ECG có 64 GAP + 4 RR)
  uint16_t gap_channels; // = 0 nếu không dùng F_GAP_IN
  uint16_t aux_channels; // = 0 nếu không có nhánh phụ (như RR)

  // Con trỏ dữ liệu đã lượng tử hóa
  const int8_t *weights;  //[Cout * K_len]
  const int32_t *bias;    // [Cout]
  const int8_t *shift;    // [Cout] (NULL nếu F_OUT_INT32)
  const int8_t *preshift; // [Cout] (chỉ dùng cho F_ROW_COMBINE, còn lại NULL)
} LayerConfig;

typedef struct
{
  uint8_t pe_rows;
  uint8_t pe_cols;
  uint32_t clk_hz;
  uint16_t ifmap_depth;  // Bytes/Bank (pingpong)
  uint16_t wgt_depth;    // Bytes/Bank
  uint16_t feeder_depth; // K tối đa
  uint16_t cout_max;     // Cout tối đa
  uint16_t bias_depth;   // 256
} HwParams;

#endif /* HW_CONTRACT_H*/