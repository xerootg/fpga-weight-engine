# References

Vendor documents this knowledge base relies on. They are **not** copied into this repository. AMD/Xilinx and
Micron documents are freely downloadable, but redistribution is restricted, so the notes here hold our own
findings, short paraphrases and pointers (document, version, table or section) only. Fetch the documents from the
links below. The versions are the ones read when the notes were written; check for newer revisions before relying on
a number.

| Key | Document | Version read | Where |
|---|---|---|---|
| UG579 | UltraScale Architecture DSP Slice User Guide | v1.11, 2021-08-30 | https://docs.amd.com/v/u/en-US/ug579-ultrascale-dsp |
| UG573 | UltraScale Architecture Memory Resources User Guide | HTML edition current on 2026-12-10 | https://docs.amd.com/r/en-US/ug573-ultrascale-memory-resources |
| DS890 | UltraScale Architecture and Product Data Sheet: Overview | v4.10, 2026-05-21 | https://docs.amd.com/v/u/en-US/ds890-ultrascale-overview |
| DS922 | Kintex UltraScale+ FPGAs Data Sheet: DC and AC Switching Characteristics | HTML edition current on 2026-12-10 | https://docs.amd.com/r/en-US/ds922-kintex-ultrascale-plus |
| PG203 | UltraScale+ Devices Integrated 100G Ethernet Subsystem Product Guide (CMAC) | HTML edition current on 2026-12-10 (the v2.3 PDF predates the KU5P and does not list it) | https://docs.amd.com/r/en-US/pg203-cmac-usplus |
| PG150 | UltraScale Architecture-Based FPGAs Memory IP Product Guide (DDR4 MIG) | not re-read; facts here come from the generated MIG RTL of our own build | https://docs.amd.com/r/en-US/pg150-ultrascale-memory-ip |
| PG247 | SmartConnect Product Guide | not re-read; facts here come from the generated SmartConnect RTL of our own build | https://docs.amd.com/r/en-US/pg247-smartconnect |
| UG578 | UltraScale Architecture GTY Transceivers User Guide | not read yet (needed for a CMAC link) | https://docs.amd.com/r/en-US/ug578-ultrascale-gty-transceivers |
| MT40A512M16 | Micron 8Gb DDR4 SDRAM x16 data sheet (part MT40A512M16TB-062E on the board) | not read; timing values here come from the MIG configuration | https://www.micron.com/products/memory/dram-components/ddr4-sdram |
| GIST | Chester-Gillon, notes on the XCKU5P single-QSFP board (board features, DDR4 part, QSFP quad, FMC pin C39 hazard, flash id, DNA lookup), from the seller's schematic | read 2026-12-09 | https://gist.github.com/Chester-Gillon/b1f959e725e46800c3e7bbdc5bd6cbfa |
| LISTING | The seller's eBay listing text for the board (feature list only) | read 2026-12-06 | the seller's listing; a copy is in the private box notes |
| INTEL-PCH600 | Intel 600 Series Chipset Family PCH datasheet, peer-to-peer support table | read 2026-12-26 | Intel document 648364 |
| INTEL-CORE12-VOL2 | 12th Gen Intel Core Processors datasheet Vol 2, §2.15 peer-to-peer | read 2026-12-26 | Intel document 655259-003 |

Sources inside our own builds (these are the ground truth for this board and bitstream):

- `~/fpga-build/fwe/build.log` on seattle-4: `BUILDNOTE` lines from `hw/shell/build_fwe.tcl` (address map, AXI interface
  parameters, MIG clock settings).
- The generated block design and IP under `~/fpga-build/fwe/XCKU5P_SINGLE_QSFP_dma_ddr4/` (MIG `.xci`, MIG RTL
  `rtl/ip_top/*_ddr4.sv`, `rtl/ui/ddr4_v2_2_ui_cmd.sv`, `rtl/controller/ddr4_v2_2_mc_ctl.sv`; SmartConnect sub-IP
  RTL under `ip/*_axi_smc_0/bd_0/ip/`).
- `util.rpt`, `util_hier.rpt`, `timing.rpt` and the `fwe_0` synthesis log
  (`*.runs/XCKU5P_SINGLE_QSFP_dma_ddr4_fwe_0_0_synth_1/runme.log`).
- Board constraints from [Chester-Gillon/fpga_sio](https://github.com/Chester-Gillon/fpga_sio)
  (`XCKU5P_SINGLE_QSFP/constraints/*.xdc`).

Papers (arXiv; cited as `[datasheet: arXiv:<id> §…]`; read 2026-12-10, version v1 unless noted):

| Key | Paper | Used for |
|---|---|---|
| arXiv:2502.10659 | Li et al., "Pushing up to the Limit of Memory Bandwidth and Capacity Utilization for Efficient LLM Decoding on Embedded FPGA", DATE 2025 | DDR4 data arrangement, 85% bandwidth on a KV260 ([mig-ddr4.md](mig-ddr4.md)) |
| arXiv:2611.22019 | Balın, "Computed Permutation Trellis Coding: Near-Optimal Quantization from Two Multiplications and a 64-Byte Table" | CPTC decoder, quality, Qwen3.8-27B run ([formats.md](formats.md)) |
| arXiv:2406.11235 | Tseng et al., "QTIP: Quantization with Trellises and Incoherence Processing" (v4) | bitshift trellis, 1MAD/3INST/HYB ([formats.md](formats.md)) |
| arXiv:2610.00432 | Que et al., "XOR-Trellis: Ultra-Low-Complexity Dequantization and Curvature-Aware Hadamard-Free LLM Quantization" | XOR-Trellis decoder ([formats.md](formats.md)) |

Other code read for format notes:

- ik_llama.cpp ([ikawrakow/ik_llama.cpp](https://github.com/ikawrakow/ik_llama.cpp), `main` on 2026-12-10):
  `ggml/src/ggml-common.h` (`block_iq*_kt`), `ggml/src/ggml-cuda/convert.cu` (`trellis_next_int`,
  `dequantize_block_iq*_kt`), `ggml/src/iqk/iqk_quantize.cpp` (`QuantizerIQKT`); pull requests
  [#113](https://github.com/ikawrakow/ik_llama.cpp/pull/113), [#441](https://github.com/ikawrakow/ik_llama.cpp/pull/441)
  and [#505](https://github.com/ikawrakow/ik_llama.cpp/pull/505) for layouts, CPU support and stated quality.
