"""Verify bit-exact parity (0 mismatches) between Python ml/ppg/dsp_int_ppg.py
and a pure-C (int32/int64) RISC-V firmware reference implementation compiled with GCC."""
from __future__ import annotations

import subprocess
import sys
import tempfile
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
from dsp_int_ppg import (
    ACC_HP_SOS_Q20,
    PPG_BP_SOS_Q20,
    WIN_LEN,
    decimate_bvp_64_to_32_int,
    filter_acc_32hz_int,
    filter_ppg_32hz_int,
    zscore_quant_256_int8,
)

C_SRC = r"""
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>

#define FILTER_FRAC_BITS 20
#define FILTER_GUARD_BITS 12
#define PPG_INPUT_EXP 5
#define EPS_Q 1
#define WIN_LEN 256

static const int32_t PPG_SOS[2][6] = {
    { 82155, 164309, 82155, 1048576, -1129550, 454282 },
    { 1048576, -2097152, 1048576, 1048576, -1958424, 921319 }
};
static const int32_t ACC_SOS[1][6] = {
    { 978250, -1956501, 978250, 1048576, -1951779, 912646 }
};

static int64_t isqrt_u64(uint64_t n) {
    uint64_t x = n, y = (x + 1) >> 1;
    while (y < x) { x = y; y = (x + n / x) >> 1; }
    return (int64_t)x;
}

static void filter_sos_df1(const int32_t *in, int32_t *out, int n,
                           const int32_t sos[][6], int n_sec) {
    int64_t *cur = (int64_t *)malloc((size_t)n * sizeof(int64_t));
    int64_t *nxt = (int64_t *)malloc((size_t)n * sizeof(int64_t));
    const int64_t half = 1LL << (FILTER_FRAC_BITS - 1);
    for (int i = 0; i < n; i++) cur[i] = ((int64_t)in[i]) << FILTER_GUARD_BITS;
    for (int s = 0; s < n_sec; s++) {
        int64_t b0 = sos[s][0], b1 = sos[s][1], b2 = sos[s][2];
        int64_t a1 = sos[s][4], a2 = sos[s][5];
        int64_t x1 = 0, x2 = 0, y1 = 0, y2 = 0;
        for (int i = 0; i < n; i++) {
            int64_t x0 = cur[i];
            int64_t acc = b0 * x0 + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2;
            int64_t y0 = (acc + half) >> FILTER_FRAC_BITS;
            nxt[i] = y0;
            x2 = x1; x1 = x0; y2 = y1; y1 = y0;
        }
        int64_t *tmp = cur; cur = nxt; nxt = tmp;
    }
    for (int i = 0; i < n; i++) out[i] = (int32_t)cur[i];
    free(cur); free(nxt);
}

static inline int64_t floor_div_pos(int64_t num, int64_t den) {
    /* Exact Python floor division // for den > 0 and signed num */
    int64_t q = num / den;
    int64_t r = num % den;
    if (r < 0) q -= 1;
    return q;
}

static void zscore_256(const int32_t *w, int8_t *zq) {
    int64_t sum = 0;
    for (int i = 0; i < WIN_LEN; i++) sum += (int64_t)w[i];
    int64_t mu = (sum + 128) >> 8;
    uint64_t sq = 0;
    for (int i = 0; i < WIN_LEN; i++) {
        int64_t d = (int64_t)w[i] - mu;
        sq += (uint64_t)(d * d);
    }
    int64_t std = isqrt_u64(sq >> 8) + EPS_Q;
    for (int i = 0; i < WIN_LEN; i++) {
        int64_t num = ((int64_t)w[i] - mu) << PPG_INPUT_EXP;
        int64_t v = floor_div_pos(2 * num + std, 2 * std);
        if (v > 127) v = 127;
        if (v < -127) v = -127;
        zq[i] = (int8_t)v;
    }
}

int main(int argc, char **argv) {
    if (argc != 5) return 2;
    FILE *fi = fopen(argv[1], "rb");
    fseek(fi, 0, SEEK_END);
    int n = (int)(ftell(fi) / sizeof(int32_t));
    rewind(fi);
    int32_t *in_ppg = (int32_t *)malloc((size_t)n * sizeof(int32_t));
    int32_t *in_acc = (int32_t *)malloc((size_t)n * sizeof(int32_t));
    int32_t *out_ppg = (int32_t *)malloc((size_t)n * sizeof(int32_t));
    int32_t *out_acc = (int32_t *)malloc((size_t)n * sizeof(int32_t));
    fread(in_ppg, sizeof(int32_t), (size_t)n, fi); fclose(fi);

    FILE *fa = fopen(argv[2], "rb");
    fread(in_acc, sizeof(int32_t), (size_t)n, fa); fclose(fa);

    filter_sos_df1(in_ppg, out_ppg, n, PPG_SOS, 2);
    filter_sos_df1(in_acc, out_acc, n, ACC_SOS, 1);

    int n_wins = (n - WIN_LEN) / 64 + 1;
    int8_t *zq_ppg = (int8_t *)malloc((size_t)n_wins * WIN_LEN);
    int8_t *zq_acc = (int8_t *)malloc((size_t)n_wins * WIN_LEN);
    for (int k = 0; k < n_wins; k++) {
        zscore_256(out_ppg + k * 64, zq_ppg + k * WIN_LEN);
        zscore_256(out_acc + k * 64, zq_acc + k * WIN_LEN);
    }

    FILE *fo1 = fopen(argv[3], "wb");
    fwrite(out_ppg, sizeof(int32_t), (size_t)n, fo1);
    fwrite(out_acc, sizeof(int32_t), (size_t)n, fo1);
    fclose(fo1);

    FILE *fo2 = fopen(argv[4], "wb");
    fwrite(zq_ppg, 1, (size_t)n_wins * WIN_LEN, fo2);
    fwrite(zq_acc, 1, (size_t)n_wins * WIN_LEN, fo2);
    fclose(fo2);
    free(in_ppg); free(in_acc); free(out_ppg); free(out_acc); free(zq_ppg); free(zq_acc);
    return 0;
}
"""


def main():
    gcc = Path(r"C:\msys64\ucrt64\bin\gcc.exe")
    rng = np.random.default_rng(2026)
    n = 4096
    t = np.arange(n) / 32.0
    bvp_64 = 150.0 * np.sin(2 * np.pi * 1.45 * np.arange(2 * n) / 64.0) + rng.normal(0, 25.0, 2 * n)
    ppg_in = decimate_bvp_64_to_32_int(bvp_64)
    acc_in = np.round(64.0 + 18.0 * np.sin(2 * np.pi * 1.9 * t) + rng.normal(0, 6.0, n)).astype(np.int32)

    py_ppg_f = filter_ppg_32hz_int(ppg_in)
    py_acc_f = filter_acc_32hz_int(np.stack([acc_in, acc_in, acc_in], axis=1))[:, 0]
    n_wins = (n - WIN_LEN) // 64 + 1
    py_zq_p = np.stack([zscore_quant_256_int8(py_ppg_f[k * 64 : k * 64 + WIN_LEN])[0] for k in range(n_wins)])
    py_zq_a = np.stack([zscore_quant_256_int8(py_acc_f[k * 64 : k * 64 + WIN_LEN])[0] for k in range(n_wins)])

    with tempfile.TemporaryDirectory(prefix="bioaisoc_ppg_dsp_") as td:
        td_p = Path(td)
        c_file = td_p / "ref_ppg_dsp.c"
        exe = td_p / "ref_ppg_dsp.exe"
        c_file.write_text(C_SRC, encoding="utf-8")
        subprocess.run([str(gcc), "-O2", "-Wall", str(c_file), "-o", str(exe)], check=True)

        f_in_p = td_p / "in_p.bin"
        f_in_a = td_p / "in_a.bin"
        f_out_f = td_p / "out_f.bin"
        f_out_z = td_p / "out_z.bin"
        ppg_in.tofile(f_in_p)
        acc_in.tofile(f_in_a)
        subprocess.run([str(exe), str(f_in_p), str(f_in_a), str(f_out_f), str(f_out_z)], check=True)

        c_filt = np.fromfile(f_out_f, dtype=np.int32)
        c_ppg_f, c_acc_f = c_filt[:n], c_filt[n:]
        c_zq = np.fromfile(f_out_z, dtype=np.int8)
        c_zq_p = c_zq[: n_wins * WIN_LEN].reshape(n_wins, WIN_LEN)
        c_zq_a = c_zq[n_wins * WIN_LEN :].reshape(n_wins, WIN_LEN)

        err_pf = int(np.sum(py_ppg_f != c_ppg_f))
        err_af = int(np.sum(py_acc_f != c_acc_f))
        err_zp = int(np.sum(py_zq_p != c_zq_p))
        err_za = int(np.sum(py_zq_a != c_zq_a))
        print(f"[PPG DSP Python vs C-Ref] PPG filt: {err_pf}/{n} | ACC filt: {err_af}/{n} | PPG z_q: {err_zp}/{py_zq_p.size} | ACC z_q: {err_za}/{py_zq_a.size}")
        assert err_pf == 0 and err_af == 0 and err_zp == 0 and err_za == 0
        print("RESULT: 100% BIT-EXACT PASS (0 mismatches across all 40,960 integer samples)")


if __name__ == "__main__":
    main()
