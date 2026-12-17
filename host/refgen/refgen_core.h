// SPDX-License-Identifier: GPL-3.0-only
//
// refgen_core: IQ4_XS x Q8_K job generation shared by refgen (simulation vectors) and fwe-test (hardware).
// Weights are quantized with ggml's IQ4_XS quantizer (or are raw edge-case blocks), activations with ggml's
// quantize_row_q8_K, and the expected result of a row is ggml's CPU-dispatched ggml_vec_dot_iq4_xs_q8_K
// (AVX2 on the x86 build box), which the engine matches bit for bit.
#pragma once

#include <cstdint>
#include <random>
#include <string>
#include <vector>

namespace refgen {

constexpr int QK = 256;
constexpr int IQ4XS_BYTES = 136;
constexpr int Q8K_BYTES = 292;
constexpr int R = 4;  // rows interleaved per super-block in the weight stream

struct Job {
    std::string name;
    int K = 0;
    int rows = 0;                  // real rows; w is padded to a multiple of R with all-zero blocks
    int cols = 1;                  // activation columns (milestone 2 K-column mode); results are row-major
    std::vector<uint8_t> w;        // rows x nb x 136, row major
    std::vector<uint8_t> act;      // cols x nb x 292 (block_q8_K), column major (column c first)
    int nb() const { return K / QK; }
    int groups() const { return (rows + R - 1) / R; }
    int rows_padded() const { return groups() * R; }
};

// Activation copy length in 32-byte beats: qs (8 per super-block), then the scales, 8 per beat.
inline int act_beats(int nb) { return 8 * nb + (nb + 7) / 8; }

void init(uint64_t seed);          // seeds the generator and initializes ggml-cpu
std::mt19937_64 & rng();
float gauss();
uint16_t rand_fp16_finite(int emin, int emax);
void raw_block(uint8_t * b, uint16_t d);
void quant_acts(Job & jb, const std::vector<float> & x);
void quant_acts_multi(Job & jb, int cols, float scale = 1.0f);  // cols gaussian activation columns into jb.act
void quant_weights(Job & jb);                 // gaussian weights through ggml's IQ4_XS quantizer
void raw_weights(Job & jb, int emin, int emax);  // random raw blocks, fp16 d exponents in [emin, emax]
void pad_rows(Job & jb);

// The simulation job set (k256 ... rand), rows padded. Consumes the generator in a fixed order, so a seed gives
// the same jobs in refgen and fwe-test.
std::vector<Job> standard_jobs();

uint32_t dot_cpu(const Job & jb, int row, int col = 0);  // fp32 bits of the dispatched ggml kernel
std::vector<uint8_t> weight_stream(const Job & jb);   // group, super-block, row order (docs/m1-design.md)
std::vector<uint8_t> act_blob(const Job & jb, int col = 0);  // DDR4 layout of docs/m1-hw-integration.md 3.1
std::vector<uint8_t> act_region(const Job & jb);      // cols act blobs back to back (docs/m2-kcolumn.md)

}  // namespace refgen
