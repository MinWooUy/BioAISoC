/* DSP số nguyên của PPG + ACC viết bằng C, bản mẫu cho firmware RISC-V.
 * Hằng số lấy từ weights.h đã xuất, nên kiểm luôn cả file header.
 * Dùng: dsp_ref.exe <vào.bin> <ra.bin>
 *   vào.bin: int32 N, rồi N mẫu PPG và N mẫu ACC (int32, 32 Hz).
 *   ra.bin : 4 kênh sau lọc (4 x N int32), rồi z-score INT8 [số cửa sổ][4][256], bước 64 mẫu.
 * Đối chiếu với ml/ppg/dsp.py bằng: python -m ml.ppg.check_dsp */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include "weights.h"

#define STRIDE 64
#define EPS_Q  1

static int64_t isqrt64(uint64_t n)
{
    uint64_t x = n, y = (n + 1) >> 1;
    while (y < x) {
        x = y;
        y = (x + n / x) >> 1;
    }
    return (int64_t)x;
}

/* Chia làm tròn xuống như toán tử // của Python, den > 0 (phép / của C làm tròn về 0) */
static int64_t floor_div(int64_t num, int64_t den)
{
    int64_t q = num / den;
    return (num % den < 0) ? q - 1 : q;
}

/* Các biquad Direct Form I nối tiếp, hệ số Q20, trạng thái đầu bằng 0 */
static void filter_sos(const int32_t *in, int32_t *out, int n, const int32_t sos[][6], int n_sections)
{
    const int64_t half = 1LL << (PPG_FILTER_FRAC_BITS - 1);
    int64_t x1[4] = {0}, x2[4] = {0}, y1[4] = {0}, y2[4] = {0};
    for (int i = 0; i < n; i++) {
        int64_t v = (int64_t)in[i] << PPG_FILTER_GUARD_BITS;
        for (int s = 0; s < n_sections; s++) {
            int64_t acc = sos[s][0] * v + sos[s][1] * x1[s] + sos[s][2] * x2[s]
                        - sos[s][4] * y1[s] - sos[s][5] * y2[s];
            int64_t y = (acc + half) >> PPG_FILTER_FRAC_BITS;
            x2[s] = x1[s];
            x1[s] = v;
            y2[s] = y1[s];
            y1[s] = y;
            v = y;
        }
        out[i] = (int32_t)v;
    }
}

static void first_difference(const int32_t *in, int32_t *out, int n)
{
    out[0] = 0;
    for (int i = 1; i < n; i++)
        out[i] = in[i] - in[i - 1];
}

static void zscore_int8(const int32_t *w, int8_t *z)
{
    int64_t sum = 0;
    uint64_t square_sum = 0;
    for (int i = 0; i < PPG_WIN_LEN; i++)
        sum += w[i];
    int64_t mean = floor_div(2 * sum + PPG_WIN_LEN, 2 * PPG_WIN_LEN);
    for (int i = 0; i < PPG_WIN_LEN; i++) {
        int64_t d = w[i] - mean;
        square_sum += (uint64_t)(d * d);
    }
    int64_t std = isqrt64(square_sum / PPG_WIN_LEN) + EPS_Q;
    for (int i = 0; i < PPG_WIN_LEN; i++) {
        int64_t v = floor_div((w[i] - mean) * (2LL << PPG_INPUT_EXP) + std, 2 * std);
        if (v > 127) v = 127;
        if (v < -127) v = -127;
        z[i] = (int8_t)v;
    }
}

int main(int argc, char **argv)
{
    if (argc != 3)
        return 2;
    FILE *fin = fopen(argv[1], "rb");
    FILE *fout = fopen(argv[2], "wb");
    int32_t n = 0;
    if (!fin || !fout || fread(&n, 4, 1, fin) != 1)
        return 2;

    int32_t *raw = malloc((size_t)n * 2 * sizeof(int32_t));
    int32_t *channels = malloc((size_t)n * 4 * sizeof(int32_t));
    if (!raw || !channels || fread(raw, 4, (size_t)n * 2, fin) != (size_t)n * 2)
        return 2;
    filter_sos(raw, channels, n, PPG_BP_SOS, 2);
    first_difference(channels, channels + n, n);
    filter_sos(raw + n, channels + 2 * n, n, ACC_HP_SOS, 1);
    first_difference(channels + 2 * n, channels + 3 * n, n);
    fwrite(channels, 4, (size_t)n * 4, fout);

    for (int start = 0; start + PPG_WIN_LEN <= n; start += STRIDE) {
        for (int c = 0; c < 4; c++) {
            int8_t z[PPG_WIN_LEN];
            zscore_int8(channels + c * n + start, z);
            fwrite(z, 1, PPG_WIN_LEN, fout);
        }
    }
    free(raw);
    free(channels);
    fclose(fin);
    fclose(fout);
    return 0;
}
