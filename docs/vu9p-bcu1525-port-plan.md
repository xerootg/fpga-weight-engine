# Port plan: the weight engine on a BCU1525-class Virtex UltraScale+ board

Status: plan only. No RTL is changed by this document. Written 2026-12-17.
Source tags as in [hw-library/README.md](hw-library/README.md): `[measured: …]` is our own build, run or
source reading; `[datasheet: …]` cites an AMD or vendor document; `[assumption: …]` is not verified and
names what to check.

This plan replaces the earlier "U200 port" framing. The card in hand is not an Alveo U200; it is a
Xilinx-built mining-variant board (section 2). The Alveo U200 is the sibling card: same FPGA die class,
same board designer lineage, and the Alveo documentation set is the closest published reference for it.

## 0. What the card is

Markings read off the board:

| Marking | Meaning | Source |
|---|---|---|
| `SQRL` + `Xilinx` | Squirrels Research Labs branding; SQRL sold Xilinx-built blockchain cards | [measured: owner's card silkscreen] |
| p/n `HSP0035` rev03, `1.02.01.0083h`, date code `1834` (2018 week 34) | board part and revision | [measured: owner's card silkscreen] |
| `XBB1526` | read as Xilinx's own name for the blockchain board family; the mining tool documentation (Zetheron) lists `XBB1525` next to `VCU1525` and `BCU1525` | [measured: silkscreen]; [assumption: XBB15xx = the blockchain board family, and XBB1526 is a revision of the same board. Open question 13.1: compare silkscreen and part placement against the VCU1525 schematic during bring-up.] |

The working model for everything below: **a Xilinx VCU1525 acceleration development board, sold as the
BCU1525 blockchain variant**. The VCU1525 is the Virtex UltraScale+ VU9P board whose files ship with
Vivado; the BCU1525 is the same hardware with a mining bitstream in flash and (typically) different DIMMs.
Where the two are known to differ, this document says so.

| Item | Value | Source |
|---|---|---|
| FPGA | XCVU9P, package FSGD2104, speed grade -2L(-E), written `xcvu9p-fsgd2104-2L-e` by board XDCs | [measured: corundum VCU1525 XDC header; d953i create_project.tcl `-part xcvu9p-fsgd2104-2L-e`] |
| SLRs | 3 (SSI stacked-silicon-interconnect device) | [datasheet: DS962 v1.7, FPGA Resource Information: "The XCU200 comprises three SLRs" — the U200 uses the same die class] |
| LUTs / FFs | 1,182K / 2,364K on the die class | [datasheet: DS962 v1.7 Table 1 (U200 column); DS890 Table 9 carries the same per-device numbers] |
| Block RAM | 2,160 × 36 Kb | [datasheet: DS890 Table 9, cross-checked against a third-party device compilation; re-verify with a Vivado device query] |
| UltraRAM | 960 × 288 Kb = 33.75 MiB | [datasheet: DS962 v1.7 Table 1] |
| DSP48E2 | 6,840 | [datasheet: DS962 v1.7 Table 1] |
| PCIe | Gen3 x16 wired (lanes on GTY channels X1Y20–X1Y35, quads 224–227; refclk MGTREFCLK0_226; PERST# on BD21) | [measured: corundum and Rosebud VCU1525 XDCs — two independent projects, identical assignments] |
| QSFP28 | 2. QSFP0 = quad 231 (channels X1Y48–X1Y51, common X1Y12), QSFP1 = quad 230 (X1Y44–X1Y47, common X1Y11); refclks from an SI570 and an SI5335 (FS pins set 156.25 or 161.1328125 MHz) | [measured: corundum and Rosebud VCU1525 XDCs; d953i BCU1525_QSFP.xdc] |
| DDR4 | 4 DIMM sockets. Board file presets: 4 × MIG, 72-bit, Micron MTA18ASF2G72PZ-2G3 RDIMM (16 GB, DDR4-2400, ECC), AXI 512-bit, 300 MHz reference clock. **BCU1525 boards take UDIMMs, 64-bit, rank 1** — the community XDCs say so explicitly | [measured: XilinxBoardStore `boards/Xilinx/vcu1525/1.3` preset.xml; d953i BCU1525_DIMM0.xdc comment "For BCU1525 Only! DDR4 UDIMM 64-bit, rank 1"] |
| Configuration | 1 Gb QSPI NOR flash `mt25qu01g` (x1/x2/x4), master SPI mode M[2:0]=001 hardwired, JTAG always available | [measured: Zetheron non-volatile setup guide (mt25qu01g for VCU1525/BCU1525); corundum XDC config constraints] |
| USB | front USB: JTAG to the FPGA (Vivado Hardware Manager auto-connect) plus a Silicon Labs CP2105 USB-UART bridge | [measured: Zetheron instructions; XilinxBoardStore board.xml component CP2105-F01-GM] |
| Core voltage | LTC3884 PMBus controller, stock 0.85 V, adjustable (mining guides quote 0.70–0.95 V), persists in the controller's NVRAM | [measured: Zetheron non-volatile setup guide and instructions] |

The Alveo U200 (`xcu200-fsgd2104-2-e`, XCU200) for comparison: same die class and package family, 4 × 16 GB
DDR4-2400 RDIMM (64 GB, ECC, 77 GB/s), Gen3 x16, 2 × QSFP28, passive dual-slot card, 215 W card load
(65 W slot + 150 W aux), 225 W tier with the 8-pin aux per the card user guide
[datasheet: DS962 v1.7 Table 1; UG1289 v1.1 Table 1]. It matters here mainly as (a) the documentation
sibling and (b) the only VU9P-class part the Alveo device tier covers (section 2).

## 1. Goal and why

The M1/K-column engine is proven on the KU5P: one activation vector per weight stream at first, now
K = 1..4 activation columns per weight stream, bit-exact against the CPU, 7.66 GB/s sustained DDR4
[measured: `docs/m1-hw-integration.md` section 11; `docs/m2-kcolumn.md` measurements]. The engine is small
relative to a VU9P and the KU5P board has only 2 GiB of DDR4 and one memory channel. The port buys two
things, in order:

1. **Weight capacity and bandwidth.** Four DDR4 channels. With the mining-typical 4 × 4 GB UDIMMs that is
   16 GB of weights; with 4 × 16 GB UDIMMs, 64 GB. Peak is 19.2 GB/s per channel at DDR4-2400 (2400 MT/s
   × 8 B) and 76.8 GB/s aggregate [datasheet arithmetic on the board file presets]. The engine measured
   72% of peak on the KU5P channel [measured: `docs/hw-library/mig-ddr4.md`]; planning 70–85% per channel
   gives about 54–65 GB/s aggregate sustained [assumption: the same efficiency class transfers to the
   64/72-bit MIG; Li et al. reached 85% on an UltraScale+ DDR4 system, `docs/hw-library/mig-ddr4.md`].
   One engine instance per channel multiplies the M1 result by four.
2. **A second machine in the slot.** The engine currently shares a host CPU with production decode. A
   VU9P card with a 100G link takes activations from a peer machine over QSFP28 and returns rows, so the
   weight engine becomes a network-attached device instead of a PCIe device of one host.

What does not change: the bit-exactness contract. Every (row, column) result must equal the x86 AVX2
`ggml_vec_dot_iq4_xs_q8_K` order bit for bit, as on the KU5P [measured: M1/KC verification history].
Row-splitting across engines keeps each row's float chain on one engine, so the port adds no rounding
point (section 8).

## 2. Licensing: does Vivado 2026.1 build for XCVU9P?

**Not on the free tier.** From 2026.1 Vivado moved to a tier-based subscription model — Basic, Core, Pro
(annual) and Enterprise, Gold (perpetual) — and a valid licence file is required before the tool launches
at all [datasheet: UG973 v2026.1, chapter 2, "Device Availability by Subscription Tier"]:

| Device family | Basic | Core | Pro | Enterprise/Gold |
|---|---|---|---|---|
| Virtex UltraScale+ (incl. XCVU9P) | **None** | All | All | All |
| Kintex UltraScale+ (incl. XCKU5P) | XCKU3P, XCKU5P | All | All | All |
| Alveo cards | "Supported through the dedicated Alveo tier only" | | | |

Consequences, checked against what this project already runs:

- The existing build host compiles XCKU5P under the free tier, which the table confirms (XCKU5P is in
  Basic) [measured: `docs/m1-hw-integration.md` section 6, "BASIC licence"]. **That licence does not cover
  XCVU9P.** Every build in this plan needs at least Core (or Enterprise/Gold, or an evaluation key).
- The free "Alveo tier" is a device tier for Alveo cards (XCU200/XCU250), not for the bare XCVU9P in this
  board, and it is documented as a device tier only — whether it even permits non-Vitis custom shells is
  untested [assumption: it does not help here; the card is not an Alveo device. Do not spend time on it
  before a Core-tier key exists].
- Fallbacks, in order:
  1. **60-day evaluation**: UG973 documents generating a free evaluation licence that enables the
     Enterprise feature set [datasheet: UG973 v2026.1, chapter on licence management]. Good enough for
     bring-up and the first builds.
  2. **Core or Pro subscription** for anything longer. Check current pricing before committing; this is
     open question 13.2.
  3. Vivado Lab Edition (free) programs devices over JTAG without a design licence — flash recovery does
     not wait on the tier question [measured: Zetheron instructions use Vivado Lab Edition for exactly
     this].

What to verify on the day: `vivado -mode batch -source <(echo "puts [get_property NAME [get_parts xcvu9p*]]; exit")`
plus a one-cell trial synthesis of `fwe_axi_wrap` for `xcvu9p-fsgd2104-2L-e` under the installed licence.
The licence error, if any, appears at the first synthesis or bitstream step, not at project creation
[assumption: standard Vivado behaviour; the trial build settles it in minutes].

## 3. Bring-up of a damaged card

The card is damaged; the nature of the damage is unknown. Bring-up therefore starts with no assumptions
about what works, and every step has a stop/go gate. The order is chosen so that the cheapest, least
invasive probes come first and nothing can make the damage worse.

### Step 0: pre-power

1. **Drying.** The PCB is being cleaned with isopropyl alcohol. Do not apply power until the board is
   fully dry — isopropyl is hygroscopic enough to leave conductive residue while wet, and liquid in
   DIMM sockets or under the heatsink takes hours to evaporate. Gate: visual inspection under good light,
   no wet film, no smell of solvent; wait at least overnight in a dry room after the last wipe
   [assumption: conservative hold time; there is no datasheet for "wet PCB"].
2. **Visual inventory.** Photograph both sides. Compare part placement and silkscreen against the
   VCU1525 board files and, if the owner obtains the schematic, against it directly. Record every part
   that differs from the VCU1525 reference design (XBB1526 is an unverified family revision; question
   13.1). Look specifically for: burnt or discoloured components near the power stages (LTC3884 and the
   VCCINT phases), cracked DIMM latches, bent PCIe edge fingers, QSFP cage damage, the fan and its
   connector.
3. **Unpowered electrical checks** with a multimeter, no PSU connected:
   - PCIe edge: 12 V pins must not short to ground; 3.3 V must not short to ground.
   - Each 8-pin PCIe aux connector: 12 V to ground resistance.
   - DIMM sockets: 2.5 V/1.2 V rails not shorted (compare the four sockets against each other).
   Gate: no dead short on any rail. A rail near 0 Ω stops the plan until the fault is found.

### Step 1: power with no PCIe host, fan confirmed

1. Power the card without a PCIe host first: a powered mining-style riser feeds slot 12 V and 3.3 V from a
   bench or spare ATX supply (paperclip or switch on PS_ON), with the aux 8-pin from the same supply. No
   host bus is attached, so a fault cannot take a host down with it. Then measure: the fan spins (the VCU1525 is an actively cooled board [assumption: verify — the board file
   declares `heat_sink_type=medium`; mining practice added case fans]), no component gets hot in the
   first minute (finger-safe IR or touch test on the power stages), current draw from the aux rail is
   small while unconfigured.
2. Gate: rails up, no thermal event, no shutdown cycling. Stop condition: the LTC3884 refusing to enable
   or cycling points at a power-stage fault — do not proceed to JTAG until stable.

### Step 2: JTAG chain inventory

1. Connect the front USB to a separate machine (Vivado Hardware Manager, free Lab Edition is enough).
   Expected: one `xcvu9p_0` target. Read the IDCODE. If a second device appears in the chain (a board
   controller), record it — the Alveo cards carry a satellite controller in the chain; the VCU1525 board
   files list only the FPGA [measured: XilinxBoardStore board.xml jtag_chain has only `part0`]
   [assumption: no satellite controller on this board; whatever the chain shows is the truth].
2. Read SYSMON over JTAG: VCCINT, VCCBRAM, VCCAUX, VCCO banks, temperatures. At 0.85 V stock VCCINT with
   an unconfigured die, expect VCCINT near 0.85 V and die temperature near ambient. Absolute maximum Tj
   is 125 °C [datasheet: DS923 v1.5, absolute maximum ratings].
3. Dump the configuration flash ID (mt25qu01g expected) and the first sectors — this tells us which
   image sits in the user region (likely a mining bitstream) without erasing anything.
4. Gate: IDCODE sane (device not in a locked/hot state), SYSMON rails within the DS923 operating ranges
   (VCCINT 0.825–0.876 V at 0.85 V setting [datasheet: DS923 v1.5, DC characteristics]), flash ID
   matches. Go/no-go recorded per rail.

### Step 3: first volatile bitstream (the real "does the die work" test)

1. Build a trivial design (LED blink + SYSMON AXI dump + the engine's ID register) for
   `xcvu9p-fsgd2104-2L-e` from the VCU1525 board-file pins (LEDs BC21/BB21/BA20, DIP switches, UART).
   **Starting XDC: the Rosebud project's working VCU1525 file**
   (`fpga_src/boards/VCU1525_200g_8RPU/fpga.xdc`), MIT-licensed (LICENSE, copyright Moein Khazraee
   2019–2023) [measured: fetched and compared 2026-12-17]. It covers the four 300 MHz DDR reference
   clocks, the SI570 user clock, LEDs, reset, DIP switches, UART, both QSFP28s (QSFP0 on GTY quad 231),
   DDR4 and PCIe, for `xcvu9p-fsgd2104-2L-e` — the same assignments as the corundum XDC, which is the
   same file lineage with more config constraints and I/O timing exceptions added. Cross-check both
   against the XilinxBoardStore board files; where all three agree, treat the pin as settled; where they
   differ (Rosebud leaves a few QSFP0 TX/RX lines active that corundum comments out), resolve against the
   board files and the silkscreen during bring-up. Load over JTAG (volatile; nothing in flash is
   touched).
2. Gate: bitstream loads, DONE goes high, the UART echoes, SYSMON shows a temperature rise consistent
   with an active die. This proves die, JTAG, configuration path and at least one I/O bank.
3. **Mining bitstream in flash does not block any of this.** JTAG programming overrides the mode pins;
   the flash is only read at power-up [datasheet: UG570 configuration behaviour; UG1289 v1.1 "JTAG mode
   is always available independent of the mode pin settings"]. Replacing the flash image, if wanted, is a
   separate, later step (section 12): generate an MCS with `write_cfgmem` (interface spix4, size 128,
   compressed bitstream), program the `mt25qu01g`, expect tens of minutes of programming time and about
   15 s boot-from-flash [measured: Zetheron non-volatile guide]. On the Alveo cards the region below
   0x01002000 is a write-protected golden image [datasheet: UG1289 v1.1]; whether the BCU1525 flash has
   the same layout is unknown [assumption: it does not — mining MCS files occupy the user region; back up
   the flash contents before erasing anything, so the card can be returned to its as-found state].

### Step 4: per-channel DDR4 memory test

1. Read the SPD EEPROMs over the board's I2C (the I2C bus at BF20/BF17 with the mux; on the BCU1525 the
   QSFP I2C hangs off a mux at address 0x74 alongside SYSMON and the user clock [measured: d953i
   BCU1525_QSFP.xdc comments]) to learn what is actually populated: which sockets, which DIMM part, what
   size. Mining BCU1525s commonly carry 4 GB UDIMMs; the community flow supports Crucial Ballistix 4 GB,
   Micron 8 GB and Samsung 4/16 GB UDIMMs [measured: d953i Memory/ custom part files]. Do not assume the
   Alveo 64 GB RDIMM config — this board takes UDIMMs [measured: d953i XDC].
2. Build a shell with one MIG on the channel whose DIMM is present, run a full-capacity write/readback
   test (the same test the KU5P bring-up used: 0 bytes different over the whole DIMM).
3. Repeat per populated channel.
4. Gate per channel: calibration completes and a full-capacity write/readback is clean. A channel that
   fails calibration twice gets marked bad and excluded; the engine plan works with 2 or 3 channels
   (section 7) — 4 is the target, not the floor.
5. If a DIMM itself is suspect: swap sockets before condemning the channel. Sockets are UDIMM; the DIMMs
   are replaceable consumer parts (question 13.3).

### Step 5: PCIe enumeration

1. Power the host with the card seated. Expect a Gen3 x16 link: the board wires all 16 lanes
   [measured: corundum XDC], the target host slot is x16 electrically to the CPU. Record the trained
   width/speed from `lspci` and the kernel log — the KU5P host trained only x4 because of its slot; this
   host is specified x16 [assumption: verify the trained link on the day; a x16 card in a x16 slot
   should train x16].
2. With a trivial XDMA bitstream: BAR enumeration, one H2C/C2H transfer, `lspci -vv` capability dump.
3. Gate: link trains at Gen3 x16 (or a documented lower state), DMA works both directions, no AER errors
   under a 10-minute loop.

### Step 6: thermals at load

Run a power-virus-class bitstream (or the engine itself streaming DDR4) and watch SYSMON: Tj, VCCINT
current draw, and the fan. The -2LE device at 0.85 V follows the standard -2 timing and temperature
specification; operation above Tj 100–110 °C is a limited-lifetime region (1% of device lifetime up to
110 °C) [datasheet: DS923 v1.5 note 14]. Gate: sustained Tj below 90 °C with the intended chassis airflow;
if not, fix cooling before the engine builds (section 11).

## 4. Shell: XDMA, BARs, register map

**Keep the existing shell architecture: XDMA, not QDMA, for the first build.**

- The KU5P shell is proven end to end with XDMA: BAR0 32 KiB user (AXI-Lite, engine at offset 0x6000),
  BAR2 64 KiB XDMA config, H2C/C2H through the character devices, `poll_mode=1` in production
  [measured: `docs/hw-library/board.md`; `docs/m1-hw-integration.md` section 8]. The host backend
  (`fwe-engine` `backend-fpga`) speaks exactly this: BAR0 MMIO at 0x6000, `pwrite`/`pread` on
  `/dev/xdma0_h2c_0` and `/dev/xdma0_c2h_0`, no `readv`/`preadv` (kernel panic — xdma driver bug,
  `docs/hw-library/board.md`) [measured: fwe-engine `crates/backend-fpga/src/xdma.rs`].
- XDMA supports up to four H2C and four C2H channels, poll mode, and an AXI4-Lite master BAR
  [datasheet: PG195, feature list]. That is exactly what a four-engine card needs without changing IP.
- QDMA (PG302) is the later option if per-queue streaming or descriptor bypass becomes the bottleneck:
  it offers AXI4 Memory Mapped and AXI4-Stream per queue, 2048 descriptor rings, and internal-descriptor
  modes [datasheet: PG302, feature list]. It would replace the driver and the backend transport — not
  worth it before the M2 descriptor-bypass step of `docs/m2.md` has measured what a software ring alone
  saves.

**Register map: unchanged, extended by segmentation.** The engine's AXI-Lite segment (13-bit address,
`ID` 0x000 … `FREE_HI` 0x074, `K` at 0x038, `PARAMS2` at 0x03C with K_MAX in [7:0]) stays byte-identical
[measured: `docs/m1-hw-integration.md` section 4; `docs/m2-kcolumn.md` register table]. Four engines get
four 8 KiB segments in the user BAR, at 0x6000, 0x8000, 0xA000, 0xC000 — the KU5P layout already reserves
the segment size and leaves 0x5000 free; the user BAR only needs to grow from 32 KiB to 64 KiB, which is
an XDMA configuration, not an RTL change [design; the XDMA BAR sizes are IP parameters, PG195]. The host
constants to update live in one place (`BAR0_MAP_BYTES`, engine base per instance) [measured:
fwe-engine `xdma.rs`].

Hosts that must keep working: `fwe-test` (probe/id/refgen/stress/bw), the llama.cpp hook, and
`fwe-engine` `backend-fpga`. All of them derive everything from the register block and PARAMS/PARAMS2
readback [measured: `docs/m2-kcolumn.md`, KC6 host behaviour]. A KU5P-protocol host pointed at engine 0
of the new card works with no changes.

**Clocking note.** The engine runs on the MIG `ui_clk`. At DDR4-2400 the MIG user clock is 300 MHz (4:1
over the 1.2 GHz DRAM clock), against 333.25 MHz on the KU5P [measured: KU5P MIG at TimePeriod 750;
datasheet arithmetic for 2400 MT/s]. The engine closes 333 MHz on KU5P-2 with WNS +0.018 ns
[measured: `docs/m2-kcolumn.md`], and the Virtex -2 at 0.85 V carries the same primitive limits (DSP48E2
775 MHz, block RAM 737 MHz, UltraRAM 600 MHz with OREG, BUFG 775 MHz) [datasheet: DS923 v1.5 Tables 33–36,
-2 at 0.85 V columns — identical values to DS922's Kintex -2 columns]. So 300 MHz is comfortable, and the
host's `ENGINE_CLOCK_HZ` becomes a board-profile constant (333.25e6 → 300e6) [measured: the constant
exists in fwe-engine `xdma.rs`].

## 5. Memory subsystem

### Layout and configuration

| Item | Decision | Source |
|---|---|---|
| Controllers | 4 × MIG, one per DIMM socket, 512-bit AXI each (board file preset), 300 MHz `ui_clk` | [measured: XilinxBoardStore vcu1525 preset.xml: 4 presets `ddr4_sdram_c0..c3`, MTA18ASF2G72PZ-2G3, TimePeriod 833, AXI 512] |
| BCU1525 DIMMs | UDIMM 64-bit rank 1; per-channel AXI width and capacity follow the SPD read (section 3, step 4). Custom MIG part files for the actual DIMMs; the community flow provides Ballistix/Micron/Samsung part CSVs | [measured: d953i BCU1525 XDCs and Memory/ custom part files] |
| Speed | DDR4-2400 first. DDR4-2666 on UDIMMs needs a MIG patch; the community flow ships one for current Vivado (and a 2025.2 variant) — optional later step | [measured: d953i Patches/xilinx_mig `time_periods*.patch`, create_project.tcl comment] |
| Peak bandwidth | 19.2 GB/s per channel, 76.8 GB/s aggregate at 2400; 21.3/85.3 at 2666 | [datasheet arithmetic] |
| ECC | None on UDIMMs. The KU5P board also has no ECC on its x16 parts; the engine's bit-exact test gates catch corruption, and the weight regions are written once and read many times — consider a host-side CRC over loaded regions as a cheap integrity check | [measured: d953i XDC; design suggestion] |

### One engine per channel, no crossbar

The KU5P engine is a self-contained AXI master over one MIG [measured: `docs/m1-hw-integration.md`].
The port replicates that unit: **four engine instances, each with its `m_axi` on its own MIG through its
own SmartConnect port, its own activation/result regions in its own channel**. No engine ever reads
another channel. A crossbar was considered and rejected: it would add latency and LUTs in front of
streams that are 72% efficient today, and the workload never needs it — the scheduler splits matrices by
rows (section 8), so each engine owns a disjoint row range of the same matrix
[measured: fwe-engine `SplitMatMulScheduler` splits by `RowRange`].

Expected per-channel sustained rate: the engine achieved 7.66 GB/s of a 10.66 GB/s peak (72%) on the KU5P
MIG [measured]. The VCU1525 MIG is a different controller width (512-bit AXI) and DIMM type; plan for
13.5–16.3 GB/s per channel (70–85%) and measure first [assumption]. The 28% loss on the KU5P was never
attributed (engine credit loop versus controller) — `docs/hw-library/mig-ddr4.md` lists the counter
builds that would settle it; the four-channel build is a chance to run that diagnosis on a channel with
headroom.

### SLR placement and crossings

The device has 3 SLRs [datasheet: DS962]. On the U200 floorplan the PCIe lanes land in SLR0, both QSFP28s
in SLR1, and the DDR4 connections span the SLRs [datasheet: DS962 v1.7 Figures 3]. On this board the
exact mapping is: PCIe quads 224–227 and QSFP quads 230/231 are all in the X1 GT column (X1Y20–X1Y51)
[measured: corundum XDC]; the per-channel MIG banks follow the DIMM socket pin groups and are read from
the first placement, not assumed [assumption: verify with a Vivado site query during the first
one-channel build, as was done for the KU5P].

Design rules for the build:

- **One engine per SLR third where possible, engine and its MIG in the same SLR.** Each engine is about
  62.6k LUTs [measured: `fwe_0` in the 2026-12-16 build]; four engines plus four MIGs, XDMA, CMAC and
  SmartConnects land near 450–500k LUTs, under half the device [arithmetic], so there is room to place
  without pressure.
- **No engine-internal signal may cross an SLR.** The engine is a single-clock closed pipeline
  [measured: `docs/m1-rtl-architecture.md`]; each instance fits one SLR (62.6k LUTs against roughly 394k
  LUTs per SLR [arithmetic from DS890's 1,182k over 3 SLRs]).
- The only planned crossings are AXI paths engine→MIG and XDMA→SmartConnects. Keep each on the
  same-SLR side where the MIG allows; where a crossing is unavoidable, it is a registered AXI path, not a
  fanout cone.
- SLR crossings use Super Long Lines (SLL); registered crossings can be locked into Laguna register sites
  with `USER_SLL_REG`, and AMD recommends CLOCKREGION-range pblocks over LAGUNA ranges for SLR
  partitioning [datasheet: UG949 2026.1, "Super Long Line (SLL) Routes" and the SLR partition sections].
- Timing target: 300–333 MHz. 300 MHz is the DDR4-2400 `ui_clk`; 333 MHz returns if the DDR4-2666 patch
  is adopted. Both are far inside the -2 (0.85 V) primitive limits [datasheet: DS923]. The KU5P build
  met 333 MHz with +0.018 ns WNS [measured]; expect the VU9P first build to close 300 MHz without
  heroics [assumption].

## 6. Scaling the engine: four instances

### Fabric

Each engine instance is the K-column engine unchanged: `fwe_axi_top` + `fwe_dot_top` with K = 1..4
[measured: `docs/m2-kcolumn.md`]. The K_MAX = 4 register behaviour (`K` at 0x038, sticky, `PARAMS2[7:0]`
readback) is per instance. No shared state between instances — the only shared fabric is the shell
(XDMA, SmartConnects, and later the CMAC).

Resource check [arithmetic from measured KU5P numbers; the VU9P build replaces the estimate]:

| Block | Per instance | × 4 |
|---|---|---|
| LUTs | 62,620 | 250,480 (21% of 1,182K) |
| BRAM tiles | ~30 of the 137.5 total (engine share of the KU5P build) | ~120 of 2,160 |
| DSPs | ~30 of 118 total | ~120 of 6,840 |

The KU5P whole-design numbers include the shell; the VU9P shell (4 MIG + XDMA + 2 SmartConnect tiers +
CMAC) will be larger than the KU5P shell, but the device has 5.4× the LUTs, 4.5× the BRAM and 57× the
DSPs of the KU5P [datasheet: DS962/DS890 vs DS890]. Capacity is not the constraint; SLR congestion near
the MIGs is the thing to watch in the first build.

### Per-instance job rings

The KU5P card runs one job at a time; the host drives it through posted register writes and a `DONE`
poll [measured: `docs/m1-hw-integration.md` section 8]. With four instances the host has four
independent engines. Two ring designs were considered:

- **Chosen: one host ring pair per engine instance** — four SPSC ring pairs, one dedicated
  `AsyncFpgaWorker` thread each. This mirrors what exists: the worker already owns one `XdmaDevice`, one
  in-flight job, pre-allocated staging, and a lock-free submission/completion pair
  [measured: fwe-engine `crates/backend-fpga/src/worker.rs`, `ring.rs`]. Four workers are four copies of
  a proven object. XDMA serves four H2C/C2H channel pairs from one IP [datasheet: PG195], so each worker
  opens `/dev/xdma0_h2c_{0..3}` and its engine segment.
- Rejected for now: one worker multiplexing four engines round-robin. It would serialize jobs behind one
  in-flight slot and add a scheduler to the hot path; revisit only if four worker threads cost more CPU
  than the gains (they are parked between requests today [measured: worker spin-then-park behaviour]).

### How the scheduler shards rows

`SplitMatMulScheduler::execute_split` takes a `RowRange` for the FPGA share and a `RowRange` for the CPU,
submits the FPGA slice first, and merges both outputs [measured: fwe-engine `crates/runtime/src/scheduler.rs`].
The change for four engines:

1. Split the FPGA `RowRange` into N contiguous sub-ranges (N = healthy channel count), one per engine,
   sized by each engine's measured rate so all N finish together — the same balance rule the CPU/FPGA
   split already uses, applied once more [design; the split rationale is `docs/m1-design.md`].
2. Each engine's weights for its sub-range are uploaded to its own channel at its own `W_BASE`; the
   existing 4 KiB-aligned repack and `W_LEN == GROUPS * 4 * NB * 136` rules apply per channel unchanged
   [measured: `docs/m1-hw-integration.md` section 2].
3. Activations: the K-column activation blob (K blobs back to back) is H2C-written into each engine's
   channel, or written once to channel 0 and copied by the engines' AXI masters if per-call H2C cost
   shows up — measure first (the KU5P activation copy is 0.5–2 µs inside the engine [measured:
   `docs/m1-hw-integration.md` section 3]).
4. Results: each engine writes its sub-range's rows to its own result region; the host merge concatenates
   sub-ranges in row order. Bit-exactness is untouched: every (row, column) keeps its own float chain on
   exactly one engine, and row-major result packing is per instance [measured design argument from
   `docs/m2-kcolumn.md` decisions 2 and 6].
5. `AsyncFpgaWorker` gains a per-engine device handle and ring; `FpgaBoardProfile` gains the BCU1525
   profile (channel count, per-channel capacity, clock) — the profile type already carries
   `ddr4_channels` [measured: fwe-engine `lib.rs`, `FpgaBoardProfile`; note the existing `alveo_u200`
   constructor assumes 64 GiB and 77 GB/s, which is the Alveo RDIMM config, not this board].

### What the numbers say a four-engine card delivers

| Quantity | KU5P today [measured] | 4 × BCU1525 channel [assumption, to measure] |
|---|---|---|
| Sustained weight rate per engine | 7.66 GB/s | 13.5–16.3 GB/s |
| Aggregate weight rate | 7.66 GB/s | 54–65 GB/s |
| Effective rate at K = 3 (3 columns per weight stream) | 23.0 GB/s equivalent | 162–195 GB/s equivalent |
| Engine time, ffn_up 2,264 × 5,120, K = 4 | 810.4 µs (one engine, whole matrix slice) | ~203 µs for the same slice split 4 ways |
| Host overhead per call | 37–55 µs | unchanged per engine; 4 calls per matrix in parallel |

For scale: the KU5P step-5/KC6 production model put the engine's fair share of rows at about 12% at
K = 3 against a 62 GB/s CPU [measured: `docs/m2-kcolumn.md`]. At 54–65 GB/s aggregate the fair share
rises to roughly half the matrix against the same CPU class, and the production gain stops being
fair-share-bound — the per-call overhead and the MTP pass structure become the next limits
[assumption: model to be re-run with measured numbers; `docs/m2.md` predicted +8% from a doubled engine
rate alone].

## 7. Network: 100G CMAC on QSFP28

### Why and what traffic

The engine's input is small and its output is small: per matmul call, one activation blob in and
row results out. Sizes for the target model's shapes [arithmetic from the measured layout]:

| Shape | Activation blob in (K columns) | Results out (rows × K fp32) |
|---|---|---|
| ffn_up 2,264 × 5,120, K = 3 | 3 × (5,120 B qs + 80 fp32 scales) ≈ 16.4 KB | 2,264 × 3 × 4 B ≈ 27.2 KB |
| ffn_down 668 × 17,408, K = 3 | 3 × (17,408 + 272) ≈ 52.5 KB | 668 × 3 × 4 B ≈ 8.0 KB |

At one token with ~200 offloaded calls, that is on the order of a few hundred kilobytes in and out per
token — trivial against 100G (12.5 GB/s line rate: the largest blob above serializes in about 4 µs)
[arithmetic]. The network exists to attach the card to a different host, not to move weights. Weights
never cross the network (lesson 8 of `docs/lessons-from-exact-moe-inference.md`: ship activations and
rows, never weights, over a slow link — and no link is slower than the card's own DDR fill path).

### Link and peer

- Peer: a DGX Spark class machine with an NVIDIA ConnectX-7 100G port, direct-attached (DAC or AOC) to
  QSFP0. The Spark-class host is the natural peer because the exact-inference work already runs there and
  its per-layer window is measured: about 0.3 ms at 2-bit-class weights to about 2 ms at 4-bit-class
  [measured: `docs/lessons-from-exact-moe-inference.md` section 6]. A round trip budget of ≤ 50 µs fits
  every measured window with two orders of magnitude to spare [arithmetic].
- CMAC: the VU9P has integrated 100G Ethernet MACs with RS-FEC; the CAUI-4 lanes must come from one GTY
  quad in the CMAC's clock region or up to two regions above or below [datasheet: PG203, CMAC/GT
  selection rules — the same rule the KU5P analysis used in `docs/hw-library/ku5p-die.md`]. On this board
  each QSFP has its own quad (231 and 230) and its own reference clock path (SI570 via buffer, and the
  SI5335 with FS-pin-selectable 156.25/161.1328125 MHz) [measured: corundum XDC; d953i BCU1525_QSFP.xdc],
  so each port can carry its own CMAC. Which CMAC sites the -2L FSGD2104 device offers, and their clock
  regions relative to quads 230/231, come from a Vivado site query at build time [assumption: sites
  adjacent to the quads exist, as on the KU5P where the CMAC sits in the QSFP quad's region; the site
  query settles it]. The CMAC subsystem core is no-charge with Vivado [datasheet: PG203, licensing].
- PHY: 100G CAUI-4 over DAC for in-rack runs. RS-FEC on. QSFP module temperature limits apply to the
  optical modules if AOCs are used instead [datasheet: DS962 v1.7, Network Interfaces, for the sibling
  card's module classes].

### Raw Ethernet frames vs RoCE v2

**Start raw.** A custom L2 framing (etherType + a small header: job id, layer id, sequence, length) over
the CMAC, with a matching userspace sender on the ConnectX-7 side (raw sockets or DPDK/DOCA).

- The payload is fixed-shape, connection-free and retransmit-free by design: the host recomputes any
  missing or late result on the CPU, exactly the deadline-with-local-fallback rule that made the remote
  helper work pay in the exact-inference work [measured: `docs/lessons-from-exact-moe-inference.md`
  section 6: adaptive caps turned −37% into +4%].
- Raw frames keep the FPGA side free of IP/UDP/RoCE offload machinery and keep the latency deterministic.
  The measured round trips that matter on tuned links were 81–86 µs over USB-tethered 10G and the
  hardware floor below that is unknown — the plan's gate is a measured p50 well under the 0.3 ms window,
  not a specific technology [measured: lessons section 6; the 100G gate is in section 12].
- **RoCE v2 is the fallback**, not the start: it buys interop with anything that speaks RDMA and loses
  determinism (PFC tuning, NIC cache warm-up, the sleep-state traps the lessons document records). Add it
  only if raw framing cannot meet the latency gate or a second consumer needs RDMA semantics.

### Traffic and latency budget

Per layer, per token, at K = 3 (production pass shape [measured: `docs/m2-kcolumn.md`]):

| Step | Bytes (typical) | Time at 100G |
|---|---|---|
| Activation blob up (ffn_up shape) | ~16.4 KB | ~1.3 µs wire |
| Rows back | ~27.2 KB | ~2.2 µs wire |
| Round trip, wire | | ~3.5 µs |
| Round trip, measured gate | | ≤ 50 µs p99 including host software both ends |

Budget holds only if the card's engine time per call (~200 µs at K = 4 today for a full slice; ~50 µs
per engine when split 4 ways) overlaps the network wait rather than serializing after it — the job
submission order (submit all four engines, then wait) already does this on the PCIe path [design].

## 8. Power and thermal

| Item | Value | Source |
|---|---|---|
| Power inputs | PCIe slot (75 W class) + 8-pin PCIe aux on the upper back edge of the card | [measured: Zetheron instructions, step 6: "connect an additional 8-pin PCIe power connector to the upper back of the card"] |
| PSU sizing | Mining guidance: allow 350 W per card | [measured: Zetheron instructions, required hardware list] |
| Core voltage | 0.85 V stock (LTC3884, NVRAM-persistent setting); mining practice ran 0.70–0.95 V | [measured: Zetheron non-volatile guide and instructions] |
| Cooling | Active heatsink + fan on the VCU1525-class board; mining rigs added high case airflow on open frames. Mechanical reference: the `d953i/vcu1525_mechanical` repo (Apache-2.0) has STEP models and drawings of the board (active and passive versions), the heatsink, heat spreaders, cover and bracket — dimensions are hand-measured and "for reference only", but they give heatsink and clearance numbers for the enclosure plan | [assumption: board files declare `heat_sink_type=medium` with 20–30 °C heatsink range; Zetheron requires "high ambient airflow". Verify the fan in bring-up step 1.] |
| Die limits | Absolute max Tj 125 °C; −2LE above Tj 100 °C is a limited-lifetime region (up to 110 °C bounded to 1% of device lifetime) | [datasheet: DS923 v1.5 absolute maximums and note 14] |
| Monitoring | SYSMON (UG580 measurement-error note applies: account for ±3 °C class errors when reading) | [datasheet: DS923 v1.5 note 13] |
| Sibling card comparison | Alveo U200/U250: 215 W card load (65 W slot + 150 W aux), 225 W tier with the 8-pin aux; card shutdown at FPGA 107 °C / board 125 °C by the satellite controller; passive card needing 300–750 LFM depending on inlet temperature and QSFP rating | [datasheet: DS962 v1.7 Tables 1, 6, 9–12; UG1289 v1.1 Table 1] |

Notes:

- The 350 W per-card PSU figure is a supply budget for mining clocks and voltages, not a board rating;
  this design targets the stock 0.85 V and the engine's measured power class (the KU5P build box never
  reported card-level power, so the engine's draw is unmeasured [assumption: expect well under the
  mining load; SYSMON + aux-rail measurement in bring-up step 6 gives the real number]).
- The aux connector must be populated before heavy fabric activity; running slot-only limits the card the
  same way it limits the Alveo (which drops to a 53.5 A VCCINT cap without aux [datasheet: DS962 v1.7
  Table 6 — the sibling's protection table; the BCU1525's LTC3884 limits are read off the board's PMBus
  during bring-up]).
- The target host's front-to-back chassis airflow aimed at the slot suits this card; the fan is still
  required and its failure is a bring-up gate [assumption; mining cards are often found with dead fans —
  check and replace before load].

## 9. Milestones

Each milestone has a measurable gate. Bit-exactness gates reuse the existing harnesses (refgen vectors,
H0/H1/H2/H4, `fwe verify-fpga`) unchanged.

| # | Milestone | Gate |
|---|---|---|
| M0 | Bring-up inventory (section 3, steps 0–2) | Board dry and inspected; rails up without shutdown; JTAG IDCODE read; SYSMON rails in DS923 range; flash ID + backup taken |
| M1 | Die alive | Volatile LED/SYSMON/UART bitstream loads and runs; temperature rises with activity; 24 h soak at idle with no drift or shutdown |
| M2 | One channel of DDR4 | MIG calibrates; full-capacity write/readback 0 bytes different; repeat for every populated channel; SPD contents recorded |
| M3 | PCIe host link | Gen3 x16 trains; XDMA BAR map as section 4; H2C/C2H loop 10 min without AER or driver incident; measured H2C and C2H GB/s recorded |
| M4 | Engine on one channel, K = 1 | `fwe_0` at 0x6000, KU5P protocol unchanged; H1 refgen bit-exact; H2 1,000 jobs 0 mismatches; H4 GB/s and beats/cycle recorded against the 19.2 GB/s peak |
| M5 | Four engines | H2 across 4 engines (4 × 250 jobs) 0 mismatches; per-channel H4 within 10% of each other; aggregate GB/s ≥ 4 × min(single-channel); one process drives all four via 4 worker threads with pinned cores |
| M6 | K-column live, 4 engines | `fwe verify-fpga` bit-exact K = 1..8 against CPU reference; live CPU + 4-engine split at K = 3 with token ids identical to CPU-only; FPGA wait per step recorded |
| M7 | Flash and autonomy | Our shell as the MCS user image; power-cycle boots the engine without JTAG; the as-found flash image restorable from the M0 backup |
| M8 | Production A/B on the target host | The `docs/m2.md` success check: production-config benchmark, three rotations, Welch t > 5, outputs bit-identical to CPU-only; tok/s delta reported honestly whether positive or not |
| M9 | 100G link | IBERT on quad 231 with the DAC closes at CAUI-4; CMAC design links up; raw-frame ping-pong p50 ≤ 10 µs, p99 ≤ 50 µs; sustained ≥ 90 Gb/s with large frames |
| M10 | Network-attached engine | Activations-over-Ethernet prototype against the Spark-class peer: bit-exact rows vs the CPU reference across the link; measured per-layer latency inside the peer's measured window |
| M11 (optional) | DDR4-2666 | MIG patch applied; calibration on the actual DIMMs; full-channel test clean; H4 re-measured; adopt only if the gain is real and stable |

## 10. Risks

| Risk | Effect | Mitigation |
|---|---|---|
| Unknown hardware damage | Any subsystem may be dead | Bring-up gates isolate it; the plan works with 2–3 of 4 channels (M5 gate scales); power-stage faults stop everything early, cheaply |
| UDIMMs without ECC | Silent weight corruption shows up as wrong tokens, not errors | Bit-exact test gates per load; optional host-side CRC over weight regions; weights are re-loadable in about a minute over x16 [assumption: 16 GB at ~10 GB/s measured-class DMA] |
| Vivado tier cost | Builds blocked after the 60-day evaluation; the owner will not buy a licence for this card | Start the evaluation only once the card passes Steps 0–2 (Lab Edition covers those), and batch builds into that window; Lab Edition keeps programming/flash work unblocked; XSIM simulation runs on any tier [assumption: verify simulator tiering]. No open-source place-and-route and bitstream flow exists for XCVU9P as of 2026-12 (openXC7 covers 7-series only; prjuray is a dormant bitstream-documentation project), so there is no licence-free build path |
| −2L silicon at 333 MHz (2666 path) | Timing closure risk if 2666 is adopted | Baseline plan is 300 MHz; 333 MHz is only the optional M11; the -2 0.85 V primitive limits are identical to the proven KU5P -2 [datasheet: DS923] |
| SLR congestion near MIGs | Routing failures or frequency loss at 4 engines | One engine per SLR region, pblocks by CLOCKREGION range, Laguna registers on any forced crossing [datasheet: UG949]; first build measures, no assumptions |
| xdma driver quirks on the new host | The `preadv` panic class and poll-mode behaviour repeat | The backend already avoids vectored calls and documents the trap [measured: `docs/hw-library/board.md`]; run P0-style probes before bulk traffic |
| Mining flash image | Card boots a miner at power-up | JTAG override always available; M7 replaces the user image only after the M0 flash backup; volatile loads unaffected [datasheet: UG570/UG1289 configuration behaviour] |
| CMAC site/quad mismatch on -2L | 100G link cannot close on the wired quad | Site query before committing the CMAC into the shell; PG203 placement rule checked against the query result [datasheet: PG203] |

## 11. What transfers from the Alveo U200, and what does not

The Alveo documentation set (DS962, UG1289) is the best published reference for this board's class and
is cited throughout. What carries over directly: the die's resource and SLR facts, the QSPI/`mt25qu01g`
programming flow, the CMAC placement rules, the thermal-shutdown philosophy, and the write_cfgmem
parameters. What does not: the Alveo shell and its satellite-controller management (this board has an
LTC3884 PMBus core-voltage controller and, as far as the board files and the mining flow show, no
satellite controller in the JTAG chain), the RDIMM memory config (this board takes UDIMMs), the card
power/airflow tables, and — decisively — the Alveo licence tier does not cover this card's XCVU9P
(section 2).

## 12. Open questions for the owner

1. **XBB1526 identity**: is there a schematic or board file for the XBB1526 marking, or should bring-up
   treat it as VCU1525 rev-compatible and diff by silkscreen? (Assumption today: VCU1525-compatible.)
2. **Licence budget** (answered 2026-12-17): no paid licence. The plan fits inside free Lab Edition plus
   the 60-day Enterprise evaluation, started only after the card passes Steps 0–2.
3. **DIMMs**: what is actually populated (SPD read in M2 will answer), and is buying 4 × 16 GB UDIMMs to
   reach 64 GB on the table, or is the mining-typical 16 GB the working capacity?
4. **Fault history** (partly answered 2026-12-17): the card appears to have sat submerged in an unknown
   liquid. Surface rust on the shields and blue corrosion on capacitors; cleaned in 91 % isopropyl and
   dried at low oven heat. Step 0's rail-to-ground checks and per-part comparisons get extra weight. Still
   open: anything else known (transport, power event, mining
   thermal)? It changes which bring-up gates get extra attention.
5. **Aux power**: is a spare 8-pin PCIe (CPU/PEG-class) cable available from the host PSU for the card?
6. **Network peer**: which ConnectX-7 port and cable type (DAC length) on the Spark-class machine, and is
   installing a raw-frame sender there acceptable, or must the link speak an existing stack (RoCE)?
7. **Fan**: replace-or-keep decision if the stock fan is dead or noisy (mining heritage makes this likely).
8. **Flash policy**: keep the as-found mining image as the fallback boot image behind our MCS (dual-image
   by address), or wipe to a single image after the backup?
9. **DDR4-2666**: is the MIG-patch path (community-maintained) acceptable to try after M4, or is 2400 the
   stability bar for production?
10. **Host slot sharing**: the target host has one x16 slot — confirm no riser/bifurcation change is
    planned that would retrain the link below x16.

## 13. References

AMD documents (freely downloadable; versions read for this plan):

| Key | Document | Where |
|---|---|---|
| DS962 v1.7 | Alveo U200 and U250 Data Center Accelerator Cards Data Sheet | https://docs.amd.com/r/en-US/ds962-u200-u250 (PDF: DS962, 2023-06-23) |
| UG1289 v1.1 | Alveo U200 and U250 Accelerator Cards User Guide | https://docs.amd.com/r/en-US/ug1289-u200-u250-reconfig-accel |
| DS923 v1.5 | Virtex UltraScale+ FPGA Data Sheet: DC and AC Switching Characteristics | https://docs.amd.com/r/en-US/ds923-virtex-ultrascale-plus |
| DS890 v4.10 | UltraScale Architecture and Product Data Sheet: Overview | https://docs.amd.com/v/u/en-US/ds890-ultrascale-overview |
| UG973 v2026.1 | Vivado Design Suite User Guide: Release Notes, Installation, and Licensing | https://docs.amd.com/r/2026.1-English/ug973-vivado-release-notes-install-license |
| UG949 2026.1 | UltraFast Design Methodology Guide (SLR/SLL/Laguna sections) | https://docs.amd.com/r/2026.1-English/ug949-vivado-design-methodology |
| PG195 | DMA/Bridge Subsystem for PCI Express (XDMA) | https://docs.amd.com/r/en-US/pg195-dma-bridge |
| PG302 | QDMA Subsystem for PCI Express | https://docs.amd.com/r/en-US/pg302-qdma |
| PG203 | UltraScale+ Devices Integrated 100G Ethernet Subsystem (CMAC) | https://docs.amd.com/r/en-US/pg203-cmac-usplus |
| UG570 | UltraScale Architecture Configuration User Guide | https://docs.amd.com/r/en-US/ug570-ultrascale-configuration |
| UG580 | UltraScale Architecture System Monitor User Guide | https://docs.amd.com/r/en-US/ug580-ultrascale-systemmonitor |

Board files and community sources:

| Source | What it provided |
|---|---|
| XilinxBoardStore, `boards/Xilinx/vcu1525/1.3` (board.xml, part0_pins.xml, preset.xml) | The Vivado board part: pinout, 4 × MIG presets (MTA18ASF2G72PZ-2G3, 72-bit, AXI 512), JTAG chain, UART/LED/DIP pins, PCIe block location |
| corundum (Corundum NIC project), `fpga/lib/pcie/example/VCU1525/fpga/fpga.xdc` | Full community XDC: part string, config constraints, PCIe 16 lanes with GT site comments, QSFP0/1 quads and refclks, clocks, LEDs |
| Rosebud (UCSD sysnet), `fpga_src/boards/VCU1525_200g_8RPU/fpga.xdc`, MIT (© 2019–2023 Moein Khazraee) | Second working VCU1525 XDC, same lineage and assignments as corundum: 4 × 300 MHz DDR clocks, SI570 user clock, LEDs, reset, DIP, UART, both QSFP28s (QSFP0 = GTY quad 231), DDR4, PCIe. Used as the starting XDC (bring-up step 3) |
| d953i/vcu1525_mechanical (Apache-2.0) | 3D models and drawings of the VCU1525 board (active and passive enclosures), heatsink (STEP), heat spreaders, cover and bracket — hand-measured, reference-only, for heatsink/clearance planning |
| d953i/Custom_Part_Data_Files (Apache-2.0) | BCU1525-specific XDCs (UDIMM 64-bit note, QSFP I2C mux map), custom MIG part CSVs for Ballistix/Micron/Samsung UDIMMs, XDMA + 4 × MIG example build (tested to Vivado 2023.2), DDR4-2666 MIG patch |
| d953i/vcu1525_scripts | Multi-card bitstream loading scripts (VCU/BCU/BTU) |
| Zetheron Technology, "Non-Volatile FPGA Programming Guide" (2018) and "VCU1525 (VU9P) Crypto-Mining Installation & Operating Instructions" (2018) | Flash part (mt25qu01g), MCS flow and timings, 8-pin aux connector, stock 0.85 V core voltage, LTC3884/DC1613A voltage control, 350 W/card PSU sizing, airflow expectations |
