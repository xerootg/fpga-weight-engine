# M5 feasibility study: FPGA-direct NVMe weight/KV store on the KU5P bench card

Written 2026-12-24. Feasibility study only - no build. Owner's goal: the Samsung 9100 PRO 1 TB
(Gen5 x4 NVMe) going into the bench box (seattle-4, XPS 8950) becomes a store the FPGA controls
directly, bypassing the CPU, as a KV/weight store/cache for the fwe datapath.

**Verdict up front: feasible, with one hard constraint and one config change.** The card has a
single PCIe hard block and it is already used by XDMA, so the FPGA can never be the drive's PCIe
root port on this part. The workable architecture is PCIe peer-to-peer through the host fabric:
the drive stays in the host's second M.2 slot (Gen4 x4 there), and the FPGA - as an endpoint -
issues NVMe doorbell/completion traffic to the drive's BAR and receives drive DMA into its own
memory. Reference design with the same shape, proven on real hardware: `mcrl/NVMe` (BSD-3).
No hardware purchase is required.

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

Shell changes, in three stages:

| stage | change | what it buys | cost |
|---|---|---|---|
| D0 (today) | - | host-driven everything; kernel/SPDK in the loop | - |
| D1 | enable `xdma_axilite_slave` (AXI-Lite -> PCIe outbound bridge with AXIBAR2PCIEBAR windows) | FPGA logic can ring doorbells and poll CQs itself: CPU leaves the control loop | one XDMA config change + shell revalidation; NVMe-issuer RTL (small FSM + CSR, ported from mcrl's `nvme_driver.sv` concepts) |
| D2 | + PCIe-to-AXI-MM aperture (drive DMAs into card DDR4) | CPU leaves the data path too: drive completions land in card DDR4, engine consumes locally | XDMA AXI-MM bridge config (PG195: exact support in Advanced mode to verify) or a PG194 AXI-PCIe bridge redesign; PRP/p2pdma software for the address handoff |

D1 already delivers the headline property (deterministic, CPU-free command issue). D2 removes
the host-RAM bounce; it is where the real engineering is. The drive's Gen4 x4 link (7.88 GB/s
line) is faster than every path the FPGA can offer it on this box (card link Gen3 x4, ~3.4 GB/s
measured DMA), so the FPGA link stays the bottleneck in every stage - the drive choice is not
wasted, it headrooms the future CPU-side and multi-drive uses.

### C. Host-routed P2P caveat

Both devices under one PCH is the friendly case, but Intel does not document PCH root-port
peer forwarding, and vendor root complexes are known to vary here (Linux `pci_p2pdma` classifies
this as "P2P through root complex / host bridge"). **Open question U1, one-day test** (section 6).
If the PCH refuses P2P, fallback is D1-with-drive-DMA-to-host-RAM (kernel `pci_p2pdma`-free:
data still transits host RAM; CPU out of the control loop but one copy remains), or moving the
card to the CPU x16 slot (occupied by the GPU - only if fwe-serve ever moves off it).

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
| U1 | Does the Z690 PCH forward P2P memory TLPs between its own root ports (RP#1 FPGA <-> RP#25 drive)? | One-day test, no drive needed for a first probe: XDMA H2C descriptor targeting any other PCH device's BAR (the PC611's BAR0 exists today). Then with the drive: host sets up admin queues, FPGA rings a doorbell via D1's bridge, watch the drive fetch. |
| U2 | Can XDMA's DMA engines target a peer BAR at all (descriptor addresses beyond host RAM), or is outbound strictly the D1 AXI-Lite bridge? | PG195 review + the same U1 probe. Determines whether doorbells can ride the DMA engines (faster, batched) or must go single-beat over AXI-Lite. |
| U3 | Does XDMA 4.2 in Advanced mode support the PCIe->AXI-MM aperture (drive DMA into card DDR4), or does D2 need the PG194 AXI-PCIe bridge replacing XDMA? | PG195 parameter review; if absent, scope D2 as a shell-v2 (PG194 bridge + own DMA engines) - bigger, still bounded. |
| U4 | 9100 PRO measured Gen4-fallback bandwidth and QD1 latency on this box; kernel-vs-D1 tail comparison. | On arrival: fio/SPDK baseline, then the U1 rig. |
| U5 | Linux p2pdma + nvme P2P state on this kernel for the address handoff (PRPs pointing into an FPGA aperture need either p2pdma, IOMMU passthrough for the drive, or mcrl-style FPGA-held queues which sidestep it). | Kernel config check + small p2pdma test; mcrl's inverted-queue model is the fallback that needs no kernel P2P support. |
| U6 | Which GTY quad the QSFP uses (board schematic; constraints in fpga_sio do not show it) - matters only if a future D3 ever wants a direct-attach second link on a part that has a spare PCIE4 block. | fpga_sio schematic. |

Hardware to buy for this study: **nothing.** The drive goes into the existing free M.2 slot;
all D1 work is a config flag + RTL; D2's worst case is a shell redesign with no new parts.
(A later multi-drive or direct-attach direction would be the first thing to need new hardware:
a board with a second PCIE4 block.)

## 7. Recommendation

1. Accept D1 as the first build target once the drive is installed: enable `xdma_axilite_slave`,
   port the mcrl bring-up/doorbell FSMs to an endpoint issuer, run U1/U2/U4 measurements.
2. Decide D2 (aperture into card DDR4) on U3's answer before writing any of it.
3. Keep the M2 DSP work parked; this direction does not reopen it.

Sources: Samsung 9100 PRO datasheet Rev 1.0 (Jan 2025, downloaded PDF); Dell XPS 8950 service
manual (two M.2 slots); seattle-4 `lspci -vv` link caps (2026-12-24); Vivado 2026.1 device data
for xcku5p-ffvb676-2-i (one PCIE40E4 site, 4 GTY quads); fwe m1/m4 docs (DMA + DDR4 measurements);
[mcrl/NVMe README](https://github.com/mcrl/NVMe) (measured numbers, architecture, section 5
limitations); [yhqiu16/NVMeCHA](https://github.com/yhqiu16/NVMeCHA);
[yu-zou/DirectNVM](https://github.com/yu-zou/DirectNVM);
[antmicro/nvme-verilog-pcie](https://github.com/antmicro/nvme-verilog-pcie);
[Linux PCI P2P DMA docs](https://docs.kernel.org/driver-api/pci/p2pdma.html).
