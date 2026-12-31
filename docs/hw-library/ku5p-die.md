# XCKU5P die: hard blocks, limits, what we use

Part: **xcku5p-ffvb676-2-i** (Kintex UltraScale+, speed grade -2, industrial, VCCINT 0.85 V)
[measured: part string in every build log on seattle-4, re-checked 2026-12-30; datasheet: DS922 v1.18 column
headers "0.85 V: -2, -1" for the voltage].

Source tags: `[datasheet: …]` cites a document in [references.md](references.md); `[measured: …]` is a log or
report from our own builds or runs; `[assumption: …]` is not verified. Fact check 2026-12-30: every DS890 and DS922
number below was compared with DS890 v4.10 and DS922 v1.18; corrections are marked "(corrected 2026-12-30)". A second
round checked every UG579 v1.11, UG573 v1.14 and PG203 v3.1 claim against the PDFs: all matched; the page cites below
are from that round.

## Resources

| Resource | KU5P | M1 build (from m1-hw-integration.md §11, not re-verified) | m4-fix build (2026-12-19) | m6-uram-bar (2026-12-28) |
|---|---|---|---|---|
| CLB LUTs | 216,960 [datasheet: DS890 v4.10 Table 9 p.10] | 58,851, 27% | 106,061, 48.89% | 110,305, 50.84% |
| CLB flip-flops | 433,920 [datasheet: DS890 Table 9 p.10] | | 97,919, 22.57% | 111,308, 25.65% |
| Distributed RAM | 6.1 Mb [datasheet: DS890 Table 9 p.10] | | | |
| Block RAM | 480 × 36 Kb = 16.9 Mb [datasheet: DS890 Table 9 p.10] | 94 tiles, 20% | 138 tiles, 28.75% | 154 tiles, 32.08% |
| UltraRAM | 64 × 288 Kb = 18.0 Mb [datasheet: DS890 Table 9 p.10] | **0** | 0 | **64 of 64, 100%** (the 2 MiB BAR4 window) |
| DSP48E2 | 1,824 [datasheet: DS890 Table 9 p.10] | 34, 2% | 118, 6.47% | 118, 6.47% |
| CMTs (1 MMCM + 2 PLLs each) | 4 [datasheet: DS890 Table 9 p.10] | | | |
| GTY transceivers, **28.21 Gb/s at -2** (the build part; the speed grade of our unit is unverified, see KNOWLEDGE-INDEX gap A1; corrected 2026-12-30; 32.75 Gb/s is the -3 / 0.90 V figure, -1 = 25.785) | 16 [datasheet: DS890 Table 9 p.10; rate: DS922 v1.18 Table 64 p.54 FGTYMAX] | 8 for PCIe (quads 225, 226) [measured: fpga_sio `pcie.xdc`] | 8 GTYE4_CHANNEL, 2 GTYE4_COMMON | 8 / 2 |
| PCIE4 block (Gen3 x16) | 1 [datasheet: DS890 Table 9 p.10] | XDMA, configured Gen3 x8; **trained x4 in the old chipset slot, x8 since 2026-12-25** (corrected 2026-12-30), see [board.md](board.md) | PCIE40E4 1 of 1 | 1 of 1 |
| 100G Ethernet MAC with RS-FEC (CMAC) | **1** [datasheet: DS890 Table 9 p.10] | 0 | 0 | 0 |
| 150G Interlaken | 0 [datasheet: DS890 Table 9 p.10] | | | |

Column sources: M1 from m1-hw-integration.md §11 (2026-12-09 `util.rpt`; the box file it cites has since been
overwritten by the M2 build, so these three numbers cannot be re-read); m4-fix and m6-uram-bar from the archived
`util.rpt`/`utilization.rpt` on the box, copied into [measurements.md](measurements.md)
[measured: `archive/m4-fix-wns0.051/util.rpt`, `archive/m6-uram-bar/utilization.rpt`, 2026-12-30]. Timing endpoints:
m4-fix 271,411 setup endpoints, m6 318,950.

GTY rate by package: DS890 Table 9 note 3 limits SFVB784 to 12.5 Gb/s and FFVA676, FFVD900 and FFVA1156 to
16.3 Gb/s. **FFVB676 is not in that list**, so the full speed-grade rate applies: 28.21 Gb/s for -2 (25.785 if the unit turns out to be -1, gap A1), enough for
4 × 25.78 Gb/s CAUI-4 [datasheet: DS890 Table 9 note 3 p.10; DS922 Table 64 p.54] (corrected 2026-12-30 from
"32.75").

## Clock limits for -2 at 0.85 V

[datasheet: DS922 v1.18; table and page numbers added 2026-12-30, all values re-checked and matching]

| Block | Fmax | Condition | Source |
|---|---|---|---|
| DSP48E2 | 775 MHz | all registers used (FMAX) | [datasheet: DS922 Table 36 p.35] |
| DSP48E2 | 687 MHz | with the pattern detector (FMAX_PATDET) | [datasheet: DS922 Table 36 p.35] |
| DSP48E2 | 544 MHz | two-register multiply without MREG (FMAX_MULT_NOMREG) | [datasheet: DS922 Table 36 p.35] |
| Block RAM | 738 MHz | WRITE_FIRST or NO_CHANGE (FMAX_WF_NC); FIFO without ECC (FMAX_FIFO) | [datasheet: DS922 Table 33 p.33] |
| Block RAM | 637 MHz | READ_FIRST (FMAX_RF), or ECC without pipeline (FMAX_ECC) | [datasheet: DS922 Table 33 p.33] |
| UltraRAM | 600 MHz | output register (OREG_B) on (FMAX) | [datasheet: DS922 Table 34 p.34] |
| UltraRAM | 500 MHz | no output register, no ECC (FMAX_NOPIPELINE) | [datasheet: DS922 Table 34 p.34] |
| UltraRAM | 400 MHz | no output register, ECC on (FMAX_ECC_NOPIPELINE) | [datasheet: DS922 Table 34 p.34] |
| Global clock tree (BUFG, BUFGCE_DIV) | 775 MHz | | [datasheet: DS922 Table 37 p.35, clock buffers] |
| DDR4 component, single rank | 2666 MT/s (-2), 2400 MT/s (-1) | 0.85 V | [datasheet: DS922 Table 27 p.21] |

These are primitive limits; fabric logic between primitives closes lower. The M1 engine closed at 333.25 MHz with
WNS +0.191 ns (BURST=64, `burst64-3e068db`) [measured: build log on the box, re-checked 2026-12-30] and +0.128 ns
(BURST=128) [measured: `fwe-b128` build log, 2026-12-10, not re-read]. Later builds: m3 +0.054, m3fix +0.037,
m4-counters +0.044, m4-fix +0.051, m5-ddr4-bar +0.045, m6-uram-bar +0.032 ns, all with WHS +0.010 ns
[measured: archived `timing.rpt` files, 2026-12-30; full table in [measurements.md](measurements.md)].

## DSP48E2

All from [datasheet: UG579 v1.11, chapter 2 and the attribute tables p.56; checked 2026-12-30, all match] unless tagged
otherwise. The slice is a 27 × 18 two's-complement multiplier with a 48-bit ALU [datasheet: UG579 v1.11 p.9, p.15, p.20].

- **SIMD adder.** `USE_SIMD` = `ONE48` (default, not SIMD), `TWO24` or `FOUR12`. The 48-bit adder splits into 2 × 24 or
  4 × 12 bits with the carry chain broken between segments. SIMD requires `USE_MULT = NONE`: no multiplier.
  Segmentation is static (an attribute). The operation (`ALUMODE`, `OPMODE`) is dynamic but shared by all segments
  [datasheet: UG579 v1.11 p.40-41 "SIMD Mode"; USE_SIMD attribute p.56].
- **Per-segment carry-out** (`CARRYOUT[3:0]`): `FOUR12` gives one per 12-bit lane (P[11:0] → CO[0], P[23:12] → CO[1],
  P[35:24] → CO[2], P[47:36] → CO[3]); `TWO24` gives CO[1] for P[23:0] and CO[3] for P[47:24] [datasheet: UG579 v1.11 Table 2-9 p.35].
  **CARRYOUT is valid only for a two-input add/subtract or a one-input accumulate** (`P ± A:B`, `P ± C`). It is not
  valid for three- or four-input forms (`A:B + C + PCIN`, `P + A:B + C`) or when the multiplier is used
  [datasheet: UG579 v1.11 p.35, "CARRYCASCOUT and CARRYOUT Ports", the paragraph above Table 2-9].
- **Inputs to a SIMD add:** A:B (48 bits, split into lanes), C (48 bits), P feedback, PCIN cascade. The guide
  describes two segments of dual, ternary or quad adders with 24-bit inputs for TWO24 [datasheet: UG579 v1.11 p.41
  bullets; Figure 2-14 p.40]. PCOUT → PCIN cascades SIMD sums slice to slice.
- **Pattern detector:** one per slice. `PATTERNDETECT = AND over bits of ((P == PATTERN) | MASK)`, plus
  `PATTERNBDETECT` for the complement; pattern and mask come from attributes or the C input; same-cycle as P
  [datasheet: UG579 v1.11 p.36 "PATTERNDETECT and PATTERNBDETECT Logic"; p.41 "Pattern Detect Logic"]. It is a single 48-bit compare, not one per SIMD lane. Masking all but one
  lane watches one lane. UG579 does not say whether it works in SIMD mode [assumption: it does, because it only sees
  the P bus; check in simulation with the unisim DSP48E2 model before relying on it].
- **Auto-reset** (`AUTORESET_PATDET`) clears the whole P register, so it cannot wrap a single SIMD lane
  [datasheet: UG579 v1.11 p.56, pattern detector attributes, AUTORESET_PATDET].
- Using it as a terminal count: preload a lane with 2^12 − N (or 2^24 − N); that lane's CARRYOUT fires after N
  increments. This is a valid two-input form [datasheet: UG579 v1.11 p.35 conditions; the trick itself is our
  inference].
- Fmax 775 MHz with all registers, 687 MHz with the pattern detector (table above) [datasheet: DS922 Table 36 p.35].
- Synthesis inference of SIMD: [assumption: Vivado can infer SIMD adders from RTL with the `use_dsp = "simd"`
  attribute (UG901); not checked yet. The fallback is instantiating DSP48E2 directly].

## Block RAM

- 480 × RAMB36E2 [datasheet: DS890 Table 9 p.10, matches] (each splits into 2 × RAMB18E2), true dual-port, up to
  72-bit wide in simple dual-port mode [datasheet: UG573 v1.14 p.5-6; p.29 (RAMB36E2 SDP port width x64 or x72);
  checked 2026-12-30].
- Fmax 738 MHz (WRITE_FIRST, NO_CHANGE) or 637 MHz (READ_FIRST) at -2 (table above) [datasheet: DS922 Table 33 p.33].

## UltraRAM

All from [datasheet: UG573 v1.14, UltraRAM resources p.89-92; checked 2026-12-30, all match] unless tagged.

- 288 Kb per block, **fixed 4K × 72**; "single port width of x72", so no aspect ratios other than 4K × 72
  [datasheet: UG573 v1.14 p.89 summary, p.90 key features].
- **Two ports, one read or one write per port per cycle, single clock.** Internally single-ported cells execute port A
  then port B in one cycle [datasheet: UG573 v1.14 p.89].
- **No initialisation:** contents power up as zeros and there is no INIT attribute. Tables must be written at
  runtime by the design [datasheet: UG573 v1.14 p.90].
- 16 UltraRAMs per clock-region column, with dedicated cascade routing inside the column; up to 4 pipeline stages per
  port; ECC (64-bit SECDED) on both ports [datasheet: UG573 v1.14 p.89-90; comparison table p.92].
- Fmax 600 MHz with OREG_B at -2 (table above) [datasheet: DS922 Table 34 p.34].
- In use: the M6 URAM-BAR design instantiates all 64 (`URAM288`, 2.00 MiB as 64 × 4K × 72 with 64 data bits used)
  behind BAR4 and at AXI 0x8000_0000, and the 2 MiB cross-port write/read test passed bit-exact
  [measured: `utilization.rpt` in the m6 archive, 2026-12-30; flash-script assertions 2026-12-28].

## CMAC (integrated 100G Ethernet)

- **The KU5P has one** [datasheet: DS890 Table 9 p.10, "100G Ethernet w/RS-FEC" row; matches].
- The subsystem core is "provided at no additional cost" with Vivado, with a no-charge licence key; the built-in
  RS-FEC needs no extra licence; AN/LT (for KR4/CR4) is licensed separately [datasheet: PG203 v3.1 "Licensing and
  Ordering" p.8-9 and note 1 p.9; checked 2026-12-30].
- Lane placement for CAUI-4: the 4 GTYs must be contiguous, **from one GTY quad**, in the CMAC's horizontal clock
  region or up to two regions above or below, and within one SLR [datasheet: PG203 v3.1 "Transceiver Selection
  Rules" p.86-87; checked 2026-12-30].
- Whether the board's QSFP28 can reach it depends on the CMAC site's clock region and on which quad the QSFP is
  wired to; see [board.md](board.md): CMACE4_X0Y0 is in X3Y3, the same region as quad 227.

## Dead ends and open questions

- The v2.3 PDF of PG203 predates the KU5P and has no KU5P site table; the HTML edition of 2026-12-10 had no
  per-device table either. The CMAC site came from Vivado's device model (board.md). The 2026-12-30 check of PG203
  v3.1 covered the licensing and transceiver-selection text (p.8-9, p.86-87); whether v3.1 has a per-device site
  table was not looked for.
- Dropped 2026-12-30: an earlier method note here said DS890 Table 9 "extracts column-wise" from the PDF and had
  to be decoded by grouping values; the v4.10 PDF read with `pdftotext -layout` gives the KU5P column directly and
  every value above matched.
- GTY line rate: UG578 v1.4 p.24 also treats 28.21 Gb/s as the UltraScale+ rate threshold, consistent with the
  DS922 -2 figure [datasheet: UG578 v1.4 p.24].
