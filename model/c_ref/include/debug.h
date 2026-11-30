#ifndef DEBUG_H
#define DEBUG_H

#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <hw_contract.h>

#ifdef DBG

static inline void dbg_read_bin(const char *path, void *dst, size_t bytes)
{
  FILE *f = fopen(path, "rb");

  if (!f)
  {
    perror(path);
    exit(1);
  }

  fread(dst, 1, bytes, f);
  fclose(f);
}

static inline void dbg_log_layer(int idx, const LayerConfig *L)
{
  printf("[RUN] L%d %-6s | in_c=%u out_c=%u k=%u out_len=%u flags=0x%02X\n", idx, L->name, L->cin, L->cout, L->k_len, L->out_len, L->flags);
}

static inline void dbg_check_i8(const char *name, const int8_t *got, const char *gold_path, int n)
{
  int8_t *exp = (int8_t *)malloc((size_t)n);
  dbg_read_bin(gold_path, exp, (size_t)n);

  int err = 0;
  for (int i = 0; i < n; i++)
  {
    if ((int32_t)got[i] != exp[i])
    {
      if (err < 5)
      {
        printf("[MISMATCH] %s[%d]: got=%d, exp=%d\n", name, i, got[i], exp[i]);
      }
      err++;
    }
  }
  printf("[DBG] %-6s: %s (%d/%d errors)\n", name, err == 0 ? "PASS" : "FAIL", err, n);
  free(exp);
}

static inline void dbg_check_gap(const uint16_t* got, const char* gold_path, int n){
  int32_t* exp = (int32_t*)malloc((size_t)n * sizeof(int32_t));
  dbg_read_bin(gold_path, exp, (size_t)n * sizeof(int32_t));
  int err = 0;
  for(int i = 0; i < n ; i++){
    if((int32_t)got[i] != exp[i]){
      if(err < 5){
        printf("[MISMATCH] gap[%d]: got=%u, exp=%d\n", i, got[i], exp[i]);
      }
      err++;
    }
  }

  printf("[DBG] %-6s: %s (%d/%d errors)\n", "gap", err == 0 ? "PASS" : "FAIL", err, n);
  free(exp);
}

#define DBG_LOG_LAYER(idx, L) dbg_log_layer(idx, L)
#define DBG_CHECK_I8(name, got, path, n) dbg_check_i8(name, got, path, n)
#define DBG_CHECK_GAP(got, path, n) dbg_check_gap(got, path, n)

#else

/* Khi không bật -ĐBG: biên dịch thành rỗng, không tốn bất kỳ chi phí*/
#define DBG_LOG_LAYER(idx, L) \
  do                          \
  {                           \
  } while (0)
#define DBG_CHECK_I8(name, got, path, n) \
  do                                     \
  {                                      \
  } while (0)
#define DBG_CHECK_GAP(got, path, n) \
  do                                \
  {                                 \
  } while (0)

#endif /*DBG*/
#endif /* DEBUG_H */