#include "hw_contract.h"
#include <string.h>

/*
  Chạy 1 layer chuẩn bit - accurate
  - in_fmap: channel-last X[t][c] đã đệm pad sẵn (dùng cho Conv1D & FC2)
  - in_gap: Mảng GAP uint16_t từ conv3 (chỉ dùng khi có cờ F_GAP_IN)
  - in_aux: Mảng RR int8_t (chỉ dùng khi có cờ F_ROW_COMBINE)
  - out_fmap: Đầu ra int8_t (đã pool & đệm pad_next cho Layer sau)
  - out_gap: Đầu ra uint16_t (Khi L -> gap == 1)
  - out_i32: Đầu ra Logits int32_t (Khi có cờ F_OUT_INT32)
  - out_pred: Kết quả argmax (Khi có cờ F_ARGMAX)
  - out_acc: Giá trị int32 ngay trước khi dịch bit, [vị trí][kênh], để gỡ lỗi. NULL nếu không cần
*/

void run_layer_ref(
  const LayerConfig* L, 
  const int8_t* in_fmap, 
  const uint16_t* in_gap, 
  const int8_t* in_aux, 
  int8_t* out_fmap, 
  uint16_t* out_gap, 
  int32_t* out_i32, 
  uint8_t* out_pred,
  int32_t* out_acc
){
  // Trường hợp FC1 (F_ROW_COMBINE | F_GAP_IN)
  if((L->flags & F_ROW_COMBINE) && (L->flags & F_GAP_IN)){
    for(int o = 0; o < L->cout; o++){
      const int8_t* w_row = &L->weights[o * L->k_len];
      int64_t acc_g = 0;
      int64_t acc_r = 0;

      for(int i = 0; i < L->gap_channels; i++)
        acc_g += (int64_t) w_row[i] * (int64_t)in_gap[i];

      for(int i = 0; i < L->aux_channels; i++)
        acc_r += (int64_t)w_row[L->gap_channels + i] *(int64_t)in_aux[i];
      
        int64_t pre = hw_rshift_round(acc_g, L->preshift[o]);
        int64_t sum = pre + acc_r + (int64_t)L->bias[o];
        if(out_acc) out_acc[o] = (int32_t)sum;
        out_fmap[o] = hw_relu_clamp_i8(hw_rshift_round(sum, L->shift[o]));
    }
    return;
  }

  // Trường hợp FC2 (F_OUT_INT32 | F_ARGMAX)
  if(L->flags & F_OUT_INT32){
    int best_idx = 0;
    int32_t best_val = (-2147483647 - 1);

    for(int o = 0; o < L->cout; o++){
      const int8_t* w_row = &L->weights[o * L->k_len];
      int64_t acc = (int64_t)L->bias[o];
      for(int i = 0; i < L->k_len; i++)
        acc += (int64_t)w_row[i] * (int64_t)in_fmap[i];
      
      out_i32[o] = (int32_t)acc;
      if(out_acc) out_acc[o] = (int32_t)acc;
      if(out_i32[o] > best_val){
        best_val = out_i32[o];
        best_idx = o;
      }
    }

    if((L->flags & F_ARGMAX) && out_pred){
      *out_pred = (uint8_t)best_idx;
    }
    return;
  }

  // Trường hợp CONV1D (+ ReLU/Requant + MaxPool/GAP + Pad)
  if(L->gap){
    memset(out_gap, 0, L->cout * sizeof(uint16_t));
  }else{
    int out_t = (L->pool ? L->out_len / 2 : L->out_len) + 2 * L->pad_next;
    memset(out_fmap, 0, (size_t)out_t * L->cout);
  }

  for(int t = 0; t < L->out_len; t++){
    const int8_t* x_win = &in_fmap[t * L->cin];

    for(int o = 0; o < L->cout; o++){
      const int8_t* w_row = &L->weights[o * L->k_len];
      int64_t acc = (int64_t)L->bias[o];

      for(int j = 0; j < L->kw; j++){
        const int8_t* x_row = &x_win[j * L->dilation * L->cin];
        for(int i = 0; i < L->cin; i++)
          acc += (int64_t)w_row[j * L->cin + i] * (int64_t)x_row[i];
      }

      if(out_acc) out_acc[t * L->cout + o] = (int32_t)acc;
      int8_t y = hw_relu_clamp_i8(hw_rshift_round(acc, L->shift[o]));

      if(L->gap){
        out_gap[o] += (uint64_t)y;
      }else if(L->pool){
        int dst_t = (t/2) + L->pad_next;
        int idx = dst_t * L->cout + o;
        if((t & 1) == 0 || y > out_fmap[idx]){
          out_fmap[idx] = y;
        }
      }else {
        int dst_t = t + L->pad_next;
        out_fmap[dst_t * L->cout + o] = y;
      }
    }
  }
}