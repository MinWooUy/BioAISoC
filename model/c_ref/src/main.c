/*
  Kiểm chứng mô hình C tham chiếu với vector golden, từng layer, từng mẫu.

    sim_ecg.exe                                  mẫu đầu của đoạn mặc định
    sim_ecg.exe <thư mục golden>                 như trên, bộ golden khác
    sim_ecg.exe <thư mục golden> <đoạn> ...      MỌI mẫu của các đoạn được liệt kê

  Mô hình (ECG hay PPG) chọn lúc biên dịch bằng -Imodel/ecg/generated hoặc -Imodel/ppg/generated.
  Mỗi mẫu so: pool0..pool2, gap, fc1, đầu ra int32 và argmax (nếu có). Mã thoát: 0 PASS, 1 FAIL.
*/
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "hw_contract.h"
#include "model_graph.h"

void run_layer_ref(
  const LayerConfig* L, 
  const int8_t* in_fmap, 
  const uint16_t* in_gap, 
  const int8_t* in_aux, 
  int8_t* out_fmap, 
  uint16_t* out_gap, 
  int32_t* out_i32, 
  uint8_t* out_pred
);

// Tên đoạn và tên mảng golden của từng mô hình
#ifdef PPG_GRAPH_H
  #define GOLDEN_DIR_DEFAULT "ml/export/ppg_v0/golden"
  #define SEGMENT_DEFAULT "s07_sitting_128"
  #define UNIT "win"
  #define NAME_X "x_q"
  #define NAME_OUT "out_i32"
#else
  #define GOLDEN_DIR_DEFAULT "ml/export/ecg_seminar/golden"
  #define SEGMENT_DEFAULT "rec101_93600"
  #define UNIT "beat"
  #define NAME_X "z_q"
  #define NAME_OUT "logits"
#endif

#define FMAP_MAX 8192   // byte của một feature map (đã đệm)
#define COUT_MAX 64
#define OUT_MAX 8       // số đầu ra int32 tối đa
#define N_CONV 4

static const char* g_golden_dir = GOLDEN_DIR_DEFAULT;

// Đọc cả file <golden>/<đoạn>_<đơn vị>_<tên>.bin; trả về bộ đệm (gọi free), số byte ghi vào *bytes
static void* read_golden(const char* segment, const char* name, size_t* bytes){
  char path[512];
  snprintf(path, sizeof(path), "%s/%s_%s_%s.bin", g_golden_dir, segment, UNIT, name);
  FILE* f = fopen(path, "rb");
  if(!f){
    perror(path);
    exit(1);
  }
  fseek(f, 0, SEEK_END);
  *bytes = (size_t)ftell(f);
  rewind(f);
  void* buf = malloc(*bytes);
  if(!buf || fread(buf, 1, *bytes, f) != *bytes){
    fprintf(stderr, "%s: doc loi\n", path);
    exit(1);
  }
  fclose(f);
  return buf;
}

// Từ chối model có shift/preshift ngoài miền hợp đồng [0, HW_SHIFT_MAX]
static int check_shift_contract(void){
  int bad = 0;
  for(int i = 0; i < MODEL_NUM_LAYERS; i++){
    const LayerConfig* L = &MODEL_LAYERS[i];
    for(int o = 0; o < L->cout; o++){
      if(L->shift && !hw_shift_is_valid(L->shift[o])){
        fprintf(stderr, "%s: shift[%d] = %d ngoai [0, %d]\n", L->name, o, L->shift[o], HW_SHIFT_MAX);
        bad = 1;
      }
      if(L->preshift && !hw_shift_is_valid(L->preshift[o])){
        fprintf(stderr, "%s: preshift[%d] = %d ngoai [0, %d]\n", L->name, o, L->preshift[o], HW_SHIFT_MAX);
        bad = 1;
      }
    }
  }
  return bad;
}

// Chép mảng golden [C][L] (channel-first) sang X[t][c] có pad hàng 0 ở hai đầu
static void to_channel_last(const int8_t* src, int8_t* dst, int channels, int len, int pad){
  memset(dst, 0, (size_t)(len + 2 * pad) * channels);
  for(int c = 0; c < channels; c++)
    for(int t = 0; t < len; t++)
      dst[(t + pad) * channels + c] = src[c * len + t];
}

// Đếm số phần tử khác nhau, in vị trí lệch đầu tiên của layer
static int count_diff_i8(const char* layer, int sample, const int8_t* got, const int8_t* exp, int n){
  int diff = 0;
  for(int i = 0; i < n; i++){
    if(got[i] != exp[i]){
      if(diff == 0)
        printf("[MISMATCH] mau %d %s[%d]: got=%d exp=%d\n", sample, layer, i, got[i], exp[i]);
      diff++;
    }
  }
  return diff;
}

// Chạy các mẫu đầu của một đoạn (max_samples = 0: tất cả). Trả về tổng số phần tử lệch.
static int run_segment(const char* segment, int max_samples, int* n_samples){
  const LayerConfig* first = &MODEL_LAYERS[0];
  const LayerConfig* fc1 = &MODEL_LAYERS[N_CONV];
  const LayerConfig* fc2 = &MODEL_LAYERS[N_CONV + 1];
  const int x_bytes = first->out_len * first->cin;
  const int has_pred = (fc2->flags & F_ARGMAX) != 0;

  size_t bytes;
  int8_t* gold_x = (int8_t*)read_golden(segment, NAME_X, &bytes);
  int n = (int)(bytes / x_bytes);
  if(max_samples > 0 && n > max_samples) n = max_samples;
  int8_t* gold_pool[N_CONV - 1];
  gold_pool[0] = (int8_t*)read_golden(segment, "pool0", &bytes);
  gold_pool[1] = (int8_t*)read_golden(segment, "pool1", &bytes);
  gold_pool[2] = (int8_t*)read_golden(segment, "pool2", &bytes);
  int32_t* gold_gap = (int32_t*)read_golden(segment, "gap", &bytes);
  int8_t* gold_fc1 = (int8_t*)read_golden(segment, "fc1", &bytes);
  int32_t* gold_out = (int32_t*)read_golden(segment, NAME_OUT, &bytes);
  int8_t* gold_pred = NULL;
  int8_t* gold_aux = NULL;
#ifndef PPG_GRAPH_H   // PPG không có nhánh phụ: 4 byte aux bằng 0, không có nhãn argmax
  gold_pred = (int8_t*)read_golden(segment, "pred", &bytes);
  gold_aux = (int8_t*)read_golden(segment, "rr_q", &bytes);
#endif

  static int8_t buf_a[FMAP_MAX], buf_b[FMAP_MAX], want[FMAP_MAX];
  static uint16_t gap[COUT_MAX];
  const int8_t zero_aux[8] = {0};
  int32_t out[OUT_MAX] = {0};
  uint8_t pred = 0;
  int total_diff = 0;

  for(int s = 0; s < n; s++){
    const int8_t* aux = gold_aux ? &gold_aux[s * fc1->aux_channels] : zero_aux;
    int8_t *in_p = buf_a, *out_p = buf_b;
    to_channel_last(&gold_x[s * x_bytes], in_p, first->cin, first->out_len, first->dilation * (first->kw / 2));

    for(int i = 0; i < MODEL_NUM_LAYERS; i++){
      const LayerConfig* L = &MODEL_LAYERS[i];
      run_layer_ref(L, in_p, gap, aux, out_p, gap, out, &pred);

      if(i < N_CONV - 1){
        int len = L->out_len / 2;
        to_channel_last(&gold_pool[i][s * L->cout * len], want, L->cout, len, L->pad_next);
        total_diff += count_diff_i8(L->name, s, out_p, want, (len + 2 * L->pad_next) * L->cout);
      }else if(i == N_CONV - 1){
        for(int c = 0; c < L->cout; c++)
          total_diff += (gap[c] != gold_gap[s * L->cout + c]);
      }else if(i == N_CONV){
        total_diff += count_diff_i8(L->name, s, out_p, &gold_fc1[s * L->cout], L->cout);
      }
      int8_t* tmp = in_p;
      in_p = out_p;
      out_p = tmp;
    }

    const int32_t* want_out = &gold_out[s * fc2->cout];
    for(int o = 0; o < fc2->cout; o++) total_diff += (out[o] != want_out[o]);
    if(has_pred) total_diff += (pred != (uint8_t)gold_pred[s]);

    if(max_samples == 1){   // chế độ một mẫu: in giá trị để đọc bằng mắt
      printf("C_REF out: [");
      for(int o = 0; o < fc2->cout; o++) printf("%s%d", o ? ", " : "", out[o]);
      printf("]  pred = %u\nGOLD  out: [", pred);
      for(int o = 0; o < fc2->cout; o++) printf("%s%d", o ? ", " : "", want_out[o]);
      printf("]  pred = %u\n", has_pred ? (unsigned)gold_pred[s] : 0u);
    }
  }

  free(gold_x); free(gold_pool[0]); free(gold_pool[1]); free(gold_pool[2]);
  free(gold_gap); free(gold_fc1); free(gold_out); free(gold_pred); free(gold_aux);
  *n_samples = n;
  return total_diff;
}

int main(int argc, char** argv){
  if(argc >= 2) g_golden_dir = argv[1];

  if(check_shift_contract()){
    printf("RESULT: FAIL (shift ngoai hop dong)\n");
    return 1;
  }

  int total_diff = 0, total_samples = 0, n = 0;
  if(argc <= 2){
    total_diff = run_segment(SEGMENT_DEFAULT, 1, &n);
    total_samples = n;
  }else{
    for(int a = 2; a < argc; a++){
      int diff = run_segment(argv[a], 0, &n);
      printf("%-20s %4d mau, %d phan tu lech\n", argv[a], n, diff);
      total_diff += diff;
      total_samples += n;
    }
  }
  printf("RESULT: %s (%d mau, %d phan tu lech)\n", total_diff == 0 ? "PASS" : "FAIL", total_samples, total_diff);
  return total_diff == 0 ? 0 : 1;
}
