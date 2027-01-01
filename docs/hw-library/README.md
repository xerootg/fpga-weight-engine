# Hardware knowledge library

Facts about the hardware this project runs on, each tagged with where it came from. Read by humans and by other
agent sessions, which see only the remote repository, so it is pushed with each batch of work even when incomplete.

## Conventions

- One file per subject. This index lists each file with a one-sentence summary and the date it last changed; keep it
  current.
- Every number carries an inline source tag:
  - `[measured: <log file or command>, <date>]`: our own runs and builds, including values read from generated IP;
  - `[datasheet: <doc ID and section>]`: published external sources listed in [references.md](references.md):
    vendor documents, papers (by arXiv ID) and upstream code;
  - `[assumption: <why>]`: unverified.
- If a measurement contradicts a datasheet, keep both and note the difference.
- Record negative results and dead ends: what was tried, what happened, why it was dropped.
- Vendor documents are referenced, never copied: redistribution is restricted. Keep quotations short.

## Files

| File | Summary | Updated |
|---|---|---|
| [references.md](references.md) | Vendor documents, papers and upstream code (ID, version, link), and the build artifacts cited throughout. | 2026-12-10 |
| [ku5p-die.md](ku5p-die.md) | XCKU5P resources, -2 Fmax limits, DSP48E2 SIMD and pattern-detector rules, BRAM/URAM features, the single CMAC. | 2026-12-10 |
| [board.md](board.md) | The XCKU5P single-QSFP board: DDR4 parts, PCIe quads (Gen3 x8 in CPU root port `00:01.0`, earlier Gen3 x4 in PCH `00:1c.0`), GTY Quad 227 `100G` QSFP28 + 3.3V SFF-8636 pin map, QSPI/`ICAPE3` reload overview, and the xdma `preadv` kernel-panic bug. | 2026-12-31 |
| [qspi-icap-hotreload.md](qspi-icap-hotreload.md) | Userspace `MT25QU128` QSPI flasher, zero-reboot `ICAPE3` `IPROG` PCIe hot-reload (`1.98 s` end-to-end), unified M8/M9 `BAR0`/`BAR4` register map (including `100G` Remote Worker Bridge), GTY RX gearbox sync, Linux `pcieport` runtime-PM & AER rules, and Vivado 2026.1 lessons. | 2027-01-01 |
| [mig-ddr4.md](mig-ddr4.md) | The MIG as built (address map, ordering, timing, refresh), measured 72% read efficiency, the BURST=128 dead end, Li et al.'s techniques checked against ours, open causes (engine credit loop not yet ruled out). | 2026-12-10 |
| [axi-shell.md](axi-shell.md) | SmartConnect topology, outstanding-transaction limits and the AXI address map around the engine. | 2026-12-10 |
| [build-box.md](build-box.md) | seattle-4: i7-12700, 2 × 16 GB DDR5-4800 (70 GB/s measured), services, build timing. | 2026-12-10 |
| [gpu-3050.md](gpu-3050.md) | The RTX 3050 6 GB in seattle-4: specs and its role in production decode. | 2026-12-10 |
| [formats.md](formats.md) | IQ4_XS and trellis candidates (CPTC, QTIP, XOR-Trellis, IQ*_KT): decode cost per lane and per beat, CPU references, stated quality; the compressibility dead end. | 2026-12-10 |

Not written yet: `dgx-spark.md` (no facts recorded in any session yet).
