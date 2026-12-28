# Knowledge index: the XCKU5P card in the build box, and what is still missing

Compiled 2026-12-28 from this repository (`origin/main` and its live branches), the private notes repositories,
the agent memory, and a read-only sweep of the build box. Purpose: one map that a person or a local model can
start from to write RTL or host code for this board, and one honest list of what nobody has written down yet.

Conventions: paths are repo-relative unless marked; `fwe-engine/...` paths are in the separate `xerootg/fwe-engine` repository. Files under `docs/hw-library/` are referred to as `hw-library/<name>`. `(private)` marks sources that are not public; they
are named so a reader on the box knows what to ask for, never copied here. Source tags follow
[hw-library/README.md](hw-library/README.md). The box is called "the build box" (hostname seattle-4).

## 0. Read these first, in this order

1. [hw-library/board.md](hw-library/board.md): part, DDR4, PCIe quads, BARs, the `preadv` panic, the reload recipe.
2. [hw-library/axi-shell.md](hw-library/axi-shell.md) for the address map. Its clock table and the "Outstanding-transaction limits"
   section (512-beat credit left open) are **superseded by** [m4-mig-efficiency.md](m4-mig-efficiency.md) (switchboard moved to 333.25 MHz,
   9.86 GB/s). Likewise [hw-library/mig-ddr4.md](hw-library/mig-ddr4.md) "Open: where the 20 points go" is
   answered by M4, and [m3-pipelined-engine.md](m3-pipelined-engine.md) already says the credit was never the limit.
3. [m1-hw-integration.md](m1-hw-integration.md) §4 and [m2-kcolumn.md](m2-kcolumn.md): the engine register map
   (BAR0 + 0x6000); [m4-mig-efficiency.md](m4-mig-efficiency.md) for the diagnostic registers 0x0A0 to 0x124.
4. [iq4xs-q8k-reference.md](iq4xs-q8k-reference.md): the exact arithmetic the fabric must reproduce.
5. `hw/shell/build_fwe.tcl` and `host/scripts/systemd/README.md`: how a bitstream is built and loaded.
6. `docs/fpga-find-the-win-2026-12-18.md` on branch `m2/packed-dsp-core` (not yet on main) for what the
   card can and cannot do on this host, so new work does not repeat a refuted idea.

## 1. Board facts (category A)

| Fact | Value | Where it is written | Status |
|---|---|---|---|
| Device | xcku5p-ffvb676-2-i (build part). The eBay listing said -1; the fan hides the marking. | board.md; the private box notes | **speed grade unverified**; see gap A1 |
| Board | Single-QSFP KU5P card, 76.5 x 111.5 mm, Gen3 x8 edge, 1 QSFP28, FMC HPC (4 GT), 2 x DDR4 x16, 128 Mbit QSPI, 1 GbE, 14-pin JTAG, LEDs V1 to V7. Same board as Chester-Gillon `XCKU5P_SINGLE_QSFP`. | the private box notes; `third_party/fpga_sio/README.md` | the only place the full feature list exists is private |
| DDR4 | 2 x Micron MT40A512M16 (board marking LY-062E-IT-E; MIG configured as TB-062E), 32-bit bus, 2 GiB, run at DDR4-2666; the factory design ran DDR4-2400 | hw-library/board.md; hw-library/mig-ddr4.md; the fpga_sio `fpga_tests/XCKU5P_SINGLE_QSFP_dma_ddr4/readme.txt` (upstream clone on the box); factory speed from the private box notes | good |
| Flash | MT25QU128, 1.8 V, SPIx4; factory design reloads on power cycle or host reset | `third_party/fpga_sio/constraints/qaudspi.xdc` comments; hw-library/board.md | no flash-write recipe (gap D3) |
| Clocks | 100 MHz system/DDR4 refclk on H23/H24, bank 66, DIFF_POD12_DCI; PCIe refclk P7; PERST# K9 | `third_party/fpga_sio/constraints/sys_clk.xdc`, `pcie.xdc` | good |
| PCIe wiring | GTY quads 225 (lanes 4 to 7) and 226 (lanes 0 to 3); PCIE40E4_X0Y0 in clock region X3Y0 | hw-library/board.md | good |
| PCIe as trained | **Gen3 x8 since 2026-12-25**: the GPU was removed and the card moved to the CPU root port. Every doc written before that date says Gen3 x4 behind the chipset. | private agent memory; live `lspci` 2026-12-28 | **stale in board.md, build-box.md, find-the-win, the Rust crate docs**; see gap A3 |
| QSFP28 | 1 cage; GTY quad **unknown** (224 or 227; 227 assumed) | hw-library/board.md | gap A4 |
| FMC HPC | Hazard: a 12 V rail is wired to a connector pin that should be 3.3 V (public: the Chester-Gillon board gist linked from `third_party/fpga_sio/README.md`). Never plug an FMC module in unmodified. | that gist; the private box notes; hw-library/board.md has the row but says "owner to fill in" | fix board.md (gap A5) |
| LEDs, GbE PHY, user buttons, UART | nothing. The private open-toolchain blinky drives three bonded bank-66 pins as "LEDs"; they are not the board LEDs. A pin-probe log exists on the box. | — | gap A6 |
| Die resources, Fmax limits | DS890 and DS922 numbers, DSP48E2 and URAM rules, the one CMAC | hw-library/ku5p-die.md | good |
| Board identity | DNA, SYSMON temperature, `USR_ACCESS` timestamp at BAR0 + 0x2000 | the private box notes; fpga_sio `qaudspi.xdc` | fine |
| Schematic | none on disk. fpga_sio comments cite "XCKU5P-FFVB676.pdf", which we do not have. | — | gap A2 |

## 2. PCIe, XDMA and the host interface (B)

| Topic | Where | Notes |
|---|---|---|
| BARs | hw-library/board.md; `fwe-engine/crates/backend-fpga/src/xdma.rs` (fwe-engine repo) | BAR0 32 KiB user (AXI-Lite), BAR2 64 KiB XDMA config. M5/M6 designs add a BAR4 (256 MiB DDR4 or 2 MiB URAM window), documented only on branch `m2/packed-dsp-core` (`m5-nvme-weight-store-feasibility.md`). |
| Factory design | hw-library/board.md; the private box notes | class 0x070001 "Serial controller", one 64 KiB BAR, 64 KiB BRAM aliased everywhere, DDR4 reset GPIO at BAR0 + 0x4000 (**never write it**: the rule in agent memory). No copy of the factory bitstream exists anywhere. |
| Engine registers | m1-hw-integration.md §4, m2-kcolumn.md, m3-pipelined-engine.md, m4-mig-efficiency.md | ID `FWE1` at 0x6000. **Split over four documents; no single current map** (gap B1). The Rust side (`xdma.rs`, `queue.rs`, `ring.rs`) is the de-facto ABI. |
| Driver | `host/scripts/xdma/`, docs/xdma-poll-cpus.md, `host/scripts/systemd/` | `dma_ip_drivers` upstream a918c51 plus the out-of-tree poll-cpus patch; loaded with `poll_mode=1`; udev group `fpga`. |
| Hazards | hw-library/board.md, `host/scripts/box/README.md` | `preadv`/`readv` panic; two openers of `/dev/xdma0_*` hard-reset the host; ad-hoc `pwritev` script reset it once; factory reload on any reset. |
| Hot reload | hw-library/board.md; private agent memory, 2026-12-27 | rmmod, JTAG program, rescan, insmod. **New since the slot move**: set `power/control=on` on the root port before `remove`, and after a cold boot from the 1-BAR factory image open the bridge prefetchable window registers by hand. Not yet in this repository (gap B2). |
| P2P, ACS | private agent memory, 2026-12-27; `m5-nvme-weight-store-feasibility.md` (branch) | BIOS now has P2P on and ACS off on both CPU root ports. Peer reads measured UR before the BIOS change; not re-measured after. |

## 3. Engine RTL (C)

- Modules: `hw/rtl/` (15 `.sv` files plus `fwe_axi_wrap.v`): `fwe_axi_top` (CSR, descriptor queue), `fwe_axi_rd`/`fwe_axi_wr`,
  `fwe_dot_top`, `iq4xs_realign`, `iq4xs_decode`, `dot64`, `lane_accum`, `lane_fma`, `fp32_fma`, `row_reduce`,
  `act_buf`, `result_fifo`, `fwe_rd_fifo`, `fwe_pkg`, and the block-design top `fwe_axi_wrap.v`.
- Design documents: m1-rtl-architecture.md (dataflow, bit-exactness argument, simulation), m1-hw-integration.md
  (shell, read path, CSRs), m2-kcolumn.md (K columns, up to 4 in production), m3-pipelined-engine.md (descriptor
  queue, 0.72 beats/cycle fix), m4-mig-efficiency.md (9.86 GB/s stream, diagnostics).
- Branch-only RTL (`m2/packed-dsp-core`, worktree `fwe-hw-m2`): `fwe_k64_array.sv`, `row_reduce16.sv`,
  `fp32_*_fast.sv`, `fwe_cdc_fifo.sv`, `fwe_p2p_probe.sv`, `fwe_tail_skel.sv`, plus uncommitted
  `fwe_uram_sram.sv`, `fwe_uram_wrap.v`, `p2p_uram_bar_build.tcl` (the M6 URAM BAR). Not on main (gap C2).
- Formats: iq4xs-q8k-reference.md (exact), hw-library/formats.md (trellis candidates), `host/formats/cptc/`
  (C golden model for a future fabric decoder; no RTL yet).
- Testbenches: `hw/sim/` (xsim), `host/refgen/` and `host/llama-ref/` (golden vectors from ggml).

## 4. Build flow and programming (D)

| Step | Where | Notes |
|---|---|---|
| Vivado | hw-library/build-box.md; the private box notes | 2026.1, Kintex UltraScale+ only, BASIC licence to 2027-12-09. No Vivado Lab, Vitis present but unused. Only KCU116 has a vendor board file; **our board has none** (gap D1). |
| Build | `hw/shell/build_fwe.tcl` | Sources fpga_sio `create_project.tcl` (on the box, not in this repository), adds RTL, patches MIG. Memory: the script's default is 1 job under a 27 GB cap (`build_fwe.tcl` header, m1-hw-integration.md §6.2); private notes report 4 jobs under 22 GB also working and 16 jobs livelocking the box. Not reconciled (gap D5). About 23 minutes with 1 job (m1-hw-integration.md §6.2). Stops `fwe-serve`. Use `fwe-box run -t 10800`. |
| MIG gotcha | `hw/shell/build_fwe.tcl` lines 41 to 48; m1-hw-integration.md §6.2 | set `DDR4_TimePeriod 750` and `DDR4_InputClockPeriod 10000` in one `-dict`, or the refclk silently becomes 70 MHz and calibration fails. Already handled by the build script. |
| Program | `host/scripts/systemd/fwe-fpga-up`, `fwe-box reprogram` | Vivado batch `prog_engine.tcl` (on the box only) through `hw_server` and a Digilent FT232H. `openFPGALoader` is installed but unused for the engine. |
| Bitstreams | on the box, `fpga-build/archive/<tag>/` under the build user's home | m2 … m4-fix (the boot image), m5-ddr4-bar, m6-uram-bar (with an `.mcs` that was never written to flash). None in git, none with a published digest (gap D4). |
| Out-of-context | `hw/syn/` | OOC synthesis and elaboration for timing checks. |
| Open toolchain | a private open-toolchain repository (VU9P-oriented) | KU5P blinky through yosys/nextpnr once; chipdb needs about 9 GB RAM. Not usable for the engine. |

## 5. Host software (E)

- Rust (fwe-engine repo): `fwe-engine/crates/backend-fpga/` (`xdma.rs`, `job.rs`, `queue.rs`, `ring.rs`, `worker.rs`,
  `format.rs`, `probe.rs`), CLI benches `fpga_call_bench.rs`, `fpga_queue_bench.rs`, `fpga_moe_bench.rs`.
  No crate README; the `lib.rs` header is the only prose (gap E1).
- C++: `host/fwe-test/` (bring-up and bandwidth tool), `host/llama-hook/` (llama.cpp row split).
- Box tooling: `host/scripts/box/fwe-box` (the lock), `host/scripts/systemd/` (boot programming, service
  drop-ins), `host/scripts/xdma/` (driver build).

## 6. Measurements and lessons (F)

- Stream: 7.66 GB/s (M1, m1-hw-integration.md §11), 9.86 GB/s (M4, m4-mig-efficiency.md) of a 10.7 GB/s peak. Per-call fixed cost: about 117 µs (M1 §11); about 110 µs per descriptor batch in the branch-only find-the-win doc; 30 to 60 µs uncontended per the fwe-engine PR #30 notes. Not reconciled.
- System: +1.2 to +1.9 % decode (M1 step 5, llama.cpp hook); Qwen3.8 on fwe-engine: +2.4 % at share 0.05,
  +3.7 % at share 0.10, -12 % at 0.15 (xdma-poll-cpus.md §measurements); Qwen4 experts (GPU config): +0.4 % to about +1 % at share 0.06,
  within noise; CPU-only at 0.06 is a loss; 0.15 and above lose in every config (`fwe-engine/bench/results.md`,
  fwe-engine repo).
- Host XDMA at Gen3 x4: H2C about 3.4 GB/s, C2H about 2.2 GB/s. **No x8 measurement exists** (gap F1).
- Where the time goes and what cannot win: `docs/fpga-find-the-win-2026-12-18.md` (branch `m2/packed-dsp-core`), lessons-from-exact-moe-inference.md.

## 7. Plans not built (G)

m2.md (K-column goal), m2 fit studies and `hw/model/m2_cycle_model.py` (branch `m2/packed-dsp-core`), K = 128 prefill co-processor
(the branch-only find-the-win doc §3.4; **no design document**), NVMe/P2P weight store (`m5-nvme-weight-store-feasibility.md`, branch),
VU9P/BCU1525 port (branch `docs/u200-port-plan`), CPTC fabric decoder (formats.md).

## 8. What is missing

Ordered by how much it would help a model write correct code for this board.

### Board (A)
- **A1 Speed grade.** Builds target -2; the listing said -1. Read the marking (fan off) or the DNA lot, or build a
  known -2-only timing case and watch for failure. Until then every Fmax number is provisional.
- **A2 Schematic or pin list.** No schematic, no vendor XDC beyond PCIe/DDR4/QSPI/sysclk. Ask the seller for
  "XCKU5P-FFVB676.pdf"; failing that, derive pins by probe (JTAG `get_package_pins`, IBERT on quads 224/227).
- **A3 Slot move not propagated.** board.md, build-box.md, find-the-win, the Rust crate docs and the agent profile
  all say Gen3 x4 behind the chipset (`docs/hw-library/board.md`, `docs/hw-library/build-box.md`). Now Gen3 x8 on the CPU root port, GPU gone. One correcting commit.
- **A4 QSFP28 GTY quad.** Needed before any network or inter-card design. IBERT loopback test, one evening.
- **A5 FMC hazard** is in the public board gist and our private notes; hw-library/board.md still says "owner to fill in".
- **A6 LEDs V1 to V7, GbE PHY, buttons, UART pins** unknown. Harmless for the engine; blocks any blinky-style
  onboarding example, which is the first thing a model is asked to write.
- **A7 DDR4 part** mismatch between the board marking (LY-062E-IT-E) and the MIG part (TB-062E): record whether
  the timing sets differ.

### Host interface (B)
- **B1 One register map.** Consolidate BAR0 + 0x6000 (ID, queue, K-column, diagnostics 0x0A0 to 0x124) and the
  GPIOs at 0x2000 and 0x4000 into one table with the RTL file and line for each register, and the Rust constant.
- **B2 Hot-reload recipe after the slot move** (root-port power pin, bridge window registers) is only in private
  memory. Put it in `docs/hw-library/board.md` and in `host/scripts/systemd/fwe-fpga-up`.
- **B3 Factory bitstream.** Keep a copy of the factory QSPI image (read it back over JTAG) before any flash write.
- **B4 PG195 (XDMA) and PG150 (MIG) are not listed** in `docs/hw-library/references.md`; the poll-mode, descriptor and BAR
  knowledge comes only from the driver source and generated RTL.

### RTL (C)
- **C1 Module-level interface doc.** No per-module port and timing description outside the RTL comments; a model
  cannot add a stage without reading all 16 files.
- **C2 Branch-only RTL** (K64 array, P2P probe, URAM BAR) and the uncommitted M6 files are not on main.
- **C3 K = 128 prefill core** has no design document, only a roofline paragraph.

### Build (D)
- **D1 Board file** for Vivado (`board.xml`, preset for the MIG and PCIe) so a project can be created without
  the fpga_sio tcl.
- **D2 Micron data sheet** for MT40A512M16 never read; MIG timing values come only from the generated IP.
- **D3 Flash programming recipe** (MCS to MT25QU128 over JTAG, and how to go back to factory) has never been run.
- **D4 Bitstream digests.** Archive tags exist on the box only; no sha256 in git, so a reader cannot tell which
  bit a measurement used.
- **D5 Memory and job settings** for Vivado disagree across four sources; one measured table is needed.

### Host software (E)
- **E1 `fwe-backend-fpga` README** describing the job ABI, the ring layout and the two bring-up benches.
- **E2 `fwe-test` is not installed** on the box path; the only sanctioned bring-up tool must be built by hand.

### Measurements (F)
- **F1 Gen3 x8 XDMA bandwidth**, H2C and C2H, and the per-call fixed cost after the move.
- **F2 P2P after the BIOS change** (ACS off): the M5 "UR on peer reads" result predates it.

### Vendor documents (all)
- None are on disk. The fetch method (Fluid Topics API) is in a private agent skill.
  For a model to write code it needs at least: DS890, DS922, UG571 (SelectIO), UG573, UG579, UG578, PG150,
  PG195, PG247, PG203, and the Micron MT40A512M16 sheet. Redistribution is restricted, so keep them on the box,
  outside git, and point to them from `docs/hw-library/references.md`.

### Housekeeping
- Local worktrees of this repository (`fwe-hw`, `fwe-notes`) and the box copies of `docs/` are months of commits behind main: a reader
  gets M2-era register maps. Delete or fast-forward them.
- This repository is public and about 170 tracked files on main (hw-library docs, handoffs, `host/fwe-test/Makefile`,
  `host/scripts/xdma/load-xdma.sh`, `host/scripts/systemd/*`, `host/m1-step5/windows/*.sh`, the M1 logs) carry a
  home-directory path with a user name. Scrub them to `$HOME` or placeholders in one pass.
