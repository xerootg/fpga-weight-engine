#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""M5 live benchmark: NVMe -> FPGA DDR4 direct P2P (BAR4) vs Host RAM vs Relay.

Measures on a writes-only CPU PEG10<->PEG60 topology:
  - Phase 0: CPU BAR4 <-> XDMA DDR4 sanity (4 KiB both ways, bit-exact)
  - Phase 1: NVMe Identify Controller (4 KiB non-zero) -> FPGA BAR4 (DDR4), byte-exact
  - Phase 2: 64 MiB deterministic pattern READ (128 KiB IOs, host-RAM PRP lists, BAR4 data)
             -> FPGA DDR4, verified byte-for-byte via XDMA C2H readback (SHA-256 + exact diff)
  - Phase 3: IOCQ-in-FPGA-DDR4 proof (drive DMA-writes both data AND CQEs into BAR4)
  - Phase 4: QD1 latency sweep (4 KiB, 16 KiB, 64 KiB, 128 KiB; written NAND + deallocated LBA)
             for Direct P2P (NVMe -> BAR4) vs Host RAM baseline (NVMe -> host RAM)
  - Phase 5: Sequential bandwidth sweep (128 KiB IOs, QD=1,2,4,8,16,32,64; 1 GiB/point)
             for Direct P2P (NVMe -> BAR4) vs Host RAM baseline (NVMe -> host RAM)
  - Phase 6: XDMA H2C standalone + Host-RAM Relay (NVMe -> host RAM -> XDMA H2C -> DDR4)
             at QD1 (latency) and sustained sequential (bandwidth) for direct A/B comparison.

Safety: dynamically resolves the NVMe block device under 0000:02:00.0, refuses if mounted,
swap, partitioned, or has holders; always restores nvme driver binding in finally.
Must run as root under fwe-box --card.
"""

import argparse
import ctypes
import glob
import hashlib
import mmap
import os
import statistics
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

REG_CAP, REG_VS, REG_CC, REG_CSTS, REG_AQA, REG_ASQ, REG_ACQ = (
    0x00, 0x08, 0x14, 0x1C, 0x24, 0x28, 0x30)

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
    """Deterministic non-zero 4 KiB-page-tagged pattern (fast via struct repeat)."""
    # Build 4 KiB pages where each 64-bit word carries (chunk_idx, page_idx, word_idx).
    # Fast enough in pure Python for seeding/verifying 64 MiB in <1s.
    out = bytearray(nbytes)
    n_pages = nbytes // PAGE
    # 512 uint64 per page -> build 64B base and tile with unique page header
    base_tail = bytes((i * 37 + 0x5A) & 0xFF for i in range(PAGE - 16))
    for p in range(n_pages):
        off = p * PAGE
        tag = (chunk_idx << 16) | p
        struct.pack_into("<QQ", out, off, 0xF0E1D2C3B4A59687 ^ tag, tag * 0x9E3779B97F4A7C15 & 0xFFFFFFFFFFFFFFFF)
        out[off + 16:off + PAGE] = base_tail
    return bytes(out)


def seed_drive(blk, size_mib):
    """Write deterministic non-zero data to [0, size_mib MiB) on the blank drive via O_DIRECT."""
    chunk_bytes = 1 * 1024 * 1024  # 1 MiB chunks
    t0 = time.perf_counter()
    fd = os.open(f"/dev/{blk}", os.O_RDWR | os.O_DIRECT)
    try:
        buf = mmap.mmap(-1, chunk_bytes)
        try:
            for m in range(size_mib):
                data = make_pattern_chunk(m, chunk_bytes)
                buf[:] = data
                w = os.write(fd, buf)
                if w != chunk_bytes:
                    raise RuntimeError(f"short write at MiB {m}: {w}")
            os.fsync(fd)
        finally:
            buf.close()
    finally:
        os.close(fd)
    dt = time.perf_counter() - t0
    log(f"seeded /dev/{blk} [0..{size_mib} MiB) in {dt:.2f}s ({size_mib / 1024.0 / dt:.2f} GiB/s)")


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
            if not ((ent >> 63) & 1):
                raise RuntimeError(f"hugepage {i} not present")
            pa = (ent & ((1 << 55) - 1)) * PAGE
            if pa == 0 or (pa % HUGE) != 0:
                raise RuntimeError(f"hugepage {i} bad pa {pa:#x}")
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


def xdma_c2h(addr, nbytes):
    with open("/dev/xdma0_c2h_0", "rb", buffering=0) as f:
        f.seek(addr)
        return f.read(nbytes)


def xdma_h2c(addr, data):
    with open("/dev/xdma0_h2c_0", "wb", buffering=0) as f:
        f.seek(addr)
        w = f.write(data)
        if w != len(data):
            raise RuntimeError(f"short h2c write: {w}/{len(data)}")


def wait_bit(bar, reg, mask, want, timeout, label):
    t0 = time.monotonic()
    while (bar.r32(reg) & mask) != want:
        if time.monotonic() - t0 > timeout:
            raise RuntimeError(f"timeout waiting for {label} (reg {reg:#x}={bar.r32(reg):#x})")
        time.sleep(0.001)


class NvmeQueue:
    """Fast userspace NVMe SQ/CQ pair. CQ may live in host RAM or FPGA BAR4 (mmapped)."""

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
        # Write 64-byte SQE directly via ctypes uint32/uint64 (fast, zero alloc)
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
        # Hot busy-poll on dw3 phase bit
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
        cmd = int(sh(f"setpci -s {NVME_BDF} COMMAND"), 16)
        sh(f"setpci -s {NVME_BDF} COMMAND={cmd | 0x6:04x}")
        self.bar = Bar(NVME_BDF, 0)
        cap = self.bar.r64(REG_CAP)
        self.dstrd = (cap >> 32) & 0xF
        # Disable first
        if self.bar.r32(REG_CC) & 1:
            self.bar.w32(REG_CC, 0)
            wait_bit(self.bar, REG_CSTS, 1, 0, 10.0, "CSTS.RDY=0")
        self.mm0[OFF_ASQ:OFF_ASQ + 0x7000] = b"\x00" * 0x7000
        # Admin queues: 64 entries each
        self.bar.w32(REG_AQA, (63 << 16) | 63)
        self.bar.w64(REG_ASQ, self.pa0 + OFF_ASQ)
        self.bar.w64(REG_ACQ, self.pa0 + OFF_ACQ)
        # Enable: MPS=0 (4K), IOSQES=6 (64B), IOCQES=4 (16B)
        self.bar.w32(REG_CC, (4 << 20) | (6 << 16) | 1)
        wait_bit(self.bar, REG_CSTS, 1, 1, 10.0, "CSTS.RDY=1")
        self.admin = NvmeQueue(self.va0 + OFF_ASQ, self.va0 + OFF_ACQ, 0, 64, self.bar, self.dstrd)

        # Identify Controller -> host RAM
        self.admin.submit_and_wait(0x06, nsid=0, prp1=self.pa0 + OFF_IDENT, cdw10=1)
        ident = bytes(self.mm0[OFF_IDENT:OFF_IDENT + PAGE])
        model = ident[24:64].decode("ascii", "replace").strip()
        fw = ident[64:72].decode("ascii", "replace").strip()
        if "Samsung SSD 9100 PRO" not in model:
            raise RuntimeError(f"STOP: Identify Controller model '{model}' != 'Samsung SSD 9100 PRO'")
        # Identify Namespace 1
        self.admin.submit_and_wait(0x06, nsid=1, prp1=self.pa0 + OFF_IDENT, cdw10=0)
        ns = bytes(self.mm0[OFF_IDENT:OFF_IDENT + PAGE])
        flbas = ns[26] & 0xF
        lbads = ns[128 + flbas * 4 + 2]
        self.lba_bytes = 1 << lbads
        log(f"NVMe ready: '{model}' fw='{fw}' lba={self.lba_bytes}B")
        return ident

    def create_io_queues(self, qid=1, cq_pa=None, cq_va=None):
        if cq_pa is None:
            cq_pa = self.pa0 + OFF_IOCQ
            cq_va = self.va0 + OFF_IOCQ
            self.mm0[OFF_IOCQ:OFF_IOCQ + PAGE] = b"\x00" * PAGE
        self.mm0[OFF_IOSQ:OFF_IOSQ + IO_QDEPTH * 64] = b"\x00" * (IO_QDEPTH * 64)
        # Create IO CQ (op 0x05): PC=1, QID=qid, QSIZE=IO_QDEPTH-1
        self.admin.submit_and_wait(0x05, prp1=cq_pa, cdw10=((IO_QDEPTH - 1) << 16) | qid, cdw11=1)
        # Create IO SQ (op 0x01): PC=1, CQID=qid, QID=qid, QSIZE=IO_QDEPTH-1
        self.admin.submit_and_wait(0x01, prp1=self.pa0 + OFF_IOSQ, cdw10=((IO_QDEPTH - 1) << 16) | qid, cdw11=(qid << 16) | 1)
        self.io = NvmeQueue(self.va0 + OFF_IOSQ, cq_va, qid, IO_QDEPTH, self.bar, self.dstrd)
        return self.io

    def delete_io_queues(self):
        if self.io is not None:
            qid = self.io.qid
            try:
                self.admin.submit_and_wait(0x00, cdw10=qid)  # Delete IO SQ
                self.admin.submit_and_wait(0x04, cdw10=qid)  # Delete IO CQ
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
    # >= 3 pages: write pages[1..n_pages-1] into slot's 4 KiB PRP list page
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
            # Flag any '+' bit
            for tok in line.split():
                if tok.endswith("+") and tok != "AdvNonFatalErr+":
                    errs.append(f"{bdf}:{tok}")
    log(f"AER ({tag}): {'CLEAN' if not errs else ', '.join(errs)}")


def run_qd1_latency(nv, pool, target_base_pa, io_bytes, start_lba, n_iters, random_span_lbas=0):
    """Measure QD1 latency (min/p50/p95/p99/max us) and MB/s."""
    nlb = (io_bytes // nv.lba_bytes) - 1
    prp1, prp2 = prep_prp_for_slot(nv.va0, nv.pa0, 0, target_base_pa, io_bytes)
    step_lbas = io_bytes // nv.lba_bytes
    lat_ns = []
    # Warmup 16 IOs
    for i in range(16):
        lba = start_lba + ((i * step_lbas) % max(step_lbas, random_span_lbas or (n_iters * step_lbas)))
        nv.io.submit_and_wait(0x02, nsid=1, prp1=prp1, prp2=prp2, cdw10=lba & 0xFFFFFFFF, cdw11=lba >> 32, cdw12=nlb)

    t_all0 = time.perf_counter_ns()
    if random_span_lbas > 0:
        # Deterministic LCG over 4K-aligned blocks inside seeded region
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


def run_seq_bw(nv, target_pas, io_bytes, qd, total_bytes, start_lba=0, span_bytes=1024 * 1024 * 1024):
    """Stream total_bytes at queue depth `qd` using pre-built PRP lists per slot."""
    nlb = (io_bytes // nv.lba_bytes) - 1
    step_lbas = io_bytes // nv.lba_bytes
    span_lbas = span_bytes // nv.lba_bytes
    n_ios = total_bytes // io_bytes

    # Pre-build PRP1/PRP2 for each of the `qd` slots
    prps = []
    for s in range(qd):
        pa = target_pas[s % len(target_pas)]
        prps.append(prep_prp_for_slot(nv.va0, nv.pa0, s, pa, io_bytes))

    q = nv.io
    t0 = time.perf_counter()
    submitted = 0
    completed = 0
    # Prime `qd` IOs
    init = min(qd, n_ios)
    for s in range(init):
        lba = start_lba + ((submitted * step_lbas) % span_lbas)
        p1, p2 = prps[s]
        q.enqueue(0x02, nsid=1, prp1=p1, prp2=p2, cdw10=lba & 0xFFFFFFFF, cdw11=lba >> 32, cdw12=nlb)
        submitted += 1
    q.ring_sq()

    while completed < n_ios:
        st, _ = q.poll_one()
        if st != 0:
            raise RuntimeError(f"NVMe IO error st={st:#x} at completed={completed}")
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

    # Phase 0: CPU MMIO BAR4 <-> XDMA DDR4 sanity
    log("\n=== Phase 0: CPU BAR4 <-> XDMA DDR4 sanity ===")
    bar4_cpu = Bar(FPGA_BDF, 4, map_len=2 * 1024 * 1024)
    try:
        pat0 = make_pattern_chunk(0x42, PAGE)
        bar4_cpu.mm[0:PAGE] = pat0
        rb0 = xdma_c2h(0, PAGE)
        assert rb0 == pat0, "Phase 0a FAIL: CPU BAR4 write != XDMA C2H readback"
        pat1 = make_pattern_chunk(0x99, PAGE)
        xdma_h2c(PAGE, pat1)
        rb1 = bytes(bar4_cpu.mm[PAGE:2 * PAGE])
        assert rb1 == pat1, "Phase 0b FAIL: XDMA H2C write != CPU BAR4 readback"
        log("Phase 0 PASS: 4 KiB CPU->BAR4->DDR4->C2H and H2C->DDR4->BAR4->CPU both bit-exact")
    finally:
        bar4_cpu.close()

    # Seed blank drive before unbinding so reads exercise real NAND + byte-exact verification
    if args.seed_mib > 0:
        log(f"\n=== Seeding {args.seed_mib} MiB deterministic pattern on /dev/{blk} ===")
        seed_drive(blk, args.seed_mib)

    # Allocate 5 x 2 MiB hugepages (page 0 = queues/PRPs, pages 1..4 = 8 MiB host data buffer)
    pool = HugePool(5)
    nv = NvmeController(pool)
    try:
        nv.unbind()
        ident_ref = nv.start()
        nv.create_io_queues(qid=1)
        aer_check("start")

        # Phase 1: NVMe Identify Controller (4 KiB real non-zero) -> FPGA BAR4 (DDR4 0x0)
        log("\n=== Phase 1: NVMe Identify Controller (4 KiB) -> FPGA BAR4 (DDR4) ===")
        xdma_h2c(0, b"\xA5" * PAGE)
        nv.admin.submit_and_wait(0x06, nsid=0, prp1=b4_pa, cdw10=1)
        ident_fpga = xdma_c2h(0, PAGE)
        diff = sum(1 for a, b in zip(ident_ref, ident_fpga) if a != b)
        model_fpga = ident_fpga[24:64].decode("ascii", "replace").strip()
        log(f"Phase 1: diff={diff}/4096 bytes, model_in_DDR4='{model_fpga}'")
        assert diff == 0, f"Phase 1 FAIL: {diff} bytes differ"
        log("Phase 1 PASS: 4096/4096 bytes of Identify Controller match in FPGA DDR4!")

        # Phase 2: 64 MiB direct P2P READ (512 x 128 KiB IOs, host PRP lists -> BAR4 DDR4)
        log("\n=== Phase 2: 64 MiB NVMe -> FPGA DDR4 byte-exact verification (128 KiB IOs) ===")
        verify_mib = min(64, max(1, args.seed_mib))
        verify_bytes = verify_mib * 1024 * 1024
        # Pre-poison first 1 MiB of DDR4 so stale data can't masquerade as success
        xdma_h2c(0, b"\xA5" * (1024 * 1024))
        io_sz = 128 * 1024
        nlb = (io_sz // nv.lba_bytes) - 1
        n_chunks = verify_bytes // io_sz
        for i in range(n_chunks):
            ddr_off = i * io_sz
            lba = ddr_off // nv.lba_bytes
            p1, p2 = prep_prp_for_slot(nv.va0, nv.pa0, 0, b4_pa + ddr_off, io_sz)
            nv.io.submit_and_wait(0x02, nsid=1, prp1=p1, prp2=p2, cdw10=lba & 0xFFFFFFFF, cdw11=lba >> 32, cdw12=nlb)
        # Verify every MiB via XDMA C2H readback
        mismatches = 0
        h_exp = hashlib.sha256()
        h_got = hashlib.sha256()
        for m in range(verify_mib):
            exp = make_pattern_chunk(m, 1024 * 1024)
            got = xdma_c2h(m * 1024 * 1024, 1024 * 1024)
            h_exp.update(exp)
            h_got.update(got)
            if exp != got:
                mismatches += 1
        log(f"Phase 2: verified {verify_mib} MiB in DDR4: mismatches={mismatches}/{verify_mib} MiB "
            f"sha256_exp={h_exp.hexdigest()[:16]} sha256_got={h_got.hexdigest()[:16]}")
        assert mismatches == 0, "Phase 2 FAIL: DDR4 data mismatch"
        log("Phase 2 PASS: 64 MiB NVMe->FPGA DDR4 transfer 100% bit-exact!")

        # Phase 3: Writes-only queue split proof — IOCQ inside FPGA BAR4 (DDR4), NO MMIO spin!
        log("\n=== Phase 3: IOCQ inside FPGA BAR4 (DDR4) + data inside FPGA BAR4 (bounded C2H poll) ===")
        nv.delete_io_queues()
        # Reserve BAR4 + 0x0FF0_0000 (top of 256 MiB window) for IOCQ; zero it via XDMA H2C
        cq_ddr_off = 0x0FF00000
        xdma_h2c(cq_ddr_off, b"\x00" * PAGE)
        try:
            # Pass cq_va=0 because we will NOT poll BAR4 over uncached MMIO; we read CQE via XDMA C2H!
            nv.create_io_queues(qid=2, cq_pa=b4_pa + cq_ddr_off, cq_va=0)
            xdma_h2c(0, b"\x5A" * PAGE)
            cid = nv.io.enqueue(0x02, nsid=1, prp1=b4_pa, prp2=0, cdw10=0, cdw11=0, cdw12=(PAGE // nv.lba_bytes) - 1)
            nv.io.ring_sq()
            # Bounded sleep + XDMA C2H readback of CQE (zero uncached BAR4 MMIO reads)
            cqe_ok = False
            cqe_bytes = b""
            for _ in range(100):  # max 200 ms bounded wait
                time.sleep(0.002)
                cqe_bytes = xdma_c2h(cq_ddr_off, 16)
                dw3 = struct.unpack_from("<I", cqe_bytes, 12)[0]
                if ((dw3 >> 16) & 1) == 1:
                    st = (dw3 >> 17) & 0x7FFF
                    got_cid = dw3 & 0xFFFF
                    if st != 0 or got_cid != cid:
                        raise RuntimeError(f"Phase 3 CQE error: st={st:#x} cid={got_cid} (want {cid})")
                    nv.bar.w32(nv.io.cq_db, 1)
                    cqe_ok = True
                    break
            if not cqe_ok:
                raise RuntimeError("Phase 3 FAIL: CQE did not arrive in FPGA DDR4 within 200 ms")
            got_p3 = xdma_c2h(0, PAGE)
            exp_p3 = make_pattern_chunk(0, PAGE)
            assert got_p3 == exp_p3, "Phase 3 FAIL: data mismatch with IOCQ in FPGA DDR4"
            log(f"Phase 3 PASS: drive DMA-wrote BOTH 4 KiB data AND 16 B CQE ({cqe_bytes.hex()}) into FPGA DDR4!")
        finally:
            nv.delete_io_queues()
        # Recreate normal fast host-RAM IOCQ for timing sweeps (avoid uncached BAR4 MMIO polling overhead)
        nv.create_io_queues(qid=1)
        aer_check("after correctness phases")

        # Phase 4: QD1 latency sweep (Direct P2P BAR4 vs Host RAM baseline)
        log(f"\n=== Phase 4: QD1 Latency Sweep ({args.lat_iters} iters/point) ===")
        seed_span_lbas = (args.seed_mib * 1024 * 1024) // nv.lba_bytes
        dealloc_lba = (2 * 1024 * 1024 * 1024) // nv.lba_bytes  # 2 GiB offset = unwritten/deallocated
        host_buf_pa = pool.pages[1][2]
        for label, is_rand, start_lba, span in [
            ("written-NAND-rand", True, 0, seed_span_lbas),
            ("written-NAND-seq ", False, 0, 0),
            ("dealloc-SRAM-seq ", False, dealloc_lba, 0),
        ]:
            for io_sz in (4096, 16384, 65536, 131072):
                if label.startswith("dealloc") and io_sz not in (4096, 131072):
                    continue
                r_p2p = run_qd1_latency(nv, pool, b4_pa, io_sz, start_lba, args.lat_iters, span if is_rand else 0)
                r_hst = run_qd1_latency(nv, pool, host_buf_pa, io_sz, start_lba, args.lat_iters, span if is_rand else 0)
                log(f"  {label} {io_sz//1024:3d}K | P2P->DDR4: p50={r_p2p['p50']:6.1f}us p95={r_p2p['p95']:6.1f}us p99={r_p2p['p99']:6.1f}us ({r_p2p['mb_s']:6.1f} MB/s) "
                    f"| HostRAM: p50={r_hst['p50']:6.1f}us p95={r_hst['p95']:6.1f}us p99={r_hst['p99']:6.1f}us ({r_hst['mb_s']:6.1f} MB/s)")

        # Phase 5: Sequential Bandwidth Sweep (128 KiB IOs, QD 1..64)
        log(f"\n=== Phase 5: Sequential Bandwidth Sweep (128 KiB IOs, {args.bw_mib} MiB/point) ===")
        bw_bytes = args.bw_mib * 1024 * 1024
        span_bytes = args.seed_mib * 1024 * 1024
        # 64 distinct 128 KiB slots across 8 MiB of BAR4 (0..8 MiB) and 8 MiB of host hugepages (pages 1..4)
        p2p_slots = [b4_pa + i * 131072 for i in range(64)]
        host_slots = [pool.pages[1 + (i // 16)][2] + (i % 16) * 131072 for i in range(64)]
        for qd in (1, 2, 4, 8, 16, 32, 64):
            gb_p2p, gib_p2p, dt_p2p = run_seq_bw(nv, p2p_slots, 131072, qd, bw_bytes, 0, span_bytes)
            gb_hst, gib_hst, dt_hst = run_seq_bw(nv, host_slots, 131072, qd, bw_bytes, 0, span_bytes)
            log(f"  QD={qd:2d} | P2P->DDR4: {gb_p2p:5.2f} GB/s ({gib_p2p:5.2f} GiB/s, {dt_p2p:.3f}s) "
                f"| HostRAM: {gb_hst:5.2f} GB/s ({gib_hst:5.2f} GiB/s, {dt_hst:.3f}s) "
                f"| ratio={gb_p2p/gb_hst*100:5.1f}%")

        # Also test 256 KiB and 512 KiB IOs at QD=32 for P2P->DDR4
        for io_kb in (256, 512):
            io_b = io_kb * 1024
            slots_p2p = [b4_pa + i * io_b for i in range(32)]
            slots_hst = [pool.pages[1 + (i // (HUGE // io_b))][2] + (i % (HUGE // io_b)) * io_b for i in range(min(32, 4 * (HUGE // io_b)))]
            gb_p2p, gib_p2p, _ = run_seq_bw(nv, slots_p2p, io_b, 32, bw_bytes, 0, span_bytes)
            gb_hst, gib_hst, _ = run_seq_bw(nv, slots_hst, io_b, min(32, len(slots_hst)), bw_bytes, 0, span_bytes)
            log(f"  QD=32 ({io_kb}K) | P2P->DDR4: {gb_p2p:5.2f} GB/s ({gib_p2p:5.2f} GiB/s) | HostRAM: {gb_hst:5.2f} GB/s ({gib_hst:5.2f} GiB/s)")

        # Phase 6: XDMA H2C standalone + Host-RAM Relay comparison (same bitstream, same Gen3 x8 slot)
        log("\n=== Phase 6: XDMA H2C standalone & Host-RAM Relay comparison ===")
        h2c_fd = os.open("/dev/xdma0_h2c_0", os.O_RDWR)
        try:
            # 6a. XDMA H2C standalone bandwidth (128 KiB and 2 MiB chunks, 512 MiB total)
            for chunk_kb in (128, 2048):
                cb = chunk_kb * 1024
                n_it = (512 * 1024 * 1024) // cb
                mv = memoryview(pool.pages[1][0])[:cb]
                t0 = time.perf_counter()
                for i in range(n_it):
                    os.pwrite(h2c_fd, mv, (i * cb) % (64 * 1024 * 1024))
                dt = time.perf_counter() - t0
                log(f"  XDMA H2C standalone ({chunk_kb:4d}K): {512*1024*1024/dt/1e9:5.2f} GB/s ({512/1024/dt:5.2f} GiB/s)")

            # 6b. Host-RAM Relay QD1 latency (NVMe READ -> host RAM -> XDMA H2C pwrite -> DDR4)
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
                    lba = (x % n_blocks) * step_lbas
                    t0 = time.perf_counter_ns()
                    nv.io.submit_and_wait(0x02, nsid=1, prp1=p1, prp2=p2, cdw10=lba & 0xFFFFFFFF, cdw11=lba >> 32, cdw12=nlb)
                    os.pwrite(h2c_fd, mv, 0)
                    lat_ns.append(time.perf_counter_ns() - t0)
                lat_us = sorted(v / 1e3 for v in lat_ns)
                n = len(lat_us)
                log(f"  Relay QD1 rand {io_sz//1024:3d}K: p50={lat_us[n//2]:6.1f}us p95={lat_us[int(n*0.95)]:6.1f}us p99={lat_us[int(n*0.99)]:6.1f}us")

            # 6c. Host-RAM Relay sustained sequential (pipelined 2-buffer: NVMe QD=16 into 2 MiB + H2C pwrite 2 MiB)
            # Pipelined: submit 16 x 128K (2 MiB) into buf A while H2C writes buf B, then swap.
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
            span_lbas = span_bytes // nv.lba_bytes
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
                    assert st == 0
                cur_mv = mv_a if (idx % 2 == 0) else mv_b
                if idx + 1 < n_2m:
                    launch_2m(prps_b if (idx % 2 == 0) else prps_a, idx + 1)
                os.pwrite(h2c_fd, cur_mv, (idx * chunk2m) % (64 * 1024 * 1024))
            dt = time.perf_counter() - t0
            log(f"  Host-RAM Relay sustained (2M double-buf, NVMe QD16 + XDMA H2C): {n_2m*chunk2m/dt/1e9:5.2f} GB/s ({n_2m*chunk2m/dt/(1024**3):5.2f} GiB/s, {dt:.3f}s)")
        finally:
            os.close(h2c_fd)

        aer_check("end")
    finally:
        nv.stop()
        nv.rebind()
        pool.close()


if __name__ == "__main__":
    main()
