#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""M5 live benchmark: NVMe -> FPGA DDR4 direct P2P (BAR4) vs Host RAM vs Relay + DDR4 contention.

Measures on a writes-only CPU PEG10<->PEG60 topology:
  - Phase 0: CPU BAR4 <-> XDMA DDR4 sanity (4 KiB both ways, bit-exact) + MIG_STATUS check
  - Phase 1: NVMe Identify Controller (4 KiB non-zero) -> FPGA BAR4 (DDR4), byte-exact
  - Phase 2: 64 MiB deterministic pattern READ (128 KiB IOs, host-RAM PRP lists, BAR4 data)
             -> FPGA DDR4, verified byte-for-byte via XDMA C2H readback (SHA-256 + exact diff)
  - Phase 3: IOCQ-in-FPGA-DDR4 proof (drive DMA-writes both data AND CQEs into BAR4; C2H poll)
  - Phase 4: QD1 latency sweep (4 KiB, 16 KiB, 64 KiB, 128 KiB; freshly-seeded SLC-cached NAND
             + deallocated SRAM zeros) for Direct P2P (NVMe -> BAR4) vs Host RAM baseline
  - Phase 5: Sequential bandwidth sweep (128 KiB IOs, QD=1,2,4,8,16,32,64; + 256K/512K at QD=32)
             for Direct P2P (NVMe -> BAR4) vs Host RAM baseline
  - Phase 6: XDMA H2C standalone + Host-RAM Relay (NVMe -> host RAM -> XDMA H2C -> DDR4)
             at QD1 (latency) and sustained sequential (2 MiB double-buffered)
  - Phase 7: DDR4 bus contention (fwe_0 engine stream alone vs concurrent with NVMe->BAR4 fill),
             driven via BAR0+0x6000 in the same process (single /dev/xdma0* opener) with
             hardware cycle & MIG stall counters at 333.25 MHz.

Safety & audit fixes (per Mythos 5.1 review):
  - Verifies target by BOTH PCI BDF (0000:02:00.0) and model ("Samsung SSD 9100 PRO") in sysfs
    and NVMe Identify Controller; refuses if mounted, swap, partitioned, or has holders.
  - Masks legacy INTx (PCI COMMAND bit 10 DisINTx+ AND NVMe INTMS=0xFFFFFFFF) on unbind.
  - Caps default seed region to 256 MiB (requires --allow-large-seed above 256 MiB).
  - Derives Phase 3 CQ offset dynamically from BAR4 size; uses explicit RuntimeError checks
    instead of assert; never tight-spins uncached BAR4 MMIO.
  - Restores nvme driver binding in finally. Must run as root under fwe-box --card.
"""

import argparse
import ctypes
import glob
import hashlib
import mmap
import os
import struct
import subprocess
import sys
import time

FPGA_BDF = "0000:01:00.0"
NVME_BDF = "0000:02:00.0"
PCI = "/sys/bus/pci/devices"

PAGE = 4096
HUGE = 2 * 1024 * 1024
MAP_HUGETLB = 0x40000

REG_CAP, REG_VS, REG_INTMS, REG_CC, REG_CSTS, REG_AQA, REG_ASQ, REG_ACQ = (
    0x00, 0x08, 0x0C, 0x14, 0x1C, 0x24, 0x28, 0x30)

# fwe_0 engine CSR offsets inside BAR0 (base 0x6000, ui_clk = 333.25 MHz):
FWE_BASE = 0x6000
FWE_UI_HZ = 333_250_000.0
FWE_ID = FWE_BASE + 0x000
FWE_CTRL = FWE_BASE + 0x008
FWE_STATUS = FWE_BASE + 0x00C
FWE_C_TOTAL = FWE_BASE + 0x040
FWE_C_W = FWE_BASE + 0x048
FWE_C_BEATS = FWE_BASE + 0x04C
FWE_C_STALL_DDR = FWE_BASE + 0x050
FWE_Q_BASE = FWE_BASE + 0x080
FWE_Q_COUNT = FWE_BASE + 0x084
FWE_Q_CTRL = FWE_BASE + 0x088
FWE_Q_STATUS = FWE_BASE + 0x08C
FWE_Q_ERRS = FWE_BASE + 0x094
FWE_MIG_STATUS = FWE_BASE + 0x0BC
FWE_MIG_RDY_LOW = FWE_BASE + 0x0C0
FWE_MIG_CMD_ACC = FWE_BASE + 0x0C4
FWE_MIG_HOL_STALL = FWE_BASE + 0x0F0
FWE_MIG_OUTST_MAX = FWE_BASE + 0x11C

# Layout inside hugepage 0 (2 MiB):
OFF_ASQ = 0x0000      # 4 KiB (64 entries)
OFF_ACQ = 0x1000      # 4 KiB
OFF_IOSQ = 0x2000     # 16 KiB (256 entries * 64B)
OFF_IOCQ = 0x6000     # 4 KiB (256 entries * 16B)
OFF_IDENT = 0x7000    # 4 KiB
OFF_PRPL = 0x10000    # 256 KiB (64 slots * 4 KiB per PRP list)
IO_QDEPTH = 256

libc = ctypes.CDLL("libc.so.6", use_errno=True)


def log(msg):
    print(msg, flush=True)


def check(cond, msg):
    if not cond:
        raise RuntimeError(msg)


def sh(cmd):
    r = subprocess.run(cmd, shell=True, capture_output=True, text=True)
    return (r.stdout + r.stderr).strip()


def sysfs_read(path):
    with open(path) as f:
        return f.read().strip()


def sysfs_write(path, value):
    with open(path, "w") as f:
        f.write(value)


def bar_info(bdf, idx):
    lines = sysfs_read(f"{PCI}/{bdf}/resource").splitlines()
    lo, hi, flags = (int(x, 16) for x in lines[idx].split()[:3])
    size = (hi - lo + 1) if hi > lo else 0
    return lo, size, flags


def find_nvme_block():
    cands = [os.path.basename(x) for x in glob.glob(f"{PCI}/{NVME_BDF}/nvme/nvme*/nvme*n1")]
    if len(cands) != 1:
        raise SystemExit(f"STOP: expected 1 nvme block under {NVME_BDF}, got {cands}")
    blk = cands[0]
    real = os.path.realpath(f"/sys/block/{blk}")
    if f"/{NVME_BDF}/" not in real:
        raise SystemExit(f"STOP: /sys/block/{blk} -> {real} is not under {NVME_BDF}")
    sysfs_model = sysfs_read(f"/sys/block/{blk}/device/model")
    if "Samsung SSD 9100 PRO" not in sysfs_model:
        raise SystemExit(f"STOP: {blk} under {NVME_BDF} model is '{sysfs_model}', expected 'Samsung SSD 9100 PRO'")
    mounts = sysfs_read("/proc/mounts")
    swaps = sysfs_read("/proc/swaps")
    if f"/dev/{blk}" in mounts or f"/dev/{blk}" in swaps:
        raise SystemExit(f"STOP: /dev/{blk} is mounted or swap")
    parts = [p for p in os.listdir(f"/sys/block/{blk}") if p.startswith(blk + "p")]
    holders = os.listdir(f"/sys/block/{blk}/holders")
    if parts or holders:
        raise SystemExit(f"STOP: /dev/{blk} has partitions={parts} or holders={holders}")
    log(f"verified target: /dev/{blk} -> {NVME_BDF} model='{sysfs_model}' (0 partitions, unmounted)")
    return blk


def make_pattern_chunk(chunk_idx, nbytes):
    """Deterministic non-zero 4 KiB-page-tagged pattern."""
    out = bytearray(nbytes)
    n_pages = nbytes // PAGE
    base_tail = bytes((i * 37 + 0x5A) & 0xFF for i in range(PAGE - 16))
    for p in range(n_pages):
        off = p * PAGE
        tag = (chunk_idx << 16) | p
        struct.pack_into(
            "<QQ", out, off,
            0xF0E1D2C3B4A59687 ^ tag,
            (tag * 0x9E3779B97F4A7C15) & 0xFFFFFFFFFFFFFFFF,
        )
        out[off + 16:off + PAGE] = base_tail
    return bytes(out)


def seed_drive(blk, size_mib):
    """Write deterministic non-zero data to [0, size_mib MiB) on verified blank drive via O_DIRECT."""
    chunk_bytes = 1 * 1024 * 1024
    t0 = time.perf_counter()
    fd = os.open(f"/dev/{blk}", os.O_RDWR | os.O_DIRECT)
    try:
        buf = mmap.mmap(-1, chunk_bytes)
        try:
            for m in range(size_mib):
                buf[:] = make_pattern_chunk(m, chunk_bytes)
                w = os.write(fd, buf)
                check(w == chunk_bytes, f"short write at MiB {m}: {w}")
            os.fsync(fd)
        finally:
            buf.close()
    finally:
        os.close(fd)
    dt = time.perf_counter() - t0
    log(f"seeded /dev/{blk} LBA range [0..{size_mib} MiB) in {dt:.2f}s ({size_mib / 1024.0 / dt:.2f} GiB/s)")


class HugePool:
    """Allocates N mlocked 2 MiB hugetlb pages with verified physical addresses."""

    def __init__(self, n_pages):
        self.hp_path = "/proc/sys/vm/nr_hugepages"
        self.hp_orig = int(sysfs_read(self.hp_path))
        free = int(sysfs_read("/proc/meminfo").split("HugePages_Free:")[1].split()[0])
        if free < n_pages:
            sysfs_write(self.hp_path, str(self.hp_orig + (n_pages - free)))
        self.pages = []
        for i in range(n_pages):
            mm = mmap.mmap(-1, HUGE, flags=mmap.MAP_PRIVATE | mmap.MAP_ANONYMOUS | MAP_HUGETLB)
            va = ctypes.addressof(ctypes.c_char.from_buffer(mm))
            mm[:] = b"\x00" * HUGE
            if libc.mlock(ctypes.c_void_p(va), ctypes.c_size_t(HUGE)) != 0:
                raise OSError(ctypes.get_errno(), "mlock failed")
            with open("/proc/self/pagemap", "rb") as f:
                f.seek((va // PAGE) * 8)
                ent = struct.unpack("<Q", f.read(8))[0]
            check(bool((ent >> 63) & 1), f"hugepage {i} not present")
            pa = (ent & ((1 << 55) - 1)) * PAGE
            check(pa != 0 and (pa % HUGE) == 0, f"hugepage {i} bad pa {pa:#x}")
            self.pages.append((mm, va, pa))
        log(f"hugepool: allocated {n_pages} x 2 MiB pages (page0 pa={self.pages[0][2]:#x})")

    def close(self):
        for mm, va, _ in self.pages:
            try:
                libc.munlock(ctypes.c_void_p(va), ctypes.c_size_t(HUGE))
                mm.close()
            except Exception:
                pass
        try:
            sysfs_write(self.hp_path, str(self.hp_orig))
        except Exception:
            pass


class Bar:
    def __init__(self, bdf, idx, map_len=None):
        self.base_pa, self.full_size, _ = bar_info(bdf, idx)
        self.size = map_len if map_len is not None else self.full_size
        self.fd = os.open(f"{PCI}/{bdf}/resource{idx}", os.O_RDWR | os.O_SYNC)
        self.mm = mmap.mmap(self.fd, self.size, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE)
        self.va = ctypes.addressof(ctypes.c_char.from_buffer(self.mm))

    def r32(self, off):
        return ctypes.c_uint32.from_address(self.va + off).value

    def w32(self, off, val):
        ctypes.c_uint32.from_address(self.va + off).value = val & 0xFFFFFFFF

    def r64(self, off):
        return self.r32(off) | (self.r32(off + 4) << 32)

    def w64(self, off, val):
        self.w32(off, val & 0xFFFFFFFF)
        self.w32(off + 4, val >> 32)

    def close(self):
        self.mm.close()
        os.close(self.fd)


def xdma_c2h(c2h_fd, addr, nbytes):
    data = os.pread(c2h_fd, nbytes, addr)
    check(len(data) == nbytes, f"short c2h read: {len(data)}/{nbytes}")
    return data


def xdma_h2c(h2c_fd, addr, data):
    w = os.pwrite(h2c_fd, data, addr)
    check(w == len(data), f"short h2c write: {w}/{len(data)}")


def wait_bit(bar, reg, mask, want, timeout, label):
    t0 = time.monotonic()
    while (bar.r32(reg) & mask) != want:
        if time.monotonic() - t0 > timeout:
            raise RuntimeError(f"timeout waiting for {label} (reg {reg:#x}={bar.r32(reg):#x})")
        time.sleep(0.001)


class NvmeQueue:
    """Fast userspace NVMe SQ/CQ pair."""

    def __init__(self, sq_va, cq_va, qid, depth, bar, dstrd):
        self.sq_va = sq_va
        self.cq_va = cq_va
        self.qid = qid
        self.depth = depth
        self.bar = bar
        self.sq_db = 0x1000 + (2 * qid) * (4 << dstrd)
        self.cq_db = 0x1000 + (2 * qid + 1) * (4 << dstrd)
        self.sq_tail = 0
        self.cq_head = 0
        self.phase = 1
        self.cid = 1

    def enqueue(self, opcode, nsid=0, prp1=0, prp2=0, cdw10=0, cdw11=0, cdw12=0):
        cid = self.cid
        self.cid = (self.cid + 1) & 0xFFFF
        if self.cid == 0:
            self.cid = 1
        off = self.sq_va + self.sq_tail * 64
        ctypes.c_uint32.from_address(off + 0).value = (opcode & 0xFF) | (cid << 16)
        ctypes.c_uint32.from_address(off + 4).value = nsid
        ctypes.c_uint64.from_address(off + 8).value = 0
        ctypes.c_uint64.from_address(off + 16).value = 0
        ctypes.c_uint64.from_address(off + 24).value = prp1
        ctypes.c_uint64.from_address(off + 32).value = prp2
        ctypes.c_uint32.from_address(off + 40).value = cdw10
        ctypes.c_uint32.from_address(off + 44).value = cdw11
        ctypes.c_uint32.from_address(off + 48).value = cdw12
        ctypes.c_uint32.from_address(off + 52).value = 0
        ctypes.c_uint32.from_address(off + 56).value = 0
        ctypes.c_uint32.from_address(off + 60).value = 0
        self.sq_tail = (self.sq_tail + 1) % self.depth
        return cid

    def ring_sq(self):
        self.bar.w32(self.sq_db, self.sq_tail)

    def poll_one(self, timeout=5.0):
        cqe_addr = self.cq_va + self.cq_head * 16
        dw3_ptr = ctypes.c_uint32.from_address(cqe_addr + 12)
        ph = self.phase
        deadline = None
        spins = 0
        while True:
            dw3 = dw3_ptr.value
            if ((dw3 >> 16) & 1) == ph:
                self.cq_head += 1
                if self.cq_head == self.depth:
                    self.cq_head = 0
                    self.phase ^= 1
                self.bar.w32(self.cq_db, self.cq_head)
                status = (dw3 >> 17) & 0x7FFF
                return status, dw3 & 0xFFFF
            spins += 1
            if (spins & 0x3FFF) == 0:
                if deadline is None:
                    deadline = time.monotonic() + timeout
                elif time.monotonic() > deadline:
                    raise RuntimeError(f"NVMe CQ timeout (qid={self.qid}, head={self.cq_head}, dw3={dw3:#x})")

    def submit_and_wait(self, opcode, nsid=0, prp1=0, prp2=0, cdw10=0, cdw11=0, cdw12=0, timeout=5.0):
        self.enqueue(opcode, nsid, prp1, prp2, cdw10, cdw11, cdw12)
        self.ring_sq()
        status, cid = self.poll_one(timeout)
        if status != 0:
            raise RuntimeError(f"NVMe cmd op={opcode:#x} failed: status={status:#x} cid={cid}")
        return status


class NvmeController:
    def __init__(self, pool):
        self.pool = pool
        self.mm0, self.va0, self.pa0 = pool.pages[0]
        self.bar = None
        self.admin = None
        self.io = None
        self.dstrd = 0
        self.lba_bytes = 512
        self.unbound = False

    def unbind(self):
        drv = f"{PCI}/{NVME_BDF}/driver"
        if os.path.exists(drv):
            sysfs_write(f"{drv}/unbind", NVME_BDF)
            self.unbound = True
            log(f"unbound {NVME_BDF} from nvme")

    def rebind(self):
        if not os.path.exists(f"{PCI}/{NVME_BDF}/driver"):
            sysfs_write("/sys/bus/pci/drivers/nvme/bind", NVME_BDF)
            time.sleep(0.5)
            log(f"rebound {NVME_BDF} to nvme")
        self.unbound = False

    def start(self):
        # Enable MemSpace + BusMaster AND set bit 10 (DisINTx+) so unbound CQ posts cannot
        # assert legacy INTx on a shared line without an IRQ handler (Mythos audit fix #2).
        cmd = int(sh(f"setpci -s {NVME_BDF} COMMAND"), 16)
        sh(f"setpci -s {NVME_BDF} COMMAND={cmd | 0x0406:04x}")
        self.bar = Bar(NVME_BDF, 0)
        self.bar.w32(REG_INTMS, 0xFFFFFFFF)
        cap = self.bar.r64(REG_CAP)
        self.dstrd = (cap >> 32) & 0xF
        if self.bar.r32(REG_CC) & 1:
            self.bar.w32(REG_CC, 0)
            wait_bit(self.bar, REG_CSTS, 1, 0, 10.0, "CSTS.RDY=0")
        self.bar.w32(REG_INTMS, 0xFFFFFFFF)
        self.mm0[OFF_ASQ:OFF_ASQ + 0x7000] = b"\x00" * 0x7000
        self.bar.w32(REG_AQA, (63 << 16) | 63)
        self.bar.w64(REG_ASQ, self.pa0 + OFF_ASQ)
        self.bar.w64(REG_ACQ, self.pa0 + OFF_ACQ)
        self.bar.w32(REG_CC, (4 << 20) | (6 << 16) | 1)
        wait_bit(self.bar, REG_CSTS, 1, 1, 10.0, "CSTS.RDY=1")
        self.bar.w32(REG_INTMS, 0xFFFFFFFF)
        self.admin = NvmeQueue(self.va0 + OFF_ASQ, self.va0 + OFF_ACQ, 0, 64, self.bar, self.dstrd)

        self.admin.submit_and_wait(0x06, nsid=0, prp1=self.pa0 + OFF_IDENT, cdw10=1)
        ident = bytes(self.mm0[OFF_IDENT:OFF_IDENT + PAGE])
        model = ident[24:64].decode("ascii", "replace").strip()
        fw = ident[64:72].decode("ascii", "replace").strip()
        if "Samsung SSD 9100 PRO" not in model:
            raise RuntimeError(f"STOP: Identify Controller model '{model}' != 'Samsung SSD 9100 PRO'")
        self.admin.submit_and_wait(0x06, nsid=1, prp1=self.pa0 + OFF_IDENT, cdw10=0)
        ns = bytes(self.mm0[OFF_IDENT:OFF_IDENT + PAGE])
        flbas = ns[26] & 0xF
        lbads = ns[128 + flbas * 4 + 2]
        self.lba_bytes = 1 << lbads
        log(f"NVMe ready: '{model}' fw='{fw}' lba={self.lba_bytes}B (DisINTx+ & INTMS masked)")
        return ident

    def create_io_queues(self, qid=1, cq_pa=None, cq_va=None):
        if cq_pa is None:
            cq_pa = self.pa0 + OFF_IOCQ
            cq_va = self.va0 + OFF_IOCQ
            self.mm0[OFF_IOCQ:OFF_IOCQ + PAGE] = b"\x00" * PAGE
        self.mm0[OFF_IOSQ:OFF_IOSQ + IO_QDEPTH * 64] = b"\x00" * (IO_QDEPTH * 64)
        # Create IO CQ (op 0x05): PC=1 (bit0), IEN=0 (bit1=0, interrupts disabled!)
        self.admin.submit_and_wait(0x05, prp1=cq_pa, cdw10=((IO_QDEPTH - 1) << 16) | qid, cdw11=1)
        self.admin.submit_and_wait(0x01, prp1=self.pa0 + OFF_IOSQ, cdw10=((IO_QDEPTH - 1) << 16) | qid, cdw11=(qid << 16) | 1)
        self.io = NvmeQueue(self.va0 + OFF_IOSQ, cq_va, qid, IO_QDEPTH, self.bar, self.dstrd)
        return self.io

    def delete_io_queues(self):
        if self.io is not None:
            qid = self.io.qid
            try:
                self.admin.submit_and_wait(0x00, cdw10=qid)
                self.admin.submit_and_wait(0x04, cdw10=qid)
            except Exception as e:
                log(f"warn: delete IO queues qid={qid}: {e}")
            self.io = None

    def stop(self):
        self.delete_io_queues()
        if self.bar is not None:
            try:
                cc = self.bar.r32(REG_CC)
                if cc & 1:
                    self.bar.w32(REG_CC, (cc & ~(3 << 14)) | (1 << 14))
                    try:
                        wait_bit(self.bar, REG_CSTS, 3 << 2, 2 << 2, 5.0, "SHST")
                    except Exception:
                        pass
                    self.bar.w32(REG_CC, 0)
                    wait_bit(self.bar, REG_CSTS, 1, 0, 10.0, "CSTS.RDY=0")
            finally:
                self.bar.close()
                self.bar = None


def prep_prp_for_slot(pool0_va, pool0_pa, slot_idx, target_pa, nbytes):
    """Build PRP1 + optional PRP2 list in hugepage 0 for a contiguous-PA target buffer."""
    n_pages = (nbytes + PAGE - 1) // PAGE
    prp1 = target_pa
    if n_pages == 1:
        return prp1, 0
    if n_pages == 2:
        return prp1, target_pa + PAGE
    prpl_off = OFF_PRPL + slot_idx * PAGE
    prpl_va = pool0_va + prpl_off
    prpl_pa = pool0_pa + prpl_off
    for i in range(1, n_pages):
        ctypes.c_uint64.from_address(prpl_va + (i - 1) * 8).value = target_pa + i * PAGE
    return prp1, prpl_pa


def aer_check(tag):
    errs = []
    for bdf in (FPGA_BDF, "0000:00:01.0", NVME_BDF, "0000:00:06.0"):
        out = sh(f"lspci -vv -s {bdf} | grep -E 'UESta|CESta'")
        for line in out.splitlines():
            for tok in line.split():
                if tok.endswith("+") and tok != "AdvNonFatalErr+":
                    errs.append(f"{bdf}:{tok}")
    log(f"AER ({tag}): {'CLEAN' if not errs else ', '.join(errs)}")


def run_qd1_latency(nv, target_base_pa, io_bytes, start_lba, n_iters, random_span_lbas=0):
    nlb = (io_bytes // nv.lba_bytes) - 1
    prp1, prp2 = prep_prp_for_slot(nv.va0, nv.pa0, 0, target_base_pa, io_bytes)
    step_lbas = io_bytes // nv.lba_bytes
    lat_ns = []
    for i in range(16):
        lba = start_lba + ((i * step_lbas) % max(step_lbas, random_span_lbas or (n_iters * step_lbas)))
        nv.io.submit_and_wait(0x02, nsid=1, prp1=prp1, prp2=prp2, cdw10=lba & 0xFFFFFFFF, cdw11=lba >> 32, cdw12=nlb)

    t_all0 = time.perf_counter_ns()
    if random_span_lbas > 0:
        n_blocks = random_span_lbas // step_lbas
        x = 0x12345678
        for _ in range(n_iters):
            x = (1664525 * x + 1013904223) & 0xFFFFFFFF
            lba = start_lba + (x % n_blocks) * step_lbas
            t0 = time.perf_counter_ns()
            nv.io.submit_and_wait(0x02, nsid=1, prp1=prp1, prp2=prp2, cdw10=lba & 0xFFFFFFFF, cdw11=lba >> 32, cdw12=nlb)
            lat_ns.append(time.perf_counter_ns() - t0)
    else:
        for i in range(n_iters):
            lba = start_lba + i * step_lbas
            t0 = time.perf_counter_ns()
            nv.io.submit_and_wait(0x02, nsid=1, prp1=prp1, prp2=prp2, cdw10=lba & 0xFFFFFFFF, cdw11=lba >> 32, cdw12=nlb)
            lat_ns.append(time.perf_counter_ns() - t0)
    t_all = (time.perf_counter_ns() - t_all0) / 1e9
    lat_us = sorted(x / 1e3 for x in lat_ns)
    n = len(lat_us)
    mb_s = (n_iters * io_bytes) / t_all / 1e6
    return {
        "min": lat_us[0],
        "p50": lat_us[n // 2],
        "p95": lat_us[int(n * 0.95)],
        "p99": lat_us[int(n * 0.99)],
        "max": lat_us[-1],
        "mb_s": mb_s,
    }


def run_seq_bw(nv, target_pas, io_bytes, qd, total_bytes, start_lba=0, span_bytes=256 * 1024 * 1024):
    nlb = (io_bytes // nv.lba_bytes) - 1
    step_lbas = io_bytes // nv.lba_bytes
    span_lbas = max(step_lbas, span_bytes // nv.lba_bytes)
    n_ios = total_bytes // io_bytes

    prps = []
    for s in range(qd):
        pa = target_pas[s % len(target_pas)]
        prps.append(prep_prp_for_slot(nv.va0, nv.pa0, s, pa, io_bytes))

    q = nv.io
    t0 = time.perf_counter()
    submitted = 0
    completed = 0
    init = min(qd, n_ios)
    for s in range(init):
        lba = start_lba + ((submitted * step_lbas) % span_lbas)
        p1, p2 = prps[s]
        q.enqueue(0x02, nsid=1, prp1=p1, prp2=p2, cdw10=lba & 0xFFFFFFFF, cdw11=lba >> 32, cdw12=nlb)
        submitted += 1
    q.ring_sq()

    while completed < n_ios:
        st, _ = q.poll_one()
        check(st == 0, f"NVMe IO error st={st:#x} at completed={completed}")
        completed += 1
        if submitted < n_ios:
            s = submitted % qd
            lba = start_lba + ((submitted * step_lbas) % span_lbas)
            p1, p2 = prps[s]
            q.enqueue(0x02, nsid=1, prp1=p1, prp2=p2, cdw10=lba & 0xFFFFFFFF, cdw11=lba >> 32, cdw12=nlb)
            submitted += 1
            q.ring_sq()

    dt = time.perf_counter() - t0
    gb_s = total_bytes / dt / 1e9
    gib_s = total_bytes / dt / (1024 ** 3)
    return gb_s, gib_s, dt


def prep_fwe_engine_batch(bar0, h2c_fd, n_jobs=16):
    """Stage an M3 descriptor queue in DDR4 above 512 MiB (disjoint from BAR4 0..256 MiB)."""
    w_base = 0x20000000    # 512 MiB
    act_base = 0x30000000  # 768 MiB
    res_base = 0x38000000  # 896 MiB
    q_base = 0x3C000000    # 960 MiB
    nb = 20
    groups = 16384         # 65,536 rows -> 178,257,920 B (~170 MiB) per job
    w_len = groups * nb * 544
    k = 1
    # Zero activation region + weight region so fp16 scales are 0.0 (valid finite, no ERR_SPECIAL)
    xdma_h2c(h2c_fd, act_base, b"\x00" * 16384)
    z2m = b"\x00" * (2 * 1024 * 1024)
    for off in range(0, w_len, len(z2m)):
        chunk = z2m if (w_len - off) >= len(z2m) else b"\x00" * (w_len - off)
        xdma_h2c(h2c_fd, w_base + off, chunk)

    # Clear sticky engine flags while idle
    bar0.w32(FWE_CTRL, 0x4)
    time.sleep(0.001)

    # Build n_jobs x 32-byte descriptors in DDR4 at q_base
    q_buf = bytearray(n_jobs * 32)
    for idx in range(n_jobs):
        load = 1 if idx == 0 else 0
        flags_word = (load << 25) | (0 << 24) | (k << 16) | (nb << 8) | nb
        struct.pack_into(
            "<IIIIIIII", q_buf, idx * 32,
            w_base, w_len, act_base, res_base,
            flags_word, groups, idx + 1, 0,
        )
    xdma_h2c(h2c_fd, q_base, bytes(q_buf))
    bar0.w32(FWE_Q_BASE, q_base)
    bar0.w32(FWE_Q_COUNT, n_jobs)
    return w_len * n_jobs


def read_fwe_engine_stats(bar0):
    qst = bar0.r32(FWE_Q_STATUS)
    qerr = bar0.r32(FWE_Q_ERRS)
    c_total = bar0.r32(FWE_C_TOTAL)
    c_w = bar0.r32(FWE_C_W)
    c_beats = bar0.r32(FWE_C_BEATS)
    c_stall = bar0.r32(FWE_C_STALL_DDR)
    mig_st = bar0.r32(FWE_MIG_STATUS)
    rdy_low = bar0.r32(FWE_MIG_RDY_LOW)
    cmd_acc = bar0.r32(FWE_MIG_CMD_ACC)
    hol = bar0.r32(FWE_MIG_HOL_STALL)
    outst_max = bar0.r32(FWE_MIG_OUTST_MAX) & 0xFFFF
    w_sec = c_w / FWE_UI_HZ if c_w else 0.0
    gb_s = (c_beats * 32.0) / w_sec / 1e9 if w_sec > 0 else 0.0
    return {
        "q_status": qst,
        "q_errs": qerr,
        "c_total": c_total,
        "c_w": c_w,
        "c_beats": c_beats,
        "c_stall_ddr": c_stall,
        "mig_status": mig_st,
        "rdy_low": rdy_low,
        "cmd_acc": cmd_acc,
        "hol_stall": hol,
        "outst_max": outst_max,
        "w_ms": w_sec * 1e3,
        "gb_s": gb_s,
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seed-mib", type=int, default=256, help="MiB to seed on blank drive [0..256] (0=skip)")
    ap.add_argument("--allow-large-seed", action="store_true", help="Allow --seed-mib > 256 (requires explicit consent)")
    ap.add_argument("--bw-mib", type=int, default=1024, help="MiB to read per BW sweep point")
    ap.add_argument("--lat-iters", type=int, default=1000, help="Iterations per QD1 latency point")
    args = ap.parse_args()
    if os.geteuid() != 0:
        raise SystemExit("run as root")
    if args.seed_mib > 256 and not args.allow_large_seed:
        raise SystemExit(f"STOP: --seed-mib={args.seed_mib} > 256 MiB requires --allow-large-seed (owner consent)")

    blk = find_nvme_block()
    b0_pa, b0_sz, _ = bar_info(FPGA_BDF, 0)
    b2_pa, b2_sz, _ = bar_info(FPGA_BDF, 2)
    b4_pa, b4_sz, _ = bar_info(FPGA_BDF, 4)
    log(f"FPGA {FPGA_BDF}: BAR0={b0_pa:#x} ({b0_sz//1024}K) BAR2={b2_pa:#x} ({b2_sz//1024}K) BAR4={b4_pa:#x} ({b4_sz//(1024*1024)}M)")
    if b4_sz < 64 * 1024 * 1024:
        raise SystemExit(f"STOP: BAR4 size {b4_sz:#x} too small (expected >= 64 MiB DDR4-BAR bitstream)")

    bar0 = Bar(FPGA_BDF, 0)
    h2c_fd = os.open("/dev/xdma0_h2c_0", os.O_RDWR)
    c2h_fd = os.open("/dev/xdma0_c2h_0", os.O_RDONLY)

    try:
        # Phase 0: Engine ID, MIG_STATUS, and CPU BAR4 <-> XDMA DDR4 sanity
        log("\n=== Phase 0: FWE1 ID, MIG_STATUS, and CPU BAR4 <-> XDMA DDR4 sanity ===")
        fwe_id = bar0.r32(FWE_ID)
        mig_st = bar0.r32(FWE_MIG_STATUS)
        log(f"FWE_ID={fwe_id:#010x} (want 0x46574531) MIG_STATUS={mig_st:#010x} (want 0x0000a501)")
        check(fwe_id == 0x46574531, f"bad FWE_ID {fwe_id:#x}")
        check(mig_st == 0x0000A501, f"MIG tap missing ({mig_st:#x}) — MIG patches did not reach synthesis!")

        bar4_cpu = Bar(FPGA_BDF, 4, map_len=2 * 1024 * 1024)
        try:
            pat0 = make_pattern_chunk(0x42, PAGE)
            bar4_cpu.mm[0:PAGE] = pat0
            rb0 = xdma_c2h(c2h_fd, 0, PAGE)
            check(rb0 == pat0, "Phase 0a FAIL: CPU BAR4 write != XDMA C2H readback")
            pat1 = make_pattern_chunk(0x99, PAGE)
            xdma_h2c(h2c_fd, PAGE, pat1)
            rb1 = bytes(bar4_cpu.mm[PAGE:2 * PAGE])
            check(rb1 == pat1, "Phase 0b FAIL: XDMA H2C write != CPU BAR4 readback")
            log("Phase 0 PASS: FWE1 + MIG_STATUS=0xa501 verified; 4 KiB BAR4<->DDR4<->XDMA bit-exact both ways")
        finally:
            bar4_cpu.close()

        if args.seed_mib > 0:
            log(f"\n=== Seeding {args.seed_mib} MiB deterministic pattern on /dev/{blk} ===")
            seed_drive(blk, args.seed_mib)

        pool = HugePool(5)
        nv = NvmeController(pool)
        try:
            nv.unbind()
            ident_ref = nv.start()
            nv.create_io_queues(qid=1)
            aer_check("start")

            # Phase 1: NVMe Identify Controller (4 KiB real non-zero) -> FPGA BAR4 (DDR4 0x0)
            log("\n=== Phase 1: NVMe Identify Controller (4 KiB) -> FPGA BAR4 (DDR4) ===")
            xdma_h2c(h2c_fd, 0, b"\xA5" * PAGE)
            nv.admin.submit_and_wait(0x06, nsid=0, prp1=b4_pa, cdw10=1)
            ident_fpga = xdma_c2h(c2h_fd, 0, PAGE)
            diff = sum(1 for a, b in zip(ident_ref, ident_fpga) if a != b)
            model_fpga = ident_fpga[24:64].decode("ascii", "replace").strip()
            log(f"Phase 1: diff={diff}/4096 bytes, model_in_DDR4='{model_fpga}'")
            check(diff == 0, f"Phase 1 FAIL: {diff} bytes differ")
            log("Phase 1 PASS: 4096/4096 bytes of Identify Controller match in FPGA DDR4!")

            # Phase 2: 64 MiB direct P2P READ (512 x 128 KiB IOs, host PRP lists -> BAR4 DDR4)
            if args.seed_mib > 0:
                log("\n=== Phase 2: 64 MiB NVMe -> FPGA DDR4 byte-exact verification (128 KiB IOs) ===")
                verify_mib = min(64, args.seed_mib)
                verify_bytes = verify_mib * 1024 * 1024
                xdma_h2c(h2c_fd, 0, b"\xA5" * (1024 * 1024))
                io_sz = 128 * 1024
                nlb = (io_sz // nv.lba_bytes) - 1
                for i in range(verify_bytes // io_sz):
                    ddr_off = i * io_sz
                    lba = ddr_off // nv.lba_bytes
                    p1, p2 = prep_prp_for_slot(nv.va0, nv.pa0, 0, b4_pa + ddr_off, io_sz)
                    nv.io.submit_and_wait(0x02, nsid=1, prp1=p1, prp2=p2, cdw10=lba & 0xFFFFFFFF, cdw11=lba >> 32, cdw12=nlb)
                mismatches = 0
                h_exp = hashlib.sha256()
                h_got = hashlib.sha256()
                for m in range(verify_mib):
                    exp = make_pattern_chunk(m, 1024 * 1024)
                    got = xdma_c2h(c2h_fd, m * 1024 * 1024, 1024 * 1024)
                    h_exp.update(exp)
                    h_got.update(got)
                    if exp != got:
                        mismatches += 1
                log(f"Phase 2: verified {verify_mib} MiB in DDR4: mismatches={mismatches}/{verify_mib} MiB "
                    f"sha256_exp={h_exp.hexdigest()[:16]} sha256_got={h_got.hexdigest()[:16]}")
                check(mismatches == 0, "Phase 2 FAIL: DDR4 data mismatch")
                log("Phase 2 PASS: 64 MiB NVMe->FPGA DDR4 transfer 100% bit-exact!")

            # Phase 3: IOCQ inside FPGA BAR4 (derived from b4_sz, bounded C2H readback)
            log("\n=== Phase 3: IOCQ inside FPGA BAR4 (DDR4) + data inside FPGA BAR4 (bounded C2H poll) ===")
            nv.delete_io_queues()
            cq_ddr_off = b4_sz - 0x100000  # top MiB of BAR4 window (dynamic per Mythos audit fix #1)
            xdma_h2c(h2c_fd, cq_ddr_off, b"\x00" * PAGE)
            try:
                nv.create_io_queues(qid=2, cq_pa=b4_pa + cq_ddr_off, cq_va=0)
                xdma_h2c(h2c_fd, 0, b"\x5A" * PAGE)
                cid = nv.io.enqueue(0x02, nsid=1, prp1=b4_pa, prp2=0, cdw10=0, cdw11=0, cdw12=(PAGE // nv.lba_bytes) - 1)
                nv.io.ring_sq()
                cqe_ok = False
                cqe_bytes = b""
                for _ in range(100):
                    time.sleep(0.002)
                    cqe_bytes = xdma_c2h(c2h_fd, cq_ddr_off, 16)
                    dw3 = struct.unpack_from("<I", cqe_bytes, 12)[0]
                    if ((dw3 >> 16) & 1) == 1:
                        st = (dw3 >> 17) & 0x7FFF
                        got_cid = dw3 & 0xFFFF
                        check(st == 0 and got_cid == cid, f"Phase 3 CQE error: st={st:#x} cid={got_cid} (want {cid})")
                        nv.bar.w32(nv.io.cq_db, 1)
                        cqe_ok = True
                        break
                check(cqe_ok, "Phase 3 FAIL: CQE did not arrive in FPGA DDR4 within 200 ms")
                if args.seed_mib > 0:
                    got_p3 = xdma_c2h(c2h_fd, 0, PAGE)
                    exp_p3 = make_pattern_chunk(0, PAGE)
                    check(got_p3 == exp_p3, "Phase 3 FAIL: data mismatch with IOCQ in FPGA DDR4")
                log(f"Phase 3 PASS: drive DMA-wrote BOTH 4 KiB data AND 16 B CQE ({cqe_bytes.hex()}) into BAR4+{cq_ddr_off:#x}!")
            finally:
                nv.delete_io_queues()
            nv.create_io_queues(qid=1)
            aer_check("after correctness phases")

            # Phase 4: QD1 latency sweep (labeled honestly: freshly seeded = likely SLC-cached)
            log(f"\n=== Phase 4: QD1 Latency Sweep ({args.lat_iters} iters/point; seeded region is freshly written / SLC-cached) ===")
            span_mib = args.seed_mib if args.seed_mib > 0 else 256
            seed_span_lbas = (span_mib * 1024 * 1024) // nv.lba_bytes
            dealloc_lba = (max(2048, span_mib * 2) * 1024 * 1024) // nv.lba_bytes
            host_buf_pa = pool.pages[1][2]
            cases = []
            if args.seed_mib > 0:
                cases.append(("seeded-SLC-rand", True, 0, seed_span_lbas))
                cases.append(("seeded-SLC-seq ", False, 0, 0))
            cases.append(("dealloc-zero-seq", False, dealloc_lba, 0))
            for label, is_rand, start_lba, span in cases:
                for io_sz in (4096, 16384, 65536, 131072):
                    if label.startswith("dealloc") and io_sz not in (4096, 131072):
                        continue
                    r_p2p = run_qd1_latency(nv, b4_pa, io_sz, start_lba, args.lat_iters, span if is_rand else 0)
                    r_hst = run_qd1_latency(nv, host_buf_pa, io_sz, start_lba, args.lat_iters, span if is_rand else 0)
                    log(f"  {label} {io_sz//1024:3d}K | P2P->DDR4: p50={r_p2p['p50']:6.1f}us p95={r_p2p['p95']:6.1f}us p99={r_p2p['p99']:6.1f}us ({r_p2p['mb_s']:6.1f} MB/s) "
                        f"| HostRAM: p50={r_hst['p50']:6.1f}us p95={r_hst['p95']:6.1f}us p99={r_hst['p99']:6.1f}us ({r_hst['mb_s']:6.1f} MB/s)")

            # Phase 5: Sequential Bandwidth Sweep (128 KiB IOs, QD 1..64)
            log(f"\n=== Phase 5: Sequential Bandwidth Sweep (128 KiB IOs, {args.bw_mib} MiB/point) ===")
            bw_bytes = args.bw_mib * 1024 * 1024
            span_bytes = span_mib * 1024 * 1024
            p2p_slots = [b4_pa + i * 131072 for i in range(64)]
            host_slots = [pool.pages[1 + (i // 16)][2] + (i % 16) * 131072 for i in range(64)]
            for qd in (1, 2, 4, 8, 16, 32, 64):
                gb_p2p, gib_p2p, dt_p2p = run_seq_bw(nv, p2p_slots, 131072, qd, bw_bytes, 0, span_bytes)
                gb_hst, gib_hst, dt_hst = run_seq_bw(nv, host_slots, 131072, qd, bw_bytes, 0, span_bytes)
                log(f"  QD={qd:2d} | P2P->DDR4: {gb_p2p:5.2f} GB/s ({gib_p2p:5.2f} GiB/s, {dt_p2p:.3f}s) "
                    f"| HostRAM: {gb_hst:5.2f} GB/s ({gib_hst:5.2f} GiB/s, {dt_hst:.3f}s) "
                    f"| ratio={gb_p2p/gb_hst*100:5.1f}%")

            for io_kb in (256, 512):
                io_b = io_kb * 1024
                slots_p2p = [b4_pa + i * io_b for i in range(32)]
                slots_hst = [pool.pages[1 + (i // (HUGE // io_b))][2] + (i % (HUGE // io_b)) * io_b for i in range(4 * (HUGE // io_b))]
                gb_p2p, gib_p2p, _ = run_seq_bw(nv, slots_p2p, io_b, 32, bw_bytes, 0, span_bytes)
                gb_hst, gib_hst, _ = run_seq_bw(nv, slots_hst, io_b, len(slots_hst), bw_bytes, 0, span_bytes)
                log(f"  QD=32 ({io_kb}K) | P2P->DDR4: {gb_p2p:5.2f} GB/s ({gib_p2p:5.2f} GiB/s) | HostRAM: {gb_hst:5.2f} GB/s ({gib_hst:5.2f} GiB/s)")

            # Phase 6: XDMA H2C standalone + Host-RAM Relay comparison
            log("\n=== Phase 6: XDMA H2C standalone & Host-RAM Relay comparison ===")
            for chunk_kb in (128, 2048):
                cb = chunk_kb * 1024
                n_it = (512 * 1024 * 1024) // cb
                mv = memoryview(pool.pages[1][0])[:cb]
                t0 = time.perf_counter()
                for i in range(n_it):
                    os.pwrite(h2c_fd, mv, (i * cb) % (64 * 1024 * 1024))
                dt = time.perf_counter() - t0
                log(f"  XDMA H2C standalone ({chunk_kb:4d}K): {512*1024*1024/dt/1e9:5.2f} GB/s ({512/1024/dt:5.2f} GiB/s)")

            for io_sz in (4096, 131072):
                nlb = (io_sz // nv.lba_bytes) - 1
                step_lbas = io_sz // nv.lba_bytes
                p1, p2 = prep_prp_for_slot(nv.va0, nv.pa0, 0, host_buf_pa, io_sz)
                mv = memoryview(pool.pages[1][0])[:io_sz]
                lat_ns = []
                n_blocks = seed_span_lbas // step_lbas
                x = 0x12345678
                for _ in range(args.lat_iters):
                    x = (1664525 * x + 1013904223) & 0xFFFFFFFF
                    lba = (x % n_blocks) * step_lbas if args.seed_mib > 0 else dealloc_lba
                    t0 = time.perf_counter_ns()
                    nv.io.submit_and_wait(0x02, nsid=1, prp1=p1, prp2=p2, cdw10=lba & 0xFFFFFFFF, cdw11=lba >> 32, cdw12=nlb)
                    os.pwrite(h2c_fd, mv, 0)
                    lat_ns.append(time.perf_counter_ns() - t0)
                lat_us = sorted(v / 1e3 for v in lat_ns)
                n = len(lat_us)
                log(f"  Relay QD1 {io_sz//1024:3d}K: p50={lat_us[n//2]:6.1f}us p95={lat_us[int(n*0.95)]:6.1f}us p99={lat_us[int(n*0.99)]:6.1f}us")

            chunk2m = 2 * 1024 * 1024
            n_2m = 256  # 512 MiB
            mv_a = memoryview(pool.pages[1][0])
            mv_b = memoryview(pool.pages[2][0])
            slots_a = [pool.pages[1][2] + i * 131072 for i in range(16)]
            slots_b = [pool.pages[2][2] + i * 131072 for i in range(16)]
            prps_a = [prep_prp_for_slot(nv.va0, nv.pa0, i, slots_a[i], 131072) for i in range(16)]
            prps_b = [prep_prp_for_slot(nv.va0, nv.pa0, 16 + i, slots_b[i], 131072) for i in range(16)]
            nlb128 = (131072 // nv.lba_bytes) - 1
            step128 = 131072 // nv.lba_bytes
            span_lbas = max(step128, span_bytes // nv.lba_bytes)
            q = nv.io

            def launch_2m(prps, base_idx):
                for i in range(16):
                    lba = ((base_idx * 16 + i) * step128) % span_lbas
                    p1, p2 = prps[i]
                    q.enqueue(0x02, nsid=1, prp1=p1, prp2=p2, cdw10=lba & 0xFFFFFFFF, cdw11=lba >> 32, cdw12=nlb128)
                q.ring_sq()

            t0 = time.perf_counter()
            launch_2m(prps_a, 0)
            for idx in range(n_2m):
                for _ in range(16):
                    st, _ = q.poll_one()
                    check(st == 0, "relay nvme err")
                cur_mv = mv_a if (idx % 2 == 0) else mv_b
                if idx + 1 < n_2m:
                    launch_2m(prps_b if (idx % 2 == 0) else prps_a, idx + 1)
                os.pwrite(h2c_fd, cur_mv, (idx * chunk2m) % (64 * 1024 * 1024))
            dt = time.perf_counter() - t0
            log(f"  Host-RAM Relay sustained (2M double-buf, NVMe QD16 + XDMA H2C): {n_2m*chunk2m/dt/1e9:5.2f} GB/s ({n_2m*chunk2m/dt/(1024**3):5.2f} GiB/s, {dt:.3f}s)")

            # Phase 7: Fill-while-engine-streams DDR4 contention measurement (Mythos audit fix #4)
            log("\n=== Phase 7: 32-bit Strict DDR4 contention (fwe_0 stream alone vs concurrent NVMe->BAR4 fill) ===")
            eng_bytes = prep_fwe_engine_batch(bar0, h2c_fd, n_jobs=16)  # ~2.85 GB (~290 ms alone)

            # 7a. Engine stream ALONE
            bar0.w32(FWE_Q_CTRL, 1)
            t_e0 = time.monotonic()
            while (bar0.r32(FWE_Q_STATUS) & 0x3) != 0x2:
                if time.monotonic() - t_e0 > 5.0:
                    raise RuntimeError(f"Phase 7a engine timeout: Q_STATUS={bar0.r32(FWE_Q_STATUS):#x}")
                time.sleep(0.001)
            s_alone = read_fwe_engine_stats(bar0)
            check((s_alone["q_status"] & 0xC) == 0, f"Phase 7a engine err: q_status={s_alone['q_status']:#x} q_errs={s_alone['q_errs']:#x}")
            log(f"  7a. Engine stream ALONE ({eng_bytes/1e9:.2f} GB): {s_alone['gb_s']:5.2f} GB/s "
                f"(w_ms={s_alone['w_ms']:.1f}ms, stall_ddr={s_alone['c_stall_ddr']}, rdy_low={s_alone['rdy_low']}, "
                f"hol_stall={s_alone['hol_stall']}, outst_max={s_alone['outst_max']})")

            # 7b. Concurrent: start 32-job engine stream (~5.7 GB, ~1.0s under contention) AND stream
            #     1 GiB of NVMe QD=32 128 KiB reads into BAR4 (0..8 MiB), measuring NVMe rate WHILE engine is BUSY.
            prep_fwe_engine_batch(bar0, h2c_fd, n_jobs=32)
            bar0.w32(FWE_Q_CTRL, 1)
            # Confirm engine is busy before starting NVMe fill
            check((bar0.r32(FWE_Q_STATUS) & 0x1) == 1, "Phase 7b: engine did not enter BUSY")
            gb_fill_conc, gib_fill_conc, dt_fill = run_seq_bw(nv, p2p_slots, 131072, 32, 1024 * 1024 * 1024, 0, span_bytes)
            still_busy = bool(bar0.r32(FWE_Q_STATUS) & 0x1)
            t_e1 = time.monotonic()
            while (bar0.r32(FWE_Q_STATUS) & 0x3) != 0x2:
                if time.monotonic() - t_e1 > 10.0:
                    raise RuntimeError(f"Phase 7b engine timeout: Q_STATUS={bar0.r32(FWE_Q_STATUS):#x}")
                time.sleep(0.001)
            s_conc = read_fwe_engine_stats(bar0)
            check((s_conc["q_status"] & 0xC) == 0, f"Phase 7b engine err: q_status={s_conc['q_status']:#x} q_errs={s_conc['q_errs']:#x}")
            log(f"  7b. CONCURRENT (engine_still_busy_at_fill_end={still_busy}):")
            log(f"      NVMe->BAR4 fill under stream: {gb_fill_conc:5.2f} GB/s ({gib_fill_conc:5.2f} GiB/s, {dt_fill:.3f}s)")
            log(f"      Engine DDR4 read under fill : {s_conc['gb_s']:5.2f} GB/s "
                f"(w_ms={s_conc['w_ms']:.1f}ms, stall_ddr={s_conc['c_stall_ddr']}, rdy_low={s_conc['rdy_low']}, "
                f"hol_stall={s_conc['hol_stall']}, outst_max={s_conc['outst_max']})")

            aer_check("end")
        finally:
            nv.stop()
            nv.rebind()
            pool.close()
    finally:
        os.close(c2h_fd)
        os.close(h2c_fd)
        bar0.close()


if __name__ == "__main__":
    main()
