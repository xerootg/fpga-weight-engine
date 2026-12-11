// SPDX-License-Identifier: GPL-3.0-only
//
// fwe_hook: FPGA row split for llama.cpp's CPU matmuls (M1 step 5, docs/m1-step5.md).
//
// Compiled into ggml-cpu when llama.cpp is configured with -DGGML_CPU_FWE_HOOK=<this directory>. At run time it is
// off unless FWE_ENABLE=1. For every IQ4_XS ffn_gate/ffn_up/ffn_down weight that the CPU backend computes, the FPGA
// owns the last rows [cpu_rows, ne01) (a multiple of 4). Their IQ4_XS blocks are repacked into the engine's R = 4
// interleaved stream and written to the card's DDR4 once, the first time a CPU graph uses the weight. Each
// single-column (decode) mul_mat on such a weight then runs the FPGA job on the activation ggml has already
// quantized to Q8_K, while the CPU threads compute rows [0, cpu_rows). ggml's thread 0 drives the card: it starts
// the job, collects the rows between its own chunks once the job is done, or after its chunks if it is not.
//
// Concurrency: one CPU graph at a time. fwe_hook_graph_begin takes a mutex that fwe_hook_graph_end releases, so
// concurrent ggml_graph_compute calls (several contexts on their own threads) serialize on the single device and the
// single job state; registration, the per-slice checks and the job in flight all happen under that mutex.
//
// Weight identity: a slice is matched by data address and full layout (type, ne, nb). Each graph_begin also checks a
// fingerprint of the FPGA rows of every slice the graph uses (FNV-1a over three sampled 4 KiB windows) against the host,
// so a weight rewritten in place (ggml_backend_tensor_set, a reload into the same allocation) is repacked and
// uploaded again before it is used. A slice whose name reappears at a new address drops every slice and reloads.
//
// Environment:
//   FWE_ENABLE=1             turn the hook on (otherwise every call below is a no-op / returns NULL)
//   FWE_SHARE=<f>            FPGA share of rows for every matrix type (default 0.08); FWE_SHARE_GATE, FWE_SHARE_UP,
//                            FWE_SHARE_DOWN override per type. A share of 0 keeps the type on the CPU but still
//                            times its calls (no device access at all if every share is 0).
//   FWE_DEV=/dev/xdma0       XDMA device prefix (load the driver with poll_mode=1)
//   FWE_ENGINE_GBPS=7.6      engine rate used to decide when to start checking for DONE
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

// Main thread, before the worker threads start: takes the hook mutex, registers (and uploads) eligible weights the
// first time they appear and re-uploads any slice the graph uses whose host bytes changed.
void fwe_hook_graph_begin(struct ggml_cgraph * graph);

// Main thread, after every thread has finished the graph: releases the hook mutex.
void fwe_hook_graph_end(struct ggml_cgraph * graph);

// The split of src0 for a single-column mul_mat, or NULL if src0 is not split or its layout (type, ne, nb) differs
// from the registered weight (a view of a registered weight stays on the CPU). Any thread; read-only.
const struct fwe_slice * fwe_hook_find(const struct ggml_tensor * src0);

// Rows the CPU computes: [0, cpu_rows).
int64_t fwe_hook_cpu_rows(const struct fwe_slice * s);

// Thread 0, after the Q8_K activation is complete (block_q8_K[ne00 / 256]): upload the activation if needed and start
// the FPGA job, which produces rows [cpu_rows, ne01) of dst.
void fwe_hook_start(const struct fwe_slice * s, const void * act_q8k, float * dst);

// Thread 0, after each of its chunks: if the job should be done by now, check, and collect the rows if it is.
void fwe_hook_poll(const struct fwe_slice * s);

// Thread 0, after its chunks: wait for the job if needed and make sure the FPGA rows are in dst.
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
