# fpga-weight-engine

Make cheap hardware run large language models faster by putting an accessible FPGA next to the weights.

## Why

Token generation (decode) on a desktop is almost all weight movement. In one profile of a 27B hybrid model
(llama.cpp, CPU + 6 GB GPU, DDR5-4800 dual channel), weight matrix multiplies took 92% of decode time. Every
token reads every weight byte once, so the speed is set by how fast the bytes reach the arithmetic, not by the
arithmetic. The serial parts (linear-attention recurrence, norms, sampling) were under 8%.

A GPU or CPU fixes nothing here: each one has to pull the weights over its own memory bus. An FPGA can instead
keep a share of the weights in memory wired to the FPGA, run the whole matrix-vector product in a fabric pipeline
next to that memory, and send only the small activation and result vectors over the host bus. The host's memory
bus no longer carries those bytes, so the FPGA's memory bandwidth adds to the host's instead of competing with it.

Stages that are serial on a GPU but natural in fabric fit inside that pipeline: trellis-quant decoding
(IQ*_KT / QTIP style), entropy decoding, and small recurrent state kept in on-chip RAM.

## What it is not

- Not a way past PCIe. Anything that must reach the GPU still crosses the GPU's own link.
- Not lossless compression magic. Quantized weights are close to random; lossless coding of Q4_K tensors gains at
  most about 1.08x. Density gains come from better quant formats, decoded in fabric.

## Milestone 1

One FFN weight slice lives in the FPGA's DDR4. The host sends an activation vector over PCIe, the FPGA streams the
slice through a dequantize + dot-product pipeline and returns the result vector. Success is measured as decode
tokens per second against the CPU + GPU baseline, with output checked against the CPU reference.

Rough expectation (estimate, to be measured): with a 32-bit DDR4-2666 bus (about 10.7 GB/s peak), the FPGA can take
about 1.6 to 1.8 GB of weights per token in parallel with the CPU, about 13 to 15% faster decode.

Measured (step 5, 2026-12-10): **+1.2 to +1.9% decode** (two interleaved measurements) with bit-identical output. The FPGA takes 8.5 to 9.5% of the rows
of every IQ4_XS FFN matmul, about 0.5 GB per token. It can only work while the CPU is in such a matmul, and its 7.66
GB/s is about a tenth of the CPU's. See `docs/m1-step5.md` (section 6) for the gap and what would close it.

## Where to start

`docs/KNOWLEDGE-INDEX.md` maps every document, RTL file, script and measurement for this board and lists what is
still unknown. Read it before writing code for the card.

## Hardware

First target: a low-cost XCKU5P-FFVB676 PCIe board (Gen3 x8 edge, 1x QSFP28, FMC HPC, 2 GB DDR4 as two x16 chips,
128 Mbit QSPI flash). It is sold under several names; notes on the same board:
https://gist.github.com/Chester-Gillon/b1f959e725e46800c3e7bbdc5bd6cbfa

**Warning:** the board's schematic connects 12 V to FMC pin C39, which the FMC standard defines as 3.3 V. Do not
plug an FMC module or FMC-to-M.2 adapter into it unless that connection is cut.

Toolchain: AMD Vivado 2026.1 with the free BASIC licence tier (covers the XCKU5P).

## Layout

- `hw/` FPGA designs (Vivado Tcl, HDL).
- `host/` Linux host side: driver glue, llama.cpp integration, benchmarks.
- `docs/` design notes and measurements.
- `third_party/fpga_sio/` board pin constraints from Chester-Gillon/fpga_sio (MIT licence, see its LICENSE).

## Licence

GPL-3.0-only, see `LICENSE`. Files under `third_party/` keep their own licences.
