// SPDX-License-Identifier: GPL-3.0-only
//
// fmagen: test vectors for the fp32_fma RTL unit. Each line: <a> <b> <c> <fmaf(a,b,c)> as fp32 bit patterns.
// fmaf from glibc (or the FMA instruction with -mfma) is correctly rounded, round to nearest even, subnormals
// kept. Cases: random bits, near-cancellation, subnormal-heavy, signed zeros, overflow, inf/nan, int25 operands.
//
// Usage: fmagen <count> [seed] > fma.hex

#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint64_t s = 88172645463325252ull;
static uint64_t rnd(void) { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s; }
static uint32_t f2u(float f) { uint32_t u; memcpy(&u, &f, 4); return u; }
static float u2f(uint32_t u) { float f; memcpy(&f, &u, 4); return f; }

static uint32_t rand_exp(int lo, int hi) {  // random sign/mantissa, biased exponent in [lo, hi]
    uint32_t e = lo + (uint32_t)(rnd() % (uint64_t)(hi - lo + 1));
    return (uint32_t)(rnd() & 0x807fffffu) | (e << 23);
}

static void emit(uint32_t a, uint32_t b, uint32_t c) {
    float y = fmaf(u2f(a), u2f(b), u2f(c));
    printf("%08x %08x %08x %08x\n", a, b, c, f2u(y));
}

int main(int argc, char ** argv) {
    long n = argc > 1 ? atol(argv[1]) : 100000;
    if (argc > 2) s ^= strtoull(argv[2], NULL, 0) * 0x9e3779b97f4a7c15ull;

    // Fixed edge cases.
    const uint32_t sp[] = {0x00000000, 0x80000000, 0x00000001, 0x80000001, 0x007fffff, 0x00800000, 0x3f800000,
                           0xbf800000, 0x7f7fffff, 0xff7fffff, 0x7f800000, 0xff800000, 0x7fc00000, 0x34000000,
                           0x4b800000, 0x3f000000, 0x00400000, 0x0b800000};
    const int nsp = sizeof(sp) / sizeof(sp[0]);
    for (int i = 0; i < nsp; ++i)
        for (int j = 0; j < nsp; ++j)
            for (int k = 0; k < nsp; ++k) emit(sp[i], sp[j], sp[k]);

    for (long i = 0; i < n; ++i) {
        uint32_t a, b, c;
        switch (i % 8) {
            case 0:  // random full bit patterns (incl. inf/nan rarely)
                a = (uint32_t)rnd(); b = (uint32_t)rnd(); c = (uint32_t)rnd();
                break;
            case 1:  // normal range, product and addend of similar size
                a = rand_exp(100, 154); b = rand_exp(100, 154);
                c = f2u(u2f(a) * u2f(b)) ^ (uint32_t)(rnd() & 0x800000ffu);
                break;
            case 2:  // near-exact cancellation: c = -RN(a*b) +/- a few ulps
                a = rand_exp(60, 190); b = rand_exp(60, 190);
                c = (f2u(u2f(a) * u2f(b)) ^ 0x80000000u) + (uint32_t)(rnd() % 5) - 2;
                break;
            case 3:  // subnormal-heavy
                a = rand_exp(0, 70); b = rand_exp(40, 127); c = rand_exp(0, 3);
                break;
            case 4:  // product underflows into subnormal range, c tiny or zero
                a = rand_exp(1, 64); b = rand_exp(1, 64); c = (rnd() & 1) ? rand_exp(0, 2) : (uint32_t)(rnd() & 0x80000000u);
                break;
            case 5:  // the pipeline's real use: D (fp32) * int25 lane value + acc
                a = rand_exp(90, 125);
                b = f2u((float)((int32_t)(rnd() % 33032193u) - 16516096));
                c = rand_exp(90, 140);
                break;
            case 6:  // overflow region
                a = rand_exp(190, 254); b = rand_exp(127, 200); c = rand_exp(200, 254);
                break;
            default:  // large exponent gaps
                a = rand_exp(1, 254); b = rand_exp(1, 254); c = rand_exp(1, 254);
                break;
        }
        emit(a, b, c);
    }
    return 0;
}
