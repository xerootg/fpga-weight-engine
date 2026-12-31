#!/usr/bin/env python3
"""Every number in docs/ku5p-custom-board-max-ddr4.md tables comes from here. One metric definition each.
peak GB/s = data_bits/8 * MT/s / 1000 (decimal GB). Capacity counts data lanes only (ECC lane excluded)."""
def gbs(data_bits, mts): return data_bits/8*mts/1000
def gib(n_data_dev, dens_gbit): return n_data_dev*dens_gbit/8
R = []
def row(topo, cfg, dev, dens, data_bits, ranks, mts, rate_src, notes):
    n_data = data_bits//dev*ranks
    n_total = n_data + (8//dev*ranks if "ECC" in cfg else 0)
    R.append((topo, cfg, n_total, gib(n_data, dens), gbs(data_bits, mts), mts, rate_src, notes))
# Topology A: soldered components (max nine devices per interface, PG150)
row("A soldered", "64-bit x8 16 Gb mono, 1 rank", 8, 16, 64, 1, 2666, "DS922 T27 1R component; Vivado min period 750 ps", "8 devices; custom part (no stock 16 Gb mono part in the IP list)")
row("A soldered", "72-bit ECC x8 16 Gb mono, 1 rank", 8, 16, 64, 1, 2666, "same", "9 devices = PG150 maximum")
row("A soldered", "64-bit x8 32 Gb TwinDie (2 ranks), CS=2", 8, 32, 64, 1, 2133, "DS922 T27 note 3: six or more DDP devices = 2133", "8 devices, each 2 x 16 Gb dies; custom part")
row("A soldered", "64-bit x16 16 Gb mono, 1 rank", 16, 16, 64, 1, 2666, "DS922 T27 1R component", "4 devices; 72-bit would need 5 with half unused")
row("A soldered", "64-bit x16 32 Gb TwinDie single-rank (MT40A2G16)", 16, 32, 64, 1, 2400, "DS922 T27 note 3: five or fewer DDP = 1R DIMM rate", "4 devices")
row("A soldered", "32-bit x4 16 Gb mono, 1 rank (no AXI)", 4, 16, 32, 1, 2666, "DS922 T27", "8 devices; x4 components max 32-bit and no AXI (PG150)")
row("A soldered", "clamshell, any width", 8, 16, 64, 1, 2666, "Vivado accepted 750 ps with Clamshell=true", "no capacity change: clamshell is single rank, same device count, +1 CS pin")
# Topology B: modules
row("B SO-DIMM", "1 slot, 32 GB 2Rx8 16 Gb (laptop stick)", 8, 16, 64, 2, 2133, "DS922 T27 2-rank DIMM; Vivado min 938 ps", "primary choice")
row("B SO-DIMM", "1 slot, 16 GB 1Rx8 16 Gb", 8, 16, 64, 1, 2400, "DS922 T27 1-rank DIMM; Vivado min 833 ps", "faster, half the capacity")
row("B SO-DIMM", "2 slots, 2 x 32 GB 2Rx8 (stacked sockets)", 8, 16, 64, 4, 1600, "DS922 T27 4-rank DIMM row (note 5: 2 rank 2 slot)", "PENDING Vivado dual-slot check")
row("B SO-DIMM", "2 slots, 2 x 16 GB 1Rx8", 8, 16, 64, 2, 2133, "DS922 T27 note 4: 1 rank 2 slot = 2-rank rate", "")
row("B UDIMM", "1 slot, 32 GB ECC 2Rx8", 8, 16, 64, 2, 2133, "DS922 T27 2-rank DIMM", "288-pin socket; same silicon as SO-DIMM")
row("B RDIMM", "1 slot, 64 GB 2Rx4 16 Gb", 4, 16, 64, 2, 2133, "DS922 T27 2-rank DIMM; Vivado min 938 ps", "RCD on module; x4 RDIMM keeps AXI")
row("B RDIMM", "1 slot, 128 GB 2S2Rx4 3DS (2 ranks x 2 stack)", 4, 32, 64, 2, 2133, "Vivado accepted 938 ps for the 128 GB 3DS part", "AXI 37 bits = 128 GiB, the PG150 ceiling")
row("B LRDIMM", "1 slot, 128 GB 4Rx4 (2 x 16 Gb per x4 site)", 4, 32, 64, 2, 2400, "DS922 T27 note 2: LRDIMM 2 or 4 rank 1 slot = 1-rank rate; Vivado accepted 833 ps", "data buffers isolate DQ; dearest module")
print("| Topology | Configuration | Devices on bus | GiB per die | Peak GB/s per die | MT/s | Rate source | Notes |")
print("|---|---|---|---|---|---|---|---|")
for t in R: print(f"| {t[0]} | {t[1]} | {t[2]} | {t[3]:.0f} | {t[4]:.1f} | {t[5]} | {t[6]} | {t[7]} |")
print()
print("| Peak GB/s | 32-bit | 64-bit (also 72-bit ECC) |")
print("|---|---|---|")
for m in (1600,1866,2133,2400,2666): print(f"| DDR4-{m} | {gbs(32,m):.1f} | {gbs(64,m):.1f} |")
print()
ku = dict(lut=216960, ff=433920, dsp=1824, bram=480, uram=64, gty=16, hp=208)
vu = dict(lut=1182240, ff=2364480, dsp=6840, bram=2160, uram=960, gty=120)
print("| Dies | LUT | DSP48E2 | BRAM (MiB) | URAM (MiB) | GTY lanes | SO-DIMM 1 slot 32 GB: GiB / GB/s | 2 slots: GiB / GB/s | LRDIMM 128 GB: GiB / GB/s |")
print("|---|---|---|---|---|---|---|---|---|")
for k in (1,2,4):
    print(f"| {k} x XCKU5P | {k*ku['lut']:,} | {k*ku['dsp']:,} | {k*ku['bram']*36/8/1024:.1f} | {k*ku['uram']*288/8/1024:.1f} | {k*ku['gty']} | {32*k} / {k*gbs(64,2133):.1f} | {64*k} / {k*gbs(64,1600):.1f} | {128*k} / {k*gbs(64,2400):.1f} |")
print(f"| 1 x XCVU9P (U200/BCU1525) | {vu['lut']:,} | {vu['dsp']:,} | {vu['bram']*36/8/1024:.1f} | {vu['uram']*288/8/1024:.1f} | {vu['gty']} | 4 x 16 GB RDIMM: 64 / {4*gbs(64,2400):.1f} | 4 x 32 GB: 128 / {4*gbs(64,2133):.1f} | 4 x 64 GB 2Rx4: 256 / {4*gbs(64,2133):.1f} |")
print()
# GTY link budgets
for lanes, rate, name in ((4, 25.78125, "one quad, 25.78125 Gb/s (-2 FFVB676)"), (4, 16.3, "one quad at 16.3 Gb/s (FFVA676/FFVD900 cap)"), (4, 12.5, "one quad at 12.5 Gb/s (SFVB784 cap)"), (8, 25.78125, "two quads")):
    raw = lanes*rate; pay = raw*64/66
    print(f"{name}: raw {raw:.1f} Gb/s, 64b/66b payload {pay:.1f} Gb/s = {pay/8:.2f} GB/s")
pcie3x4 = 4*8*128/130/8
print(f"PCIe Gen3 x4: {pcie3x4:.2f} GB/s raw payload; x8 {2*pcie3x4:.2f}; four dies x4 each = {4*pcie3x4:.1f} GB/s")
# config time: KU5P bitstream bits (UG570 table) -> filled from agent; placeholder
bits = 123_449_056  # XCKU5P, UG570 Table 1-1
for name, bps in (("SelectMAP x32 @ 60 MHz (0.85 V limit)", 32*60e6), ("slave serial @ 60 MHz", 60e6), ("QSPI x4 @ 60 MHz", 4*60e6), ("JTAG @ 30 MHz", 30e6)):
    print(f"config {name}: {bits/bps*1000:.0f} ms")
