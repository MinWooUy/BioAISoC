/*
  Ghi số trung gian của bản C ra file để so với RTL, board hoặc golden bằng common/compare.py.

  Bật bằng tham số khi chạy (--dump), không cần biên dịch lại. Cấu trúc thư mục, mọi nguồn dùng chung:
    <thư mục>/layers.csv                   cấu hình từng lớp
    <thư mục>/l<lớp>_bias.bin, _shift.bin  int32, int8 theo kênh ra
    <thư mục>/c/s<mẫu>_l<lớp>_out.bin      đầu ra, đúng thứ tự byte trong SRAM của RTL
    <thư mục>/c/s<mẫu>_l<lớp>_acc.bin      int32 ngay trước khi dịch bit, [vị trí][kênh], chưa pool
    <thư mục>/golden/s<mẫu>_l<lớp>_out.bin golden theo cùng thứ tự byte
*/
#ifndef DEBUG_H
#define DEBUG_H

#include <stdio.h>
#include <stdlib.h>
#ifdef _WIN32
  #include <direct.h>
  #define DBG_MKDIR(path) _mkdir(path)
#else
  #include <sys/stat.h>
  #define DBG_MKDIR(path) mkdir(path, 0755)
#endif
#include "hw_contract.h"

static inline void dbg_write(const char* path, const void* data, size_t bytes){
  FILE* f = fopen(path, "wb");
  if(!f || fwrite(data, 1, bytes, f) != bytes){
    perror(path);
    exit(1);
  }
  fclose(f);
}

// Một dòng cấu hình của lớp, dạng CSV. layer < 0: dòng tiêu đề
static inline void dbg_layer(FILE* f, int layer, const LayerConfig* L){
  if(layer < 0){
    fprintf(f, "layer,name,out_len,cout,cin,kw,dilation,pool,gap,pad_next,flags\n");
    return;
  }
  fprintf(f, "%d,%s,%u,%u,%u,%u,%u,%u,%u,%u,%u\n", layer, L->name, L->out_len, L->cout, L->cin, L->kw,
          L->dilation, L->pool, L->gap, L->pad_next, L->flags);
}

// Tạo thư mục, ghi cấu hình, bias và shift của mọi lớp
static inline void dbg_open(const char* dir, const LayerConfig* layers, int n_layers){
  char path[512];
  const char* parts[] = {"", "/c", "/golden"};
  for(int i = 0; i < 3; i++){
    snprintf(path, sizeof(path), "%s%s", dir, parts[i]);
    DBG_MKDIR(path);
  }

  snprintf(path, sizeof(path), "%s/layers.csv", dir);
  FILE* f = fopen(path, "w");
  if(!f){
    perror(path);
    exit(1);
  }
  for(int i = -1; i < n_layers; i++) dbg_layer(f, i, i < 0 ? NULL : &layers[i]);
  fclose(f);

  for(int i = 0; i < n_layers; i++){
    snprintf(path, sizeof(path), "%s/l%d_bias.bin", dir, i);
    dbg_write(path, layers[i].bias, layers[i].cout * sizeof(int32_t));
    if(!layers[i].shift) continue;
    snprintf(path, sizeof(path), "%s/l%d_shift.bin", dir, i);
    dbg_write(path, layers[i].shift, layers[i].cout);
  }
}

// source: "c" hoặc "golden"; point: "out" hoặc "acc"
static inline void dbg_dump(const char* dir, const char* source, int sample, int layer, const char* point,
                            const void* data, size_t bytes){
  char path[512];
  snprintf(path, sizeof(path), "%s/%s/s%03d_l%d_%s.bin", dir, source, sample, layer, point);
  dbg_write(path, data, bytes);
}

#endif // DEBUG_H
