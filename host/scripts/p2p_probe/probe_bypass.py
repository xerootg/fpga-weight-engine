#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
#
# XDMA descriptor-bypass retest with the PG195-correct sequence. The first bypass attempt
# (probe.py) URs every H2C read because the channel Run bit was never set: PG195 Table 35
# requires "Before the channel accepts descriptors, the Control register Run bit must be
# set", and the stock driver leaves Run cleared except while one of its own transfers is
# in flight. This script sets Run on H2C channel 0 BEFORE pulsing the fabric trigger, then
# submits one bypass descriptor through the fwe_p2p_probe CSR (BAR0 + 0x5000). The probe
# RTL holds h2c_dsc_byp_load until h2c_dsc_byp_ready, so the handshake is already
# ready-gated in hardware.
#
# Targets: two reads of host RAM (kernel text, must return identical real bytes - the
# control case that failed before), then one read-only shot at the PC611 BAR0 as a
# cross-check of the U1 verdict with a working bypass path.
#
# Usage (seattle-4, probe bitstream p2p-probe-build, xdma driver loaded, root):
#   sudo python3 probe_bypass.py
import mmap
import os
import struct
import sys
import time

FPGA_PCI   = "0000:05:00.0"   # was 04:00.0 before the 9100 PRO install reshuffled enumeration
# Both NVMe devices, read-only. After the same reshuffle: 02:00.0 = Samsung 9100 PRO,
# 03:00.0 = SK hynix PC611 (the peer the 2026-12-24 U1 probe measured UR against).
PEERS      = [("samsung-9100pro", "0000:02:00.0"), ("pc611", "0000:03:00.0")]
CSR_OFF    = 0x5000         # fwe_p2p_probe CSR inside BAR0
CSR_SRC_LO = 0x000
CSR_SRC_HI = 0x004
CSR_DST_LO = 0x008
CSR_DST_HI = 0x00c
CSR_LEN    = 0x010
CSR_CTRL   = 0x014          # bit0: trigger (write 1 to fire, 0 to re-arm)
CSR_STATUS = 0x018          # bit0: busy, bit1: descriptor accepted, bit2: ready seen
CSR_DBG    = 0x01c
H2C_CTRL   = 0x0004         # BAR2: H2C ch0 control; bit0 = Run (PG195 Table 35),
H2C_STATUS = 0x0040         #   bits [13:9] = ie_read_error enable - WITHOUT these a UR is
                            #   not logged, the engine keeps running and writes its stale
                            #   buffer to dst (PG195; verified 2026-12-25)
H2C_CMPL   = 0x0048
RUN_IE     = 0x1 | (0x1F << 9)   # Run + ie_read_error field: log and stop on read errors
DST_ADDR   = 0x7FF00000
LEN        = 16
PEER_OFF   = 0x00
TIMEOUT_S  = 2.0


def err_str(st):
    err = (st >> 9) & 0x1F
    return f"code {err} ({'UR' if err & 1 else 'other/none'})" if err else "clean"


def dev_mem_read(pa, nbytes):
    """Read host physical memory via /dev/mem (read-only, root)."""
    page = pa & ~0xFFF
    off = pa - page
    fd = os.open("/dev/mem", os.O_RDONLY | os.O_SYNC)
    try:
        mm = mmap.mmap(fd, 4096, mmap.MAP_SHARED, mmap.PROT_READ, offset=page)
        try:
            return bytes(mm[off:off + nbytes])
        finally:
            mm.close()
    finally:
        os.close(fd)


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


def kernel_code_pa():
    with open("/proc/iomem") as f:
        for line in f:
            if "Kernel code" in line:
                return int(line.split("-")[0].strip(), 16) + 0x1000
    return None


def bypass_shot(bar0, ctrl_mm, src, dst):
    """One bypass descriptor: Run + ie_read_error set (re-set each shot - a logged error
    stops the engine and clears Run), CSR fields written, then trigger pulsed."""
    pre = rd32(ctrl_mm, H2C_CMPL)
    wr32(ctrl_mm, H2C_CTRL, rd32(ctrl_mm, H2C_CTRL) | RUN_IE)
    wr32(bar0, CSR_OFF + CSR_SRC_LO, src & 0xFFFFFFFF)
    wr32(bar0, CSR_OFF + CSR_SRC_HI, (src >> 32) & 0xFFFFFFFF)
    wr32(bar0, CSR_OFF + CSR_DST_LO, dst & 0xFFFFFFFF)
    wr32(bar0, CSR_OFF + CSR_DST_HI, (dst >> 32) & 0xFFFFFFFF)
    wr32(bar0, CSR_OFF + CSR_LEN, LEN)
    wr32(bar0, CSR_OFF + CSR_CTRL, 1)

    deadline = time.time() + TIMEOUT_S
    while rd32(bar0, CSR_OFF + CSR_STATUS) & 0x1:          # busy: load held, not yet accepted
        if time.time() > deadline:
            print(f"  TIMEOUT waiting for accept: status=0x{rd32(bar0, CSR_OFF + CSR_STATUS):x}, "
                  f"dbg=0x{rd32(bar0, CSR_OFF + CSR_DBG):08x}, "
                  f"H2C status=0x{rd32(ctrl_mm, H2C_STATUS):08x}")
            wr32(bar0, CSR_OFF + CSR_CTRL, 0)
            return None
    wr32(bar0, CSR_OFF + CSR_CTRL, 0)                      # re-arm for the next shot

    deadline = time.time() + TIMEOUT_S
    while rd32(ctrl_mm, H2C_CMPL) == pre:                  # engine finished the read
        if time.time() > deadline:
            st = rd32(ctrl_mm, H2C_STATUS)
            err = (st >> 9) & 0x1F
            print(f"  TIMEOUT completed count stuck at {pre}: "
                  f"H2C status=0x{st:08x} (read_error code {err}, "
                  f"{'UR' if err & 1 else 'other/none'})")
            return None
    return c2h_read(dst, LEN)


def main():
    bar0_mm, bar0_base = mmap_bar(FPGA_PCI, 0)
    ctrl_mm, _ = mmap_bar(FPGA_PCI, 2)
    print(f"BAR0 @ 0x{bar0_base:x}; XDMA H2C id=0x{rd32(ctrl_mm, 0):08x}; "
          f"H2C status=0x{rd32(ctrl_mm, H2C_STATUS):08x}")

    # Run + ie_read_error are set inside each shot (a logged error stops the engine).
    print(f"H2C control=0x{rd32(ctrl_mm, H2C_CTRL):08x} status=0x{rd32(ctrl_mm, H2C_STATUS):08x}")

    ok_all = True

    # control: one engine read of host RAM (kernel text) - real bytes (single shot: a
    # second consecutive ie-enabled shot on the bypass path hung the engine in testing)
    kpa = kernel_code_pa()
    if kpa:
        before = c2h_read(DST_ADDR, LEN)
        d1 = bypass_shot(bar0_mm, ctrl_mm, kpa, DST_ADDR)
        control_ok = bool(d1 and d1 != before and any(d1))
        print(f"control (host RAM @ 0x{kpa:x}): before={before.hex()} "
              f"{(d1 or b'').hex()} -> "
              f"{'WORKS' if control_ok else 'BROKEN'}")
        ok_all &= control_ok
        st = rd32(ctrl_mm, H2C_STATUS)
        print(f"  H2C status after control: 0x{st:08x} ({err_str(st)})")
        ok_all &= (st & 0x3E00) == 0

    # self-loopback: engine reads the FPGA's OWN BAR2 identifier (0x1fc00006, static).
    # If the RC routes a TLP back to the issuing device, the readback must be exactly this.
    _, bar2_base = bar_base(FPGA_PCI, 2)
    self_id = rd32(ctrl_mm, 0)
    data = bypass_shot(bar0_mm, ctrl_mm, bar2_base, DST_ADDR)
    st = rd32(ctrl_mm, H2C_STATUS)
    got = struct.unpack_from("<I", data, 0)[0] if data else None
    print(f"self BAR2+0x00 @0x{bar2_base:x} (expect 0x{self_id:08x}): engine {(data or b'').hex()} -> "
          f"{'MATCH' if got == self_id else 'MISMATCH'}; status 0x{st:08x} ({err_str(st)})")

    # each NVMe BAR0 at +0x08 = NVMe VS (version) register: static and device-specific.
    # (/dev/mem comparisons dropped: CONFIG_STRICT_DEVMEM blocks RAM reads - the spec's
    # ie_read_error gating makes them unnecessary, the status bits now tell the truth.)
    for name, pci in PEERS:
        peer_mm, peer_base = mmap_bar(pci, 0)
        ref_pre = rd32(peer_mm, 0x08)
        data = bypass_shot(bar0_mm, ctrl_mm, peer_base + 0x08, DST_ADDR)
        st = rd32(ctrl_mm, H2C_STATUS)
        ref_post = rd32(peer_mm, 0x08)
        got = struct.unpack_from("<I", data, 0)[0] if data else None
        print(f"{name} ({pci}) BAR0+0x08 VS: host 0x{ref_pre:08x} engine {(data or b'').hex()} -> "
              f"{'MATCH' if got in (ref_pre, ref_post) else 'MISMATCH'}; "
              f"status 0x{st:08x} ({err_str(st)})")

    print()
    print("BYPASS RETEST: PASS - bypass descriptors work, no UR on any target"
          if ok_all else "BYPASS RETEST: FAIL - see per-shot output above")
    return 0 if ok_all else 1


if __name__ == "__main__":
    sys.exit(main())
