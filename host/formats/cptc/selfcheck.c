/* SPDX-License-Identifier: GPL-3.0-only */
/* Self-check on unit-variance Gaussian data: generate a table with Lloyd's iteration on the trellis, then
 * measure MSE and effective bits Keff = -log4(MSE) (paper Eq. 1, exact for the Gaussian) on held-out seeds.
 *   selfcheck -K 4 [-L 16] [-T 256] [-k pair_column] [-t train_blocks] [-r rounds] [-d damped]
 *             [-n snap_rounds] [-c e2m5_scale] [-e eval_blocks] [-s eval_seeds] [-i table_in] [-o table_out]
 *             [-q] [-v]
 * -k: Table 6 column (1..6, 0 = unified; default K). -c: E2M5 storage scale (default 2). -i: start Lloyd from a
 * float table written by -o instead of Equation (2). -q: evaluate the final table only. */
#include "cptc.h"
#include "cptc_enc.h"

#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

/* arXiv:2611.22019 Table 2, CPTC row (L=16, T=256, Q=6, E2M5 table), K = 1..6. */
static const double paper_keff[7] = {0, 0.950, 1.948, 2.943, 3.934, 4.913, 5.802};
/* App. A.2 "All-K selection": the unified pair at L=16 with generated E2M5 tables. */
static const double paper_unified[7] = {0, 0.948, 1.945, 2.938, 3.931, 4.906, 5.795};

static float *gaussian_set(uint64_t seed, size_t n)
{
    cptc_rng r;
    cptc_rng_seed(&r, seed);
    float *x = malloc(n * sizeof *x);
    if (!x) {
        perror("malloc");
        exit(1);
    }
    for (size_t i = 0; i < n; i++)
        x[i] = (float)cptc_rng_normal(&r);
    return x;
}

static double now(void)
{
    struct timespec ts;
    timespec_get(&ts, TIME_UTC);
    return (double)ts.tv_sec + 1e-9 * (double)ts.tv_nsec;
}

/* Mean Keff over the evaluation seeds, and their spread. */
static double evaluate(cptc_enc *e, const cptc_params *p, unsigned T, size_t nblk, unsigned nseeds, double *mse_out,
                       double *spread)
{
    double ksum = 0, kmin = INFINITY, kmax = -INFINITY, msum = 0;
    cptc_enc_set_params(e, p);
    for (unsigned s = 0; s < nseeds; s++) {
        float *x = gaussian_set(1 + s, nblk * T); /* evaluation seeds 1.. ; training uses 1000 + K */
        double mse = cptc_encode_set(e, x, nblk, NULL, NULL) / ((double)nblk * T);
        double k = -0.5 * log2(mse);
        ksum += k;
        msum += mse;
        kmin = fmin(kmin, k);
        kmax = fmax(kmax, k);
        free(x);
    }
    *mse_out = msum / nseeds;
    *spread = kmax - kmin;
    return ksum / nseeds;
}

int main(int argc, char **argv)
{
    unsigned K = 4, L = 16, T = 256, rounds = 20, damped = 10, snap = 10, nseeds = 3, verbose = 0, col = 99;
    unsigned last_only = 0;
    size_t ntrain = 1024, neval = 4096;
    float scale = 2.0f;
    const char *fin = NULL, *fout = NULL;
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        unsigned long v = (i + 1 < argc) ? strtoul(argv[i + 1], NULL, 0) : 0;
        if (!strcmp(a, "-v") || !strcmp(a, "-q")) {
            if (a[1] == 'v')
                verbose = 1;
            else
                last_only = 1;
            continue;
        }
        if (i + 1 >= argc || a[0] != '-' || strlen(a) != 2) {
            fprintf(stderr, "usage: see the comment at the top of selfcheck.c\n");
            return 2;
        }
        switch (a[1]) {
        case 'K': K = (unsigned)v; break;
        case 'L': L = (unsigned)v; break;
        case 'T': T = (unsigned)v; break;
        case 't': ntrain = v; break;
        case 'r': rounds = (unsigned)v; break;
        case 'd': damped = (unsigned)v; break;
        case 'n': snap = (unsigned)v; break;
        case 'e': neval = v; break;
        case 's': nseeds = (unsigned)v; break;
        case 'k': col = (unsigned)v; break;
        case 'c': scale = strtof(argv[i + 1], NULL); break;
        case 'i': fin = argv[i + 1]; break;
        case 'o': fout = argv[i + 1]; break;
        default: fprintf(stderr, "unknown option %s\n", a); return 2;
        }
        i++;
    }
    cptc_params p = {0};
    if (col == 99)
        col = K;
    if (L < 7 || K < 1 || K > 6 || !cptc_coeffs(L, col, &p.a0, &p.a1)) {
        fprintf(stderr, "need 7 <= L <= 16 and 1 <= K <= 6\n");
        return 2;
    }
    /* Zero counts would divide by zero in evaluate() (and in Lloyd), giving NaN scores that pass the comparison
     * below without evaluating any data. */
    if (ntrain == 0 || neval == 0 || nseeds == 0 || T == 0) {
        fprintf(stderr, "need -t, -e, -s and -T all > 0 (got -t %zu -e %zu -s %u -T %u)\n", ntrain, neval, nseeds,
                T);
        return 2;
    }
    /* A zero or non-finite scale makes the snapped table NaN; Lloyd would then keep the unsnapped float table while
     * the report labels it E2M5. */
    /* Sample counts are ntrain * T and neval * T floats; refuse counts whose byte size would wrap size_t. */
    if (ntrain > SIZE_MAX / sizeof(float) / T || neval > SIZE_MAX / sizeof(float) / T) {
        fprintf(stderr, "-t %zu or -e %zu times -T %u overflows the sample buffer size\n", ntrain, neval, T);
        return 2;
    }
    if (!(scale > 0.0f) || !isfinite(scale)) {
        fprintf(stderr, "need a finite -c scale > 0 (got %g)\n", (double)scale);
        return 2;
    }
    cptc_enc *e = cptc_enc_new(L, K, T);
    if (!e) {
        fprintf(stderr, "cptc_enc_new failed\n");
        return 1;
    }
    double t0 = now();
    cptc_start_table(&p, K);
    if (fin) {
        FILE *f = fopen(fin, "r");
        for (unsigned j = 0; j < CPTC_HALF; j++)
            if (!f || fscanf(f, "%f", &p.t[j]) != 1 || !isfinite(p.t[j])) {
                fprintf(stderr, "cannot read 64 finite table entries from %s\n", fin);
                return 1;
            }
        fclose(f);
    }
    cptc_params start = p;

    float *xt = gaussian_set(1000 + K, ntrain * T);
    cptc_lloyd_opts o = {.rounds = rounds, .damped = damped, .snap = 0, .scale = scale, .verbose = (int)verbose};
    double tr_float = cptc_lloyd(e, &p, xt, ntrain, &o);
    cptc_params flt = p;
    if (fout) {
        FILE *f = fopen(fout, "w");
        for (unsigned j = 0; f && j < CPTC_HALF; j++)
            fprintf(f, "%.9g\n", p.t[j]);
        if (!f || fclose(f)) {
            perror(fout);
            return 1;
        }
    }
    o.rounds = snap;
    o.damped = 0;
    o.snap = 1;
    double tr_e2m5 = snap ? cptc_lloyd(e, &p, xt, ntrain, &o) : NAN;
    cptc_params e2m5 = p;
    free(xt);
    double t1 = now();

    struct { const char *name; const cptc_params *p; double tr; } rows[3] = {
        {fin ? "start (table from -i)" : "start (Eq. 2, rescaled)", &start, NAN},
        {"Lloyd, float table", &flt, tr_float},
        {"Lloyd, E2M5 table", &e2m5, tr_e2m5}};
    int nrows = snap ? 3 : 2, fail = 0;
    printf("K=%u L=%u T=%u pair %04X,%04X: train %zu x %u samples (%u+%u float, %u E2M5 rounds), "
           "eval %u seeds x %zu samples\n",
           K, L, T, p.a0, p.a1, ntrain, T, rounds, damped, snap, nseeds, neval * T);
    for (int r = last_only ? nrows - 1 : 0; r < nrows; r++) {
        double mse, spread, k = evaluate(e, rows[r].p, T, neval, nseeds, &mse, &spread);
        printf("  %-28s eval MSE %.6f  Keff %.4f (seed spread %.4f)  train Keff %.4f", rows[r].name, mse, k, spread,
               -0.5 * log2(rows[r].tr));
        if (L == 16 && (col == K || col == 0)) {
            double ref = col ? paper_keff[K] : paper_unified[K];
            printf("  paper %.3f  diff %+.4f", ref, k - ref);
            if (k < ref - 0.02) {
                printf("  FAIL: more than 0.02 bits below the paper");
                fail = 1;
            }
        }
        printf("\n");
    }
    printf("  E2M5 table (stored value = %g x entry), T_down[0..63]:", scale);
    for (unsigned j = 0; j < CPTC_HALF; j++)
        printf("%s%02X", j % 16 ? " " : "\n    ", cptc_float_to_e2m5(rows[nrows - 1].p->t[j] * scale));
    printf("\n  time: train %.0f s, total %.0f s\n", t1 - t0, now() - t0);
    cptc_enc_free(e);
    return fail;
}
