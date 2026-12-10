// SPDX-License-Identifier: GPL-3.0-only
//
// fwe_hook: FPGA row split for llama.cpp's CPU matmuls (M1 step 5, docs/m1-step5.md).
//
// Compiled into ggml-cpu when llama.cpp is configured with -DGGML_CPU_FWE_HOOK=<this directory>. At run time it is
// off unless FWE_ENABLE=1. For every IQ4_XS ffn_gate/ffn_up/ffn_down weight that the CPU backend computes, the FPGA
// owns the last rows [cpu_rows, ne01) (a multiple of 4). Their IQ4_XS blocks are repacked into the engine's R = 4
// interleaved stream and written to the card's DDR4 once, the first time a CPU graph uses the weight. Each
// single-column (decode) mul_mat on such a weight then runs the FPGA job on the activation ggml has already
// quantized to Q8_K, driven by a helper thread, while all CPU threads compute rows [0, cpu_rows); thread 0 waits for
// the FPGA rows after its own share.
//
// Environment:
//   FWE_ENABLE=1             turn the hook on (otherwise every call below is a no-op / returns NULL)
//   FWE_SHARE=<f>            FPGA share of rows for every matrix type (default 0.11); FWE_SHARE_GATE, FWE_SHARE_UP,
//                            FWE_SHARE_DOWN override per type. A share of 0 keeps the type on the CPU but still
//                            times its calls (no device access at all if every share is 0).
//   FWE_DEV=/dev/xdma0       XDMA device prefix
//   FWE_SPIN_MS=200          how long the helper thread spins for the next call before it sleeps
//   FWE_HELPER_CPU=<n>       pin the helper thread to CPU n
//   FWE_VERIFY=1             recompute every FPGA row with ggml's CPU kernel and compare bits (slow; debugging)
//   FWE_TRACE=<file>         per-call timing CSV, written at exit
//   FWE_QUIET=1              no summary on stderr at exit
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

struct ggml_tensor;
struct ggml_cgraph;
struct fwe_slice;

// Main thread, before the worker threads start: registers (and uploads) eligible weights the first time they appear.
void fwe_hook_graph_begin(struct ggml_cgraph * graph);

// The split of src0 for a single-column mul_mat, or NULL if src0 is not split. Any thread; read-only.
const struct fwe_slice * fwe_hook_find(const struct ggml_tensor * src0);

// Rows the CPU computes: [0, cpu_rows).
int64_t fwe_hook_cpu_rows(const struct fwe_slice * s);

// Thread 0, after the Q8_K activation is complete (block_q8_K[ne00 / 256]): hand the FPGA call to the helper thread,
// which uploads the activation, runs the job and writes rows [cpu_rows, ne01) of dst.
void fwe_hook_start(const struct fwe_slice * s, const void * act_q8k, float * dst);

// Thread 0, after its share of the CPU rows: wait until the FPGA rows are in dst.
void fwe_hook_finish(const struct fwe_slice * s);

// Repack rows of IQ4_XS blocks (row stride row_bytes, nb super-blocks each, n_rows a multiple of 4) into the
// engine's stream order: group of 4 rows, then super-block, then row. Exposed for the unit test.
void fwe_hook_repack(const uint8_t * rows, uint64_t row_bytes, int nb, int n_rows, uint8_t * out);

// Activation in the engine's DDR4 layout (int8 qs of every super-block, then the fp32 scales padded to 32 bytes)
// from block_q8_K[nb]; returns its size in bytes. Exposed for the unit test.
size_t fwe_hook_act_blob(const void * act_q8k, int nb, uint8_t * out);

#ifdef __cplusplus
}
#endif
