#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
#
# M5 U1 probe (docs/m5-nvme-weight-store-feasibility.md): does a PCIe peer read from the FPGA
# reach another endpoint on the same host fabric? Read-only toward the peer by construction:
# the XDMA H2C engine issues memory-READ TLPs only, and the target is a peer BAR0 config register.
#
# Flow: host writes the peer BAR address + a card-DDR4 marker address into the fwe_p2p_probe CSR
# (BAR0 +0x7000) and pulses trigger. The probe hands one H2C descriptor to the XDMA through the
# descriptor-bypass interface, so the ENGINE (not the host) issues the read TLPs; the returned
# bytes land in card DDR4. The host reads them back through the xdma C2H char device and compares
# against its own read of the same peer offset. PASS needs an exact match on both probe offsets.
#
# Usage (on seattle-4, card programmed with the p2p_probe bitstream, xdma driver loaded):
#   sudo python3 probe.py
import mmap
import os
import struct
import sys
import time

FPGA_PCI   = "0000:04:00.0"
PEER_PCI   = "0000:02:00.0"      # SK hynix PC611 NVMe, PCH root port 00:1a.0
CSR_OFF    = 0x5000              # probe CSR offset inside BAR0 (p2p_probe_build.tcl)
BAR0_LEN   = 0x8000
BAR2_LEN   = 0x10000
H2C_ID     = 0x0000
H2C_CTRL   = 0x0004              # bit0 = Run; 9:13 read-error IE, 19:23 desc-error IE
H2C_STATUS = 0x0040
H2C_CMPL   = 0x0048
DST_ADDR   = 0x7FF00000          # card DDR4 scratch (engine idle during the probe)
LEN        = 16
TARGET_OFF = (0x00, 0x08)        # peer BAR0: 0x00 = NVMe CAP, 0x08 = VS
TIMEOUT_S  = 2.0


def bar_path(pci, idx):
    return f"/sys/bus/pci/devices/{pci}/resource{idx}"


def bar_base(pci, idx):
    # the text table lives in `resource`; `resourceN` is the raw BAR window itself
    with open(f"/sys/bus/pci/devices/{pci}/resource") as f:
        lines = f.readlines()
    line = lines[idx].split()
    start = int(line[0], 16)
    end = int(line[1], 16)
    return start, end - start + 1


def mmap_bar(pci, idx):
    start, size = bar_base(pci, idx)
    f = os.open(bar_path(pci, idx), os.O_RDWR | os.O_SYNC)
    return mmap.mmap(f, size, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE), start, size


def rd32(mm, off):
    return struct.unpack_from("<I", mm, off)[0]


def wr32(mm, off, val):
    struct.pack_into("<I", mm, off, val)


def c2h_read(addr, nbytes):
    """Read nbytes from card AXI address addr through the xdma C2H char device."""
    with open("/dev/xdma0_c2h_0", "rb", buffering=0) as f:
        f.seek(addr)
        return f.read(nbytes)


def probe_shot(bar0, bar2, peer_addr, dst, poll_pre):
    """One descriptor: engine reads LEN bytes at peer_addr into card DDR4 at dst."""
    wr32(bar0, CSR_OFF + 0x00, peer_addr & 0xFFFFFFFF)
    wr32(bar0, CSR_OFF + 0x04, (peer_addr >> 32) & 0xFFFFFFFF)
    wr32(bar0, CSR_OFF + 0x08, dst & 0xFFFFFFFF)
    wr32(bar0, CSR_OFF + 0x0C, (dst >> 32) & 0xFFFFFFFF)
    wr32(bar0, CSR_OFF + 0x10, LEN)
    # clear trigger, then pulse it
    wr32(bar0, CSR_OFF + 0x14, 0)
    time.sleep(0.001)
    wr32(bar0, CSR_OFF + 0x14, 1)

    deadline = time.time() + TIMEOUT_S
    cmpl = rd32(bar2, H2C_CMPL)
    while rd32(bar2, H2C_CMPL) == cmpl:
        if time.time() > deadline:
            status = rd32(bar2, H2C_STATUS)
            csr_status = rd32(bar0, CSR_OFF + 0x18)
            print(f"  TIMEOUT: completed count stuck at {cmpl}, "
                  f"H2C status=0x{status:08x}, probe status=0x{csr_status:08x}")
            return None
        time.sleep(0.001)
    data = c2h_read(dst, LEN)
    return data


def kernel_code_pa():
    """First 'Kernel code' physical range from /proc/iomem - stable host-RAM content."""
    with open("/proc/iomem") as f:
        for line in f:
            if "Kernel code" in line:
                lo = line.split("-")[0].strip()
                return int(lo, 16) + 0x1000  # skip the first page of the range
    return None


def main():
    bar0, bar0_base, _ = mmap_bar(FPGA_PCI, 0)
    bar2, bar2_base, _ = mmap_bar(FPGA_PCI, 2)
    peer, peer_base, peer_size = mmap_bar(PEER_PCI, 0)
    print(f"FPGA BAR0 @ 0x{bar0_base:x}, BAR2 @ 0x{bar2_base:x}; peer BAR0 @ 0x{peer_base:x} "
          f"({peer_size:#x} bytes)")

    ident = rd32(bar2, H2C_ID)
    print(f"H2C ch0 identifier = 0x{ident:08x}")
    if (ident >> 16) != 0x1FC0:
        print("  WARNING: identifier does not look like an XDMA H2C engine")

    # enable the engine (Run) with read-error and desc-error logging so a failure
    # leaves its reason in the status register
    ctrl = rd32(bar2, H2C_CTRL)
    wr32(bar2, H2C_CTRL, ctrl | 0x1 | (0x1F << 9) | (0x1F << 19))
    print(f"H2C control: 0x{ctrl:08x} -> 0x{rd32(bar2, H2C_CTRL):08x}")

    # control shot: engine reads host RAM twice; two identical results prove the
    # engine, its AXI path and host-routed reads all work before we blame the peer.
    # SWAPPED=True uses the observed bypass orientation (the engine took the PCIe-side
    # address from the dst_addr field: every descriptor UR'd regardless of src_addr,
    # including reads of host RAM - see the 2026-12-24 probe log).
    SWAPPED = True
    kpa = kernel_code_pa()
    if kpa:
        if SWAPPED:
            d1 = probe_shot(bar0, bar2, DST_ADDR, kpa, b"")
            d2 = probe_shot(bar0, bar2, DST_ADDR, kpa, b"") if d1 else None
        else:
            d1 = probe_shot(bar0, bar2, kpa, DST_ADDR, b"")
            d2 = probe_shot(bar0, bar2, kpa, DST_ADDR, b"") if d1 else None
        if d1 and d2 and d1 == d2 and any(d1):
            print(f"\ncontrol (host RAM @ 0x{kpa:x}, swapped={SWAPPED}): two reads identical "
                  f"({d1.hex()}) -> engine + host-routed path WORKS")
            control_ok = True
        else:
            print(f"\ncontrol (host RAM @ 0x{kpa:x}, swapped={SWAPPED}): d1={d1 and d1.hex()} "
                  f"d2={d2 and d2.hex()} -> engine/path BROKEN, peer result not attributable")
            control_ok = False
    else:
        print("\nno Kernel code range found; skipping control shot")
        control_ok = None

    results = []
    for off in TARGET_OFF:
        reference = rd32(peer, off)
        pre = c2h_read(DST_ADDR, LEN)
        print(f"\nprobe offset 0x{off:02x}: peer reference = 0x{reference:08x}, "
              f"DDR4 pre = {pre.hex()}")
        if SWAPPED:
            data = probe_shot(bar0, bar2, DST_ADDR, peer_base + off, pre)
        else:
            data = probe_shot(bar0, bar2, peer_base + off, DST_ADDR, pre)
        if data is None:
            results.append((off, False, None))
            continue
        got = struct.unpack_from("<I", data, 0)[0]
        ok = got == reference
        print(f"  engine-returned = {data.hex()} (first word 0x{got:08x}) "
              f"-> {'MATCH' if ok else 'MISMATCH'}")
        results.append((off, ok, got))

    ok_all = all(ok for _, ok, _ in results) and len(results) == len(TARGET_OFF)
    print()
    if ok_all and control_ok is not False:
        print("U1 PROBE: PASS - FPGA-issued peer read reached the peer BAR and returned "
              "exact data via the host-routed path")
    elif control_ok is False:
        print("U1 PROBE: FAIL - control shot failed; engine or host path broken")
    else:
        print("U1 PROBE: FAIL - see per-shot output above")
    return 0 if (ok_all and control_ok is not False) else 1


if __name__ == "__main__":
    sys.exit(main())
