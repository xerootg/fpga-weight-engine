# References

Vendor documents this knowledge base relies on. They are **not** copied into this repository. AMD/Xilinx and
Micron documents are freely downloadable, but redistribution is restricted, so the notes here hold our own
findings, short paraphrases and pointers (document, version, table or section) only. Fetch the documents from the
links below. The versions are the ones read when the notes were written; check for newer revisions before relying on
a number.

Local copies (outside git): the build box keeps the PDFs and their `pdftotext -layout` output under a `vendor-docs/`
directory in the build user's home; a laptop cache holds the same set. The fetch method (docs.amd.com Fluid Topics
API: search for the map id, list attachments, download) is in a private agent skill; the `/v/u/` and
`/maps/<id>/pdf` URL forms return no PDF. Fact check of 2026-12-30: every `[datasheet: ...]` number in ku5p-die.md and
mig-ddr4.md was compared against the editions below; the outcome per claim is in those files.

| Key | Document | Version read | Where |
|---|---|---|---|
| DS890 | UltraScale Architecture and Product Data Sheet: Overview | v4.10, 2026-05-21 (PDF; earlier notes read it only as HTML). Re-read 2026-12-30: Table 9 p.10 | https://docs.amd.com/v/u/en-US/ds890-ultrascale-overview |
| DS922 | Kintex UltraScale+ FPGAs Data Sheet: DC and AC Switching Characteristics | v1.18, 2024-08-09 (PDF). Re-read 2026-12-30: Tables 27, 33, 34, 36, 37, 64 | https://docs.amd.com/v/u/en-US/ds922-kintex-ultrascale-plus |
| UG571 | UltraScale Architecture SelectIO Resources User Guide | v1.16, 2025-01-14 (PDF, fetched 2026-12-30; not yet cited) | https://docs.amd.com/r/en-US/ug571-ultrascale-selectio |
| UG573 | UltraScale Architecture Memory Resources User Guide | v1.14, 2025-11-18 (PDF, fetched 2026-12-30). Block RAM and UltraRAM claims in ku5p-die.md checked against this PDF 2026-12-30: all match (p.5-6, p.29, p.89-92) | https://docs.amd.com/r/en-US/ug573-ultrascale-memory-resources |
| UG578 | UltraScale Architecture GTY Transceivers User Guide | v1.4, 2025-12-19 (PDF, fetched 2026-12-30; needed for a CMAC link; cited once in ku5p-die.md for the 28.21 Gb/s threshold, p.24) | https://docs.amd.com/r/en-US/ug578-ultrascale-gty-transceivers |
| UG579 | UltraScale Architecture DSP Slice User Guide | v1.11, 2021-08-30 (PDF, fetched 2026-12-30; DSP48E2 claims in ku5p-die.md checked against this PDF 2026-12-30: all match (p.35-36, p.40-41, p.56)) | https://docs.amd.com/v/u/en-US/ug579-ultrascale-dsp |
| UG570 | UltraScale Architecture Configuration User Guide | v1.20.1, 2025-03-04 (PDF, fetched 2026-12-30; cited in host-recipes.md: Master SPI mode ch.2 p.43, CONFIGRATE p.46 and p.50) | https://docs.amd.com/r/en-US/ug570-ultrascale-configuration |
| UG908 | Vivado Design Suite User Guide: Programming and Debugging | v2026.1, 2026-06-23 (PDF, fetched 2026-12-30; cited in host-recipes.md: `write_cfgmem` p.69-70, `boot_hw_device` p.95, `program_hw_cfgmem` p.99-100, `readback_hw_cfgmem` p.100, `create_hw_cfgmem` p.150, CONFIGRATE values Table 43 p.371, mt25qu128 Table 61 p.460) | https://docs.amd.com/r/en-US/ug908-vivado-programming-debugging |
| PG150 | UltraScale Architecture-Based FPGAs Memory IP Product Guide (DDR4 MIG) | v1.4, 2026-12-09 (PDF). Read 2026-12-30 for the fact check: refresh interval, Reordering p.29, Group Machines p.29-30, Periodic Reads p.232, RD_PRI_REG p.369, and the absence of a per-pattern efficiency table. Configuration facts in mig-ddr4.md still come from the generated MIG RTL of our own build | https://docs.amd.com/r/en-US/pg150-ultrascale-memory-ip |
| PG195 | DMA/Bridge Subsystem for PCI Express (XDMA) Product Guide | v4.2 (PDF, fetched to the laptop cache; read 2026-12-30; cited in board.md and register-map.md: BAR order Table 4 p.17, DMA register space Table 37 p.49, poll mode p.29, descriptor bypass p.47, defaults p.105. Driver behaviour facts still come from the driver source) | https://docs.amd.com/r/en-US/pg195-pcie-dma |
| PG203 | UltraScale+ Devices Integrated 100G Ethernet Subsystem Product Guide (CMAC) | v3.1, 2025-12-17 (PDF, fetched 2026-12-30). The licensing and lane-placement claims in ku5p-die.md and board.md were written from the HTML edition current on 2026-12-10 (the v2.3 PDF predates the KU5P and does not list it); checked against v3.1 on 2026-12-30: all match (licensing p.8-9, transceiver selection rules p.86-87) | https://docs.amd.com/r/en-US/pg203-cmac-usplus |
| PG247 | SmartConnect Product Guide | v1.0, 2026-06-24 (PDF, read 2026-12-30; cited in axi-shell.md: clocking p.41-42, outstanding transactions p.52, Low-Area mode p.27, AR throttling p.26). The `C_*` generic names in axi-shell.md come from the generated SmartConnect RTL, not from PG247 | https://docs.amd.com/r/en-US/pg247-smartconnect |
| PG057 | FIFO Generator Product Guide | v13.2, 2017-10-04 (PDF, fetched 2026-12-30; not yet cited) | https://docs.amd.com/r/en-US/pg057-fifo-generator |
| MT40A512M16 | Micron 8Gb DDR4 SDRAM x16 data sheet (part MT40A512M16TB-062E in the MIG; LY-062E-IT-E read on the gist author's board) | Rev. N, 06/2018, via a distributor mirror (fetched 2026-12-30). The official 2023-11-16 edition is login-gated on micron.com. The mirror covers the LY package; the TB package is not in it. Read 2026-12-30: CL/CWL/tRCD/tRP confirmed (Table 159 p.358-359), tRFC/tREFI (Table 51 p.149), tRRD/tFAW (Table 162 p.364); the "TB" package code in the MIG part string is not in this sheet (x16 codes HA, JY, LY) | https://www.micron.com/products/memory/dram-components/ddr4-sdram |
| GIST | Chester-Gillon, notes on the XCKU5P single-QSFP board (board features, DDR4 part, QSFP quad, FMC pin C39 hazard, flash id, DNA lookup), from the seller's schematic | read 2026-12-09 | https://gist.github.com/Chester-Gillon/b1f959e725e46800c3e7bbdc5bd6cbfa |
| LISTING | The seller's listing text for the board (feature list only) | read 2026-12-06 | the seller's listing; a copy is in the private box notes |
| INTEL-PCH600 | Intel 600 Series Chipset Family PCH datasheet, peer-to-peer support table | read 2026-12-26 | Intel document 648364 |
| INTEL-CORE12-VOL2 | 12th Gen Intel Core Processors datasheet Vol 2, §2.15 peer-to-peer | read 2026-12-26 | Intel document 655259-003 |

Vivado-generated data used as a timing source: `[datasheet: Vivado 2026.1 DDR4 IP timingparams.csv, 8Gb x16]` is the
memory-part table the MIG wizard ships with (under the Vivado install, `data/ip/xilinx/ddr4_v2_2/...`); it is AMD's
transcription of JEDEC/Micron values, not the Micron sheet itself.

Sources inside our own builds (these are the ground truth for this board and bitstream):

- `<build-home>/fpga-build/<build>/build.log` on seattle-4: `BUILDNOTE` lines from `hw/shell/build_fwe.tcl` (address map, AXI
  interface parameters, MIG clock settings). Note (2026-12-30): `<build-home>/fpga-build/fwe/build.log` now holds the
  2026-12-16 M2 build (WNS +0.018 ns), not the M1 log that older notes cite; the M1 sub-builds are under
  `<build-home>/fpga-build/fwe/<commit>/` and `<build-home>/fpga-build/fwe/burst64-3e068db/`.
- The generated block design and IP under `<build-home>/fpga-build/<build>/XCKU5P_SINGLE_QSFP_dma_ddr4/` (MIG `.xci`, MIG RTL
  `rtl/ip_top/*_ddr4.sv`, `rtl/ui/ddr4_v2_2_ui_cmd.sv`, `rtl/controller/ddr4_v2_2_mc_ctl.sv`; SmartConnect sub-IP
  RTL under `ip/*_axi_smc_0/bd_0/ip/`).
- `util.rpt`, `util_hier.rpt`, `timing.rpt` and the `fwe_0` synthesis log
  (`*.runs/XCKU5P_SINGLE_QSFP_dma_ddr4_fwe_0_0_synth_1/runme.log`).
- The bitstream archive `<build-home>/fpga-build/archive/<tag>/` on seattle-4 (sha256 and reports listed in
  [measurements.md](measurements.md)).
- Board constraints from [Chester-Gillon/fpga_sio](https://github.com/Chester-Gillon/fpga_sio)
  (`XCKU5P_SINGLE_QSFP/constraints/*.xdc`), byte-identical to `third_party/fpga_sio/constraints/` in this repository
  [measured: diff on the box, 2026-12-30].

Papers (arXiv; cited as `[paper: arXiv:<id> §…]`; read 2026-12-10, version v1 unless noted):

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
- XDMA driver: [Xilinx/dma_ip_drivers](https://github.com/Xilinx/dma_ip_drivers) `XDMA/linux-kernel/xdma/`
  (upstream a918c51 per project notes, not re-verified on the box; module version string 2025.2.0
  [measured: `modinfo xdma.ko`, 2026-12-30]) plus `host/scripts/xdma/xdma-poll-cpus.patch`.
