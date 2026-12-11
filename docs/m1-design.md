# Milestone 1 design: FPGA row slice of CPU matmuls

## Shape of the work

Decode runs llama.cpp with some layers on the GPU and the rest on the CPU. For every large weight matrix in the
CPU layers, the FPGA owns a fixed slice of rows (output features). Per matmul call:

1. The CPU quantizes the activation vector once (as ggml already does for the CPU path).
2. The host sends that vector to the FPGA and starts it.
3. The FPGA computes its rows while the CPU computes the remaining rows.
4. The host collects the FPGA's rows into the output tensor.

This is the same row-split idea as the CPU + GPU split: both sides finish at the same time when the slice sizes
match their bandwidths. With about 62 GB/s on the CPU side and about 9 GB/s usable on the FPGA side, the FPGA share
is about 13% of each matrix's rows, which fits the 2 GB DDR4 for a 13 GB CPU share.

## Weight format in FPGA DDR4

Same blocks as the model file (first IQ4_XS, then others), repacked offline into an interleaved stream, 4 KiB
aligned per matrix. Rows of the slice are taken in groups of R = 4 and padded to a multiple of 4 with all-zero rows
(block scale d = 0; the host discards their results). The stream order is group, then super-block, then row: for
group g and super-block j, the four blocks of rows 4g..4g+3 follow each other, then super-block j+1 of the same four
rows, and so on. One step is 4 x 136 bytes = 17 beats of 32 bytes. This gives each row's float accumulator 16 cycles
between updates, which covers the fp32 FMA latency (`docs/m1-rtl-architecture.md` section 2.3);
`host/refgen/refgen.cpp` emits exactly this order. A plain row-contiguous layout would put blocks on the wrong rows
and activations while still passing the stream-length checks. No re-quantization, so the FPGA result can be compared
bit for bit with the ggml CPU dot product for the same rows (both use int8 activations, integer block dot products
and float block scales; the summation order must match for exact equality).

IQ4_XS per 256 weights: fp16 super-block scale, 8 x 6-bit block scales, 128 bytes of 4-bit indices into a fixed
16-entry int8 table. In fabric: table lookup in LUTs, int8 x int8 multiplies in DSPs, per-32 integer sums scaled
and accumulated in fp32.

## Throughput budget

- DDR4-2666 x 32 bit: about 10.7 GB/s peak. MIG AXI port: 256 bit at the 333 MHz user clock = one 32-byte beat per
  cycle at full rate.
- IQ4_XS at 4.25 bits per weight: 32 bytes is about 60 weights per cycle, about 20 G weights/s.
- Compute: about 60 int8 MACs per cycle. The XCKU5P has 1,824 DSP48E2 slices, so compute is not the limit.

## Host interface (XDMA, PCIe Gen3)

- BAR (AXI-Lite): command registers: matrix id, row range, activation length, start, done, cycle counter.
- H2C DMA: activation vector into an on-chip buffer (BRAM/URAM). A 5,120-element int8 vector plus scales is
  about 6 KB.
- C2H DMA or BAR read: result rows (fp32) back to host.
- Expected overhead per call: tens of microseconds (DMA setup + interrupt or poll). About 200 large matmuls per
  token gives a few milliseconds per token against about 210 ms of decode, so acceptable for milestone 1.

## Steps

1. DDR4 bring-up: XDMA to MIG design at DDR4-2666 (from fpga_sio), full-memory write/read test from Linux, measure
   DMA and MIG bandwidth.
2. Streaming read test: fabric reads DDR4 sequentially at full rate, counts beats; confirms usable bandwidth.
3. IQ4_XS dot-product pipeline in HDL, simulated against ggml reference vectors (Vivado XSIM).
4. Host library: load slices, run a matvec, compare with ggml CPU result.
5. llama.cpp hook: per-matrix row split CPU + FPGA, measure decode tokens/s and check output against baseline.
   Done 2026-12-10: +1.2 to +1.9% decode, output bit-identical (`docs/m1-step5.md`).

## Out of scope for milestone 1

Prefill, trellis formats, MoE, NVMe streaming, multi-board QSFP links.
