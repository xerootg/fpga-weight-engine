# XCKU5P custom board: maximum DDR4, and the standalone multi-die blade

Written 2026-12-30 for the owner's plan to lay out a custom board around the XCKU5P (Kintex UltraScale+,
the largest device in the free Vivado 2026.1 Basic tier) and have a turnkey house such as JLCPCB fabricate and
assemble it. The question was "how much DDR4 can we electrically use", and during the study the target grew
into a standalone blade with several XCKU5P, laptop SO-DIMMs, on-board M.2 NVMe and a 100G link back to the
XCKU5P card already in the host. Both are answered here.

Source tags follow the rest of `docs/hw-library`: `[datasheet: …]` is an AMD, JEDEC or vendor document (doc,
version, table or page); `[measured: Vivado 2026.1 probe]` is what the Vivado 2026.1 DDR4 IP (`xilinx.com:ip:ddr4:2.2`,
PG150 v1.4) or the device database actually accepted on the bench box in a projectless in-memory run (scripts in
`hw/scripts/ku5p-board-probe/`); `[market: …]` is a distributor or manufacturer page seen on 2026-12-30;
`[assumption: …]` is not verified. Derived numbers (GB/s, GiB, byte groups, configuration times) are recomputed by
`hw/scripts/ku5p-board-probe/tables.py`; IP outputs in §10 are transcribed from the probe logs, which are not shipped; re-run the scripts to regenerate them
(one definition per metric), not typed by hand. Peak GB/s means data bits × transfer rate, decimal gigabytes;
the measured MIG read efficiency on the current board is 72% of that ([mig-ddr4.md](hw-library/mig-ddr4.md)).

## 0. Answers first

Three premises in the brief were wrong, and they change the design:

1. **Every XCKU5P package has the same four full HP banks (64, 65, 66, 67, 52 I/O each, 208 HP I/O).** FFVB676
   does not have three. Packages differ only in HD banks (FFVA676 48, FFVB676 72, SFVB784 96, FFVD900 96) and in
   GTY line-rate caps. So the DDR4 budget is identical across packages, and FFVD900 buys nothing for memory
   [measured: Vivado 2026.1 device database, all four packages] [datasheet: DS890 v4.10 Table 10; UG575 v1.23 Table 1-5 and Table 1-9].
2. **Clamshell is not dual rank.** PG150: "Only DDR4 single Rank components are supported with this feature."
   It places the same single rank on both PCB sides with address mirroring and spends one extra CS pin. Same device
   count, same capacity, same speed (Vivado accepted the same 750 ps minimum period with Clamshell on and off)
   [datasheet: PG150 v1.4 pp. 83-84] [measured: Vivado 2026.1 probe].
3. **16 Gb is the largest monolithic DDR4 die.** Every "32 Gb" DDR4 package is two dies: TwinDie x4/x8 = two
   ranks (two CS), TwinDie x16 = one rank, 3DS = logical ranks on C[1:0] [datasheet: JESD79-4D scope 2 Gb to 16 Gb; Micron 32Gb TwinDie and 3DS datasheets]. A single-rank 64-bit soldered row therefore tops out at 16 GiB.

The ceiling, per XCKU5P, through one MIG controller (3 of the 4 HP banks):

| Question | Answer per die | Source |
|---|---|---|
| Largest capacity the controller can address | **128 GiB** (AXI address width 37 bits, PG150's maximum). Reached with one 128 GB 3DS RDIMM (2S2Rx4) at DDR4-2133, or one 128 GB 4Rx4 LRDIMM at DDR4-2400. | [datasheet: PG150 v1.4 Table 59] [measured: Vivado 2026.1 probe, both parts validate] |
| Highest bandwidth | **21.3 GB/s**: 64-bit DDR4-2666, single-rank components, 16 GiB with 16 Gb x8 dies | [datasheet: DS922 v1.18 Table 27] [measured: 750 ps accepted] |
| Owner's choice: one laptop SO-DIMM | **32 GiB at 17.1 GB/s** (2Rx8 16 Gb, DDR4-2133 is the 2-rank DIMM limit) | [datasheet: DS922 Table 27] [measured: 938 ps minimum accepted] |
| Two SO-DIMM slots | **64 GiB at 12.8 GB/s** (2R + 2R = 4 ranks, DDR4-1600) | [datasheet: DS922 Table 27 note 5] [measured: custom 32 GB 2Rx8 part, dual slot, AXI 36, min 1250 ps; §10.3] |
| Soldered BGA (JLCPCB SMT) | 16 GiB at 21.3 GB/s single rank; 32 GiB at 17.1 GB/s with 32 Gb TwinDie x8 (two ranks, 2133) | §3 |
| 80-bit interface | **Not offered** for XCKU5P in Vivado 2026.1: valid data widths are 8, 16, 32, 64, 72 | [measured: Vivado 2026.1 probe] |
| Two controllers on one die | Yes, 16 byte groups allow 64-bit + 16-bit or 2 × 32-bit, never 2 × 64-bit | §5 [calc: pin-group arithmetic; a two-controller instantiation was not probed] |

The blade (§8): four XCKU5P-2FFVB676, one or two SO-DIMM sockets each, one M.2 NVMe per die on the PCIe hard block
as a Gen3 x4 root port, two on-board 100G Aurora links per die forming a ring, one 100GbE QSFP28 per die (a one-die board adds a second cage for the Aurora chain link, §8.2), no CPU on the
board, tethered by one 100G cable to the XCKU5P card in the host. Aggregate with four dies and one 32 GB stick
each: 128 GiB and 68.3 GB/s; with two sticks each: 256 GiB and 51.2 GB/s; a used Alveo U200 / BCU1525 is
64 GiB and 76.8 GB/s (§8.1). The single biggest line in the BOM is the FPGA itself: XCKU5P-2FFVB676E is about
$2,900 to $3,000 new at distributors [market: Digi-Key 6797923, Octopart, 2026-12-30], so §8.9 recommends a
one-die first spin.

## 1. The XCKU5P by package

[measured: Vivado 2026.1 `open_io_design` on each part, bank and site enumeration] unless tagged.

| Package | Body, pitch | HP banks (52 I/O each) | HD banks (24 I/O each) | GTY | GTY line-rate cap | PCIE4 / CMAC |
|---|---|---|---|---|---|---|
| FFVB676 | 27 × 27 mm, 1.0 mm | 64, 65, 66, 67 = 208 | 84, 86, 87 = 72 | 16 (quads 224-227) | none: 28.21 Gb/s at -2, 25.785 at -1, 32.75 at -3 | 1 / 1 |
| FFVD900 | 31 × 31 mm, 1.0 mm | same 208 | 84-87 = 96 | 16 | **16.3 Gb/s** | 1 / 1 |
| FFVA676 | 27 × 27 mm, 1.0 mm | same 208 | 84, 85 = 48 | 16 | **16.3 Gb/s** | 1 / 1 |
| SFVB784 | 23 × 23 mm, 0.8 mm | same 208 | 84-87 = 96 | 16 | **12.5 Gb/s** | 1 / 1 |

Package sizes [datasheet: UG575 v1.23 Table 1-1]. Rate caps verbatim: "GTY transceiver line rates are package
limited: SFVB784 and SFRB784 to 12.5 Gb/s; FFVA676, FFVD900, FFVA1156, and FFRA1156 to 16.3 Gb/s"
[datasheet: DS922 v1.18 Table 64 note 1; DS890 v4.10 Table 9 note 3]. Each HP bank has 56 package pins: 52 I/O in
four byte groups of 13 (pins N0-N12), one VRP, one VREF, plus power; 8 pins per bank are global-clock capable and
the DBC/QBC strobe pairs sit on N0/N1 and N6/N7 of each group [measured: pin-function census per bank].
Each XCKU5P has 4 CMTs (4 MMCM), one PCIE40E4 (site X0Y0, clock region X3Y0, next to quad 224) and one CMACE4
(X0Y0, region X3Y3, next to quad 227) [measured: site query] [datasheet: UG575 Fig. 1-87].

**Cross-check against the owner's DS890 v4.10 PDF (2026-12-30):** Table 9 KU5P column = 208 HP, 96 HD max, 4 CMTs,
16 GTY, 1 PCIE4, 1 × 100G Ethernet with RS-FEC; Table 10 rows SFVB784 96/208, FFVA676 48/208, FFVB676 72/208,
FFVD900 96/208 (HD, HP), GTY 16 in each; note 3 is the rate-cap sentence above. All match the Vivado census.

**Footprint-compatible upgrade path.** DS890 note: "Packages with the same last letter and number sequence, e.g.,
B676, are footprint compatible with all other UltraScale architecture-based devices with the same sequence"
[datasheet: DS890 v4.10 Table 10 note 4; Table 6 note 3]. On a B676 footprint that is the KU3P (cheaper, 162,720 LUTs,
same 208 HP / 72 HD / 16 GTY, same rate) and the Artix UltraScale+ AU10P/AU15P/AU20P/AU25P (AU25P FFVB676: 208 HP,
72 HD, 12 GTY, 1 PCIE4; AU10P/AU15P carry PCIE4C with Gen4 x8 but only 156 HP and GTH 16.3 Gb/s)
[datasheet: DS890 v4.10 Tables 5-6]. So the same PCB can take a KU3P or AU25P as a cheaper build, keeping the
64-bit SO-DIMM (three HP banks) but losing one GTY quad on the Artix parts. **There is no upward path:** the new
Kintex UltraScale+ Gen 2 family (2KU030P/040P/050P, DS890 Tables 11-12) uses XP5IO banks with hard memory
controllers and comes only in SFVF900 (25 × 25, 0.8 mm) and SSVA1440, neither B676-compatible; KU9P and up
start at FFVD900/FFVE900 and have GTH only (16.3 Gb/s) or need bigger packages. A Gen 2 board would be a new
layout, and Vivado Basic-tier coverage of Gen 2 is unverified [assumption].

**Consequence for 100G.** CAUI-4 needs 4 × 25.78125 Gb/s. Only FFVB676 can run it; FFVD900 and FFVA676 stop at
16.3 Gb/s (four lanes = 65 Gb/s), SFVB784 at 12.5 Gb/s. The blade must be FFVB676, speed grade -2 or -1 (-1 is
exactly at the limit, 25.785 Gb/s). This matches the two cards already in the bench box
([board.md](hw-library/board.md), QSFP28 on quad 227 is an assumption there until an IBERT loopback runs).

## 2. What the Vivado 2026.1 DDR4 IP accepts on XCKU5P

All rows [measured: Vivado 2026.1 probe on xcku5p-ffvb676-2-e, `ddr4:2.2`, `validate_ip`] unless tagged.

| Setting | Accepted on XCKU5P | Note |
|---|---|---|
| Memory type | Components, SODIMMs, UDIMMs, RDIMMs, LRDIMMs | |
| Data width, components | 8, 16, 32, 64, 72 (x8 and x16); x4 components 8-32 only and no AXI [rules: the IP's own custom-part rule set, which Vivado echoes on a bad CSV; x4 not validated, §10.2] | 80 is rejected even though PG150 lists 80 for components in general [datasheet: PG150 v1.4 p. 18] |
| Data width, modules | 64, 72 | |
| Ranks | components 1 (or 2 for TwinDie parts), DIMMs 1 or 2, LRDIMM 2 or 4 | PG150 Table 116: no quad-rank DDR4 RDIMM; LRDIMM 4R allowed [datasheet: PG150 v1.4 pp. 236-238] |
| Dual slot | SODIMM/UDIMM/RDIMM with 1R or 2R modules; LRDIMM 4R dual slot on UltraScale+ | §4.3 for the measured result |
| Clamshell | Components, single rank only; CS width becomes 2, rank width stays 1 | capacity unchanged |
| 3DS | RDIMM with StackHeight 2 or 4; `ddr4_c[1:0]` pins added; AXI width grows by log2(stack) | 128 GB M393AAK40B41-CTC: AXI 37 bits |
| Row / address bits | row 14-18; A17 (18 address pins) only for x4 devices | 16 Gb x4 needs 18 rows; x8/x16 16 Gb need 17 [rules: IP custom-part rule set; the row-18 RDIMM and LRDIMM customs in §10.3 exercise it] |
| AXI address width | log2(ranks) + log2(stack) + row + col + bank + bg + log2(payload) − 3, maximum 37 = 128 GiB | [datasheet: PG150 Table 59] |
| Custom part | CSV via `C0.DDR4_CustomParts`; a 16 Gb monolithic x8 part (row 17) validates; AXI 34 bits at 64-bit = 16 GiB | no stock 16 Gb monolithic part is in the IP's list |
| Minimum period accepted | 1R components 750 ps (2666); clamshell 750; ≥ 6 TwinDie 2R components 938 (2133); 2R SODIMM/RDIMM 938; 128 GB 3DS RDIMM 938; 4R LRDIMM single slot 833 (2400) | agrees with DS922 Table 27 and its notes 2-5 |

DS922 Table 27, Kintex UltraScale+ FFV packages, DDR4, Mb/s [datasheet: DS922 v1.18 p. 21]:

| Configuration | -3 (0.90 V) | -2 (0.85 V) | -1 (0.85 V) | -2L (0.72 V) | -1L (0.72 V) |
|---|---|---|---|---|---|
| Single-rank component | 2666 | 2666 | 2400 | 2400 | 2133 |
| 1-rank DIMM (also LRDIMM 2R/4R single slot, ≤ 5 TwinDie components) | 2400 | 2400 | 2133 | 2133 | 1866 |
| 2-rank DIMM (also 1R in 2 slots, ≥ 6 TwinDie components) | 2133 | 2133 | 1866 | 1866 | 1600 |
| 4-rank DIMM (2R in 2 slots) | 1600 | 1600 | 1333 | 1333 | n/a |

SFVB784 is one step slower in every row and has no 4-rank row. Speed grade of the two bench cards is still
unverified (DNA lookup pending, see board.md); the table shows why it matters: -1 loses one speed bin everywhere.

## 3. Topology A: soldered DDR4 components (JLCPCB SMT)

Rules that bound it: at most nine components per interface; 72-bit = nine x8 or five x16 with half of one unused;
x4 components are limited to 32 bits and have no AXI; the interface must sit in one HP bank column with no bank
skipping [datasheet: PG150 v1.4 pp. 18, 113-114]. Fly-by address/command needs a far-end 39 Ω termination to VTT
and the length table covers one to nine loads [datasheet: UG583 v1.29 Table 20, Table 25].

| Configuration | Devices | GiB | Peak GB/s | MT/s | Rate source | Notes |
|---|---|---|---|---|---|---|
| 64-bit x8 16 Gb monolithic, 1 rank | 8 | 16 | 21.3 | 2666 | DS922 T27 1R component; Vivado 750 ps | custom part CSV (no stock 16 Gb mono part in the IP list) |
| 72-bit ECC x8 16 Gb monolithic, 1 rank | 9 | 16 | 21.3 | 2666 | same | nine devices = PG150 maximum [calc: 72-bit 8 Gb x8 validated at 750 ps (§10.2) + 64-bit 16 Gb x8 custom at 750 ps (§10.3); the 72-bit 16 Gb pair was not run] |
| 64-bit x8 32 Gb TwinDie (2 ranks, CS=2) | 8 | 32 | 17.1 | 2133 | DS922 T27 note 3 (≥ 6 DDP) | the only way to 32 GiB soldered; §3.1 |
| 64-bit x16 16 Gb monolithic, 1 rank | 4 | 8 | 21.3 | 2666 | DS922 T27 | fewest parts; 72-bit would need 5 with half unused |
| 64-bit x16 32 Gb TwinDie single-rank (MT40A2G16) | 4 | 16 | 19.2 | 2400 | DS922 T27 note 3 (≤ 5 DDP) | one rank, no CS cost |
| 32-bit x4 16 Gb, 1 rank | 8 | 16 | 10.7 | 2666 | DS922 T27 | no AXI; pointless here |
| Clamshell, any of the above | same | same | same | same | Vivado 750 ps | layout aid only (+1 CS pin, mirrored half) |

### 3.1 Two ranks of soldered chips

Two options exist, both verified in the IP, neither is "clamshell":

- **TwinDie packages** (MT40A2G8FSE / MT40A4G8 class): the IP's stock list carries Rank=2 component parts with CS,
  CKE, ODT and CK widths of 2 and CA mirror forced to 0 ("The valid value for CA Mirror is 0 for TwinDie Components",
  IP rule CSV). One package per byte, both ranks inside it. Six or more such packages drop the bus to 2133
  [datasheet: DS922 Table 27 note 3].
- **"Memory-down UDIMM"**: declare the soldered bus as a custom UDIMM part. Electrically a UDIMM is nothing but
  components on a fly-by bus, and the UDIMM rule set allows Rank 2 with CA mirror 1, so the second rank can be
  mirrored on the bottom side exactly like a 2Rx8 module. Result: 16 × 16 Gb x8 = 32 GiB at 2133 with ordinary
  single-die chips. [measured: Vivado 2026.1 probe, custom UDIMM 2Rx8 16 Gb validates, see §10]
  [assumption: the PHY does not care whether rank 1 sits on a module or on the board; nothing in PG150 says
  otherwise, but it has not been built].

### 3.2 Why soldered loses here anyway

- **16 Gb DDR4 is not in stock at LCSC**: zero on every Micron 16 Gb and 32 Gb part; Digi-Key shows 389 pcs of
  MT40A2G8SA-062E:F at about $83 each with a 39-week lead; 32 GB of 16 Gb x8 chips costs more than a used 32 GB
  SO-DIMM ($35-50) and a lot more than two [market: LCSC detail API, Digi-Key, eBay, 2026-12-30].
- Eighteen BGA DRAMs plus VTT/VPP regulation and fly-by routing is the hardest layout on the board; a SO-DIMM
  socket moves that onto a module JEDEC already qualified.
- The DRAM line is winding down (Digi-Key lists a July 2026 last-time-buy on an automotive 16 Gb x16 variant).

## 4. Topology B: sockets

### 4.1 Comparison

| Module | GiB per die | Peak GB/s | MT/s | Why / why not |
|---|---|---|---|---|
| **SO-DIMM 260-pin, 32 GB 2Rx8 16 Gb, one slot** | 32 | 17.1 | 2133 | **primary**: cheapest GiB, smallest socket, SMT socket JLCPCB assembles |
| SO-DIMM 16 GB 1Rx8, one slot | 16 | 19.2 | 2400 | one bin faster, half the capacity |
| SO-DIMM 2 slots, 2 × 32 GB 2Rx8 | 64 | 12.8 | 1600 | 4 ranks on one bus; stacked 4.0 + 9.2 mm sockets share one footprint |
| SO-DIMM 2 slots, 2 × 16 GB 1Rx8 | 32 | 17.1 | 2133 | same as one 32 GB stick, more parts |
| UDIMM 288-pin 32 GB ECC 2Rx8 | 32 | 17.1 | 2133 | ECC for free if wanted; 150 mm socket, vertical or SMT |
| RDIMM 64 GB 2Rx4 16 Gb | 64 | 17.1 | 2133 | register chip isolates CA; x4 RDIMM keeps AXI; used $125-165 |
| RDIMM 128 GB 2S2Rx4 3DS | 128 | 17.1 | 2133 | AXI 37 bits, the controller's ceiling |
| LRDIMM 128 GB 4Rx4 | 128 | 19.2 | 2400 | data buffers isolate DQ so 4R runs at the 1R rate; $480-830 used |
| 64 GB SO-DIMM or UDIMM | — | — | — | does not exist as a single module (every "64 GB" hit is a 2 × 32 kit); and 2Rx8 with 32 Gb TwinDie would be 4 ranks, which the IP rejects for SODIMM/UDIMM [market: 2026-12-30] [measured: §10] |

Rates [datasheet: DS922 Table 27]; AXI widths and minimum periods [measured: Vivado 2026.1 probe]; prices
[market: eBay / amcompute appraisals, 2026-12-30].

### 4.2 Pin budget for a 64-bit SO-DIMM interface

Byte-group arithmetic from PG150's rules and worked example (Table 31) [datasheet: PG150 v1.4 pp. 111-123]:

- Data: 8 byte groups (DQ 64, DQS 8 pairs on N6/N7, DM/DBI on N0). Pins N1 and N12 of each data group are free:
  16 spare pins usable for address/control in the same bank.
- Address/control, one slot, 2 ranks: A[16:0] 17 + BA 2 + BG 2 + ACT_n 1 + CK 2 pairs (4) + CKE 2 + CS_n 2 +
  ODT 2 = 32, plus reset_n (LVCMOS12, any pin) and the sys_clk pair on a GC pin pair in the same column: two full
  byte groups plus spare pins. **10 byte groups total.**
- Two slots: CK 4 pairs, CKE 4, CS_n 4, ODT 4 = 42 + 3: three byte groups. **11 byte groups total.**
- Per bank: one VRP (DCI is mandatory, cascade only ≤ 2133) and the VREF pin tied low through a resistor
  (internal VREF required) [datasheet: PG150 rules 5 and 15].

So 64-bit, one or two slots, fits in **three HP banks (12 groups) with one to two groups to spare, and the fourth
HP bank (52 I/O) stays free** on every package. The exact port list the IP generates for the dual-slot case is in
§10.

### 4.3 Dual slot, measured

[measured: Vivado 2026.1 probe, SODIMMs, stock 16 GB 2Rx8 part MTA16ATF2G64HZ-2G3, `C0.DDR4_Slot Dual`]:
validates; the IP widens CS, CKE and ODT to 4 and CK to 4 pairs, AXI address grows by one bit (35 bits for
2 × 16 GB), and the only periods it accepts are 1250 and 1600 ps, so **two 2-rank SO-DIMMs run at DDR4-1600**,
exactly DS922's 4-rank row. Two 1-rank sticks (1R + 1R) validate at 938 ps = 2133. One 2-rank stick: 938 ps = 2133.
The same dual-slot test on the 128 GB 3DS RDIMM validates at 1600 with a 38-bit AXI address (256 GiB, one bit
beyond the 37 PG150 documents), and a 4-rank LRDIMM pair validates at 2133 with CS width 8. The custom 32 GB
2Rx8 16 Gb SO-DIMM part is in §10.3.

### 4.4 Sockets JLCPCB can place

[market: LCSC detail API + JLCPCB part pages, 2026-12-30]

| Socket | LCSC | Height / type | Stock | Price | PCBA |
|---|---|---|---|---|---|
| Foxconn ASAA826-E8SB0-7H, DDR4 SO-DIMM 260 | C2761395 | standard, height not in text layer (drawing shows 4.00) | 4,130 | $1.96 | Standard only |
| LOTES ADDR0110-P005A | C962122 | 9.2 mm standard | 135 | $1.41 | Standard only |
| LOTES ADDR0205-P001A | — | 4.0 mm standard | 54 | $1.05 | Standard |
| Lian Xin ADDR0111-P001A | — | 9.2 mm reverse | 294 | $2.51 | Standard |
| TE 2309413-3 | — | 9.2 mm, through-hole | 14 | $5.69 | THT (hand solder fee) |
| Foxconn AH58893-T9B10-3F, 288-pin DIMM | C42403003 | vertical SMT | 481 | $2.01 | eligibility page did not render |
| UMAX 90405-15211-2, 288-pin DIMM | C3018879 | vertical through-hole | 109 | $2.11 | THT |

A stacked pair (4.0 mm lower, 9.2 mm upper, both "standard" key orientation; or a standard/reverse pair) gives two
slots in one 75 × 32 mm footprint. TE's 4.0 / 5.2 / 8.0 / 9.2 mm family (2309408/2309410/2309412/2309413) is the
reference drawing set [datasheet: TE drawings]; the 5.2 mm part was not found at LCSC.

## 5. Two controllers on one die

Sixteen byte groups, PG150's shared-bank rule ("AABB allowed, ABAB not", both controllers then share one reset)
[datasheet: PG150 rule 8]:

| Split | Groups | Capacity and bandwidth | Verdict |
|---|---|---|---|
| 1 × 64-bit SO-DIMM | 10-11 | 32 GiB, 17.1 GB/s (one slot) | baseline |
| 1 × 64-bit SO-DIMM + 1 × 16-bit x16 component channel | 10-11 + 4 = 14-15 | +2 GiB, +5.3 GB/s at 2666 | fits; a small fast scratch channel for KV or activations |
| 2 × 32-bit x16 components | 2 × (4 + 2-3) = 12-14 | 2 × 4 GiB, 2 × 10.7 GB/s | same bandwidth as one 64-bit bus, quarter the capacity, two independent command streams |
| 2 × 64-bit | 20-22 | — | does not fit 16 groups |

Independent controllers help only if the engine issues enough parallel streams; the measured limit on the current
board is in-order read return on one AXI ID ([mig-ddr4.md](hw-library/mig-ddr4.md)), which two controllers would
sidestep. Worth one build on the existing card before it drives the PCB.

## 6. Electrical limits and PCB rules

From UG583 v1.29 chapter 2 unless tagged [datasheet: UG583 v1.29 pp. 29-68].

- **Fly-by termination**: address/command/control end in Rtt 39 Ω to VTT (Table 20); clocks 36 Ω × 2 through
  10 nF to VCCO (Fig. 33); one 100 nF per four termination resistors on VTT. DQ/DQS are POD and terminate on-die
  to VDDQ, so VTT carries only the ~34 CA nets. For a SO-DIMM the termination lives on the module; the board only
  supplies VTT 0.6 V to the socket.
- **VTT regulator**: TI's own topology table says the CA group draws "less than 1 A of burst current"; derived
  worst case 34 nets × 0.6 V / 39 Ω = 0.52 A peak, near zero average. A TPS51200 (±2 A) or TPS51206 (1 A DC) per
  bus is plenty [datasheet: TI SLUS812E Table 6-1] [assumption: the 0.52 A derivation is ours].
- **VDD/VDDQ 1.2 V**: Micron 16 Gb x8 limits IDD4R 125-140 mA, IDD3N 61 mA, IDD2N 45 mA, IDD6N 53 mA
  [datasheet: Micron 16 Gb DDR4 Rev. H Tables 148-150]. One 2Rx8 32 GB stick (16 devices): 2.2 A if every device
  burst at once, realistically one rank bursting ≈ 1.6 A. Two sticks ≈ 3 A. Budget 4 A at 1.2 V per die for
  memory, shared with the bank VCCO (also 1.2 V, DCI loads). 
- **VPP 2.5 V**: IPP 2-4 mA per device, 72 mA for 18 devices plus refresh spikes; a small LDO per bus.
- **Per bank**: one VRP resistor (240 Ω to ground) and the VREF pin to ground through 500 Ω to 1 kΩ (internal
  VREF) [datasheet: UG583 item 13 p. 30; UG571]. Reset_n 4.7 kΩ pull-down [datasheet: PG150 rule 7].
- **Lengths**: data 6.0 in maximum, fly-by 7.15-13.15 in by load count, derating for boards over 100 mil
  (Table 19); DIMM routing tables pp. 60-68 (one and two slots). With the module carrying the fly-by, the board
  route is a short point-to-point to the socket, which is what makes SO-DIMM the beginner-safe choice.
- **Speed derating**: nothing in DS922 derates clamshell or 3DS separately; the rank and slot rows above are the
  whole rule.

## 7. JLCPCB manufacturing reality

[market: jlcpcb.com capabilities, PCBA capabilities, BGA guideline and HDI FAQ pages, 2026-12-30]

- **Pitch**: FFVB676 and FFVD900 are 1.0 mm, SFVB784 0.8 mm. Both route with ordinary through vias at
  3.5/3.5 mil (3 mil allowed in BGA fan-out) and 0.2 mm drills; no HDI needed. Via-in-pad (epoxy filled and
  capped, POFV) is free on 6-20 layer boards.
- **Layer count**: 8 layers (JLC08161H-3313: planes on L2/L7, 0.1 mm to L1/L3 and L6/L8) is enough for one die
  with one SO-DIMM and the GTY fan-out; 10 layers (JLC10161H-2116 or -1080) buys the extra stripline pairs for the
  ring links and the second SO-DIMM. DDR4 single-ended 40 Ω and 80 Ω differential are routable on either.
  Impedance ±10%. [assumption: layer count; 8 vs 10 is a routing-density judgement, not a published limit]
- **PCBA**: Standard tier is required (double-sided, 1-32 layers, BGA pitch down to 0.35 mm, SPI, X-ray on BGA).
  Economic is single-sided only and the SO-DIMM sockets are flagged "Standard only". Board 70 × 70 to 460 × 500 mm,
  panel ≤ 250 × 250 mm. Through-hole is hand/wave soldered at $3.50 + $0.0173 per joint. Press-fit is not offered,
  so a vertical 288-pin DIMM socket must be the SMT Foxconn part or through-hole.
- **Double-sided assembly** (needed only for clamshell or memory-down rank 1 on the bottom): offered, constraints
  unpublished. Another reason sockets win: everything stays on the top side.
- **Max board**: 656 × 586 mm (6+ layers) for the PCB, 460 × 500 mm for assembly: microATX and ATX both fit.

## 8. The blade: standalone multi-XCKU5P, SO-DIMMs, M.2 NVMe, 100G tether

### 8.1 Why: the free-Vivado scale-out thesis, in numbers

| Dies | LUT | DSP48E2 | BRAM MiB | URAM MiB | GTY lanes | 1 × 32 GB SO-DIMM each: GiB / GB/s | 2 slots each: GiB / GB/s | 128 GB LRDIMM each: GiB / GB/s |
|---|---|---|---|---|---|---|---|---|
| 1 × XCKU5P | 216,960 | 1,824 | 2.1 | 2.2 | 16 | 32 / 17.1 | 64 / 12.8 | 128 / 19.2 |
| 2 × XCKU5P | 433,920 | 3,648 | 4.2 | 4.5 | 32 | 64 / 34.1 | 128 / 25.6 | 256 / 38.4 |
| 4 × XCKU5P | 867,840 | 7,296 | 8.4 | 9.0 | 64 | 128 / 68.3 | 256 / 51.2 | 512 / 76.8 |
| 1 × XCVU9P (U200 / BCU1525) | 1,182,240 | 6,840 | 9.5 | 33.8 | 120 | 4 × 16 GB RDIMM: 64 / 76.8 | 4 × 32 GB: 128 / 68.3 | 4 × 64 GB 2Rx4: 256 / 68.3 |

Resources [datasheet: DS890 v4.10 Table 9] (VU9P row from [ku5p-die.md](hw-library/ku5p-die.md) and the
U200 data sheet). Four KU5P match a U200's DDR4 bandwidth only with 1R modules at 2400 (4 × 19.2 = 76.8); with the
32 GB 2R sticks they reach 68 GB/s, 90% of it, with twice the capacity. What they lack is URAM (9 MiB vs 34 MiB) and
a single address space: every cross-die access costs a 100G hop. Licence: a VU9P needs the Core/Pro tier or the
60-day evaluation; the XCKU5P device is in Basic's list for good (the CMAC core is a separate licence feature, §8.3) [datasheet: UG973 v2026.1 ch. 2].

### 8.2 GTY quads per die, FFVB676

Hard facts: PCIE4 X0Y0 sits in clock region X3Y0 beside quad 224; CMAC X0Y0 in X3Y3 beside quad 227
[measured: site query] [datasheet: UG575 Fig. 1-87]. PG213's lane-placement table for XCKU5P (all packages):
**x4 uses GTY Quad 224**; x8 uses 226+225 (lane 0 in 226, the bench card's wiring) or 225+224; x16 uses all four
[datasheet: PG213 v1.3 Table 116 p. 471; rules p. 464-465]. The CMAC may take its four lanes from the quad in
its own region or up to two regions away, so 225, 226 or 227 [datasheet: PG203, CMAC/GT selection rules].

| Quad | Lanes | Blade die (standalone) | Head card in the host (as built) |
|---|---|---|---|
| 224 | X0Y0-3 | **PCIe Gen3 x4 root port → one M.2 NVMe** (3.9 GB/s raw, ~3.5 GB/s on a 970 EVO Plus class drive) | FMC (unused) |
| 225 | X0Y4-7 | ring link A: Aurora 64B66B 4 × 25.78 = 100 Gb/s payload (12.5 GB/s) to the left neighbour | PCIe lanes 4-7 |
| 226 | X0Y8-11 | ring link B to the right neighbour | PCIe lanes 0-3 |

On a one-die board (Spin 1, §8.9) there is no neighbour on the PCB, so the quad 226 ring link leaves through a
second QSFP28 cage as Aurora, which is how one-die boards chain; the CMAC port on quad 227 stays the only Ethernet
port per die.
| 227 | X0Y12-15 | **QSFP28, CMAC 100GbE + RS-FEC** (or Aurora) to the next blade or to the host card | QSFP28 (assumed in the board notes, not yet exercised) |

Per-die link budget [tables.py]: one quad at 25.78125 Gb/s = 103.1 Gb/s raw, 100.0 Gb/s after 64b/66b,
12.5 GB/s; two quads 25 GB/s. Four dies in a ring with one QSFP28 each gives 400 Gb/s of external I/O; the
tether needs one. Vivado 2026.1 accepted Root Port on XCKU5P at x4 (pcie4_uscale_plus) and x4 and x8 (xdma); x16 root port was not probed (see §8.3, §10.4); the quad the IP
offers for x4 is recorded in §10.4.

### 8.3 PCIe root port, verified

- The PCIE4 block runs "PCI Express Endpoint, Legacy Endpoint, or Root Port Modes", x1 to x16, Gen1-3 (KU5P is
  PCIE4, so Gen3 maximum) [datasheet: PG213 v1.3 pp. 7, 11-12]. One block = one link; there is no bifurcation
  inside PCIE40E4 (single Device/Port Type and lane count per instance, switch ports unsupported) [datasheet:
  PG213 pp. 14, 380] [assumption: PG213 never prints the words "no bifurcation"; it follows from the parameters].
  Hence **one M.2 per die with no switch**; a second M.2 per die needs a PCIe switch IC (ASM2812/2824, PEX87xx).
- Root Port is only available through the AXI Bridge mode of the DMA/Bridge subsystem (xdma in bridge mode), not
  in DMA mode [datasheet: PG194 v3.0 p. 10; PG195 v4.2 p. 9]. Bridge RP: Gen3 x1/x2/x4 on every speed grade;
  Gen3 x8 and x16 only on -2/-2L/-3 [datasheet: PG194 Table 2 p. 14]. ECAM, MSI decode via the RP MSI base
  registers, MSI-X decode left to user logic, max payload 1024 B, bridge-initiated traffic 256 B
  [datasheet: PG194 pp. 71, 98-102]. NVMe queue handling then runs in fabric or on the host over the tether.
- Licence: PCIe, bridge and DMA cores are "provided at no additional cost with the Vivado Design Suite", and
  "IP Support: No change" between the 2026.1 tiers [datasheet: PG213 p. 16; PG194 p. 12; PG195 p. 13; UG973
  v2026.1 p. 13]. Basic lacks Tandem configuration, DFX, the full ILA and encrypted bitstreams [datasheet: UG973 pp. 12-13].
- Vivado 2026.1 on XCKU5P [measured: probe 3]: `pcie4_uscale_plus` 1.3 accepts Device Port Type = Root Port of
  PCI Express Root Complex with X1/X2/X4/X8/X16 and validates x4 Gen3; `xdma` 4.2 in AXI_Bridge mode offers
  Endpoint or Root Port (DMA mode offers Endpoint only) and validates Root Port x4 and x8 Gen3 on the -2 part;
  the block location is X0Y0 only. IP catalogue flags: `pcie4_uscale_plus`, `xdma`, `qdma`, `axi_pcie3`, `ddr4`,
  `aurora_64b66b` 13.0 and `gtwizard_ultrascale` 1.7 all report REQUIRES_LICENSE = 0; **`cmac_usplus` 3.1 reports
  REQUIRES_LICENSE = 1 with keys `cmac_usplus`, `cmac_an_lt`, `ieee802d3_rs_fec_full`, `ieee802d3_rs_fec_only`**,
  and the Basic licence file on the bench box carries only the Vivado_Basic_Package, Implementation, Simulation
  and Synthesis increments. Whether the CMAC generates under Basic is tested in §10.4.

### 8.4 The tether: one 100G cable to the card already in the host

The owner's choice, and the simplest: no CPU, no OS, no USB on the blade.

- **Physical**: QSFP28 on die 0 of the blade to the QSFP28 of the XCKU5P card in the host. Under 3 m a passive
  DAC ($20-40) does it, no optics; AOC or SR4 optics for longer. Blade 1's second QSFP28 (die 3) chains to blade 2.
  Exactly today's two-card topology, scaled out.
- **Protocol choice**: Aurora 64B66B is the lightest (free IP, raw framed link, ~12.5 GB/s payload, the hop
  latency is the GTY plus a few cycles of fabric). 100GbE through the CMAC lets a standard Linux box or switch
  with a ConnectX-4 Lx/5 NIC join the chain and is interoperable, at the cost of MAC/RS-FEC and a frame format.
  The bench card's QSFP28 sits on quad 227 per its board notes but has not been exercised; the CMAC core generates under Basic (§10.4), with the bitstream licence gate still untested. The CMAC core is the one IP in
  this design with a licence key (§8.3); Aurora needs none.
- **Virtual channels in the frame header** (`vc_id`): VC0 bulk (activation broadcast, remote engine job rings,
  NVMe to DDR4 weight staging, partial-sum collect), VC1 control (virtual UART/SPI/I2C, SYSMON temperatures and
  rails, fan PWM, QSFP28 SFF-8636 DOM, PMBus), VC2 configuration (an `axi_jtag`/ICAPE3/STARTUPE3 tunnel so die 0
  can reprogram its neighbours and rewrite their QSPI multiboot slots over the link, golden image in slot 0).
  On the host side the head card exposes VC1 as BAR registers; a small driver turns them into `/dev/ttyFPGA*` and
  sysfs nodes. [assumption: all of this is fabric design still to be written; nothing in it needs an IP the Basic
  tier lacks.]
- **Boot**: each die boots its own QSPI flash. A KU5P bitstream is 123,449,056 bits = 15.4 MB [datasheet: UG570
  Table 1-1], so MT25QU128 (16 MB) holds exactly one image with 8% to spare; **golden + update MultiBoot needs
  MT25QU256** (LCSC C2062658, 435 in stock, $23.90, JLCPCB Economic SMT) [market: LCSC 2026-12-30]. Load time at
  the 0.85 V master-SPI limit of 60 MHz x4: about 0.5 s; compressed bitstreams shorten it [datasheet: DS922
  configuration switching characteristics] [tables.py]. One 14-pin JTAG header on the board for the first
  golden image; after that everything goes over the tether. Power sequencing is a few sequencer pins on the
  regulators plus a reset supervisor, no MCU.
- **What it removes from the BOM**: SoM, its connectors, eMMC, Ethernet PHY, USB JTAG bridge, and a Linux image to
  maintain per blade.

### 8.5 Alternatives kept for comparison

- **On-board compute module.** Raspberry Pi CM5 (BCM2712 4 × A76, 2-16 GB, eMMC, Gigabit PHY on module,
  PCIe Gen2 x1 only, 55 × 40 mm, 2-4.5 W, $67-375 by SKU) mates to two 100-pin 0.4 mm receptacles; the CM5
  datasheet names Amphenol 10164227-1001A1RLF (LCSC C6782225, 242 pcs, $1.79) and the de-facto Hirose
  DF40C-100DS-0.4V(51) is in deep stock (C597931, 26,473 pcs, $1.00, Economic SMT) [datasheet: CM5 datasheet
  Release 5] [market: LCSC 2026-12-30]. RK3588 modules: only full-RK3588 parts (Forlinx FET3588-C, four 100-pin
  0.4 mm connectors, $190-330) bring PCIe 3.0 x4; the CM4-footprint ones (Radxa CM5, Orange Pi CM5) are PCIe
  2.0 x1. A SoM gives a Linux management plane, an XVC JTAG server (openFPGALoader knows xcku5p) and
  SelectMAP/slave-serial loading: SelectMAP x32 at the 60 MHz 0.85 V limit loads 15.4 MB in about 65 ms,
  slave serial about 2 s, JTAG at 30 MHz about 4 s, GPIO bit-bang minutes [datasheet: DS922; UG570] [tables.py].
  None of that touches a die's PCIe block. Cost: a connector pair JLCPCB places, plus one more OS per blade to
  keep alive. Full notes in the cached research file (not in the repo).
- **Compact x86 host beside the board.** For an untethered node the CPU side needs AVX-512 (trunk, GDN and
  attention math), 32-64 GB of dual-channel DDR5 and one x8 or x16 slot for the head XCKU5P card or a 100G NIC.
  Minisforum BD795i SE (Ryzen 9 7945HX, Zen 4 with AVX-512, up to 96 GB DDR5, a real PCIe 5.0 x16 slot, $384-479)
  is the fit; MS-A2 (7945HX/9955HX, x16 slot at x8, two SFP+ 10G, $800-880) if 10G uplinks matter; MS-01
  (i9-13900H) and LattePanda Sigma (i5-1340P) lack AVX-512, and Sigma has only M.2 x4; COM Express Type 6
  modules run $800-1,100 before a carrier [market: 2026-12-30]. The point of keeping x86 off the FPGA PCB: a
  CPU, its DDR5, VRM and BIOS are a second complex product on the same panel, and one bad BGA or BIOS bug scraps
  a board carrying $12k of FPGAs. The tether keeps the x86 side an ordinary PC, replaceable for $400.
- **OCuLink/MCIO x4/x8 cable to a NUC**: gives the host PCIe mastery over one die (its PCIE4 then cannot be a root
  port, so that die loses its M.2). SFF-8611 OCuLink is 4 lanes Gen3, "up to 2 m at 8 GT/s"; MCIO SFF-TA-1016 is
  the Gen4/5 successor [datasheet: SFF-8611, SFF-TA-1016; SNIA SDC2024 slides]. Inferior to the tether for this
  design because the blade already has a faster link type on every die.

### 8.6 Form factor and area

Footprints: XCKU5P FFVB676 27 × 27 mm; DDR4 SO-DIMM 69.6 × 30 mm (socket about 75 × 32 mm, stacked pair the same
footprint); M.2 2280 22 × 80 mm plus 22 × 9 mm connector; QSFP28 cage about 19 × 75 mm at the board edge; PCIe
CEM full-height full-length card 111.15 × 312 mm (346 cm²); Mini-ITX 170 × 170 (289 cm²); microATX 244 × 244
(595 cm²); ATX 305 × 244 (744 cm²) [datasheet: UG575 Table 1-1; JEDEC MO-310 via Samsung SO-DIMM drawing; PCI-SIG
CEM R4.0 sizes; ATX/microATX/Mini-ITX specs as summarised in the cached report].

Area per die cluster: FPGA with its VRMs and decoupling ≈ 45 × 45 mm, stacked SO-DIMMs 75 × 32 mm, M.2 2280
22 × 90 mm, QSPI/JTAG/clocks ≈ 20 × 20 mm, about 65 cm² of parts; with routing room and the GTY fan-out, plan
**≈ 100 cm² per die** [assumption: layout estimate]. So:

| Dies | Parts area | Board | Fit |
|---|---|---|---|
| 1 | ~100 cm² | Mini-ITX 170 × 170 (289 cm²) or FHHL card | comfortable |
| 2 | ~200 cm² | Mini-ITX tight, FHFL card (346 cm²) fine | both QSFP28 at the bracket |
| 4 | ~400 cm² | microATX 244 × 244 (595 cm²) | fits with room for the EPS connector, fans and 4 QSFP28 on one edge; FHFL does not |

A microATX blade drops into any ATX case with 120/140 mm fans and a standard ATX supply. The card form factor
only makes sense for two dies.

### 8.7 Power and thermal

Per die, estimates [assumption: XPE not run; based on the M1 build at 333 MHz and the DDR4 IDD limits above]:
VCCINT 0.85 V 10-20 A (8-17 W) for a busy engine, VCCBRAM/VCCAUX/VCCO ~3 W, GTY MGTAVCC 0.9 V + MGTAVTT 1.2 V
~4 W for 12 active lanes, DDR4 1.2 V 2-4 A (2.5-5 W), M.2 NVMe 5-8 W, QSFP28 DAC 1.5 W (optics 3.5 W). Call it
**25-40 W per die cluster, 105-165 W for four**, plus 5 W of housekeeping: one 12 V EPS 8-pin (336 W rated) or
PCIe 8-pin is enough. VCCINT needs a multiphase buck per die (TPS546D24A-class or an LTC3884 pair as on the
VCU1525); MGTAVCC/MGTAVTT want their own low-noise rails per UG583's GT guidance. Heat: 20 W from a 27 mm
flip-chip needs a 40 × 40 mm heatsink in case airflow; no exotic cooling.

### 8.8 Rough BOM, four dies

[market: Digi-Key/LCSC/eBay 2026-12-30; everything else assumption]

| Item | Qty | Each | Line |
|---|---|---|---|
| XCKU5P-2FFVB676E, new | 4 | $2,900-3,000 | **$11,600-12,000** |
| 32 GB DDR4 SO-DIMM, used | 4-8 | $35-50 | $140-400 |
| SO-DIMM sockets | 4-8 | $1.5-2 | $6-16 |
| M.2 2280 NVMe 1-2 TB | 4 | $60-120 | $240-480 |
| QSFP28 38-pin SMT receptacle + cage (cages at LCSC are through-hole: hand-solder fee) | 4 | $5-9 | $20-36 |
| MT25QU128 QSPI, regulators, clocks (Si5341 or fixed oscillators), passives | | | $300-500 |
| PCB 10-layer microATX + Standard PCBA, 2 boards | | | $600-1,200 |
| 100G DAC cables | 2 | $20-40 | $40-80 |

The FPGA is 85-90% of the cost. Grey-market or pulled XCKU5P (LCSC shows a suspicious $283 listing; AliExpress
pulls exist) are the only way a four-die board is cheap, and that is a sourcing gamble to decide before layout.
[market: LCSC C1553711 price flagged as data error by the search; unverified]

### 8.9 Verdict

**Spin 1: one XCKU5P-2FFVB676, two stacked SO-DIMM sockets, one M.2, two QSFP28 (quad 227 as the CMAC uplink, quad 226 carrying the Aurora down-link to the next blade over the second cage, since one die has one CMAC), Mini-ITX.**
It proves every new thing at once (SO-DIMM MIG at 2133 and the 1600 dual-slot case, root-port NVMe, Aurora over a
DAC to the bench card, the VC protocol, QSPI multiboot over the link) on a board that costs one FPGA, and a
ring of these blades is the same thing as a four-die board, just with cables instead of traces. Do not spend
four FPGAs on the first layout. **Spin 2** is the four-die microATX blade once the one-die board runs; by then the
grey-market FPGA question and the real per-die power are known. The two-die FHFL card is the odd one out: it
needs a host slot it does not use, and the FHFL envelope caps it at two dies.

## 9. Market facts that bound the design (2026-12-30)

- 16 Gb monolithic DDR4: Micron MT40A2G8 (x8), MT40A1G16 (x16), MT40A4G4 (x4); -062E = 3200, -075 = 2666,
  -083 = 2400; 78-ball 7.5 × 11 / 9 × 11 / 10 × 11 mm (x4/x8), 96-ball 7.5 × 13 / 9 × 13 / 10 × 13 (x16). LCSC: zero
  stock on all of them. Digi-Key MT40A2G8SA-062E:F about $83, 389 pcs, 39-week lead. Alliance Memory second-sources
  the same numbers.
- 32 Gb: MT40A4G8 / MT40A8G4 TwinDie = two ranks; MT40A2G16 TwinDie = one rank x16; 3DS 2H/4H built from 8 Gb or
  16 Gb dies with C[1:0].
- Modules: 32 GB 2Rx8 is the ceiling for SO-DIMM and UDIMM; 64 GB only as RDIMM 2Rx4 (MTA36ASF8G72PZ, used
  $125-165), 128 GB as 2S2Rx4 3DS RDIMM or 4Rx4 LRDIMM (used $480-830), 256 GB as 2S4Rx4 LRDIMM ($2,000-3,300).
  DDR4 prices are rising.
- The IP's stock part list (51 entries) tops out at 8 Gb dies: the 128 GB Samsung M393AAK40B41-CTC is 8 Gb × 4-high
  3DS; 16 Gb-based modules need a custom CSV (all four we tried validate, §10).

## 10. Verification record

All on the bench box, Vivado 2026.1 (SW build 6511674), Basic licence, `create_project -in_memory`, no
synthesis. Scripts and the custom-parts CSV: `hw/scripts/ku5p-board-probe/`. Raw logs are kept outside the repo.

### 10.1 Device database (all four packages)

HP banks 64-67, 56 pins each, 52 GPIO, byte groups T0-T3 of 13 pins, 1 VRP, 1 VREF, 8 GC, 8 DBC, 8 QBC per bank;
HD banks 26-27 pins, 24 GPIO; MGT banks 224-227 with 20-22 pins (refclk pairs, RX/TX pairs, RREF/AVTTRCAL on 224);
MMCM 4, GTYE4_CHANNEL 16, GTYE4_COMMON 4, GTHE4 0, PCIE40E4_X0Y0 in X3Y0, CMACE4_X0Y0 in X3Y3; total GPIO 280
(FFVB676), 304 (FFVD900, SFVB784), 256 (FFVA676). Speed grades offered: -1, -1L, -1LV (I), -2, -2L, -2LV, -3.

### 10.2 DDR4 IP configurations that validate (xcku5p-ffvb676-2-e)

| Case | Type | Stock part | Width | Clamshell | Slots | Ranks | CS / CKE / ODT / CK | Row / stack | Density | AXI bits (= GiB) | Min period (rate) |
|---|---|---|---|---|---|---|---|---|---|---|---|
| comp_x8_8Gb_1R_72 | Components | MT40A1G8WE-075E | 72 | false | Single | 1 | 1 / 1 / 1 / 1 | 16 / 1 | 8Gb per device or module | 33 (= 8 GiB) | 750 ps (2666) |
| comp_x8_8Gb_clam_72 | Components | MT40A1G8WE-075E | 72 | true | Single | 1 | 2 / 1 / 1 / 1 | 16 / 1 | 8Gb per device or module | 33 (= 8 GiB) | 750 ps (2666) |
| comp_x16_8Gb_1R_72 | Components | MT40A512M16HA-083E | 72 | false | Single | 1 | 1 / 1 / 1 / 1 | 16 / 1 | 8Gb per device or module | 32 (= 4 GiB) | 833 ps (2400) |
| comp_x16_8Gb_clam_64 | Components | MT40A512M16HA-083E | 64 | true | Single | 1 | 2 / 1 / 1 / 1 | 16 / 1 | 8Gb per device or module | 32 (= 4 GiB) | 833 ps (2400) |
| comp_x8_16GbDDP_2R_72 | Components | MT40A2G8FSE-083E | 72 | false | Single | 2 | 2 / 2 / 2 / 1 | 16 / 1 | 16Gb per device or module | 34 (= 16 GiB) | 938 ps (2133) |
| sodimm_16GB_2Rx8_64 | SODIMMs | MTA16ATF2G64HZ-2G3 | 64 | false | Single | 2 | 2 / 2 / 2 / 2 | 16 / 1 | 16GB per device or module | 34 (= 16 GiB) | 938 ps (2133) |
| sodimm_dual | SODIMMs | MTA16ATF2G64HZ-2G3 | 64 | false | Dual | 2 | 4 / 4 / 4 / 4 | 16 / 1 | 16GB per device or module | 35 (= 32 GiB) | 1250 ps (1600) |
| udimm_16GB_2Rx8_72 | UDIMMs | MTA18ASF2G72AZ-2G3 | 72 | false | Single | 2 | 2 / 2 / 2 / 2 | 16 / 1 | 16GB per device or module | 34 (= 16 GiB) | 938 ps (2133) |
| rdimm_32GB_2Rx4_72 | RDIMMs | MTA36ASF4G72PZ-2G3 | 72 | false | Single | 2 | 2 / 2 / 2 / 1 | 17 / 1 | 32GB per device or module | 35 (= 32 GiB) | 938 ps (2133) |
| rdimm_64GB_3DS2 | RDIMMs | M393A8K40B21-CTC | 72 | false | Single | 2 | 2 / 2 / 2 / 1 | 17 / 2 | 64GB per device or module | 36 (= 64 GiB) | 938 ps (2133) |
| rdimm_128GB_3DS4 | RDIMMs | M393AAK40B41-CTC | 72 | false | Single | 2 | 2 / 2 / 2 / 1 | 17 / 4 | 128GB per device or module | 37 (= 128 GiB) | 938 ps (2133) |
| rdimm_128GB_3DS4_dual | RDIMMs | M393AAK40B41-CTC | 72 | false | Dual | 2 | 4 / 4 / 4 / 2 | 17 / 4 | 128GB per device or module | 38 (= 256 GiB) | 1250 ps (1600) |
| lrdimm_32GB_4R_72 | LRDIMMs | MTA72ASS4G72LZ-2G3 | 72 | false | Single | 4 | 4 / 2 / 2 / 1 | 16 / 1 | 32GB per device or module | 35 (= 32 GiB) | 833 ps (2400) |
| lrdimm_dual | LRDIMMs | MTA72ASS4G72LZ-2G3 | 72 | false | Dual | 4 | 8 / 4 / 4 / 2 | 16 / 1 | 32GB per device or module | 36 (= 64 GiB) | 938 ps (2133) |

All rows VALIDATE_OK. Data width 80 was rejected in every case ("Valid values are - 8, 16, 32, 64, 72"). The x4 stock part could not be selected while a x16 part was active, so x4 rows are not listed; PG150 limits x4 components to 32 bits without AXI. The x8 1R and clamshell rows accept 750 ps (2666); every 2-rank module, the 16 Gb TwinDie components and the 3DS parts stop at 938 ps (2133); the 4-rank LRDIMM in one slot accepts 833 ps (2400); two 2-rank modules stop at 1250 ps (1600). Density is the IP's label for the part (per device for components, per module for DIMMs).

### 10.3 SO-DIMM focus (one and two slots, custom 32 GB part, port widths)

All on xcku5p-ffvb676-2-e with the custom-parts CSV in `hw/scripts/ku5p-board-probe/custom_parts.csv`
(16 Gb-based parts the stock list lacks). Every row below returned VALIDATE_OK.

| Case | Type | Custom part | Width | Slots | Ranks | CS / CKE / ODT / CK | Row | Density | AXI bits (= GiB) | Min period (rate) |
|---|---|---|---|---|---|---|---|---|---|---|
| **SO-DIMM 32 GB 2Rx8 16 Gb, one slot** | SODIMMs | CUSTOM_SODIMM_2Rx8_16Gb_32GB | 64 | Single | 2 | 2 / 2 / 2 / 2 | 17 | 32 GB | 35 (= 32 GiB) | 938 ps (2133) |
| **SO-DIMM 32 GB 2Rx8, two slots** | SODIMMs | same | 64 | Dual | 2 | 4 / 4 / 4 / 4 | 17 | 32 GB each | 36 (= 64 GiB) | 1250 ps (1600) |
| SO-DIMM 16 GB 1Rx8 16 Gb, one slot | SODIMMs | CUSTOM_SODIMM_1Rx8_16Gb_16GB | 64 | Single | 1 | 1 / 1 / 1 / 1 | 17 | 16 GB | 34 (= 16 GiB) | 833 ps (2400) |
| SO-DIMM 16 GB 1Rx8, two slots | SODIMMs | same | 64 | Dual | 1 | 2 / 2 / 2 / 2 | 17 | 16 GB each | 35 (= 32 GiB) | 938 ps (2133) |
| Soldered x8 16 Gb monolithic, 1 rank | Components | CUSTOM_16Gb_x8_mono | 64 | Single | 1 | 1 / 1 / 1 / 1 | 17 | 16 Gb | 34 (= 16 GiB) | 750 ps (2666) |
| Soldered x8 32 Gb TwinDie, 2 ranks | Components | CUSTOM_32Gb_x8_DDP_2R | 64 | Single | 2 | 2 / 2 / 2 / 2 | 17 | 32 Gb | 35 (= 32 GiB) | 938 ps (2133); Clamshell forced off |
| Soldered x16 16 Gb monolithic, 1 rank | Components | CUSTOM_16Gb_x16_mono | 64 | Single | 1 | 1 / 1 / 1 / 1 | 17 | 16 Gb | 33 (= 8 GiB) | 750 ps (2666) |
| Memory-down declared as UDIMM 2Rx8 16 Gb, mirrored rank 1 | UDIMMs | CUSTOM_UDIMM_2Rx8_16Gb_32GB | 64 | Single | 2 | 2 / 2 / 2 / 2 | 17 | 32 GB | 35 (= 32 GiB) | 938 ps (2133) |
| RDIMM 64 GB 2Rx4 16 Gb (18 row bits, A17) | RDIMMs | CUSTOM_RDIMM_2Rx4_16Gb_64GB | 72 | Single | 2 | 2 / 2 / 2 / 2 | 18 | 64 GB | 36 (= 64 GiB) | 938 ps (2133) |
| RDIMM 128 GB 2S2Rx4 3DS 16 Gb | RDIMMs | CUSTOM_RDIMM_2S2Rx4_16Gb_128GB | 72 | Single | 2 × stack 2 | 2 / 2 / 2 / 2 | 18 | 128 GB | 37 (= 128 GiB) | 938 ps (2133) |
| RDIMM 128 GB 3DS, two slots | RDIMMs | same | 72 | Dual | 2 × stack 2 | 4 / 4 / 4 / 4 | 18 | 128 GB each | 38 (= 256 GiB) | 1250 ps (1600) |
| LRDIMM 128 GB 4Rx4 16 Gb | LRDIMMs | CUSTOM_LRDIMM_4Rx4_16Gb_128GB | 72 | Single | 4 | 4 / 2 / 2 / 2 | 18 | 128 GB | 37 (= 128 GiB) | 833 ps (2400) |
| LRDIMM 128 GB 4Rx4, two slots | LRDIMMs | same | 72 | Dual | 4 | 8 / 4 / 4 / 4 | 18 | 128 GB each | 38 (= 256 GiB) | 938 ps (2133) |

Rejected on purpose, with the IP's own reason: a 4Rx8 SO-DIMM ("The valid value for rank is 1 when part type is
Components, UDIMMs, SODIMMs or RDIMMs" ... "rank is 2 ... when CS width is 2"; "CS width is either 1 or 2 when Part
type is UDIMMs, SODIMMs or RDIMMs"), which is what a 64 GB 2Rx8 module built from 32 Gb TwinDie x8 would be. A
hypothetical 2Rx8 SO-DIMM with 32 Gb single-rank x8 dies (row 18) was accepted by the CSV loader (it sits in
`custom_parts_all_including_invalid.csv` with the rejected rows; the per-row files `cp_*.csv` are the exact inputs), but no such die
exists, so **64 GB SO-DIMMs are out on both counts**. The AXI address width reached 38 bits in the dual-slot
128 GB cases, one more than PG150 Table 59 documents; treat 256 GiB per controller as "the IP generates it",
not as proven.

Port widths the IP sets for the two-slot 2Rx8 SO-DIMM (from the model parameters above): DQ 64, DQS 8 pairs,
DM 8, CS_n 4, CKE 4, ODT 4, CK 4 pairs, A 17, BA 2, BG 2, ACT_n 1, reset_n 1: 131 memory pins plus sys_clk pair,
one VRP and one VREF per bank, which is the 11-byte-group budget of §4.2. (The instantiation-template step of
the probe failed on a nested sub-design error in projectless mode; the widths come from the IP's model
parameters instead.)

### 10.4 PCIe root port and IP licence flags

| IP | Version | REQUIRES_LICENSE | Licence keys | Root Port result on xcku5p-ffvb676-2-e |
|---|---|---|---|---|
| pcie4_uscale_plus | 1.3 | 0 | none | Device Port Type accepts Endpoint, Legacy Endpoint, Root Port; widths X1-X16, speeds 2.5/5.0/8.0 GT/s; block location X0Y0 only; Root Port x4 Gen3 validates |
| xdma (DMA/Bridge) | 4.2 | 0 | none | functional_mode DMA or AXI_Bridge; Root Port only in AXI_Bridge; Root Port x4 and x8 Gen3 validate |
| qdma | 5.1 | 0 | none | present |
| axi_pcie3 | 3.0 | 0 | none | present (not used on UltraScale+) |
| ddr4 | 2.2 | 0 | none | |
| aurora_64b66b | 13.0 | 0 | none | |
| gtwizard_ultrascale | 1.7 | 0 | none | |
| cmac_usplus | 3.1 | **1** | cmac_usplus, cmac_an_lt, ieee802d3_rs_fec_full, ieee802d3_rs_fec_only | Basic licence file has only Vivado_Basic_Package / Implementation / Simulation / Synthesis increments; projectless probe on 2026.1 Basic: `create_ip cmac_usplus 3.1` on xcku5p-ffvb676-2-e, CAUI-4 defaults, validate_ip OK, generate_target instantiation_template OK, generate_target synthesis OK. No licence error at generation; the licence gate for this core is at write_bitstream, which the probe did not run (no implementation allowed on the shared box). Treat 100G as "unproven on Basic until a bitstream is written"; Aurora 64b66b on the same quads needs no licence |

Quad selection for the root port: PG213 Table 116 (XCKU5P, every package) lists the lane-0 quad per maximum
width: **x16 from GTY_Quad_227 (all four quads), x8 from GTY_Quad_226 (226+225) or GTY_Quad_225 (225+224), x4 on
GTY_Quad_224** [datasheet: PG213 v1.3 Table 116 p. 471]. The `select_quad` parameter of the xdma IP reads
GTY_Quad_227 for every width in the projectless probe and snaps back after any change, so it is not the lane-0
choice; the placement is fixed by the XDC lane LOCs and must follow Table 116. The bench card's x8 wiring
(lane 0 in 226, lanes 4-7 in 225) is one of the two legal x8 placements, and the blade's x4 root port goes on
quad 224, next to the PCIE4 block.

## 11. Open items

- Speed grade of the two bench cards (DNA lookup), which decides -1 vs -2 rates in §2 and PG194's x8 limit.
- Nothing above has been built: SO-DIMM at 2133 and dual-slot at 1600 on a KU5P should be tried on the BCU1525
  (UDIMM sockets, same IP) or on the first spin; the root-port NVMe path has no prior art in this repo.
- `cmac_usplus` on Basic: generation passed (§10.4); the remaining gate is `write_bitstream` of a design containing the CMAC, which needs an implementation run on the bench box.
- Grey-market XCKU5P sourcing and the real power per die (run XPE on the M1 engine) before committing to four dies.
- Hole patterns for microATX/Mini-ITX. QSFP28 parts JLCPCB stocks: receptacle C50159077 or C51939780 (SMT, Economic),
  cages C42434127 / C48935918 (through-hole) [market: LCSC 2026-12-30]; press-fit cage handling unpublished.
