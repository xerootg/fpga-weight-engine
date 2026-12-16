// SPDX-License-Identifier: GPL-3.0-only
//
// refgen_core: job generation shared by refgen (simulation vectors) and fwe-test (hardware tests).
// See refgen_core.h.

#include "refgen_core.h"

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#include "ggml.h"
#include "ggml-cpu.h"

extern "C" {
void quantize_row_q8_K(const float * x, void * y, int64_t k);
void ggml_vec_dot_iq4_xs_q8_K(int n, float * s, size_t bs, const void * vx, size_t bx, const void * vy,
                              size_t by, int nrc);
}

namespace refgen {

static std::mt19937_64 g_rng;

std::mt19937_64 & rng() { return g_rng; }

void init(uint64_t seed) {
    g_rng.seed(seed);
    ggml_cpu_init();
}

float gauss() { static std::normal_distribution<float> nd(0.0f, 1.0f); return nd(g_rng); }

uint16_t rand_fp16_finite(int emin, int emax) {  // biased exponent range, random sign/mantissa
    std::uniform_int_distribution<int> de(emin, emax), dm(0, 1023), ds(0, 1);
    return (uint16_t)((ds(g_rng) << 15) | (de(g_rng) << 10) | dm(g_rng));
}

void raw_block(uint8_t * b, uint16_t d) {
    for (int i = 0; i < IQ4XS_BYTES; ++i) b[i] = (uint8_t)(g_rng() & 0xff);
    memcpy(b, &d, 2);
}

void quant_acts(Job & jb, const std::vector<float> & x) {
    jb.act.assign((size_t)(jb.K / QK) * Q8K_BYTES, 0);
    quantize_row_q8_K(x.data(), jb.act.data(), jb.K);
}

void quant_acts_multi(Job & jb, int cols, float scale) {
    jb.cols = cols;
    const int nb = jb.K / QK;
    jb.act.assign((size_t)cols * nb * Q8K_BYTES, 0);
    for (int c = 0; c < cols; ++c) {
        std::vector<float> x(jb.K);
        for (auto & v : x) v = gauss() * scale;
        quantize_row_q8_K(x.data(), jb.act.data() + (size_t)c * nb * Q8K_BYTES, jb.K);
    }
}

void quant_weights(Job & jb) {
    const int nb = jb.K / QK;
    std::vector<float> src((size_t)jb.rows * jb.K);
    for (auto & v : src) v = gauss() * 0.02f;
    jb.w.assign((size_t)jb.rows * nb * IQ4XS_BYTES, 0);
    const size_t got = ggml_quantize_chunk(GGML_TYPE_IQ4_XS, src.data(), jb.w.data(), 0, jb.rows, jb.K, nullptr);
    if (got != jb.w.size()) { fprintf(stderr, "quantize size mismatch %zu %zu\n", got, jb.w.size()); exit(1); }
}

void raw_weights(Job & jb, int emin, int emax) {
    const int nb = jb.K / QK;
    jb.w.assign((size_t)jb.rows * nb * IQ4XS_BYTES, 0);
    for (int r = 0; r < jb.rows; ++r)
        for (int j = 0; j < nb; ++j) raw_block(&jb.w[((size_t)r * nb + j) * IQ4XS_BYTES], rand_fp16_finite(emin, emax));
}

void pad_rows(Job & jb) { jb.w.resize((size_t)jb.rows_padded() * jb.nb() * IQ4XS_BYTES, 0); }

std::vector<Job> standard_jobs() {
    std::vector<Job> jobs;

    // Real-shaped jobs: ggml-quantized gaussian weights, gaussian activations.
    const struct { const char * name; int K, rows; } shapes[] = {
        {"k256", 256, 18}, {"k4096", 4096, 16}, {"k5120", 5120, 17}, {"k16384", 16384, 7},
        {"k17408", 17408, 9},   // ffn_down of the 27B target: 68 super-blocks
        {"k32768", 32768, 4}};  // NB_MAX = 128 super-blocks
    for (auto & s : shapes) {
        Job jb; jb.name = s.name; jb.K = s.K; jb.rows = s.rows;
        quant_weights(jb);
        std::vector<float> x(jb.K);
        for (auto & v : x) v = gauss();
        quant_acts(jb, x);
        jobs.push_back(jb);
    }

    // Edge job: K = 512. Super-block 0 activations all -127 (the lane-sum bound), super-block 1 all zero (d8 = 0).
    {
        Job jb; jb.name = "edge"; jb.K = 512; jb.rows = 14;
        std::vector<float> x(jb.K, 0.0f);
        for (int i = 0; i < 256; ++i) x[i] = 1.0f;
        quant_acts(jb, x);
        const int nb = 2;
        jb.w.assign((size_t)jb.rows * nb * IQ4XS_BYTES, 0);
        for (int r = 0; r < jb.rows; ++r) {
            for (int j = 0; j < nb; ++j) {
                uint8_t * b = &jb.w[((size_t)r * nb + j) * IQ4XS_BYTES];
                switch (r) {
                    case 0: memset(b, 0, IQ4XS_BYTES); b[0] = 0x00; b[1] = 0x3c; break;           // d=1, ls-32=-32, kv=-127
                    case 1: memset(b, 0, IQ4XS_BYTES); b[1] = 0x3c; memset(b + 2, 0xff, 6); break;  // ls-32=+31
                    case 2: memset(b, 0, IQ4XS_BYTES); break;                                      // d = +0
                    case 3: memset(b, 0, IQ4XS_BYTES); b[1] = 0x80; break;                         // d = -0
                    case 4: memset(b, 0, IQ4XS_BYTES); b[1] = 0xbc; memset(b + 8, 0xff, 128); break; // d=-1, kv=113
                    case 5: raw_block(b, 0x0001); break;                                           // smallest fp16 subnormal
                    case 6: raw_block(b, 0x7bff); break;                                           // largest finite fp16
                    case 7: raw_block(b, 0xfbff); break;
                    default: raw_block(b, rand_fp16_finite(1, 30)); break;
                }
            }
        }
        jobs.push_back(jb);
    }

    // Tiny job: activations near the bottom of the normal fp32 range so D and partial sums go subnormal.
    {
        Job jb; jb.name = "tiny"; jb.K = 512; jb.rows = 12;
        std::vector<float> x(jb.K);
        for (auto & v : x) v = gauss() * 1e-36f;
        quant_acts(jb, x);
        raw_weights(jb, 0, 14);
        jobs.push_back(jb);
    }

    // Random raw blocks: every 6-bit scale and nibble pattern is legal; realistic fp16 d range, both signs.
    {
        Job jb; jb.name = "rand"; jb.K = 1024; jb.rows = 61;
        std::vector<float> x(jb.K);
        for (auto & v : x) v = gauss() * 3.0f;
        quant_acts(jb, x);
        raw_weights(jb, 1, 18);
        jobs.push_back(jb);
    }

    // K-column jobs (milestone 2, docs/m2-kcolumn.md): the same weight stream dotted into cols activation
    // columns. Appended after the single-column jobs so the generator sequence of the existing vectors does
    // not change (a seed keeps producing identical files for them).
    const struct { const char * name; int K, rows, cols; } kshapes[] = {
        {"k256x4", 256, 10, 4},    // small, exercises the row packer at the group boundary
        {"k4096x2", 4096, 12, 2},
        {"k5120x4", 5120, 13, 4},  // the 27B ffn_up shape with the maximum column count; 4 groups, so
                               // tb_fwe_axi repeats it to a 4 KiB result region at 2 GiB
        {"k1024x3", 1024, 9, 3},   // odd groups and odd K: a row group of 12 floats straddles a result
                                   // beat and the odd-K +16 result rounding runs
        {"k32768x4", 32768, 9, 4}, // NB_MAX super-blocks: the largest K-column activation region
    };
    for (auto & s : kshapes) {
        Job jb; jb.name = s.name; jb.K = s.K; jb.rows = s.rows;
        quant_weights(jb);
        quant_acts_multi(jb, s.cols);
        jobs.push_back(jb);
    }

    // Row-reduce overflow jobs (docs/m2-kcolumn.md): every lane partial stays finite but the level-1
    // lane-pair adds in row_reduce overflow to -Inf, which must raise ERR_SPECIAL through rr_special
    // (the scale multiply and every FMA output stay finite). All 6-bit scales are 0 (ls - 32 = -32), all
    // nibbles 0 (kv = -127), all q8 = -127, so every lane sum is -16,516,096; the weight d = 65504 with
    // d8 = 2.3e26 puts each lane FMA result near -2.49e38 (finite) and two of them sum past fp32 max.
    // The benign blob is the same block with d8 = 1. Handcrafted: consumes no generator state.
    {
        const float d8_ovf = 2.3e26f;
        for (int cols = 1; cols <= 2; ++cols) {
            Job jb;
            jb.name = (cols == 1) ? "ovfk1" : "ovfk2";
            jb.K = 256;
            jb.rows = 4;
            jb.cols = cols;
            jb.w.assign((size_t)jb.rows_padded() * jb.nb() * IQ4XS_BYTES, 0);
            for (int r = 0; r < jb.rows_padded(); ++r) {
                uint8_t * b = &jb.w[(size_t)r * jb.nb() * IQ4XS_BYTES];
                const uint16_t d = 0x7bff;  // 65504, the largest finite fp16
                memcpy(b, &d, 2);           // scale and nibble bytes stay zero
            }
            jb.act.assign((size_t)cols * jb.nb() * Q8K_BYTES, 0);
            for (int c = 0; c < cols; ++c) {
                uint8_t * blob = &jb.act[(size_t)c * jb.nb() * Q8K_BYTES];
                const float d8 = (cols == 1 || c == 1) ? d8_ovf : 1.0f;
                memcpy(blob, &d8, 4);
                memset(blob + 4, 0x81, 256);  // q8 = -127
            }
            jobs.push_back(jb);
        }
    }

    for (auto & jb : jobs) pad_rows(jb);  // padding rows: all-zero blocks (d = 0)
    return jobs;
}

uint32_t dot_cpu(const Job & jb, int row, int col) {
    float s = 0;
    const int nb = jb.nb();
    const uint8_t * act_c = jb.act.data() + (size_t)col * nb * Q8K_BYTES;
    ggml_vec_dot_iq4_xs_q8_K(jb.K, &s, 0, &jb.w[(size_t)row * nb * IQ4XS_BYTES], 0, act_c, 0, 1);
    uint32_t u;
    memcpy(&u, &s, 4);
    return u;
}

std::vector<uint8_t> weight_stream(const Job & jb) {
    const int nb = jb.nb();
    std::vector<uint8_t> stream;
    stream.reserve((size_t)jb.rows_padded() * nb * IQ4XS_BYTES);
    for (int g = 0; g < jb.groups(); ++g)
        for (int j = 0; j < nb; ++j)
            for (int r = 0; r < R; ++r) {
                const uint8_t * b = &jb.w[(((size_t)(g * R + r)) * nb + j) * IQ4XS_BYTES];
                stream.insert(stream.end(), b, b + IQ4XS_BYTES);
            }
    return stream;
}

std::vector<uint8_t> act_blob(const Job & jb, int col) {
    const int nb = jb.nb();
    std::vector<uint8_t> blob((size_t)act_beats(nb) * 32, 0);
    const uint8_t * act_c = jb.act.data() + (size_t)col * nb * Q8K_BYTES;
    for (int j = 0; j < nb; ++j) {
        const uint8_t * by = act_c + (size_t)j * Q8K_BYTES;
        memcpy(&blob[(size_t)256 * j], by + 4, 256);
        memcpy(&blob[(size_t)256 * nb + 4 * j], by, 4);
    }
    return blob;
}

std::vector<uint8_t> act_region(const Job & jb) {
    std::vector<uint8_t> region;
    const std::vector<uint8_t> one = act_blob(jb, 0);
    region.reserve(one.size() * (size_t)jb.cols);
    for (int c = 0; c < jb.cols; ++c) {
        std::vector<uint8_t> b = act_blob(jb, c);
        region.insert(region.end(), b.begin(), b.end());
    }
    return region;
}

}  // namespace refgen
