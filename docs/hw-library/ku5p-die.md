# XCKU5P die: hard blocks, limits, what we use

Part: **xcku5p-ffvb676-2-i** (Kintex UltraScale+, speed grade -2, industrial, VCCINT 0.85 V)
[measured: part string in `~/fpga-build/fwe/build.log` on seattle-4, 2026-12-10].

Source tags: `[datasheet: …]` cites a document in [references.md](references.md); `[measured: …]` is a log or
report from our own builds or runs; `[assumption: …]` is not verified.

## Resources

| Resource | KU5P | Used by the M1 build |
|---|---|---|
| CLB LUTs | 216,960 [datasheet: DS890 v4.10 Table 9] | 58,851, 27% [measured: `util.rpt`, `fwe` build 2026-12-09] |
| CLB flip-flops | 433,920 [datasheet: DS890 Table 9] | |
| Distributed RAM | 6.1 Mb [datasheet: DS890 Table 9] | |
| Block RAM | 480 × 36 Kb = 16.9 Mb [datasheet: DS890 Table 9] | 94 tiles, 20% [measured: `util.rpt`, 2026-12-09] |
| UltraRAM | 64 × 288 Kb = 18.0 Mb [datasheet: DS890 Table 9] | **0** [measured: `util.rpt`, 2026-12-09] |
| DSP48E2 | 1,824 [datasheet: DS890 Table 9] | 34, 2% [measured: `util.rpt`, 2026-12-09] |
| CMTs (1 MMCM + 2 PLLs each) | 4 [datasheet: DS890 Table 9] | |
| GTY transceivers, 32.75 Gb/s | 16 [datasheet: DS890 Table 9] | 8 for PCIe (quads 225, 226) [measured: fpga_sio `XCKU5P_SINGLE_QSFP/constraints/pcie.xdc`] |
| PCIE4 block (Gen3 x16) | 1 [datasheet: DS890 Table 9] | XDMA, configured Gen3 x8; trains x4 in the build box, see [board.md](board.md) |
| 100G Ethernet MAC with RS-FEC (CMAC) | **1** [datasheet: DS890 Table 9] | 0 |
| 150G Interlaken | 0 [datasheet: DS890 Table 9] | |

GTY rate by package: DS890 Table 9 note 3 limits SFVB784 to 12.5 Gb/s and FFVA676, FFVD900 and FFVA1156 to
16.3 Gb/s. **FFVB676 is not in that list**, so the full 32.75 Gb/s applies, enough for 4 × 25.78 Gb/s CAUI-4
[datasheet: DS890 Table 9 note 3].

Reading DS890 Table 9: the PDF table extracts column-wise. The KU5P column was decoded by grouping 8 values per
device in the transceiver and hard-IP rows and cross-checked against KU15P's 4 CMACs and KU3P's 0.

## Clock limits for -2 at 0.85 V

| Block | Fmax | Condition | Source |
|---|---|---|---|
| DSP48E2 | 775 MHz | all registers used | [datasheet: DS922, DSP48 slice switching characteristics] |
| DSP48E2 | 687 MHz | with the pattern detector | [datasheet: DS922, same table] |
| DSP48E2 | 544 MHz | two-register multiply without MREG | [datasheet: DS922, same table] |
| Block RAM | 738 MHz | WRITE_FIRST or NO_CHANGE; FIFO without ECC | [datasheet: DS922, block RAM and FIFO switching characteristics] |
| Block RAM | 637 MHz | READ_FIRST, or ECC without pipeline | [datasheet: DS922, same table] |
| UltraRAM | 600 MHz | output register (OREG_B) on | [datasheet: DS922, UltraRAM switching characteristics] |
| UltraRAM | 500 MHz | no output register, no ECC | [datasheet: DS922, same table] |
| UltraRAM | 400 MHz | no output register, ECC on | [datasheet: DS922, same table] |
| Global clock tree (BUFG, BUFGCE_DIV) | 775 MHz | | [datasheet: DS922, global clock switching characteristics] |

These are primitive limits; fabric logic between primitives closes lower. The M1 engine closed at 333.25 MHz with
WNS +0.19 ns (BURST=64) [measured: `timing.rpt`, 2026-12-09] and +0.128 ns (BURST=128)
[measured: `~/fpga-build/fwe-b128/build.log`, 2026-12-10].

## DSP48E2

All from [datasheet: UG579 v1.11, chapter 2 and the attribute tables] unless tagged otherwise.

- **SIMD adder.** `USE_SIMD` = `ONE48` (default, not SIMD), `TWO24` or `FOUR12`. The 48-bit adder splits into 2 × 24 or
  4 × 12 bits with the carry chain broken between segments. SIMD requires `USE_MULT = NONE`: no multiplier.
  Segmentation is static (an attribute). The operation (`ALUMODE`, `OPMODE`) is dynamic but shared by all segments.
- **Per-segment carry-out** (`CARRYOUT[3:0]`): `FOUR12` gives one per 12-bit lane (P[11:0] → CO[0], P[23:12] → CO[1],
  P[35:24] → CO[2], P[47:36] → CO[3]); `TWO24` gives CO[1] for P[23:0] and CO[3] for P[47:24] [datasheet: UG579 Table 2-9].
  **CARRYOUT is valid only for a two-input add/subtract or a one-input accumulate** (`P ± A:B`, `P ± C`). It is not
  valid for three- or four-input forms (`A:B + C + PCIN`, `P + A:B + C`) or when the multiplier is used
  [datasheet: UG579, CARRYOUT description before Table 2-9].
- **Inputs to a SIMD add:** A:B (48 bits, split into lanes), C (48 bits), P feedback, PCIN cascade. The guide
  describes two segments of dual, ternary or quad adders with 24-bit inputs for TWO24 [datasheet: UG579, SIMD mode
  section]. PCOUT → PCIN cascades SIMD sums slice to slice.
- **Pattern detector:** one per slice. `PATTERNDETECT = AND over bits of ((P == PATTERN) | MASK)`, plus
  `PATTERNBDETECT` for the complement; pattern and mask come from attributes or the C input; same-cycle as P
  [datasheet: UG579, pattern detect logic]. It is a single 48-bit compare, not one per SIMD lane. Masking all but one
  lane watches one lane. UG579 does not say whether it works in SIMD mode [assumption: it does, because it only sees
  the P bus; check in simulation with the unisim DSP48E2 model before relying on it].
- **Auto-reset** (`AUTORESET_PATDET`) clears the whole P register, so it cannot wrap a single SIMD lane
  [datasheet: UG579 attribute table, AUTORESET_PATDET].
- Using it as a terminal count: preload a lane with 2^12 − N (or 2^24 − N); that lane's CARRYOUT fires after N
  increments. This is a valid two-input form [datasheet: UG579 Table 2-9 conditions; the trick itself is our
  inference].
- Fmax 775 MHz with all registers, 687 MHz with the pattern detector (table above).
- Synthesis inference of SIMD: [assumption: Vivado can infer SIMD adders from RTL with the `use_dsp = "simd"`
  attribute (UG901); not checked yet. The fallback is instantiating DSP48E2 directly].

## Block RAM

- 480 × RAMB36E2 (each splits into 2 × RAMB18E2), true dual-port, up to 72-bit wide in simple dual-port mode
  [datasheet: DS890 Table 9; UG573, block RAM resources].
- Fmax 738 MHz (WRITE_FIRST, NO_CHANGE) or 637 MHz (READ_FIRST) at -2 (table above).

## UltraRAM

All from [datasheet: UG573, UltraRAM resources] unless tagged.

- 288 Kb per block, **fixed 4K × 72**; "single port width of x72", so no aspect ratios other than 4K × 72.
- **Two ports, one read or one write per port per cycle, single clock.** Internally single-ported cells execute port A
  then port B in one cycle.
- **No initialisation:** contents power up as zeros and there is no INIT attribute. Tables must be written at
  runtime by the design.
- 16 UltraRAMs per clock-region column, with dedicated cascade routing inside the column; up to 4 pipeline stages per
  port; ECC (SECDED) on both ports.
- Fmax 600 MHz with OREG_B at -2 (table above).

## CMAC (integrated 100G Ethernet)

- **The KU5P has one** [datasheet: DS890 Table 9, "100G Ethernet w/RS-FEC" row].
- The subsystem core is "provided at no additional cost" with Vivado, with a no-charge licence key; the built-in
  RS-FEC needs no extra licence; AN/LT (for KR4/CR4) is licensed separately [datasheet: PG203, licensing and
  ordering].
- Lane placement for CAUI-4: the 4 GTYs must be contiguous, **from one GTY quad**, in the CMAC's horizontal clock
  region or up to two regions above or below [datasheet: PG203, CMAC/GT selection rules].
- Whether the board's QSFP28 can reach it depends on the CMAC site's clock region and on which quad the QSFP is
  wired to; see [board.md](board.md). The Vivado site query is in progress.

## Dead ends and open questions

- The v2.3 PDF of PG203 predates the KU5P and has no KU5P site table; the current HTML edition has no per-device table
  either. The CMAC site has to come from Vivado's device model.
