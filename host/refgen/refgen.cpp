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
//   <name>.aq.hex    512-bit activation chunks, chunk 4*j + c = activations 256*j + 64*c .. +63
//   <name>.ad.hex    32-bit activation scales (fp32 bits), one per super-block
//   <name>.exp.hex   per padded row: <dispatched fp32 bits> <generic fp32 bits>
// and jobs.txt: one line per job: <name> <nb> <groups> <rows> <beats>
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

extern "C" {
void quantize_row_q8_K(const float * x, void * y, int64_t k);
void ggml_vec_dot_iq4_xs_q8_K(int n, float * s, size_t bs, const void * vx, size_t bx, const void * vy,
                              size_t by, int nrc);
void ggml_vec_dot_iq4_xs_q8_K_generic(int n, float * s, size_t bs, const void * vx, size_t bx,
                                      const void * vy, size_t by, int nrc);
}

static constexpr int QK = 256;
static constexpr int IQ4XS_BYTES = 136;
static constexpr int Q8K_BYTES = 292;
static constexpr int R = 4;  // rows interleaved per super-block in the weight stream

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

struct Job {
    std::string name;
    int K = 0;
    int rows = 0;                  // real rows; padded to a multiple of R with all-zero blocks
    std::vector<uint8_t> w;        // rows_padded x nb x 136, row major
    std::vector<uint8_t> act;      // nb x 292 (block_q8_K)
};

static void write_hex_bytes(FILE * f, const uint8_t * p, int nbytes) {
    for (int i = nbytes - 1; i >= 0; --i) fprintf(f, "%02x", p[i]);
    fputc('\n', f);
}

static std::mt19937_64 rng;

static float gauss() { static std::normal_distribution<float> nd(0.0f, 1.0f); return nd(rng); }

static uint16_t rand_fp16_finite(int emin, int emax) {  // biased exponent range, random sign/mantissa
    std::uniform_int_distribution<int> de(emin, emax), dm(0, 1023), ds(0, 1);
    return (uint16_t)((ds(rng) << 15) | (de(rng) << 10) | dm(rng));
}

static void raw_block(uint8_t * b, uint16_t d) {
    for (int i = 0; i < IQ4XS_BYTES; ++i) b[i] = (uint8_t)(rng() & 0xff);
    memcpy(b, &d, 2);
}

static void quant_acts(Job & jb, const std::vector<float> & x) {
    jb.act.assign((size_t)(jb.K / QK) * Q8K_BYTES, 0);
    quantize_row_q8_K(x.data(), jb.act.data(), jb.K);
}

static void quant_weights(Job & jb) {
    const int nb = jb.K / QK;
    std::vector<float> src((size_t)jb.rows * jb.K);
    for (auto & v : src) v = gauss() * 0.02f;
    jb.w.assign((size_t)jb.rows * nb * IQ4XS_BYTES, 0);
    const size_t got = ggml_quantize_chunk(GGML_TYPE_IQ4_XS, src.data(), jb.w.data(), 0, jb.rows, jb.K, nullptr);
    if (got != jb.w.size()) { fprintf(stderr, "quantize size mismatch %zu %zu\n", got, jb.w.size()); exit(1); }
}

int main(int argc, char ** argv) {
    if (argc < 2) { fprintf(stderr, "usage: %s outdir [seed]\n", argv[0]); return 2; }
    const std::string out = argv[1];
    rng.seed(argc > 2 ? strtoull(argv[2], nullptr, 0) : 12345);
    ggml_cpu_init();
    if (ggml_quantize_requires_imatrix(GGML_TYPE_IQ4_XS)) { fprintf(stderr, "IQ4_XS needs imatrix?\n"); return 1; }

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
        const int nb = 2;
        jb.w.assign((size_t)jb.rows * nb * IQ4XS_BYTES, 0);
        for (int r = 0; r < jb.rows; ++r)
            for (int j = 0; j < nb; ++j)
                raw_block(&jb.w[((size_t)r * nb + j) * IQ4XS_BYTES], rand_fp16_finite(0, 14));
        jobs.push_back(jb);
    }

    // Random raw blocks: every 6-bit scale and nibble pattern is legal; realistic fp16 d range, both signs.
    {
        Job jb; jb.name = "rand"; jb.K = 1024; jb.rows = 61;
        std::vector<float> x(jb.K);
        for (auto & v : x) v = gauss() * 3.0f;
        quant_acts(jb, x);
        const int nb = 4;
        jb.w.assign((size_t)jb.rows * nb * IQ4XS_BYTES, 0);
        for (int r = 0; r < jb.rows; ++r)
            for (int j = 0; j < nb; ++j)
                raw_block(&jb.w[((size_t)r * nb + j) * IQ4XS_BYTES], rand_fp16_finite(1, 18));
        jobs.push_back(jb);
    }

    FILE * fj = fopen((out + "/jobs.txt").c_str(), "w");
    if (!fj) { perror("jobs.txt"); return 1; }
    long model_mismatch = 0, generic_diff = 0, total_rows = 0;
    double max_rel_generic = 0.0;

    for (auto & jb : jobs) {
        const int nb = jb.K / QK;
        const int groups = (jb.rows + R - 1) / R;
        const int rp = groups * R;
        jb.w.resize((size_t)rp * nb * IQ4XS_BYTES, 0);  // padding rows: all-zero blocks (d = 0)

        // Expected results.
        FILE * fe = fopen((out + "/" + jb.name + ".exp.hex").c_str(), "w");
        for (int r = 0; r < rp; ++r) {
            const uint8_t * row = &jb.w[(size_t)r * nb * IQ4XS_BYTES];
            float s_cpu = 0, s_gen = 0;
            ggml_vec_dot_iq4_xs_q8_K(jb.K, &s_cpu, 0, row, 0, jb.act.data(), 0, 1);
            ggml_vec_dot_iq4_xs_q8_K_generic(jb.K, &s_gen, 0, row, 0, jb.act.data(), 0, 1);
            const float s_mod = model_dot(jb.K, row, jb.act.data());
            if (f2u(s_mod) != f2u(s_cpu)) {
                ++model_mismatch;
                fprintf(stderr, "MODEL MISMATCH %s row %d: cpu %08x model %08x\n", jb.name.c_str(), r, f2u(s_cpu),
                        f2u(s_mod));
            }
            if (f2u(s_gen) != f2u(s_cpu)) {
                ++generic_diff;
                if (s_cpu != 0.0f) max_rel_generic = std::fmax(max_rel_generic, std::fabs((s_gen - s_cpu) / s_cpu));
            }
            ++total_rows;
            fprintf(fe, "%08x %08x\n", f2u(s_cpu), f2u(s_gen));
        }
        fclose(fe);

        // Weight stream: for each row group, for each super-block j, rows 4g..4g+3.
        std::vector<uint8_t> stream;
        for (int g = 0; g < groups; ++g)
            for (int j = 0; j < nb; ++j)
                for (int r = 0; r < R; ++r) {
                    const uint8_t * b = &jb.w[(((size_t)(g * R + r)) * nb + j) * IQ4XS_BYTES];
                    stream.insert(stream.end(), b, b + IQ4XS_BYTES);
                }
        if (stream.size() % 32) { fprintf(stderr, "stream not beat aligned\n"); return 1; }
        FILE * fw = fopen((out + "/" + jb.name + ".w.hex").c_str(), "w");
        for (size_t i = 0; i < stream.size(); i += 32) write_hex_bytes(fw, &stream[i], 32);
        fclose(fw);

        // Activations: qs as 512-bit chunks, scales as fp32 bits. bsums are dropped.
        FILE * fq = fopen((out + "/" + jb.name + ".aq.hex").c_str(), "w");
        FILE * fd = fopen((out + "/" + jb.name + ".ad.hex").c_str(), "w");
        for (int j = 0; j < nb; ++j) {
            const uint8_t * by = &jb.act[(size_t)j * Q8K_BYTES];
            for (int c = 0; c < 4; ++c) write_hex_bytes(fq, by + 4 + 64 * c, 64);
            uint32_t d; memcpy(&d, by, 4);
            fprintf(fd, "%08x\n", d);
        }
        fclose(fq); fclose(fd);

        fprintf(fj, "%s %d %d %d %zu\n", jb.name.c_str(), nb, groups, jb.rows, stream.size() / 32);
        printf("job %-6s K=%5d rows=%3d padded=%3d beats=%zu\n", jb.name.c_str(), jb.K, jb.rows, rp,
               stream.size() / 32);
    }
    fclose(fj);
    printf("rows=%ld model_vs_cpu_mismatch=%ld generic_vs_cpu_differ=%ld max_rel_generic=%.3g\n", total_rows,
           model_mismatch, generic_diff, max_rel_generic);
    return model_mismatch ? 1 : 0;
}
