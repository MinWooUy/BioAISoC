#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "hw_contract.h"
#include "model_graph.h"
#include "debug.h"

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

// Thư mục vector golden: argv[1], mặc định bộ W1 của nhóm môn học (scripts/fetch_seminar_export.sh)
#define GOLDEN_DIR_DEFAULT "ml/export/ecg_seminar/golden"
static const char* g_golden_dir = GOLDEN_DIR_DEFAULT;

// Ghép <golden_dir>/<name> vào bộ đệm tĩnh (mỗi lần gọi ghi đè lần trước)
static const char* gpath(const char* name){
  static char buf[512];
  snprintf(buf, sizeof(buf), "%s/%s", g_golden_dir, name);
  return buf;
}

static void read_bin(const char* path, void* dst, size_t bytes){
  FILE* f = fopen(path, "rb");
  if(!f){
    perror(path);
    exit(1);
  }
  fread(dst, 1, bytes, f);
  fclose(f);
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

int main(int argc, char** argv){
  if(argc > 2){
    fprintf(stderr, "Dùng: %s [thư mục golden] (mặc định %s)\n", argv[0], GOLDEN_DIR_DEFAULT);
    return 2;
  }
  if(argc == 2) g_golden_dir = argv[1];

  if(check_shift_contract()){
    printf("RESULT: FAIL (shift ngoai hop dong)\n");
    return 1;
  }

  static int8_t buf_a[8192], buf_b[8192];
  static uint16_t gap_buf[64];
  int8_t z_q[360], rr_q[4];
  int32_t logits[4], gold_logits[4];
  uint8_t pred = 0, gold_pred = 0;

  // Đọc beat 0 của rec101_93600 từ thư mục golden
  read_bin(gpath("rec101_93600_beat_z_q.bin"),    z_q, 360);
  read_bin(gpath("rec101_93600_beat_rr_q.bin"),   rr_q, 4);
  read_bin(gpath("rec101_93600_beat_logits.bin"), gold_logits, 4 * sizeof(int32_t));
  read_bin(gpath("rec101_93600_beat_pred.bin"),   &gold_pred, 1);

  // Đệm 3 số 0 mỗi đầu cho conv0 (Kw = 7)
  memset(buf_a, 0, sizeof(buf_a));
  memcpy(&buf_a[3], z_q, 360);

  int8_t *in_p = buf_a, *out_p = buf_b;

  for(int i = 0; i < MODEL_NUM_LAYERS; i++){
    
    run_layer_ref(
      &MODEL_LAYERS[i], 
      in_p, 
      gap_buf, 
      rr_q, 
      out_p, 
      gap_buf, 
      logits, 
      &pred
    );

    //if(i == 3) DBG_CHECK_GAP(gap_buf, gpath("rec101_93600_beat_gap.bin"), 64);
    //if(i == 4) DBG_CHECK_I8("fc1", out_p, gpath("rec101_93600_beat_fc1.bin"), 32);

    int8_t* tmp = in_p;
    in_p = out_p;
    out_p = tmp;
  }

  printf("C_REF logits: [%d, %d, %d, %d] prediction = %u\n", logits[0], logits[1], logits[2], logits[3], pred);
  printf("GOLD logits: [%d, %d, %d, %d] prediction = %u\n", gold_logits[0], gold_logits[1], gold_logits[2], gold_logits[3], gold_pred);

  int match = (memcmp(logits, gold_logits, sizeof(logits)) == 0 && (pred == gold_pred));
  printf("RESULT: %s\n", match ? "PASS" : "FAIL");
  return match ? 0 : 1;
}