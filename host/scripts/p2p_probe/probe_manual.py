#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
#
# M5 U1 probe, manual-descriptor variant. The XDMA descriptor-bypass path URs every H2C read
# (see probe.py history), so this script instead builds the H2C descriptor ITSELF in host RAM
# and hands it to the engine through the normal SGDMA fetch registers, via /dev/xdma0_control
# (the XDMA config BAR as a char device). The engine - not the host - still issues the read
# TLPs; read-only toward the peer by construction (H2C = memory reads at src_addr).
#
# Descriptor format (PG195): 32 B, magic 0xad4b, Stop bit set, len, src_adr[63:0] = PCIe-side,
# dst_adr[63:0] = card AXI side. IOMMU is off (intel_iommu=off), so the engine's DMA addresses
# are host physical addresses; the descriptor buffer's PA comes from /proc/self/pagemap and the
# page is mlocked so it cannot move between the PA lookup and the fetch.
#
# Usage (seattle-4, plain/probe bitstream with a working XDMA, xdma driver loaded):
#   sudo python3 probe_manual.py
import mmap
import os
import struct
import sys
import time

FPGA_PCI   = "0000:04:00.0"
PEER_PCI   = "0000:02:00.0"
H2C_CTRL   = 0x0004          # BAR2: H2C ch0 control, bit0 = Run
H2C_STATUS = 0x0040
H2C_CMPL   = 0x0048
SGDMA_LO   = 0x4080          # H2C SGDMA descriptor list low address
SGDMA_HI   = 0x4084
SGDMA_ADJ  = 0x4088
DST_ADDR   = 0x7FF00000
LEN        = 16
TARGET_OFF = (0x00, 0x08)
TIMEOUT_S  = 2.0
MAGIC      = 0xAD4B


def bar_base(pci, idx):
    with open(f"/sys/bus/pci/devices/{pci}/resource") as f:
        line = f.readlines()[idx].split()
    return int(line[0], 16), int(line[1], 16) - int(line[0], 16) + 1


def mmap_bar(pci, idx):
    start, size = bar_base(pci, idx)
    fd = os.open(f"/sys/bus/pci/devices/{pci}/resource{idx}", os.O_RDWR | os.O_SYNC)
    return mmap.mmap(fd, size, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE), start


def rd32(mm, off):
    return struct.unpack_from("<I", mm, off)[0]


def wr32(mm, off, val):
    struct.pack_into("<I", mm, off, val)


def page_pa(vaddr):
    """Physical address of the first page containing vaddr (root: pagemap gives real PFNs)."""
    with open("/proc/self/pagemap", "rb") as f:
        f.seek((vaddr // 4096) * 8)
        entry = struct.unpack("<Q", f.read(8))[0]
    pfn = entry & ((1 << 55) - 1)
    if pfn == 0 or (entry >> 63) == 0:
        raise RuntimeError(f"pagemap entry not present: {entry:#x}")
    return pfn * 4096


def c2h_read(addr, nbytes):
    with open("/dev/xdma0_c2h_0", "rb", buffering=0) as f:
        f.seek(addr)
        return f.read(nbytes)


def build_descriptor(buf, src, dst):
    # 0x00: magic | rsv[1:0] | nxt_adj[5:0] | control[7:0] (bit0 = Stop)
    struct.pack_into("<H", buf, 0, MAGIC)
    buf[2] = 0x00                                    # rsv + nxt_adj = 0
    buf[3] = 0x01                                    # control: Stop = 1 (terminate the list)
    struct.pack_into("<I", buf, 4, LEN)              # 4'h0, len[27:0]
    struct.pack_into("<Q", buf, 8, src)              # src_adr: PCIe side
    struct.pack_into("<Q", buf, 16, dst)             # dst_adr: card AXI side
    struct.pack_into("<Q", buf, 24, 0)               # nxt_adr unused with Stop


def probe_shot(ctrl_mm, desc_buf, desc_pa, src, dst):
    build_descriptor(desc_buf, src, dst)
    pre = rd32(ctrl_mm, H2C_CMPL)
    wr32(ctrl_mm, SGDMA_LO, desc_pa & 0xFFFFFFFF)
    wr32(ctrl_mm, SGDMA_HI, (desc_pa >> 32) & 0xFFFFFFFF)
    wr32(ctrl_mm, SGDMA_ADJ, 0)
    ctrl = rd32(ctrl_mm, H2C_CTRL)
    wr32(ctrl_mm, H2C_CTRL, ctrl | 0x1 | (0x1F << 9) | (0x1F << 19))
    deadline = time.time() + TIMEOUT_S
    while rd32(ctrl_mm, H2C_CMPL) == pre:
        if time.time() > deadline:
            print(f"  TIMEOUT: completed count stuck at {pre}, "
                  f"H2C status=0x{rd32(ctrl_mm, H2C_STATUS):08x}")
            return None
        time.sleep(0.001)
    return c2h_read(dst, LEN)


def kernel_code_pa():
    with open("/proc/iomem") as f:
        for line in f:
            if "Kernel code" in line:
                return int(line.split("-")[0].strip(), 16) + 0x1000
    return None


def main():
    ctrl_mm, _ = mmap_bar(FPGA_PCI, 2)          # XDMA config BAR via sysfs (root)
    peer_mm, peer_base = mmap_bar(PEER_PCI, 0)
    print(f"peer BAR0 @ 0x{peer_base:x}; XDMA H2C id=0x{rd32(ctrl_mm, 0):08x}")

    # one pinned page for the descriptor
    desc = mmap.mmap(-1, 4096, mmap.MAP_PRIVATE | mmap.MAP_ANONYMOUS)
    desc[0] = 0                                 # touch it
    import ctypes
    view = ctypes.c_char.from_buffer(desc)
    addr = ctypes.addressof(view)
    libc = ctypes.CDLL("libc.so.6", use_errno=True)
    if libc.mlock(ctypes.c_void_p(addr), 4096) != 0:
        raise RuntimeError(f"mlock failed: errno {ctypes.get_errno()}")
    desc_pa = page_pa(addr)
    print(f"descriptor buffer VA = 0x{addr:x}, PA = 0x{desc_pa:x}")

    results = []
    ok_all = True

    # control: engine reads host RAM (kernel code) twice - identical data proves the
    # fetch, the engine's read path and host routing all work
    kpa = kernel_code_pa()
    if kpa:
        d1 = probe_shot(ctrl_mm, desc, desc_pa, kpa, DST_ADDR)
        d2 = probe_shot(ctrl_mm, desc, desc_pa, kpa, DST_ADDR) if d1 else None
        control_ok = bool(d1 and d2 and d1 == d2 and any(d1))
        print(f"control (host RAM @ 0x{kpa:x}): "
              f"{(d1 or b'').hex()} / {(d2 or b'').hex()} -> "
              f"{'WORKS' if control_ok else 'BROKEN'}")
        ok_all &= control_ok

    for off in TARGET_OFF:
        reference = rd32(peer_mm, off)
        data = probe_shot(ctrl_mm, desc, desc_pa, peer_base + off, DST_ADDR)
        got = struct.unpack_from("<I", data, 0)[0] if data else None
        ok = got == reference
        print(f"peer BAR0+0x{off:02x}: reference=0x{reference:08x} "
              f"engine-read={(data or b'').hex()} -> {'MATCH' if ok else 'MISMATCH'}")
        results.append(ok)
        ok_all &= ok

    print()
    print("U1 PROBE: PASS - FPGA-issued peer read reached the peer BAR and returned exact data"
          if all(results) else "U1 PROBE: FAIL - see per-shot output above")
    return 0 if all(results) else 1


if __name__ == "__main__":
    sys.exit(main())
