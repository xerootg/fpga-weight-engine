# Hardware knowledge library

Facts about the hardware this project runs on, each tagged with where it came from. Read by humans and by other
agent sessions, which see only the remote repository, so it is pushed with each batch of work even when incomplete.

## How to use this library (for agents and local models)

1. **Start order.** [board.md](board.md) (what the card is and how the host sees it), then
   [register-map.md](register-map.md) (every BAR and CSR with RTL and host-code line references), then
   [host-recipes.md](host-recipes.md) (driver, JTAG reload, flash, locks, Vivado wrapper), then
   [axi-shell.md](axi-shell.md) and [mig-ddr4.md](mig-ddr4.md) for the data path, [ku5p-die.md](ku5p-die.md) for
   silicon limits, [measurements.md](measurements.md) for what each bitstream achieved, and
   [build-box.md](build-box.md) for the machine. [../KNOWLEDGE-INDEX.md](../KNOWLEDGE-INDEX.md) is the map of
   everything else and the list of gaps.
2. **Main vs branch.** Everything on `main` describes the base shell and the M1 to M4 engine (no BAR4). The M5
   DDR4-BAR and M6 URAM-BAR designs, the P2P probe and the K64 array live on branch `m2/packed-dsp-core` and are
   marked "branch, not on main" wherever they appear. The card's QSPI flash holds the M6 image since 2026-12-28, so
   the hardware you meet after a cold boot is a branch design even though `main` does not build it.
3. **Source tags.** Every number carries an inline tag (conventions below). Trust order when they disagree: a
   `[measured: ...]` value from our own build logs or hardware outranks a `[datasheet: ...]` value, which outranks
   `[paper: ...]`, and `[assumption: ...]` is a hypothesis. Keep both values when they conflict; never silently
   replace one.
4. **Vendor PDFs are outside git.** Redistribution is restricted. Copies live on the build box under a
   `vendor-docs/` directory in the build user's home and in a laptop cache, as text extracted with
   `pdftotext -layout`. [references.md](references.md) lists every document with the version and date that was
   read, so a claim tagged `[datasheet: DS922 Table 36 p.35]` can be checked against the same edition.
5. **Register and ABI questions** go to [register-map.md](register-map.md) first; the RTL (`hw/rtl/`) and the Rust
   constants in the `fwe-engine` repository outrank any prose, including the milestone documents.

## Conventions

- One file per subject. This index lists each file with a one-sentence summary and the date it last changed; keep it
  current.
- Every number carries an inline source tag:
  - `[measured: <log file or command>, <date>]`: our own runs and builds, including values read from generated IP;
    `[measured: box build logs, not in git]` marks a value read on the build box that has no copy in this repository;
  - `[datasheet: <doc ID and table or section, page>]`: published vendor documents listed in [references.md](references.md);
  - `[paper: arXiv:<id> §...]`: academic papers listed in [references.md](references.md) (older notes used
    `[datasheet: arXiv:...]` for these; retagged 2026-12-30);
  - `[code: <repo path:line>]`: upstream or project source code read directly (RTL, Tcl, driver, Rust);
  - `[assumption: <why>]`: unverified;
  - `[stale: superseded by <doc or section>]`: a section kept for history whose conclusion a later document
    replaced. The text stays; the marker tells a reader where the current answer is.
- If a measurement contradicts a datasheet, keep both and note the difference.
- Record negative results and dead ends: what was tried, what happened, why it was dropped.
- Vendor documents are referenced, never copied: redistribution is restricted. Keep quotations short.
- Public repository: no IP addresses, logins, home-directory paths, user names or device DNA values. The build box is
  "seattle-4" or "the build box"; private notes are "the private box notes" or "private agent memory".

## Files

| File | Summary | Updated |
|---|---|---|
| [references.md](references.md) | Vendor documents (ID, version, date read, link), papers, upstream code, and the build artifacts cited throughout. | 2026-12-30 |
| [board.md](board.md) | The XCKU5P single-QSFP board: DDR4 parts, PCIe quads, root port 00:01.0 Gen3 x8 since 2026-12-25, GTY quads (QSFP on 227), flash holding M6, FMC hazard, hot reload and P2P rules, BAR0 shell map, BAR4 (branch), bridge window values; the xdma `preadv` panic and pstore crash logs. | 2026-12-30 |
| [register-map.md](register-map.md) | Every BAR and every BAR0 register (shell peripherals, GPIOs, engine CSRs, queue, diagnostics, branch probe) with RTL and fwe-engine Rust line references; host DDR4 conventions; known disagreements between prose, RTL and host code. | 2026-12-30 |
| [host-recipes.md](host-recipes.md) | Driver build and load, JTAG program and hot reload, the QSPI flash recipe (backup gate, program, boot, restore), the `fwe-box` lock, the Vivado run wrapper, and the boot-script divergence. | 2026-12-30 |
| [measurements.md](measurements.md) | Ledger of every archived bitstream: sha256, WNS/WHS, utilization, and the key numbers each one measured, with which are tool-verified and which are agent-reported. | 2026-12-30 |
| [ku5p-die.md](ku5p-die.md) | XCKU5P resources (DS890 Table 9), -2 Fmax limits (DS922 tables 33, 34, 36, 37), GTY 28.21 Gb/s at -2 (build part; unit grade unverified), DSP48E2 SIMD and pattern-detector rules, BRAM/URAM features, the single CMAC; utilization of the M1, m4-fix and m6-uram-bar builds. | 2026-12-30 |
| [mig-ddr4.md](mig-ddr4.md) | The MIG as built (address map, Normal vs Strict ordering, timing from the generated RTL, refresh), the 72% read-efficiency history and its two fixes (M3 shim depth, M4 switchboard clock), the BURST=128 dead end, Li et al. checked against ours. | 2026-12-30 |
| [axi-shell.md](axi-shell.md) | SmartConnect topology before and after M4 (switchboard on `ui_clk`), outstanding-transaction limits with the M3/M4 verdict, and the AXI address map around the engine. | 2026-12-30 |
| [build-box.md](build-box.md) | seattle-4: i7-12700, 2 × 16 GB DDR5-4800 (70 GB/s measured), FPGA on root port 00:01.0, GPU removed 2026-12-25, services (fwe-serve, fwe-box), Vivado 2026.1 build 6511674 BASIC licence, memory/jobs table for builds. | 2026-12-30 |
| [gpu-3050.md](gpu-3050.md) | Historical: the RTX 3050 6 GB that was in seattle-4 until 2026-12-25; specs and its role in the M1 to M4 production decode measurements. | 2026-12-30 |
| [formats.md](formats.md) | IQ4_XS and trellis candidates (CPTC, QTIP, XOR-Trellis, IQ*_KT): decode cost per lane and per beat, CPU references, stated quality; the compressibility dead end. | 2026-12-10 |

Not written yet: `dgx-spark.md` (no facts recorded in any session yet).
