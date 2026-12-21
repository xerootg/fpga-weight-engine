// SPDX-License-Identifier: GPL-3.0-only
//
// DPI-C references for tb_fp32_fast: glibc float add/mul/fma are correctly rounded (single
// RN-even rounding each), the same trust chain as host/refgen/fmagen for the M1-verified fp32_fma.
#include <cstdint>
#include <cmath>

static inline std::uint32_t f32_bits(float v) {
    std::uint32_t r;
    __builtin_memcpy(&r, &v, sizeof(float));
    return r;
}
static inline float u2f(std::uint32_t b) {
    float f;
    __builtin_memcpy(&f, &b, sizeof(float));
    return f;
}

extern "C" std::uint32_t fmaf_bits(std::uint32_t a, std::uint32_t b, std::uint32_t c) {
    return f32_bits(::fmaf(u2f(a), u2f(b), u2f(c)));
}
extern "C" std::uint32_t fadd_bits(std::uint32_t a, std::uint32_t b) {
    return f32_bits(u2f(a) + u2f(b));
}
extern "C" std::uint32_t fmul_bits(std::uint32_t a, std::uint32_t b) {
    return f32_bits(u2f(a) * u2f(b));
}
