// SPDX-License-Identifier: GPL-3.0-only
//
// refgen: reference vectors for the IQ4_XS x Q8_K dot-product pipeline (milestone 1, step 3).
//
// Weights are quantized with ggml's own IQ4_XS quantizer (or are raw edge-case blocks), activations with
// ggml's quantize_row_q8_K, and expected results come from ggml itself:
//   - ggml_vec_dot_iq4_xs_q8_K          the CPU-dispatched kernel (AVX2 on the x86 build box): the target
//   - ggml_vec_dot_iq4_xs_q8_K_generic  the portable C kernel: informative only (different float order)
// A portable C model of docs/iq4xs-q8k-reference.md section 7 is also checked against the dispatched kernel,
// so the written spec is itself tested.
//
// Output files (all hex, one value per line, most significant digit first), per job <name>:
//   <name>.w.hex     256-bit weight beats, R = 4 rows interleaved per super-block (byte 0 = bits 7:0)
//   <name>.aq.hex    512-bit activation chunks, chunk 4*j + c = activations 256*j + 64*c .. +63; for a
//                    K-column job the columns' blobs follow one another (docs/m2-kcolumn.md)
//   <name>.ad.hex    32-bit activation scales (fp32 bits), one per super-block, per column in order
//   <name>.exp.hex   per padded row and column: <dispatched fp32 bits> <generic fp32 bits>
// and jobs.txt: one line per job: <name> <nb> <groups> <rows> <beats> <cols>
//
// Usage: refgen <outdir> [seed]

#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <random>
#include <string>
#include <vector>

#include "ggml.h"
#include "ggml-cpu.h"
#include "refgen_core.h"

extern "C" {
void ggml_vec_dot_iq4_xs_q8_K(int n, float * s, size_t bs, const void * vx, size_t bx, const void * vy,
                              size_t by, int nrc);
void ggml_vec_dot_iq4_xs_q8_K_generic(int n, float * s, size_t bs, const void * vx, size_t bx,
                                      const void * vy, size_t by, int nrc);
}

using refgen::QK;
using refgen::IQ4XS_BYTES;
using refgen::Q8K_BYTES;
using refgen::R;
using refgen::Job;

static const int8_t kvalues[16] = {-127, -104, -83, -65, -49, -35, -22, -10, 1, 13, 25, 38, 53, 69, 89, 113};

static uint32_t f2u(float f) { uint32_t u; memcpy(&u, &f, 4); return u; }
static float u2f(uint32_t u) { float f; memcpy(&f, &u, 4); return f; }

static float fp16_to_fp32(uint16_t h) {
    const uint32_t s = (uint32_t)(h >> 15) << 31;
    const int e = (h >> 10) & 0x1f;
    uint32_t m = h & 0x3ff;
    if (e == 0x1f) return u2f(s | 0x7f800000u | (m << 13));
    if (e == 0) {
        if (m == 0) return u2f(s);
        return (h & 0x8000 ? -1.0f : 1.0f) * std::ldexp((float)m, -24);  // exact
    }
    return u2f(s | ((uint32_t)(e - 15 + 127) << 23) | (m << 13));
}

// Portable model of docs/iq4xs-q8k-reference.md section 7 (the AVX2 order).
static float model_dot(int n, const uint8_t * x, const uint8_t * y) {
    float acc[8] = {0, 0, 0, 0, 0, 0, 0, 0};
    for (int j = 0; j < n / QK; ++j) {
        const uint8_t * bx = x + (size_t)j * IQ4XS_BYTES;
        const uint8_t * by = y + (size_t)j * Q8K_BYTES;
        uint16_t dh, sh; memcpy(&dh, bx, 2); memcpy(&sh, bx + 2, 2);
        float d8; memcpy(&d8, by, 4);
        const int8_t * q8 = (const int8_t *)(by + 4);
        int32_t L[8] = {0};
        for (int ib = 0; ib < 8; ++ib) {
            const int ls = ((bx[4 + ib / 2] >> 4 * (ib % 2)) & 0xf) | (((sh >> 2 * ib) & 3) << 4);
            for (int r = 0; r < 32; ++r) {
                const int w = 32 * ib + r;
                const uint8_t q = bx[8 + 16 * ib + (r % 16)];
                const int nib = r < 16 ? (q & 0xf) : (q >> 4);
                L[r / 4] += (ls - 32) * kvalues[nib] * q8[w];
            }
        }
        const float D = fp16_to_fp32(dh) * d8;
        for (int m = 0; m < 8; ++m) acc[m] = std::fma(D, (float)L[m], acc[m]);
    }
    return ((acc[0] + acc[4]) + (acc[2] + acc[6])) + ((acc[1] + acc[5]) + (acc[3] + acc[7]));
}

static void write_hex_bytes(FILE * f, const uint8_t * p, int nbytes) {
    for (int i = nbytes - 1; i >= 0; --i) fprintf(f, "%02x", p[i]);
    fputc('\n', f);
}

int main(int argc, char ** argv) {
    if (argc < 2) { fprintf(stderr, "usage: %s outdir [seed]\n", argv[0]); return 2; }
    const std::string out = argv[1];
    refgen::init(argc > 2 ? strtoull(argv[2], nullptr, 0) : 12345);
    if (ggml_quantize_requires_imatrix(GGML_TYPE_IQ4_XS)) { fprintf(stderr, "IQ4_XS needs imatrix?\n"); return 1; }

    std::vector<Job> jobs = refgen::standard_jobs();

    FILE * fj = fopen((out + "/jobs.txt").c_str(), "w");
    if (!fj) { perror("jobs.txt"); return 1; }
    long model_mismatch = 0, generic_diff = 0, total_rows = 0;
    double max_rel_generic = 0.0;

    for (auto & jb : jobs) {
        const int nb = jb.K / QK;
        const int groups = (jb.rows + R - 1) / R;
        const int rp = groups * R;
        const int cols = jb.cols;

        // Expected results: one line per (padded row, column) in row-major order.
        FILE * fe = fopen((out + "/" + jb.name + ".exp.hex").c_str(), "w");
        for (int r = 0; r < rp; ++r) {
            const uint8_t * row = &jb.w[(size_t)r * nb * IQ4XS_BYTES];
            for (int c = 0; c < cols; ++c) {
                const uint8_t * act_c = jb.act.data() + (size_t)c * nb * Q8K_BYTES;
                float s_cpu = 0, s_gen = 0;
                ggml_vec_dot_iq4_xs_q8_K(jb.K, &s_cpu, 0, row, 0, act_c, 0, 1);
                ggml_vec_dot_iq4_xs_q8_K_generic(jb.K, &s_gen, 0, row, 0, act_c, 0, 1);
                const float s_mod = model_dot(jb.K, row, act_c);
                if (f2u(s_mod) != f2u(s_cpu)) {
                    ++model_mismatch;
                    fprintf(stderr, "MODEL MISMATCH %s row %d col %d: cpu %08x model %08x\n", jb.name.c_str(), r,
                            c, f2u(s_cpu), f2u(s_mod));
                }
                if (f2u(s_gen) != f2u(s_cpu)) {
                    ++generic_diff;
                    if (s_cpu != 0.0f) {
                        max_rel_generic = std::fmax(max_rel_generic, std::fabs((s_gen - s_cpu) / s_cpu));
                    }
                }
                ++total_rows;
                fprintf(fe, "%08x %08x\n", f2u(s_cpu), f2u(s_gen));
            }
        }
        fclose(fe);

        // Weight stream: for each row group, for each super-block j, rows 4g..4g+3.
        const std::vector<uint8_t> stream = refgen::weight_stream(jb);
        if (stream.size() % 32) { fprintf(stderr, "stream not beat aligned\n"); return 1; }
        FILE * fw = fopen((out + "/" + jb.name + ".w.hex").c_str(), "w");
        for (size_t i = 0; i < stream.size(); i += 32) write_hex_bytes(fw, &stream[i], 32);
        fclose(fw);

        // Activations: qs as 512-bit chunks, scales as fp32 bits, one blob per column. bsums are dropped.
        FILE * fq = fopen((out + "/" + jb.name + ".aq.hex").c_str(), "w");
        FILE * fd = fopen((out + "/" + jb.name + ".ad.hex").c_str(), "w");
        for (int c = 0; c < cols; ++c) {
            const uint8_t * act_c = jb.act.data() + (size_t)c * nb * Q8K_BYTES;
            for (int j = 0; j < nb; ++j) {
                const uint8_t * by = act_c + (size_t)j * Q8K_BYTES;
                for (int q = 0; q < 4; ++q) write_hex_bytes(fq, by + 4 + 64 * q, 64);
                uint32_t d; memcpy(&d, by, 4);
                fprintf(fd, "%08x\n", d);
            }
        }
        fclose(fq); fclose(fd);

        fprintf(fj, "%s %d %d %d %zu %d\n", jb.name.c_str(), nb, groups, jb.rows, stream.size() / 32, cols);
        printf("job %-7s K=%5d cols=%d rows=%3d padded=%3d beats=%zu\n", jb.name.c_str(), jb.K, cols, jb.rows, rp,
               stream.size() / 32);
    }
    fclose(fj);
    printf("rows=%ld model_vs_cpu_mismatch=%ld generic_vs_cpu_differ=%ld max_rel_generic=%.3g\n", total_rows,
           model_mismatch, generic_diff, max_rel_generic);
    return model_mismatch ? 1 : 0;
}
