# Knowledge index: the XCKU5P card in the build box, and what is still missing

Compiled 2026-12-28, extended 2026-12-30 with facts recovered from chat transcripts, from this repository (`origin/main` and its live branches), the private notes repositories,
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
| Board | Single-QSFP KU5P card, 76.5 x 111.5 mm, 10-layer PCB, Gen3 x8 edge, 1 QSFP28, FMC HPC (4 GT), 2 x DDR4 x16, 128 Mbit QSPI, 1 GbE, 14-pin 2.0 mm JTAG, 7 LEDs, 2 buttons, two 100 MHz oscillators, 12 V/2 A by PCIe, FMC or barrel jack. Same board as Chester-Gillon `XCKU5P_SINGLE_QSFP` (gist and `fpga_sio`). | the private box notes; the gist; `third_party/fpga_sio/README.md` | the full feature list is now here and in the gist |
| DDR4 | 2 x Micron MT40A512M16 (gist author read LY-062E-IT-E on *their* board; MIG configured as TB-062E; both -062E = DDR4-3200 bins), 32-bit bus, 2 GiB, run at DDR4-2666; the factory design ran DDR4-2400 | hw-library/board.md; hw-library/mig-ddr4.md; the fpga_sio `fpga_tests/XCKU5P_SINGLE_QSFP_dma_ddr4/readme.txt` (upstream clone on the box); the gist | our chips never read (gap A7) |
| Flash | MT25QU128 (JEDEC 20 BB 18), 1.8 V, SPIx4, CONFIGRATE 51, compressed bitstream. **Holds the M6 URAM-BAR design since 2026-12-28**; the factory image is backed up on the box with sha256. Power cycle or host reset now loads M6, not the factory demo. | `third_party/fpga_sio/constraints/qaudspi.xdc`; hw-library/board.md | write the flash recipe (gap D3) |
| Clocks | 100 MHz system/DDR4 refclk on H23/H24, bank 66, DIFF_POD12_DCI; PCIe refclk P7; PERST# K9 | `third_party/fpga_sio/constraints/sys_clk.xdc`, `pcie.xdc` | good |
| PCIe wiring | GTY quads 225 (lanes 4 to 7) and 226 (lanes 0 to 3); PCIE40E4_X0Y0 in clock region X3Y0 | hw-library/board.md | good |
| PCIe as trained | **Gen3 x8 since 2026-12-25**: the GPU was removed and the card moved to the CPU root port. Every doc written before that date says Gen3 x4 behind the chipset. | private agent memory; live `lspci` 2026-12-28 | fixed in hw-library/board.md with this change; **still stale in build-box.md, the branch find-the-win doc and the Rust crate docs**; see gap A3 |
| QSFP28 | 1 cage on **GTY quad 227** per the seller's schematic (via the gist), with a dedicated 100 MHz LVDS oscillator on that quad's refclk0 | the gist; hw-library/board.md still says unknown | update board.md; IBERT on our unit still owed (gap A4) |
| FMC HPC | Hazard: the schematic nets VDD12 to FMC pin C39, which VITA 57 defines as 3P3V (public: the Chester-Gillon board gist linked from `third_party/fpga_sio/README.md`). Never plug an FMC module in unmodified. Population: 4 GT lanes, 27 LVDS pairs, 24 HD-bank IO, 30 HP-bank IO at 1.8 V. | that gist; the listing; hw-library/board.md has the row but says "owner to fill in" | fix board.md (gap A5) |
| LEDs, GbE PHY, user buttons, UART | Listing: 1 power LED + 6 user LEDs, 1 reset + 1 user button, gigabit PHY (part unknown), no UART. No pin numbers anywhere; the private open-toolchain blinky drives three bonded bank-66 pins that are not the board LEDs. | eBay listing text (in a private chat log) | gap A6 |
| Die resources, Fmax limits | DS890 and DS922 numbers, DSP48E2 and URAM rules, the one CMAC | hw-library/ku5p-die.md | good |
| Board identity | DNA, SYSMON temperature, `USR_ACCESS` timestamp at BAR0 + 0x2000 | the private box notes; fpga_sio `qaudspi.xdc` | fine |
| Schematic | none on disk. fpga_sio comments cite "XCKU5P-FFVB676.pdf", which we do not have. | — | gap A2 |

## 2. PCIe, XDMA and the host interface (B)

| Topic | Where | Notes |
|---|---|---|
| BARs | hw-library/board.md; `fwe-engine/crates/backend-fpga/src/xdma.rs` (fwe-engine repo) | BAR0 32 KiB user (AXI-Lite), BAR2 64 KiB XDMA config. M5/M6 designs add a BAR4 (256 MiB DDR4 or 2 MiB URAM window), documented only on branch `m2/packed-dsp-core` (`m5-nvme-weight-store-feasibility.md`). |
| Factory design | hw-library/board.md; the private box notes | class 0x070001 "Serial controller", one 64 KiB BAR, 64 KiB BRAM aliased everywhere, DDR4 reset GPIO at BAR0 + 0x4000 (tri 0x1E, data bit 0 = reset; **never write it**, the rule in agent memory), xdma probe fails with -22 on it. **No longer in flash**: replaced by M6 on 2026-12-28; a 16 MiB readback is archived with sha256 (gap B3 closed). |
| Engine registers | m1-hw-integration.md §4, m2-kcolumn.md, m3-pipelined-engine.md, m4-mig-efficiency.md | ID `FWE1` at 0x6000. **Split over four documents; no single current map** (gap B1). The Rust side (`xdma.rs`, `queue.rs`, `ring.rs`) is the de-facto ABI. |
| Driver | `host/scripts/xdma/`, docs/xdma-poll-cpus.md, `host/scripts/systemd/` | `dma_ip_drivers` upstream a918c51 plus the out-of-tree poll-cpus patch; loaded with `poll_mode=1`; udev group `fpga`. |
| Hazards | hw-library/board.md, `host/scripts/box/README.md` | `preadv`/`readv` panic; two openers of `/dev/xdma0_*` hard-reset the host; ad-hoc `pwritev` script reset it once; any reset reloads whatever is in flash (M6 since 2026-12-28; the factory demo before). |
| Hot reload | hw-library/board.md; private agent memory, 2026-12-27 | rmmod, JTAG program, rescan, insmod. **Since the slot move**: write `on` to the root port's `power/control` before removing the device, or runtime PM drops the port to D3cold, cuts PERST# and the card reboots from flash; after a cold boot from a 1-BAR image the root port's prefetchable window is sized 1 MiB, so widen its window registers 0x24/0x28/0x2C before a design with BAR4 can be assigned without a reboot. Firmware still reports the slot as not hot-plug capable; the recipe works anyway. Now in `docs/hw-library/board.md` (this change); still missing from `fwe-fpga-up` (gap B2). |
| P2P, ACS | private agent memory, 2026-12-27; `m5-nvme-weight-store-feasibility.md` (branch, updated 27fe6b4) | BIOS on both CPU root ports: P2P on, ACS off (2026-12-27). Measured the same day: peer **writes** pass in both directions, peer **reads** from the FPGA return UR. Design rule: writes-only P2P. The chipset data sheets agree (PCH ports: no peer traffic; CPU ports: writes yes, reads no). |

## 3. Engine RTL (C)

- Modules: `hw/rtl/` (15 `.sv` files plus `fwe_axi_wrap.v`): `fwe_axi_top` (CSR, descriptor queue), `fwe_axi_rd`/`fwe_axi_wr`,
  `fwe_dot_top`, `iq4xs_realign`, `iq4xs_decode`, `dot64`, `lane_accum`, `lane_fma`, `fp32_fma`, `row_reduce`,
  `act_buf`, `result_fifo`, `fwe_rd_fifo`, `fwe_pkg`, and the block-design top `fwe_axi_wrap.v`.
- Design documents: m1-rtl-architecture.md (dataflow, bit-exactness argument, simulation), m1-hw-integration.md
  (shell, read path, CSRs), m2-kcolumn.md (K columns, up to 4 in production), m3-pipelined-engine.md (descriptor
  queue, 0.72 beats/cycle fix), m4-mig-efficiency.md (9.86 GB/s stream, diagnostics).
- Branch-only RTL (`m2/packed-dsp-core`, e154794): `fwe_k64_array.sv`, `row_reduce16.sv`, `fp32_*_fast.sv`, `fwe_cdc_fifo.sv`, `fwe_p2p_probe.sv`, `fwe_tail_skel.sv`, `fwe_uram_sram.sv`, `fwe_uram_wrap.v`, `tb_fwe_uram.sv`, and the Tcl `gonogo_build.tcl`, `p2p_probe_build.tcl`, `p2p_ddr4_bar_build.tcl`, `p2p_uram_bar_build.tcl`. Not on main (gap C2).
  `fp32_*_fast.sv`, `fwe_cdc_fifo.sv`, `fwe_p2p_probe.sv`, `fwe_tail_skel.sv`, including the M6 URAM BAR files `fwe_uram_sram.sv`, `fwe_uram_wrap.v`, `p2p_uram_bar_build.tcl` (committed at e154794). Not on main (gap C2).
- Formats: iq4xs-q8k-reference.md (exact), hw-library/formats.md (trellis candidates), `host/formats/cptc/`
  (C golden model for a future fabric decoder; no RTL yet).
- Testbenches: `hw/sim/` (xsim), `host/refgen/` and `host/llama-ref/` (golden vectors from ggml).

## 4. Build flow and programming (D)

| Step | Where | Notes |
|---|---|---|
| Vivado | hw-library/build-box.md; the private box notes | 2026.1, Kintex UltraScale+ only, BASIC licence to 2027-12-09. No Vivado Lab, Vitis present but unused. Only KCU116 has a vendor board file; **our board has none** (gap D1). |
| Build | `hw/shell/build_fwe.tcl` | Sources fpga_sio `create_project.tcl` (on the box, not in this repository), adds RTL, patches MIG. Memory: the script's default is 1 job under a 27 GB cap (`build_fwe.tcl` header, m1-hw-integration.md §6.2); build logs show 2 jobs under 27 GB completing twice (2026-12-09 shell, 2026-12-18 M3) but m1-hw-integration.md §6.2 records one 2-job M1 build OOM-killed at that cap, so 2 jobs is marginal; 4 jobs under 22 GB OOM-killed; 16 jobs with no cap livelocked the box. Details in gap D5. About 23 minutes with 1 job (m1-hw-integration.md §6.2). Stops `fwe-serve`. Use `fwe-box run -t 10800`. |
| MIG gotcha | `hw/shell/build_fwe.tcl` lines 41 to 48; m1-hw-integration.md §6.2 | set `DDR4_TimePeriod 750` and `DDR4_InputClockPeriod 10000` in one `-dict`, or the refclk silently becomes 70 MHz and calibration fails. Already handled by the build script. |
| Program | `host/scripts/systemd/fwe-fpga-up`, `fwe-box reprogram` | Vivado batch `prog_engine.tcl` (on the box only) through `hw_server` and a Digilent FT232H. `openFPGALoader` is installed but unused for the engine. |
| Bitstreams | on the box, `fpga-build/archive/<tag>/` under the build user's home | m2-2026-12-16, m3, m3fix, migonly, m4-counters, m4-fix (boot image via JTAG), m5-ddr4-bar (256 MiB BAR4), m6-uram-bar (2 MiB URAM BAR4; its `.mcs` **is in the QSPI flash since 2026-12-28**), plus `factory-mt25qu128-backup.bin` with sha256. None in git (gap D4). |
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

- Stream: 7.66 GB/s (M1, m1-hw-integration.md §11), 9.86 GB/s (M4, m4-mig-efficiency.md) of a 10.7 GB/s peak; 9.83 GB/s alone on the M5 image; under a concurrent NVMe fill the engine got 6.85 GB/s and the NVMe 2.69 GB/s, 9.54 GB/s combined on the DDR4 bus (branch M5 doc). Per-call fixed cost, four different measurements that are often quoted as one number: about 117 µs host overhead for 27B-sized calls on the M1 bitstream (m1-hw-integration.md §11, `fwe_test` H4); 37 to 55 µs per call on the K-column bitstream (m2-kcolumn.md, which itself says the host split is run-to-run noise and needs more calls before it is quoted); "about 110 µs per descriptor batch" in the branch find-the-win doc, whose derivation is not recorded (m3-pipelined-engine.md's 13.5k jobs/s is streaming throughput, not fixed cost); 30 to 60 µs per call on the Rust path with an idle CPU (fwe-engine PR #30), whose real problem was a 750 µs stall when xdma poll threads shared cores with workers. None re-measured since the slot move.
- System: +1.2 to +1.9 % decode (M1 step 5, llama.cpp hook); Qwen3.8 on fwe-engine: +2.4 % at share 0.05,
  +3.7 % at share 0.10, -12 % at 0.15 (xdma-poll-cpus.md §measurements); Qwen4 experts (GPU config): +0.4 % to about +1 % at share 0.06,
  within noise; CPU-only at 0.06 is a loss; 0.15 and above lose in every config (`fwe-engine/bench/results.md`,
  fwe-engine repo).
- Host XDMA at Gen3 x4: H2C about 3.4 GB/s, C2H about 2.2 GB/s (64 MiB `dd`, M1); char-device path with page pinning 2.0 to 2.3 / 2.6 to 2.7 GB/s. At Gen3 x8 (after 2026-12-25): H2C alone 5.10 GB/s at 128 KiB and 5.77 GB/s at 2 MiB transfers (branch M5 doc, 2026-12-27); C2H not measured.
- Where the time goes and what cannot win: `docs/fpga-find-the-win-2026-12-18.md` (branch `m2/packed-dsp-core`), lessons-from-exact-moe-inference.md.

## 7. Plans not built (G)

m2.md (K-column goal), m2 fit studies and `hw/model/m2_cycle_model.py` (branch `m2/packed-dsp-core`), K = 128 prefill co-processor
(the branch-only find-the-win doc §3.4; **no design document**), NVMe/P2P weight store (`m5-nvme-weight-store-feasibility.md`, branch),
VU9P/BCU1525 port (branch `docs/u200-port-plan`), CPTC fabric decoder (formats.md).

## 8. What is missing

Ordered by how much it would help a model write correct code for this board.

### Board (A)
- **A1 Speed grade.** Builds target -2; the listing says -1, but that is the schematic's title (`XCKU5P-1FFVB676`), not a reading. AMD's Device Lookup form decodes the device DNA into package, revision and speed grade (the gist author's identical board came back 2I); we already have our DNA from Vivado, so one form submission closes this. Supporting evidence: our board calibrates and passes a 2 GiB random write/read at DDR4-2666 with the -2 build, and DS922 caps a -1 at 2400.
  known -2-only timing case and watch for failure. Until then every Fmax number is provisional.
- **A2 Schematic or pin list.** The schematic exists: the seller sent the gist author `XCKU5P-FFVB676.rar` (schematic PDF plus a mislabelled 4 Gb DDR4 datasheet) on request. Ask the seller for the same archive. Boards that look similar but are **not** ours (do not borrow their XDCs): the public GitHub projects hh-xcku5p-dev (PCIe on quad 224, QSFP on 225, 1 GB DDR4, device id 9034), OpenSourceSDRLab KU5P boards (PCIe x4, Macronix flash) and rk-xcku5p-f.
  "XCKU5P-FFVB676.pdf"; failing that, derive pins by probe (JTAG `get_package_pins`, IBERT on quads 224/227).
- **A3 Slot move partly propagated.** `docs/hw-library/board.md` is corrected by this change. `docs/hw-library/build-box.md`, the branch find-the-win doc, the Rust crate docs and the agent profile still say Gen3 x4 behind the chipset. Now Gen3 x8 on the CPU root port, GPU gone.
- **A4 QSFP28 GTY quad.** The seller's schematic (via the public gist) puts the cage on **quad 227** with its own 100 MHz LVDS oscillator on that quad's refclk0. Schematic-backed, not yet verified on our unit; an IBERT loopback on quad 227 settles it.
- **A5 FMC hazard** is in the public board gist and our private notes; hw-library/board.md still says "owner to fill in".
- **A6 LEDs, PHY, buttons, UART pins.** The listing says 1 power LED plus 6 user LEDs, 1 reset button plus 1 user button, 10/100/1000 Ethernet (PHY part not named), two 100 MHz oscillators (one GT, one system), 10-layer PCB, 12 V/2 A supply by PCIe, FMC or barrel jack, and no UART. Pin numbers for all of these are only in the seller's schematic (A2).
  onboarding example, which is the first thing a model is asked to write.
- **A7 DDR4 part.** The LY-062E-IT-E marking was read by the gist author on *their* board photo (FBGA code D9WFM) and from the schematic; nobody has read the chips on our unit. Both LY-062E and the MIG's TB-062E are DDR4-3200 bins; whether the MIG timing sets differ is still unchecked.
  the timing sets differ.

### Host interface (B)
- **B1 One register map.** Consolidate BAR0 + 0x6000 (ID, queue, K-column, diagnostics 0x0A0 to 0x124) and the
  GPIOs at 0x2000 and 0x4000 into one table with the RTL file and line for each register, and the Rust constant.
- **B2 Hot-reload recipe after the slot move** (still open for the script): the recipe is now in `docs/hw-library/board.md`; `host/scripts/systemd/fwe-fpga-up` still does not set the root port's `power/control` or widen the bridge window.
- **B5 Shell address map beyond the engine** (from the build's validate output): QSPI 0x0000, SYSMON 0x1000, GPIO0 (USR_ACCESS) 0x2000, DNA 0x3000, GPIO1 (DDR4 reset and status) 0x4000 shrunk from 16 KiB to 4 KiB so the engine fits at 0x6000, 0x5000 free (the branch P2P probe CSR uses it; status 0x5018, write-beat counter 0x501C). Engine CSRs at 0x6000: ID 0x000, PARAMS 0x004, CTRL 0x008, STATUS 0x00C, W_BASE 0x010, W_LEN 0x014, NB 0x018, queue block Q_BASE 0x080 to Q_ERRS 0x094, diagnostics 0x0A0 onward, queue records at 0x1000 within the segment (BAR0 0x7000). `fwe-serve-launch` probes only ID and K_MAX, not Q_PARAMS (0x6090), so a pre-M3 bitstream fails later with `QueueUnsupported`. All of this belongs in the B1 table.
  memory. Put it in `docs/hw-library/board.md` and in `host/scripts/systemd/fwe-fpga-up`.
- **B3 Factory bitstream.** Done 2026-12-28: a 16 MiB readback of the factory QSPI image is archived on the box next to the bitstreams, sha256 `57294ea52ce1911c3e32a3bdc47ba84781bd7e8aba017db2d82df28c9b363f01`. Keep a second copy off the box.
- **B4 PG195 (XDMA) is not listed** in `docs/hw-library/references.md` (PG150 is listed but its row says it was not read: the facts come from the generated MIG RTL). PG195 v4.2 has since been fetched to a laptop cache (see vendor documents below).
  knowledge comes only from the driver source and generated RTL.

### RTL (C)
- **C1 Module-level interface doc.** No per-module port and timing description outside the RTL comments; a model
  cannot add a stage without reading all 16 files.
- **C2 Branch-only RTL** (K64 array, P2P probe, URAM BAR `fwe_uram_sram.sv`, `fwe_uram_wrap.v`, `p2p_uram_bar_build.tcl`, `tb_fwe_uram.sv`) is pushed on `m2/packed-dsp-core` (e154794) but not on main.
- **C3 K = 128 prefill core** has no design document, only a roofline paragraph.

### Build (D)
- **D1 Board file** for Vivado (`board.xml`, preset for the MIG and PCIe) so a project can be created without
  the fpga_sio tcl.
- **D2 Micron data sheet** for MT40A512M16 never read; MIG timing values come only from the generated IP.
- **D3 Flash programming** was done on 2026-12-28: the factory MT25QU128 image was read back (16 MiB, sha256 above) and `m6_uram_bar.mcs` (SPIx4) was written and verified; a cold boot now enumerates the M6 design (Gen3 x8, BAR4 2 MiB, MIG status 0xA501). **Consequence: "a power cycle reloads the factory design" is no longer true for this card**; every doc and script that assumes it (board.md, build-box.md, `fwe-fpga-up`, `fwe-box reprogram`) needs the new default. The exact `program_hw_cfgmem` and readback Tcl is still unrecorded (it lives in a chat log): write it into `docs/hw-library/board.md` with the restore-to-factory step.
- **D4 Bitstream digests.** Archive tags exist on the box only. Known: m3fix bit sha256 starts `bf4dba38a50b3488` (agent report of 2026-12-18, built from repo commit 9c18bda; not verifiable from git); factory flash backup sha256 `57294ea52ce1911c3e32a3bdc47ba84781bd7e8aba017db2d82df28c9b363f01`. Tag to number: burst64 (M1) 7.66 GB/s at 0.719 beats/cycle; m3fix 7.80 GB/s at 0.731; m4-counters controller ready 93.8 %; m4-fix 9.86 GB/s at 92.5 %; m5-ddr4-bar engine alone 9.83 GB/s, 6.85 GB/s beside a 2.69 GB/s NVMe fill; m6-uram-bar 9.52 GB/s exact. Put this list and the sha256 of every archived bit in git.
  bit a measurement used.
- **D5 Memory and job settings**, reconciled from the build logs on the box (2026-12-09 and 2026-12-18 journals and build logs, not in git; treat as [measured] only once copied into `docs/data/`): 16 jobs with no cap = memory livelock (2026-12-09); 4 jobs under a 22 GB cap = OOM-killed after 2.5 minutes (2026-12-09, peak 13.8 GB before the kill); 2 jobs under 27 GB = about 40 minutes for the MIG-only shell (2026-12-09) and about 69 minutes for M3 (2026-12-18), although m1-hw-integration.md §6.2 records one 2-job M1 build hitting the 27 GB cap after 4 minutes, so 2 jobs is marginal; 1 job under 27 GB = about 23 minutes for M1 and is the script default. Vivado itself has no `-jobs` flag: set it in Tcl on `launch_runs`. Builds cannot overlap `fwe-serve` (17.5 GB) on the 31 GB box; the box wrapper takes the LLM lock and runs under `systemd-run -p MemoryMax=27G -p MemorySwapMax=0`. This list belongs in `docs/hw-library/build-box.md`, and m1-hw-integration.md §6.2 should point at it.

### Host software (E)
- **E1 `fwe-backend-fpga` README** describing the job ABI, the ring layout and the two bring-up benches.
- **E2 `fwe-test` is not installed** on the box path; the only sanctioned bring-up tool must be built by hand.

### Measurements (F)
- **F1 Gen3 x8 XDMA bandwidth.** H2C alone measured 5.10 GB/s at 128 KiB and 5.77 GB/s at 2 MiB on 2026-12-27 (M5 image, branch M5 doc). C2H at x8 and the per-call fixed cost after the move are still unmeasured.
- **F2 P2P after the BIOS change**: measured 2026-12-27 on the CPU root ports with ACS off. NVMe-to-FPGA peer write PASS, FPGA-to-NVMe peer write PASS, FPGA-to-NVMe peer read UR. Writes-only P2P is the design rule (submission queue and PRP lists in host RAM, completion queue and data in the FPGA BAR). Recorded in the branch M5 doc and now in `docs/hw-library/board.md`. Earlier PCH-slot result was UR via SGDMA descriptors but silent zeros via descriptor bypass: the failure mode depended on the path.

### Vendor documents (all)
- Fetched so far (laptop cache, not the box, not git): PG195 v4.2 (XDMA), PG213, DS922 v1.18, DS962, PG203, UG1289, WP486. Not fetched: PG150, UG571, UG578, PG247, the Micron MT40A512M16 sheet. DS890 was read only as HTML. The fetch method (Fluid Topics API: search for the map id, list attachments, download, `pdftotext -layout`) is in a private agent skill; the `/v/u/` and `/maps/<id>/pdf` URL forms return no PDF.
  For a model to write code it needs at least: DS890, DS922, UG571 (SelectIO), UG573, UG579, UG578, PG150,
  PG195, PG247, PG203, and the Micron MT40A512M16 sheet. Redistribution is restricted, so keep them on the box,
  outside git, and point to them from `docs/hw-library/references.md`.

### Housekeeping
- Local worktrees of this repository (`fwe-hw`, `fwe-notes`) and the box copies of `docs/` are months of commits behind main: a reader
  gets M2-era register maps. Delete or fast-forward them.
- This repository is public and about 170 tracked files on main (hw-library docs, handoffs, `host/fwe-test/Makefile`,
  `host/scripts/xdma/load-xdma.sh`, `host/scripts/systemd/*`, `host/m1-step5/windows/*.sh`, the M1 logs) carry a
  home-directory path with a user name. Scrub them to `$HOME` or placeholders in one pass.
