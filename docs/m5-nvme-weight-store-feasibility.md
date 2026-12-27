# M5 feasibility study: FPGA-direct NVMe weight/KV store on the KU5P bench card

Written 2026-12-24. Feasibility study only - no build. Owner's goal: the Samsung 9100 PRO 1 TB
(Gen5 x4 NVMe) going into the bench box (seattle-4, XPS 8950) becomes a store the FPGA controls
directly, bypassing the CPU, as a KV/weight store/cache for the fwe datapath.

**Verdict up front (updated 2026-12-27 after DDR4-BAR build + live NVMe->DDR4 benchmark): PROVEN
AND MEASURED on the existing XPS 8950 host — stop at design (a) host-orchestrated P2P.**
With the KU5P in the CPU x16 slot (`00:01.0` PEG10, full Gen3 x8, `MaxPayload=256 B`) alongside
the Samsung 9100 PRO on CPU M.2 (`00:06.0` PEG60, Gen4 x4), CPU root-port `P2P Support` enabled
+ `ACS` disabled in BIOS, and a 256 MiB 64-bit prefetchable `M_AXI_BYPASS` `BAR4` wired into
card DDR4 (`WNS=+0.045 ns`, `WHS=+0.010 ns`), **direct NVMe->FPGA DDR4 transfers are 100%
bit-exact (64 MiB SHA-256 verified, 0 AER errors)**, delivering **4.55 GB/s measured** peak
sequential fill (QD=4, 128 KiB IOs; **3.75 GB/s measured** at QD=1) with **zero bytes touching
host DDR5** and **73.7 us measured** 128 KiB QD1 p50 latency (**25.9% faster** than the
**99.5 us measured** host-RAM relay). Under concurrent `fwe_0` streaming (**9.83 GB/s measured**
alone), the single 32-bit DDR4 bus splits into **6.85 GB/s measured** engine read + **2.69 GB/s
measured** NVMe fill (**9.54 GB/s derived** combined = **89.5% derived** of the 10.66 GB/s pin
ceiling), confirming DDR4 is a time-sliced staging tier. Architecture stops at **(a)
host-orchestrated P2P** ("host-submitted control, NVMe-driven bulk data": `SQ + PRP + CQ` in
cached host RAM, payload to `BAR4`), keeping the **host-RAM relay (5.14 GB/s measured)** as the
fallback for hosts without P2P bits, dropping **(b) autonomous FPGA NVMe RTL**, and parking
**(c) BAR4->URAM/BRAM FIFO** for >32 GB capacity-overflow or 4-DIMM boards.

## 1. Hardware facts (measured or read from the build in hand)

Card: Chester-Gillon/fpga_sio `XCKU5P_SINGLE_QSFP_dma_ddr4`, xcku5p-ffvb676-2-i.

- **PCIe hard blocks: exactly one (`PCIE40E4_X0Y0`)**, counted from the device in Vivado 2026.1
  (`get_sites` on the routed go/no-go checkpoint). It is used by XDMA. A second root-port link
  for a directly-attached drive is impossible on this part. (The package bonds 4 GTY quads =
  16 GTYE4 channels; the edge x8 uses quads 225+226 per `pcie.xdc`, XDMA `select_quad=226`.)
- **Edge link today: Gen3 x4** - `lspci` on seattle-4: card LnkCap 8 GT/s x8, LnkSta 8 GT/s x4
  (downgraded by the PCH x4 slot; PCH root port `00:1c.0` caps at 8 GT/s x4). The XDMA IP is
  configured `pl_link_cap_max_link_speed = 8.0_GT/s` (Gen3), `X8`. Measured DMA (m1 doc):
  H2C ~3.4 GB/s, C2H ~2.2 GB/s.
- **XDMA configuration** (from the BD): `mode_selection=Advanced`, H2C/C2H DMA engines (M_AXI),
  AXI-Lite *master* bridge enabled (`axilite_master_en` = host BAR -> FPGA AXI-Lite, how the host
  reaches the engine's registers). **No outbound AXI-to-PCIe bridge** (`xdma_axilite_slave=false`)
  and no PCIe-to-AXI-MM aperture into card DDR4. So today's shell cannot issue a single TLP toward
  another device, and peers cannot DMA into card memory.
- **Card memory: 2 GiB DDR4-2666 on a 32-bit bus** (m4 doc: 10.66 GB/s theoretical, 9.86 GB/s
  measured read).
- Edge connector also exposes PERST# (K9, 3.3 V bank) and 100 MHz refclk (P7) - these are the
  card's own downlink signals; nothing on the card presents a socket for a second device.

Host: seattle-4 = Dell XPS 8950, i7-12700-class, Z690 PCH. Measured topology:

- CPU x16 root port `00:01.0` -> RTX 3050 (occupied, in use by fwe-serve).
- PCH root port `00:1a.0` (LnkCap **16 GT/s x4** = Gen4-capable) -> M.2 slot 1: SK hynix PC611
  (a Gen3 x4 drive; LnkSta 8 GT/s x4).
- PCH root port `00:1c.0` (8 GT/s x4 max) -> the FPGA card.
- **The XPS 8950 has two M.2 2230/2280 slots** (service manual); slot 2 is free. The 9100 PRO
  goes there. **Nothing to buy for attachment.** Whether slot 2 is PCH-attached like slot 1 gets
  confirmed by `lspci` after install (expected: yes; the manual does not say).

Drive: Samsung 9100 PRO 1 TB (MZ-VAP1T0), datasheet Rev 1.0 (Jan 2025): **PCIe 5.0 x4, NVMe 2.0**,
seq read 14,700 MB/s / write 13,300 MB/s at Gen5, 1,850 KIOPS rand read (QD256), 1 GB LPDDR4X
cache, V-NAND TLC, AES-256 + TCG Opal 2.0 (off by default). Datasheet footnote 3: **"backward
compatible with PCIe 4.0 x4 and 3.0 x4"**. In the XPS 8950 M.2 slot it will negotiate **Gen4 x4**
(port is 16 GT/s-capable, measured on slot 1): line rate 15.75 GB/s decoded = 7.88 GB/s.

## 2. Architecture options

### A. FPGA as root port, drive attached to the card (mcrl/NVMe style) - **not possible here**

The reference (`mcrl/NVMe`, below) puts a *second* PCIe hard block on the FPGA in root-port mode
and hangs the SSD off an OcuLink cable. The xcku5p has one PCIE4 site, occupied by XDMA. Dead on
this card, regardless of adapters. (A different part with 2+ PCIE4 blocks - xcku15p-class, or a
Versal - would reopen this; that is new hardware, out of scope.)

### B. Endpoint peer-to-peer through the host fabric - **the feasible architecture**

Both the FPGA (PCH RP#1) and the M.2 drive (PCH RP#25) sit under the same PCH. After the host
enumerates the drive and sets up its admin queues once, the steady state needs only memory TLPs,
and PCIe endpoints may issue memory transactions to any address:

- **FPGA -> drive**: NVMe doorbell writes (drive BAR0 +0x1000/0x1008/0x100C) and CQE polling are
  single memory writes/reads to the drive's BAR. Legal from an endpoint (P2P).
- **Drive -> FPGA**: NVMe READ commands place their PRPs at addresses inside an FPGA memory
  aperture; the drive's DMA engine writes completion data there (P2P memory writes into the
  aperture). The aperture would be card DDR4 exposed through the XDMA's PCIe-to-AXI bridge.

This is the "inverted queue" shape of `mcrl/NVMe` (queues in FPGA memory, drive fetches SQEs,
FPGA rings doorbells), rerouted through the host root complex instead of a dedicated OcuLink
link. The mcrl project measured the identical controller logic end to end on real hardware
(Gen3 x4 OcuLink, Samsung 980 PRO Gen4 drive negotiating Gen3): **QD1 read 2.4-2.84 GB/s,
write 2.4-2.43 GB/s, SSD-bound; their datapath itself runs at line rate** (README section 5).
Their measured caveats transfer: at QD>1 their 980 PRO coalesced reads (posted CQEs without
transferring payloads) - for a latency-focused KV/weight store QD1 is the operating point anyway.

Shell changes, in three stages - **stages D1/D2 are moot on this board (U1 failed; kept for
the record and for a future board that does route P2P)**:

| stage | change | what it buys | cost |
|---|---|---|---|
| D0 (today) | - | host-driven everything; kernel/SPDK in the loop | - |
| D1 | FPGA-issued doorbells. **Not `xdma_axilite_slave`** - PG195 is explicit that the XDMA's AXI4-Lite Slave reaches internal registers only and generates no host requests. The only fabric-initiated outbound path in Advanced mode is the H2C engine with `dsc_bypass_rd` descriptors (root-caused + working for host-RAM targets 2026-12-25 - see the XDMA gotchas section; peer targets still die at the root complex per U1). A Bridge-mode (PG194-style) shell has a true AXI->PCIe master. | CPU leaves the control loop | shell mode change + NVMe-issuer RTL |
| D2 | + PCIe-to-AXI-MM aperture ("PCIe to AXI Bridge Master" BAR) so drive DMAs land in card DDR4 | CPU leaves the data path too | aperture config or PG194 redesign; PRP/p2pdma software |

The drive's Gen4 x4 link (7.88 GB/s line) is faster than every path the FPGA can offer it on
this box (card link Gen3 x4, ~3.4 GB/s measured DMA) - the drive choice is not wasted, it
headrooms a future board and the host-side uses.

### C. Host-routed P2P caveat - **measured on 2026-12-24: it does not traverse on this board**

Both devices under one PCH is the friendly case in theory, but Intel does not document PCH
root-port peer forwarding, and the U1 probe (section 6, measured this day) settled it: the
Z690 root complex returns **Unsupported Request** for a peer-BAR memory read issued by the
FPGA, while the same engine read of host RAM completes with exact data. **Architecture B is
not viable on seattle-4 as-built.** What remains on this box: the drive talks to host RAM
(normal NVMe) and the FPGA talks to host RAM (normal XDMA DMA) - the CPU/kernel stays in the
loop between them. The CPU-free designs need hardware this bench does not have: a card with a
second PCIE4 block (root-port arch A), a PCIe switch chip between the slot and the two
devices, or a host board whose root complex forwards peer traffic (server-class).

## 3. Open-source NVMe host controller survey

| project | licence | HDL | what it is | fit |
|---|---|---|---|---|
| **mcrl/NVMe** (Seoul Nat'l Univ., active, 46 stars) | **BSD-3-Clause** | SystemVerilog | FPGA-resident NVMe host: second PCIE4 block as root port, SSD on OcuLink x4, XDMA host link, "inverted queue" (queues in FPGA BRAM, drive fetches SQEs, HW doorbells), autonomous HW bring-up sequencer, host tools + xsim benches. HW-verified with a Samsung 980 PRO (Gen4 drive at Gen3 x4), QD1 2.4-2.84 GB/s read, data path HW-verified through 128 KB SRAM and board DDR4. | **the reference.** Same host-link shape (XDMA) as ours; its controller FSMs port to the D1/D2 endpoint design; its bring-up/configurator code answers the admin-queue mechanics. |
| yhqiu16/NVMeCHA (Fudan, IEEE TCAD 2021, 123 stars) | GPL-3.0 | VHDL | NVMe controller with hardware-accelerated I/O, admin SW/HW co-design; KCU105; claims 7.0 GB/s, 1.7 MIOPS, 2.4 us 4 KB latency. | Numbers imply an x8 data path to the SSD (Gen3 x4 line is 3.9 GB/s) - its attachment topology does not match the README text and needs the TCAD paper to resolve; treat numbers as unverified for our topology. GPL-3.0: fine inside the private repo, viral if ever published. |
| yu-zou/DirectNVM (64 stars) | **none** (all rights reserved) | VHDL | NVMe host IP on Zynq US+ (ZCU106), Xilinx AXI-PCIe root-port bridge, PetaLinux drivers. | Cannot be used without the author's permission. Read as design documentation only. |
| antmicro/nvme-verilog-pcie (93 stars) | MIT | Verilog | PCIe plumbing (PCIe-AXI bridges, DMA, segmented-memory interface for US/US+ hard cores), cocotb-tested. No NVMe protocol. | Useful reference for D2's aperture/bridge work. |
| alexforencich/corundum (71 stars) | custom (NOASSERTION) | Verilog | Open FPGA NIC. Not NVMe. | Not needed: XDMA already provides the EP infrastructure. |
| "NVMe HOST IP" / `cheesy/nvme-core` | - | - | **Repository does not exist** (GitHub user `cheesy` has no NVMe repos; searches by name, language and RIFFA association find no such project). The name in earlier notes appears to be a conflation. | - |

Feature-set reality check for all of them: they implement admin + I/O queue pairs, doorbells,
PRP lists - plain NVMe 1.x/2.0. None of them touch the drive's encryption (TCG/Opal stays a
host-side concern; leave the drive unencrypted or pre-provisioned from the host), none use
namespaces beyond one, none need drive features beyond a standard NVMe 2.0 controller. The
9100 PRO's NVMe 2.0 interface is backward-compatible at the queue-model level (admin submission
/ completion + I/O pairs are unchanged since NVMe 1.0); the D1 issuer only needs the classic
subset mcrl already exercises.

## 4. Expected numbers

Measured facts only; estimates marked.

- Card link: Gen3 x4, H2C ~3.4 GB/s, C2H ~2.2 GB/s (m1, measured on this box).
- Card DDR4: 9.86 GB/s read (m4, measured).
- Drive in the XPS 8950 M.2: Gen4 x4, line 7.88 GB/s. Datasheet 14.7 GB/s is Gen5-only.
  **Gen4-fallback sequential/latency numbers for this drive: not measured here** (reviews put
  Gen4-fallback Gen5 drives in the ~7 GB/s class; measure on arrival - U4).
- Reference controller on Gen3 x4 with a comparable Samsung drive (mcrl, measured): QD1
  2.4-2.84 GB/s read, 2.4 GB/s write, SSD-bound; their FPGA datapath at line rate.
- Latency, the actual point of the exercise: a QD1 4 KB NVMe read is dominated by NAND
  (~tens of us for client TLC; **this drive's QD1 latency is not published - U4**). The
  FPGA-direct win is not beating NAND; it is removing the kernel from the loop: no syscall,
  scheduler, IRQ or block-layer jitter on the critical path, and the doorbell write itself is a
  single P2P memory TLP (sub-us on-link; the P2P path adds one fabric hop, order 1-2 us,
  **estimate, measure in U1's test**). Expected end state: QD1 read latency within ~1-2 us of
  the drive's own QD1 number, with far tighter tail behaviour than the kernel path
  (kernel QD1 4 KB typically ~10-20 us + tail; **measure both on the real drive, U4**).
- What the store can feed: at D2, the steady-state read rate from NVMe into card DDR4 is bounded
  by the card's Gen3 x4 link (~3.4 GB/s), not by the drive.

## 5. Where it lands in the datapath

The fwe engine is stream-bound (M4: 9.86 GB/s DDR4 read; study 5: the K=64 core serves decode at
the same stream rate). NVMe cannot feed the array directly - card DDR4 stays the first tier. The
change is **what fills card DDR4**: today weights are staged in host RAM and pushed over H2C at
~3.4 GB/s by CPU-driven XDMA; with D2 the NVMe drive pulls its own weight/KV pages straight into
card DDR4 on FPGA-issued commands. Consequences for the M2 calculus:

- Weights no longer need to transit host RAM at all - host RAM stops being a staging tier.
- Card DDR4 (2 GiB) remains the working set; the NVMe 1 TB becomes the backing store for the
  full IQ4_XS model (~15 GB) with on-demand page pull (KV/cache and cold expert weights).
- The M2 area numbers are untouched (the study that just closed bounds the array+tail); what
  changes is the shell around it: D1/D2 add a small NVMe-issuer FSM and CSR (order ~1-2k LUT,
  mcrl's controller is 9.1k LUT with buffers and counters) and the AXI aperture wiring.

## 6. Unknowns that need the physical drive / a test

| # | unknown | how to resolve |
|---|---|---|
| U1 | Does the Z690 PCH forward P2P memory TLPs between its own root ports (RP#1 FPGA <-> RP#25 drive)? | **RESOLVED 2026-12-24: NO** - see the U1 probe result below. |
| U2 | Can XDMA's DMA engines target a peer BAR at all (descriptor addresses beyond host RAM), or is outbound strictly the D1 AXI-Lite bridge? | **Moot on this board** (U1 failed before routing is even reached); the XDMA descriptor-bypass findings below stand on their own. |
| U3 | Does XDMA 4.2 in Advanced mode support the PCIe->AXI-MM aperture (drive DMA into card DDR4), or does D2 need the PG194 AXI-PCIe bridge replacing XDMA? | PG195 parameter review; if absent, scope D2 as a shell-v2 (PG194 bridge + own DMA engines) - bigger, still bounded. |
| U4 | 9100 PRO measured Gen4-fallback bandwidth and QD1 latency on this box; kernel-vs-D1 tail comparison. | On arrival: fio/SPDK baseline. |
| U5 | Linux p2pdma + nvme P2P state on this kernel for the address handoff. | Moot on this board unless the host or switch topology changes (see U1). |
| U6 | Which GTY quad the QSFP uses (board schematic; constraints in fpga_sio do not show it) - matters only if a future direct-attach second link on a part that has a spare PCIE4 block. | fpga_sio schematic. |

## U1 probe result (measured 2026-12-24, no drive needed)

Setup: probe bitstream (plain M4 shell + `fwe_p2p_probe` CSR, branch `m2/packed-dsp-core`),
`intel_iommu=off` (reboot - the IOMMU would otherwise fault the probe TLP before the routing
question), card in PCH RP#1, PC611 (boot drive) BAR0 @ 0x82e00000 behind PCH RP#25 (window
0x82e00000-0x82efffff, contains it exactly). ACS on both PCH root ports: `ReqRedir+
CmpltRedir+ UpstreamFwd+`, capability `DirectTrans-` - PCH-internal peer forwarding does not
exist on this chipset; every peer TLP is forced upstream to the root complex.

Result, with the XDMA H2C engine itself issuing the reads (descriptor hand-built in mlocked
host RAM, PA via pagemap, submitted through the SGDMA fetch registers - `host/scripts/p2p_probe/probe_manual.py`):

- **Control**: engine reads of host RAM (kernel text, 16 B) complete and return identical
  bytes on repeated reads - the engine, its descriptor fetch, the read TLPs, completions and
  the DDR4 write-back all work.
- **Peer read**: `BAR0+0x00` and `+0x08` of the PC611 -> engine status `0x200` =
  **read_error Unsupported Request**; no data. Repeated across offsets.

Conclusion: the root complex does not forward a peer device's memory read down to another
root port's device on this board. Same decode applies to posted writes (doorbells) - dropped
silently; untested by choice (the probe is read-only toward the peer). **FPGA-direct NVMe
control on this bench requires different hardware** (arch A's second PCIE4 block, a PCIe
switch, or a server-class host).

XDMA gotchas found on the way (2026.1, xdma 4.2):

- `CONFIG.dsc_bypass_rd 0001` (H2C channel descriptor bypass): **root-caused 2026-12-25 with
  PG195 v4.2 text and a working retest** (`host/scripts/p2p_probe/probe_bypass.py`). The
  original "URs every read" was two stacked misconfigurations, not an IP bug:
  1. The channel Run bit was never set - PG195 Table 35: "Before the channel accepts
     descriptors, the Control register Run bit must be set", and the stock driver leaves Run
     cleared outside its own transfers. With Run set before the load pulse, bypass-submitted
     reads of host RAM return correct data (verified twice, identical kernel bytes).
  2. Error logging is gated by Control[13:9] (`ie_read_error`): with Run-only, a UR
     completion is not logged (status stays clean), the engine keeps running, and writes its
     stale data buffer to dst - the "clean status + zeros" seen on MMIO-target reads. The
     driver's SGDMA path sets the ie bits, which is why it logged 0x200 (UR) cleanly.
  Remaining quirk: on the bypass path, MMIO-target reads (peer BARs, the FPGA's own BAR2)
  either hang the engine (no completion, status busy) or complete with zero data, even with
  the ie bits set - driver IRQ interference suspected. The U1 verdict does not depend on
  this: the SGDMA path issues the same TLPs and measured UR cleanly. A bypass-enabled
  channel also ignores the driver's own descriptor fetch (driver H2C times out) - expected
  per PG195, the driver has no bypass support.
- Descriptor word 0 is one 32-bit LE word: `0xAD4B0000 | control` (libxdma `DESC_MAGIC`);
  writing the magic as split bytes yields `MAGIC_STOPPED` (status 0x10).
- BAR2 = the XDMA config BAR (H2C ch0 at 0x0000, config block at 0x3000); H2C SGDMA
  descriptor-list registers at 0x4080/0x4084/0x4088; completed count 0x0048.

Hardware to buy for this study: **nothing.** The drive goes into the existing free M.2 slot;
all D1 work is a config flag + RTL; D2's worst case is a shell redesign with no new parts.
(A later multi-drive or direct-attach direction would be the first thing to need new hardware:
a board with a second PCIE4 block.)

## 7. Recommendation (updated by the U1 probe)

1. **Do not build D1/D2 for this bench** - the U1 probe measured that the Z690 root complex
   does not route peer traffic between its own root ports (UR on the peer read; ACS
   `DirectTrans-`, `ReqRedir+`). FPGA-direct NVMe control needs one of: a card with a second
   PCIE4 hard block (root-port arch A - the mcrl/NVMe shape), a PCIe switch chip on the bench,
   or a server-class host board.
2. The 9100 PRO still lands in the free M.2 slot as a fast host drive (Gen4 x4); the FPGA keeps
   its normal DMA path to host RAM. A weight-store tier that bypasses the CPU is a hardware
   decision, not an RTL one.
3. Keep the M2 DSP work parked; this direction does not reopen it.
4. Keep `host/scripts/p2p_probe/` (both variants) - the manual-descriptor probe is reusable
   for any future P2P question, and the probe bitstream tcl is the seed of a Bridge-mode shell.

## 8. 2026-12-27 update: CPU PEG10 <-> PEG60 peer-to-peer proven on hardware

Topology change: the RTX 3050 was removed and the KU5P moved into the CPU x16 slot (`0000:01:00.0`
under CPU root port `00:01.0` PEG10, negotiating full **Gen3 x8**), while the Samsung 9100 PRO
1 TB is installed in the CPU M.2 slot (`0000:02:00.0` under CPU root port `00:06.0` PEG60,
**Gen4 x4**). Both endpoints now sit under CPU PEG root ports (no DMI/PCH traversal).

BIOS setup (`SaSetup` via `setup_var.efi`, verified before/write/read):
- `SaSetup:0x3E2=0x1`, `SaSetup:0x3E3=0x1` — CPU RP1 (`00:06.0`) and RP2 (`00:01.0`) `P2P Support` (`0 -> 1`).
- `SaSetup:0x33D=0x0`, `SaSetup:0x33E=0x0` — CPU RP1 and RP2 `ACS` (`1 -> 0`); `Access Control Services`
  capability is absent on both `00:01.0` and `00:06.0` in `lspci -vv`.
- `SaSetup:0x32E=0x1` — RP2 `Hot Plug` (`0 -> 1`; firmware still keeps `SltCap: HotPlug-` on PEG10).
- Kernel boot parameter remains `intel_iommu=off`.

Measured hardware results (all three tests clean, zero AER errors across `00:01.0`, `01:00.0`,
`00:06.0`, `02:00.0`):

1. **T2 — Data/CQ direction (NVMe PEG60 `02:00.0` -> FPGA PEG10 `01:00.0` peer WRITE): PASS.**
   - Userspace NVMe driver (`nvme_p2p_write_test.py`) issued a 512-byte READ of LBA 0 with
     `PRP1 = 0x4017305200` (inside the FPGA's 64-bit prefetchable BAR0 **above 4 GB**, offset
     `+0x5200` inside the `fwe_p2p_probe` CSR page where writes hit `default: ;` and increment
     `dbg[31:16]` at `+0x501c`).
   - Completion: `SCT=0 SC=0x00`. Fabric counter `dbg[31:16]` jumped `0x0019 -> 0x0099`
     (`+0x80` = **+128 32-bit AXI-Lite beats = exact 512 bytes landed**). Above-4G 64-bit BAR
     targeting works directly; no 32-bit BAR workaround needed.
2. **T1 — Doorbell direction (FPGA PEG10 `01:00.0` -> NVMe PEG60 `02:00.0` peer WRITE): PASS.**
   - With `nvme` unbound and the 9100 PRO disabled (`CC.EN=0`, `CSTS.RDY=0`), CPU pre-wrote
     `AQA` (`BAR0+0x24 = 0x81200024`) to `0x00030003`.
   - FPGA XDMA C2H ch0 issued a single 4-byte manual SGDMA descriptor from card DDR4 (`0x7FF00000`,
     holding `0x001F001F`) to `0x81200024` (after a host-RAM control verified zero spillover into
     adjacent bytes).
   - CPU readback: `AQA = 0x001F001F` (exact match; `CC=0` and `CSTS=0` untouched).
3. **T3 — Peer READ (FPGA PEG10 `01:00.0` -> NVMe PEG60 `02:00.0`): UR (`h2c_st=0x200`).**
   - FPGA H2C bypass read of NVMe `BAR0+0x00` (`CAP`) returned Unsupported Request (`0x200`),
     matching Intel 12th-gen Vol 2 section 2.15.

**Architecture verdict (revised):**
- **No PCIe switch card (PLX8747/PLX88096) needed** for the NVMe-to-FPGA read path.
- **Writes-only queue split:** SQ + PRP lists live in host RAM (fetched by the drive); CQ + data
  buffers live in FPGA BAR/DDR4 (written directly by the drive via PEG60->PEG10 MWr); doorbells
  are rung directly by the FPGA (via PEG10->PEG60 MWr). Link ceiling is the FPGA's Gen3 x8
  (~6.5 GB/s payload), matching the 9100 PRO on Gen4 x4.
- **Operational note (PEG10 JTAG reload without reboot):** pin
  `/sys/bus/pci/devices/0000:00:01.0/power/control` to `on` before removing `0000:01:00.0`
  (otherwise Linux runtime PM drops `00:01.0` to `D3cold` on child removal, resetting the card
  back to its factory flash bitstream), then `rescan`, and ensure `00:01.0` hardware prefetchable
  window registers (`0x24/0x28/0x2c`) match Linux's assigned 64-bit BAR0 range.
- **Next hardware step:** expose an AXI-MM PCIe->DDR4 BAR (XDMA CQ bypass / AXI bridge master)
  in the bitstream so the 9100 PRO DMA-writes weight blocks directly into card DDR4 at full speed.

## 9. 2026-12-27 live DDR4-BAR bitstream + NVMe->DDR4 benchmark results

### Bitstream (`hw/shell/p2p_ddr4_bar_build.tcl`)

Built on top of the M4 engine shell (DDR4-2666 + `Strict` ordering + `r_channel` depth=62 patch)
by enabling XDMA 4.2 `M_AXI_BYPASS` (`CONFIG.axist_bypass_en=true`, 256-bit AXI4-MM @ 250 MHz,
`NUM_WRITE_OUTSTANDING=8`, `BAR4` = 256 MiB 64-bit prefetchable mapped to DDR4 `0x0000_0000`
via `axi_smc` `S02_AXI`):

- **Timing & utilization (measured, Vivado 2026.1):** `WNS = +0.045 ns`, `WHS = +0.010 ns`
  (`TNS = 0.000`, `THS = 0.000`); `108,288` CLB LUTs (`49.91%`), `100,691` FFs (`23.20%`),
  `138 / 480` BRAM tiles (`28.75%`), `0 / 64` URAM, `118 / 1,824` DSPs (`6.47%`).
- **PCIe enumeration (measured, `lspci -vv`):** `BAR0` = 32 KiB 64-bit pref (`0x4110000000`),
  `BAR2` = 64 KiB 64-bit non-pref (`0x81300000`), `BAR4` = 256 MiB 64-bit pref (`0x4100000000`),
  `LnkSta: Speed 8GT/s, Width x8`, `MaxPayload 256 bytes` on `00:01.0`, `01:00.0`, `00:06.0`,
  `02:00.0`. Hot-rescan note: widen `00:01.0`'s hardware prefetchable window (`0x24/0x28/0x2c`)
  to 512 MiB and remove/rescan `00:01.0` with `power/control=on` so Linux assigns the 256 MiB
  `BAR4` without a reboot.

### Correctness & integrity (measured, `host/scripts/p2p_probe/bench_nvme_p2p_ddr4.py`)

- **Phase 0:** `FWE_ID = 0x46574531` (`"FWE1"`), `MIG_STATUS = 0x0000a501` (MIG tap + patches
  confirmed active in silicon); 4 KiB CPU `BAR4` <-> XDMA H2C/C2H round-trip **0 bytes differ**.
- **Phase 1:** 4 KiB NVMe `Identify Controller` with `PRP1 = BAR4` -> read back via XDMA C2H:
  **4,096 / 4,096 bytes identical** (`'Samsung SSD 9100 PRO 1TB'`).
- **Phase 2:** **64 MiB** NVMe READ (512 x 128 KiB IOs, PRP lists in pinned host RAM, payloads
  to `BAR4` DDR4 `0x0..0x03FF_FFFF`) -> read back via XDMA C2H: **0 / 64 MiB mismatches**
  (`SHA-256` prefix `5b866a747b29870a` exact match).
- **Phase 3:** IO Completion Queue placed at `BAR4 + 0x0FF0_0000` alongside 4 KiB data at
  `BAR4 + 0x0`: drive DMA-wrote **both** the 4 KiB payload and 16 B CQE directly into card DDR4
  (verified via bounded XDMA C2H readback, no uncached `BAR4` MMIO spin).
- **AER:** `CLEAN` (zero correctable or uncorrectable errors on `00:01.0`, `01:00.0`, `00:06.0`,
  `02:00.0` across the entire run; `DisINTx+` and `INTMS=0xFFFFFFFF` masked while `nvme` unbound;
  `m4-fix-wns0.051` restored and verified afterwards).

### Measured QD1 latency (1,000 iterations/point; freshly-seeded 256 MiB region is SLC-cached)

All latency percentiles below are **measured** (`time.perf_counter_ns()`); delta columns are
**derived** from the measured p50 values:

| Workload | IO size | Direct P2P -> BAR4 DDR4 (p50 / p95 / p99 us, measured) | Host RAM baseline (p50 / p95 / p99 us, measured) | Host-RAM Relay: NVMe -> RAM -> XDMA H2C (p50 / p95 / p99 us, measured) | P2P vs Relay p50 delta (derived) |
|---|---|---|---|---|---|
| `seeded-SLC-rand` | 4 KiB | 34.2 / 40.6 / 44.1 | 33.7 / 34.2 / 35.2 | 39.4 / 40.1 / 40.7 | -5.2 us (-13.2%) |
| `seeded-SLC-rand` | 16 KiB | 41.7 / 42.3 / 47.2 | 41.8 / 42.3 / 43.0 | — | — |
| `seeded-SLC-rand` | 64 KiB | 70.0 / 70.6 / 70.9 | 70.0 / 70.6 / 70.9 | — | — |
| `seeded-SLC-rand` | 128 KiB | 73.7 / 74.1 / 77.8 | 73.6 / 74.2 / 77.0 | 99.5 / 100.3 / 104.2 | -25.8 us (-25.9%) |
| `seeded-SLC-seq` | 4 KiB | 6.4 / 6.6 / 7.6 | 6.4 / 6.6 / 14.4 | — | — |
| `seeded-SLC-seq` | 16 KiB | 9.1 / 9.5 / 41.6 | 9.1 / 9.3 / 41.4 | — | — |
| `seeded-SLC-seq` | 64 KiB | 20.0 / 20.2 / 69.7 | 16.0 / 16.3 / 69.8 | — | — |
| `seeded-SLC-seq` | 128 KiB | 34.5 / 34.8 / 73.3 | 25.3 / 25.5 / 73.4 | — | — |
| `dealloc-zero-seq` | 4 KiB | 7.0 / 7.1 / 7.4 | 6.9 / 7.1 / 8.6 | — | — |
| `dealloc-zero-seq` | 128 KiB | 34.8 / 35.1 / 38.2 | 25.7 / 26.0 / 32.9 | — | — |

Key latency takeaways:
- At 4 KiB–128 KiB random QD1, **Direct P2P matches Host RAM within 0.0–0.5 us** (the PEG60->PEG10
  root-complex hop cost is sub-microsecond) and beats the two-hop Host-RAM Relay by **5.2 us
  (13.2%)** at 4 KiB and **25.8 us (25.9%)** at 128 KiB.

### Measured sequential bandwidth & 32-bit DDR4 contention (1,024 MiB/point)

All throughput columns are **measured** (`10^9 B/s` GB/s and `2^30 B/s` GiB/s); ratios and
combined sums are **derived**:

| Path / Queue depth (IO size) | Direct P2P -> BAR4 DDR4 (GB/s / GiB/s, measured) | Host RAM baseline (GB/s / GiB/s, measured) | P2P / Host RAM (derived) |
|---|---|---|---|
| QD=1 (128 KiB) | 3.75 / 3.49 | 5.08 / 4.73 | 73.8% |
| QD=2 (128 KiB) | 4.53 / 4.22 | 7.08 / 6.60 | 64.0% |
| **QD=4 (128 KiB, P2P peak)** | **4.55 / 4.23** | **7.13 / 6.64** | **63.8%** |
| QD=8 (128 KiB) | 4.25 / 3.95 | 7.13 / 6.64 | 59.6% |
| QD=16 (128 KiB) | 4.24 / 3.95 | 7.12 / 6.63 | 59.6% |
| QD=32 (128 KiB) | 4.23 / 3.94 | 7.13 / 6.64 | 59.3% |
| QD=64 (128 KiB) | 4.23 / 3.94 | 7.12 / 6.63 | 59.4% |
| QD=32 (256 KiB) | 4.24 / 3.95 | 7.13 / 6.64 | 59.5% |
| QD=32 (512 KiB) | 4.24 / 3.95 | 7.13 / 6.64 | 59.5% |

Comparison against Host-RAM Relay and DDR4 contention (same Gen3 x8 slot & bitstream):

| Mode | Measured rate | Host DDR5 traffic (derived) | Notes |
|---|---|---|---|
| Samsung 9100 PRO -> Host RAM (Gen4 x4 ceiling) | **7.13 GB/s** (`6.64 GiB/s`) | ~7.13 GB/s write | Saturates PEG60 Gen4 x4 payload ceiling (~7.0–7.2 GB/s derived). |
| XDMA H2C standalone -> DDR4 (128 KiB / 2 MiB) | **5.10 / 5.77 GB/s** (`4.75 / 5.38 GiB/s`) | ~5.10–5.77 GB/s read | Large contiguous AXI bursts over `xdma_0/M_AXI`. |
| **Host-RAM Relay** (2 MiB double-buf: NVMe QD16 -> RAM -> XDMA H2C) | **5.14 GB/s** (`4.78 GiB/s`) | **~10.28 GB/s** (write + read) | Fallback for hosts without P2P bits; 12% higher peak bulk rate than P2P BAR4, but costs >10 GB/s of host DDR5 bandwidth, 2 MiB+ pinned staging, and +25.8 us 128 KiB latency. |
| **Direct P2P** (NVMe QD=4 -> `BAR4` `M_AXI_BYPASS` -> DDR4) | **4.55 GB/s** (`4.23 GiB/s`) | **~0 GB/s** (64 B SQE + PRP only) | Capped at ~4.55 GB/s by `M_AXI_BYPASS` `NUM_WRITE_OUTSTANDING=8` across <=256 B MWr TLPs (`8 x 128..256 B` in flight across CDC + MIG `BRESP` RTT, derived); slight dip to 4.24 GB/s at QD>=8 from multi-slot DDR4 row misses. |
| `fwe_0` engine DDR4 stream **alone** (Phase 7a, 2.85 GB) | **9.83 GB/s** (`290.2 ms`, `outst_max=29`) | 0 GB/s | Matches M4 baseline (92.2% derived of 10.66 GB/s 32-bit DDR4-2666 theoretical peak). |
| **Concurrent** `fwe_0` stream + NVMe QD32 `BAR4` fill (Phase 7b) | **6.85 GB/s** engine read + **2.69 GB/s** NVMe fill | ~0 GB/s | **9.54 GB/s derived** combined DDR4 pin traffic (**89.5% derived** bus efficiency; 64-beat engine read bursts amortize 256 B `Strict` write turnarounds well, losing only 0.29 GB/s derived, while sharing the single 10 GB/s bus). |

### Final architecture decisions

1. **Adopt design (a) — Host-orchestrated P2P ("host-submitted control, NVMe-driven bulk data"):**
   - **Writes-only queue split:** `SQ + PRP lists + CQ` stay in cached host RAM (sub-us CPU CQ
     poll, 1–3 us derived control cost per 128 KiB transfer); bulk weight/expert payloads DMA
     straight from the 9100 PRO into FPGA `BAR4` DDR4 (`4.55 GB/s` measured, zero host DDR5
     payload traffic). `T3` (FPGA-issued peer READ) remains dead (`UR 0x200`) per Intel 12th-gen
     Vol 2 sec 2.15.
   - Because `fwe_0` reads and `BAR4` writes share the single 32-bit DDR4 bus (`9.83 GB/s` alone
     -> `6.85 + 2.69 GB/s` concurrent), treat card DDR4 as a **time-sliced staging tier** (fill
     between phases/batches, or use for zero-DDR5-copy model/expert loads and >32 GB capacity
     overflow). For production deployment, widen `BAR4` from 256 MiB to 2 GiB so the entire card
     DDR4 is addressable.
2. **Retain Host-RAM Relay as the portable fallback:**
   - On hosts/chipsets without CPU PEG P2P support (or behind PCH ports), double-buffered
     `NVMe -> host RAM -> XDMA H2C` delivers **5.14 GB/s measured** at the cost of ~10.3 GB/s
     host DRAM traffic and +25.8 us 128 KiB latency.
3. **Drop design (b) — Autonomous FPGA-issued NVMe RTL:**
   - With peer reads returning UR, the FPGA can never read `CSTS` or recover NVMe controller
     errors anyway; spending ~9k LUT (`mcrl`-class FSM + `dsc_bypass_wr`) to save ~5% of one CPU
     core does not pay.
4. **Park design (c) — `BAR4` -> ~1 MiB free on-chip URAM/BRAM FIFO straight into compute:**
   - Bypasses the 32-bit DDR4 bus to reach **~14–16 GB/s derived** combined (`9.83 GB/s` DDR4 +
     `4.55–6.5 GB/s` `BAR4`->SRAM), gated by software credits so `AWREADY` never backpressures
     posted PCIe writes (which would head-of-line block `BAR0`/`BAR2` MMIO) and keeping CQ/BRESP
     ordering coherent. Parked unless targeting >32 GB capacity-overflow models on this card,
     and noted as a direct complement for 4-channel boards (BCU1525/U200 class, ~77 GB/s derived
     DDR4).

Sources: Samsung 9100 PRO datasheet Rev 1.0 (Jan 2025, downloaded PDF); Dell XPS 8950 service
manual (two M.2 slots); seattle-4 `lspci -vv` link caps (2026-12-24); Vivado 2026.1 device data
for xcku5p-ffvb676-2-i (one PCIE40E4 site, 4 GTY quads); fwe m1/m4 docs (DMA + DDR4 measurements);
[mcrl/NVMe README](https://github.com/mcrl/NVMe) (measured numbers, architecture, section 5
limitations); [yhqiu16/NVMeCHA](https://github.com/yhqiu16/NVMeCHA);
[yu-zou/DirectNVM](https://github.com/yu-zou/DirectNVM);
[antmicro/nvme-verilog-pcie](https://github.com/antmicro/nvme-verilog-pcie);
[Linux PCI P2P DMA docs](https://docs.kernel.org/driver-api/pci/p2pdma.html).
