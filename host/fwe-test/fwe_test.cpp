// SPDX-License-Identifier: GPL-3.0-only
//
// fwe-test: hardware tests for the IQ4_XS x Q8_K engine behind the XDMA + DDR4 shell
// (docs/m1-hw-integration.md section 8). Every result row is compared bit for bit with ggml's dispatched
// (x86 AVX2) ggml_vec_dot_iq4_xs_q8_K on the same bytes.
//
// Device access through the XDMA driver's character devices:
//   <dev>_user     BAR0 (AXI-Lite), mmap; the engine's registers are at 0x6000
//   <dev>_h2c_0    host to card DMA, file offset = DDR4 address
//   <dev>_c2h_0    card to host DMA, file offset = DDR4 address
//
// Modes:
//   probe  [iters]          P0: per-call costs on any shell (H2C, C2H, AXI-Lite). Writes only the DDR4 scratch
//                           area and GPIO 0 (all inputs, at BAR0 + 0x2000); never BAR0 + 0x4000 (DDR4 reset).
//   id                      H0: ID, PARAMS, SCRATCH.
//   refgen [seed]           H1: the simulation job set, with and without LOAD_ACT.
//   stress [jobs] [seed]    H2: random jobs (NB 1..128, shapes, bases, act half, LOAD_ACT on/off).
//   bw     [MiB] [calls]    H4: one large job for bandwidth, then repeated FFN slice shapes for per-call cost.
//   queue  [batches] [seed] [reps]
//                           H5: descriptor queue (docs/m3-pipelined-engine.md). Random batches of expert-sized
//                           jobs (shared or own activations, mixed NB and K, refused descriptors mid-queue),
//                           then queued against one-at-a-time timings for expert-shaped batches.
// Options before the mode: -d <device prefix> (default /dev/xdma0).

#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <cinttypes>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

#include "refgen_core.h"

using refgen::Job;

namespace {

constexpr uint32_t ENG = 0x6000;  // engine segment in BAR0
constexpr uint32_t GPIO0 = 0x2000;

enum Reg : uint32_t {
    ID = 0x000, PARAMS = 0x004, CTRL = 0x008, STATUS = 0x00C, W_BASE = 0x010, W_LEN = 0x014, NB = 0x018,
    GROUPS = 0x01C, ACT_SEL = 0x020, ACT_BASE = 0x024, ACT_NB = 0x028, RES_BASE = 0x02C, JOB_SEQ = 0x030,
    SCRATCH = 0x034, K_REG = 0x038, PARAMS2 = 0x03C,
    CYC_TOTAL = 0x040, CYC_ACT = 0x044, CYC_W = 0x048, BEATS_W = 0x04C, STALL_DDR = 0x050,
    STALL_OUT = 0x054, RD_LAT_FIRST = 0x058, OUTST_MAX = 0x05C, ROWS_WR = 0x060, CYC_DRAIN = 0x064,
    FREE_LO = 0x070, FREE_HI = 0x074,
    // descriptor queue (docs/m3-pipelined-engine.md)
    Q_BASE = 0x080, Q_COUNT = 0x084, Q_CTRL = 0x088, Q_STATUS = 0x08C, Q_PARAMS = 0x090, Q_ERRS = 0x094,
    // M4 DDR4/MIG diagnostic counters (docs/m4-mig-efficiency.md)
    OUTST_SUM_LO = 0x0A0, OUTST_SUM_HI = 0x0A4, AR_STALL = 0x0A8, CREDIT_STALL = 0x0AC,
    R_GAP_CYC = 0x0B0, R_GAP_CNT = 0x0B4, R_GAP_MAX = 0x0B8, MIG_STATUS = 0x0BC,
    MIG_RDY_LOW = 0x0C0, MIG_CMD_ACC = 0x0C4, MIG_APP_STALL = 0x0C8, MIG_SHIM_STARVE = 0x0CC,
    MIG_SAXI_IDLE = 0x0D0, MIG_RDV_GAP_CYC = 0x0D4, MIG_RDV_GAP_CNT = 0x0D8, MIG_RDV_GAP_MAX = 0x0DC,
    MIG_REF_CYC = 0x0E0, MIG_PER_CYC = 0x0E4, MIG_ACT_CNT = 0x0E8, MIG_CAS_STALL = 0x0EC,
    MIG_HOL_STALL = 0x0F0, MIG_BG0_CAS = 0x0F4, MIG_BG1_CAS = 0x0F8, MIG_TXN_FULL = 0x0FC,
    MIG_CAS_FULL = 0x100, MIG_FSM0_ACC = 0x104, MIG_FSM1_ACC = 0x108, MIG_FSM2_ACC = 0x10C,
    MIG_FSM3_ACC = 0x110, MIG_OUTST_SUM_LO = 0x114, MIG_OUTST_SUM_HI = 0x118, MIG_OUTST_MAX = 0x11C,
    MIG_PRE_ACT_WAIT = 0x120, MIG_PRE_CNT = 0x124,
    Q_REC = 0x1000,
};

constexpr uint32_t ID_VALUE = 0x46574531;  // "FWE1"
constexpr double CLK_HZ = 333.25e6;         // MIG ui_clk with DDR4-2666 (block design FREQ_HZ)

// Host DDR4 map (section 3.3).
constexpr uint64_t W_REGION_END = 0x7FF00000;
// Milestone 2 K-column mode (docs/m2-kcolumn.md): the activation region holds K blobs, up to
// 4 * 1040 * 32 = 133,120 bytes for NB = 128. The free space below the result slots is 512 KiB, so the
// two slots are 256 KiB each and adjacent (regions are half-open; the engine refuses any real overlap).
constexpr uint64_t ACT_SLOT[2] = {0x7FF00000, 0x7FF40000};
constexpr uint64_t ACT_SLOT_BYTES = 0x40000;
constexpr uint64_t RES_SLOT[2] = {0x7FF80000, 0x7FFC0000};
constexpr uint64_t RES_SLOT_BYTES = 0x40000;
static_assert((uint64_t)4 * (8 * 128 + 128 / 8) * 32 <= ACT_SLOT_BYTES, "a K = 4, NB = 128 activation region must fit a slot");
static_assert(ACT_SLOT[1] + ACT_SLOT_BYTES <= RES_SLOT[0], "activation slots overlap the result slots");

double now_us() {
    return std::chrono::duration<double, std::micro>(std::chrono::steady_clock::now().time_since_epoch()).count();
}

struct Stats {
    std::vector<double> v;
    void add(double x) { v.push_back(x); }
    double pct(double p) {
        if (v.empty()) return 0;
        std::sort(v.begin(), v.end());
        size_t i = (size_t)(p * (v.size() - 1) + 0.5);
        return v[std::min(i, v.size() - 1)];
    }
};

struct AlignedBuf {
    uint8_t * p = nullptr;
    size_t n = 0;
    explicit AlignedBuf(size_t bytes) : n(bytes) {
        const size_t sz = (bytes + 4095) & ~(size_t)4095;
        p = (uint8_t *)aligned_alloc(4096, sz ? sz : 4096);
        if (!p) { perror("aligned_alloc"); exit(1); }
        memset(p, 0, sz ? sz : 4096);
    }
    ~AlignedBuf() { free(p); }
    AlignedBuf(const AlignedBuf &) = delete;
    AlignedBuf & operator=(const AlignedBuf &) = delete;
};

// K is sticky across jobs and processes, and M1-protocol hosts may not write it. A normal return, exit() on an
// error, and the catchable signals below put it back to 1. The engine latches K at START, so the write is safe
// even while a job runs. SIGKILL cannot be caught, so every host must still write K before each job.
volatile uint32_t * g_bar = nullptr;
void restore_k() { if (g_bar) g_bar[(ENG + K_REG) / 4] = 1u; }
void restore_k_on_signal(int sig) { restore_k(); _exit(128 + sig); }
void arm_restore_k(volatile uint32_t * bar) {
    g_bar = bar;
    atexit(restore_k);
    for (int sig : {SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGPIPE, SIGABRT, SIGSEGV, SIGBUS})
        signal(sig, restore_k_on_signal);
}

struct Dev {
    int fu = -1, fh = -1, fc = -1;
    volatile uint32_t * bar = nullptr;
    static constexpr size_t BAR_BYTES = 32768;

    void open_all(const std::string & pfx) {
        fu = open((pfx + "_user").c_str(), O_RDWR | O_SYNC);
        fh = open((pfx + "_h2c_0").c_str(), O_WRONLY);
        fc = open((pfx + "_c2h_0").c_str(), O_RDONLY);
        if (fu < 0 || fh < 0 || fc < 0) { perror(("open " + pfx).c_str()); exit(1); }
        void * m = mmap(nullptr, BAR_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, fu, 0);
        if (m == MAP_FAILED) { perror("mmap user BAR"); exit(1); }
        bar = (volatile uint32_t *)m;
    }
    uint32_t rd(uint32_t off) const { return bar[off / 4]; }
    void wr(uint32_t off, uint32_t v) const { bar[off / 4] = v; }
    uint32_t er(uint32_t r) const { return rd(ENG + r); }
    void ew(uint32_t r, uint32_t v) const { wr(ENG + r, v); }

    void h2c(uint64_t addr, const void * buf, size_t n) const {
        const uint8_t * p = (const uint8_t *)buf;
        while (n) {
            const size_t c = std::min(n, (size_t)0x40000000);
            const ssize_t r = pwrite(fh, p, c, (off_t)addr);
            if (r != (ssize_t)c) { fprintf(stderr, "h2c %zu bytes at 0x%" PRIx64 ": %zd\n", c, addr, r); exit(1); }
            p += c; addr += c; n -= c;
        }
    }
    void c2h(uint64_t addr, void * buf, size_t n) const {
        uint8_t * p = (uint8_t *)buf;
        while (n) {
            const size_t c = std::min(n, (size_t)0x40000000);
            const ssize_t r = pread(fc, p, c, (off_t)addr);
            if (r != (ssize_t)c) { fprintf(stderr, "c2h %zu bytes at 0x%" PRIx64 ": %zd\n", c, addr, r); exit(1); }
            p += c; addr += c; n -= c;
        }
    }
};

struct HwJob {
    uint64_t w_base = 0, act_base = 0, res_base = 0;
    uint32_t w_len = 0, nb = 0, groups = 0, act_nb = 0;
    int cols = 1;  // activation columns (docs/m2-kcolumn.md)
    int sel = 0;
    bool load = true;
};

struct Counters {
    uint32_t status, total, act, cyc_w, beats, stall_ddr, stall_out, rd_lat, outst, rows, drain;
    uint64_t outst_sum, mig_outst_sum;
    uint32_t ar_stall, credit_stall, r_gap_cyc, r_gap_cnt, r_gap_max, mig_status;
    uint32_t mig_rdy_low, mig_cmd_acc, mig_app_stall, mig_shim_starve, mig_saxi_idle;
    uint32_t mig_rdv_gap_cyc, mig_rdv_gap_cnt, mig_rdv_gap_max;
    uint32_t mig_ref_cyc, mig_per_cyc, mig_act_cnt, mig_pre_cnt, mig_pre_act_wait;
    uint32_t mig_cas_stall, mig_hol_stall, mig_bg0_cas, mig_bg1_cas, mig_txn_full, mig_cas_full;
    uint32_t mig_fsm_acc[4], mig_outst_max;
    double wall_us;  // START write to DONE seen
};

uint32_t g_seq = 1;

// Poison the result region (plus one beat) so a job that writes nothing, or lands elsewhere, fails the compare
// instead of reading the previous job's answer back. Kept out of run_job so timed calls do not include it.
void poison_results(const Dev & d, const HwJob & j) {
    const size_t floats = (size_t)j.groups * 4 * j.cols;
    size_t bytes = ((floats * 4 + 31) & ~(size_t)31) + 32;
    // the extra beat must not cross the top of the engine's 2 GiB window (a region may end exactly there)
    if (j.res_base + bytes > 0x80000000ull) bytes = 0x80000000ull - j.res_base;
    std::vector<uint8_t> poison(bytes, 0xff);
    d.h2c(j.res_base, poison.data(), poison.size());
}

Counters run_job(const Dev & d, const HwJob & j) {
    d.ew(W_BASE, (uint32_t)j.w_base);
    d.ew(W_LEN, j.w_len);
    d.ew(NB, j.nb);
    d.ew(GROUPS, j.groups);
    d.ew(K_REG, (uint32_t)j.cols);
    d.ew(ACT_SEL, (uint32_t)j.sel);
    d.ew(ACT_BASE, (uint32_t)j.act_base);
    d.ew(ACT_NB, j.act_nb);
    d.ew(RES_BASE, (uint32_t)j.res_base);
    d.ew(JOB_SEQ, g_seq);
    const double t0 = now_us();
    d.ew(CTRL, j.load ? 3u : 1u);
    uint32_t st;
    const double limit = 2e6 + (double)j.w_len / 1e3;  // 2 s plus 1 us per kB
    // DONE alone is not enough: the previous job's DONE stays set until START is processed, and the AXI-Lite
    // interconnect may deliver this STATUS read before the CTRL write. Wait for DONE with this job's sequence
    // number and BUSY low; a job that never echoes its number (START lost) is a failure.
    for (;;) {
        st = d.er(STATUS);
        if ((st & 2) && !(st & 1) && (st >> 16) == (g_seq & 0xffff)) break;
        if (now_us() - t0 > limit) {
            fprintf(stderr,
                    "timeout: STATUS %08x (phase %u, JOB_SEQ echo %u, expected %u)\n"
                    "The engine may be hung. The DDR4 software reset (BAR0+0x4000) is safe only while the engine is\n"
                    "idle: it does not reset the SmartConnects, so reads in flight are lost and DMA to DDR4 can hang.\n"
                    "Recover by reprogramming the FPGA and rescanning PCIe (docs/m1-hw-integration.md section 4).\n",
                    st, (st >> 8) & 0xf, st >> 16, g_seq & 0xffff);
            exit(1);
        }
    }
    Counters c{};
    c.wall_us = now_us() - t0;
    c.status = st;
    ++g_seq;
    c.total = d.er(CYC_TOTAL); c.act = d.er(CYC_ACT); c.cyc_w = d.er(CYC_W); c.beats = d.er(BEATS_W);
    c.stall_ddr = d.er(STALL_DDR); c.stall_out = d.er(STALL_OUT); c.rd_lat = d.er(RD_LAT_FIRST);
    c.outst = d.er(OUTST_MAX); c.rows = d.er(ROWS_WR); c.drain = d.er(CYC_DRAIN);
    const uint32_t olo = d.er(OUTST_SUM_LO), ohi = d.er(OUTST_SUM_HI);
    c.outst_sum = ((uint64_t)ohi << 32) | olo;
    c.ar_stall = d.er(AR_STALL); c.credit_stall = d.er(CREDIT_STALL);
    c.r_gap_cyc = d.er(R_GAP_CYC); c.r_gap_cnt = d.er(R_GAP_CNT); c.r_gap_max = d.er(R_GAP_MAX);
    c.mig_status = d.er(MIG_STATUS);
    c.mig_rdy_low = d.er(MIG_RDY_LOW); c.mig_cmd_acc = d.er(MIG_CMD_ACC);
    c.mig_app_stall = d.er(MIG_APP_STALL); c.mig_shim_starve = d.er(MIG_SHIM_STARVE);
    c.mig_saxi_idle = d.er(MIG_SAXI_IDLE);
    c.mig_rdv_gap_cyc = d.er(MIG_RDV_GAP_CYC); c.mig_rdv_gap_cnt = d.er(MIG_RDV_GAP_CNT);
    c.mig_rdv_gap_max = d.er(MIG_RDV_GAP_MAX);
    c.mig_ref_cyc = d.er(MIG_REF_CYC); c.mig_per_cyc = d.er(MIG_PER_CYC);
    c.mig_act_cnt = d.er(MIG_ACT_CNT); c.mig_pre_cnt = d.er(MIG_PRE_CNT);
    c.mig_pre_act_wait = d.er(MIG_PRE_ACT_WAIT);
    c.mig_cas_stall = d.er(MIG_CAS_STALL); c.mig_hol_stall = d.er(MIG_HOL_STALL);
    c.mig_bg0_cas = d.er(MIG_BG0_CAS); c.mig_bg1_cas = d.er(MIG_BG1_CAS);
    c.mig_txn_full = d.er(MIG_TXN_FULL); c.mig_cas_full = d.er(MIG_CAS_FULL);
    c.mig_fsm_acc[0] = d.er(MIG_FSM0_ACC); c.mig_fsm_acc[1] = d.er(MIG_FSM1_ACC);
    c.mig_fsm_acc[2] = d.er(MIG_FSM2_ACC); c.mig_fsm_acc[3] = d.er(MIG_FSM3_ACC);
    const uint32_t molo = d.er(MIG_OUTST_SUM_LO), mohi = d.er(MIG_OUTST_SUM_HI);
    c.mig_outst_sum = ((uint64_t)mohi << 32) | molo;
    c.mig_outst_max = d.er(MIG_OUTST_MAX);
    return c;
}

void print_counters(const char * tag, const HwJob & j, const Counters & c) {
    const double gbs = c.cyc_w ? (double)j.w_len / (c.cyc_w / CLK_HZ) / 1e9 : 0;
    printf("  %-14s nb=%3u groups=%5u load=%d sel=%d  W %.2f GB/s  beats/cyc %.3f  stall_ddr %u stall_out %u "
           "rd_lat %u outst %u act %u drain %u total %u cyc  wall %.1f us\n",
           tag, j.nb, j.groups, j.load, j.sel, gbs, c.cyc_w ? (double)c.beats / c.cyc_w : 0.0, c.stall_ddr,
           c.stall_out, c.rd_lat, c.outst, c.act, c.drain, c.total, c.wall_us);
}

void print_mig_diag(const char * tag, const Counters & c) {
    if (!c.cyc_w) return;
    const auto pct = [&](uint64_t n) { return 100.0 * (double)n / (double)c.cyc_w; };
    printf("    [%s diag] AXI: outst mean %.1f (max %u) | ar_stall %u (%.2f%%) | credit_stall %u (%.2f%%)"
           " | r_gap %u cyc (%.2f%%) in %u gaps (mean %.2f, max %u cyc)\n",
           tag, (double)c.outst_sum / c.cyc_w, c.outst, c.ar_stall, pct(c.ar_stall), c.credit_stall,
           pct(c.credit_stall), c.r_gap_cyc, pct(c.r_gap_cyc), c.r_gap_cnt,
           c.r_gap_cnt ? (double)c.r_gap_cyc / c.r_gap_cnt : 0.0, c.r_gap_max);
    if (!(c.mig_status & 1u)) {
        printf("    [%s diag] MIG tap not present (MIG_STATUS=%08x)\n", tag, c.mig_status);
        return;
    }
    printf("    [%s diag] MIG UI (status %08x): outst mean %.1f (max %u) | cmd_acc %u (%.2f%%)"
           " | app_rdy_low %u (%.2f%%, app_stall %u = %.2f%%) | shim_starve %u (%.2f%%) | saxi_idle %u (%.2f%%)\n",
           tag, c.mig_status, (double)c.mig_outst_sum / c.cyc_w, c.mig_outst_max, c.mig_cmd_acc, pct(c.mig_cmd_acc),
           c.mig_rdy_low, pct(c.mig_rdy_low), c.mig_app_stall, pct(c.mig_app_stall), c.mig_shim_starve,
           pct(c.mig_shim_starve), c.mig_saxi_idle, pct(c.mig_saxi_idle));
    printf("    [%s diag] MIG RDV: rdv_gap %u cyc (%.2f%%) in %u gaps (mean %.2f, max %u cyc)\n",
           tag, c.mig_rdv_gap_cyc, pct(c.mig_rdv_gap_cyc), c.mig_rdv_gap_cnt,
           c.mig_rdv_gap_cnt ? (double)c.mig_rdv_gap_cyc / c.mig_rdv_gap_cnt : 0.0, c.mig_rdv_gap_max);
    printf("    [%s diag] MIG MC: ref %u cyc (%.2f%%) | periodic %u cyc (%.2f%%) | cas_stall(tCCD_L) %u (%.2f%%)"
           " | hol_stall(strict) %u (%.2f%%) | pre_act_wait %u (%.2f%%) | ACT %u PRE %u\n",
           tag, c.mig_ref_cyc, pct(c.mig_ref_cyc), c.mig_per_cyc, pct(c.mig_per_cyc), c.mig_cas_stall,
           pct(c.mig_cas_stall), c.mig_hol_stall, pct(c.mig_hol_stall), c.mig_pre_act_wait,
           pct(c.mig_pre_act_wait), c.mig_act_cnt, c.mig_pre_cnt);
    printf("    [%s diag] MIG BG/FSM: BG0_CAS %u (%.2f%%) BG1_CAS %u (%.2f%%) | txn_full %u (%.2f%%)"
           " cas_full %u (%.2f%%) | fsm_acc [%u, %u, %u, %u]\n",
           tag, c.mig_bg0_cas, pct(c.mig_bg0_cas), c.mig_bg1_cas, pct(c.mig_bg1_cas), c.mig_txn_full,
           pct(c.mig_txn_full), c.mig_cas_full, pct(c.mig_cas_full), c.mig_fsm_acc[0], c.mig_fsm_acc[1],
           c.mig_fsm_acc[2], c.mig_fsm_acc[3]);
}

// Load a job's weights at w_base and (optionally) its activation into slot sel; returns the HwJob. res_max
// bounds the result region (rows_padded * cols floats); mode_bw 'large' deliberately spans both result slots.
HwJob stage(const Dev & d, const Job & jb, uint64_t w_base, int sel, bool load, int res_slot,
            size_t res_max = RES_SLOT_BYTES) {
    const std::vector<uint8_t> stream = refgen::weight_stream(jb);
    d.h2c(w_base, stream.data(), stream.size());
    HwJob h;
    h.w_base = w_base;
    h.w_len = (uint32_t)stream.size();
    h.nb = (uint32_t)jb.nb();
    h.groups = (uint32_t)jb.groups();
    h.act_nb = h.nb;
    h.cols = jb.cols;
    h.sel = sel;
    h.load = load;
    h.act_base = ACT_SLOT[sel];
    h.res_base = RES_SLOT[res_slot];
    const size_t res_bytes = ((size_t)jb.rows_padded() * jb.cols * 4 + 31) & ~(size_t)31;
    if (res_bytes > res_max) {
        fprintf(stderr, "result region of %zu bytes does not fit a %" PRIu64 "-byte slot\n", res_bytes, res_max);
        exit(1);
    }
    if (load) {
        const std::vector<uint8_t> region = refgen::act_region(jb);
        if (region.size() > ACT_SLOT_BYTES) {
            fprintf(stderr, "activation region of %zu bytes does not fit a %" PRIu64 "-byte slot\n", region.size(),
                    ACT_SLOT_BYTES);
            exit(1);
        }
        d.h2c(h.act_base, region.data(), region.size());
    }
    return h;
}

// Read the result floats back and compare every (padded row, column) in row-major order. Returns mismatches.
// exp_errs: STATUS error bits the job is expected to raise (the 'ovf*' jobs set ERR_SPECIAL by design).
long check(const Dev & d, const Job & jb, const HwJob & h, const Counters & c, const char * tag,
           const std::vector<uint32_t> * exp_in = nullptr, uint32_t exp_errs = 0) {
    const int rows = jb.rows_padded();
    const int floats = rows * jb.cols;
    AlignedBuf buf(((size_t)floats * 4 + 31) & ~(size_t)31);
    d.c2h(h.res_base, buf.p, buf.n);
    long bad = 0;
    for (int i = 0; i < floats; ++i) {
        uint32_t got;
        memcpy(&got, buf.p + 4 * i, 4);
        const int r = i / jb.cols, col = i % jb.cols;
        const uint32_t exp = exp_in ? (*exp_in)[i] : refgen::dot_cpu(jb, r, col);
        if (got != exp) {
            if (bad < 5) {
                fprintf(stderr, "  %s %s row %d col %d: got %08x expected %08x\n", jb.name.c_str(), tag, r, col, got,
                        exp);
            }
            ++bad;
        }
    }
    const uint32_t errs = (c.status >> 2) & 0x3f;  // ERR_SPECIAL .. ERR_STRAY
    if ((errs & ~exp_errs) != 0 || (errs & exp_errs) != exp_errs) {
        fprintf(stderr, "  %s %s: STATUS error bits %02x, expected %02x\n", jb.name.c_str(), tag, errs, exp_errs);
        ++bad;
    }
    if (c.beats != h.w_len / 32) { fprintf(stderr, "  %s %s: BEATS_W %u\n", jb.name.c_str(), tag, c.beats); ++bad; }
    if (c.rows != (uint32_t)floats) { fprintf(stderr, "  %s %s: ROWS_WR %u\n", jb.name.c_str(), tag, c.rows); ++bad; }
    return bad;
}

bool engine_present(const Dev & d) {
    const uint32_t id = d.er(ID);
    if (id != ID_VALUE) {
        fprintf(stderr, "engine ID at BAR0+0x%x is %08x, expected %08x (bitstream without the engine?)\n", ENG, id,
                ID_VALUE);
        return false;
    }
    return true;
}

// ---------------------------------------------------------------- P0
int mode_probe(const Dev & d, int iters) {
    FILE * pm = fopen("/sys/module/xdma/parameters/poll_mode", "r");
    int poll = -1;
    if (pm) { if (fscanf(pm, "%d", &poll) != 1) poll = -1; fclose(pm); }
    printf("P0 per-call costs, %d iterations each, xdma poll_mode=%d\n", iters, poll);
    AlignedBuf buf(1 << 20);
    for (size_t i = 0; i < buf.n; ++i) buf.p[i] = (uint8_t)i;
    const size_t sizes[] = {64, 6144, 18432, 1 << 20};
    for (size_t n : sizes) {
        Stats s;
        for (int i = 0; i < iters; ++i) {
            const double t0 = now_us();
            d.h2c(ACT_SLOT[0], buf.p, n);
            s.add(now_us() - t0);
        }
        printf("  H2C %8zu B: median %8.2f us  p99 %8.2f us\n", n, s.pct(0.5), s.pct(0.99));
    }
    {
        Stats s;
        for (int i = 0; i < iters; ++i) {
            const double t0 = now_us();
            d.c2h(RES_SLOT[0], buf.p, 9216);
            s.add(now_us() - t0);
        }
        printf("  C2H     9216 B: median %8.2f us  p99 %8.2f us\n", s.pct(0.5), s.pct(0.99));
    }
    {
        Stats s;
        for (int i = 0; i < iters; ++i) {
            const double t0 = now_us();
            for (int k = 0; k < 1536; ++k) d.wr(GPIO0, (uint32_t)k);  // GPIO 0 is all inputs: no effect
            (void)d.rd(GPIO0);                                           // flushes the posted writes
            s.add(now_us() - t0);
        }
        printf("  1536 AXI-Lite writes + 1 read: median %8.2f us  p99 %8.2f us (%.1f ns per write)\n", s.pct(0.5),
               s.pct(0.99), s.pct(0.5) * 1e3 / 1536);
    }
    {
        Stats s;
        for (int i = 0; i < iters; ++i) {
            const double t0 = now_us();
            (void)d.rd(GPIO0);
            s.add(now_us() - t0);
        }
        printf("  AXI-Lite read: median %8.2f us  p99 %8.2f us\n", s.pct(0.5), s.pct(0.99));
    }
    return 0;
}

// ---------------------------------------------------------------- H0
int mode_id(const Dev & d) {
    const uint32_t id = d.er(ID), params = d.er(PARAMS), params2 = d.er(PARAMS2);
    printf("ID %08x PARAMS %08x (R=%u LAT=%u log2 FDEPTH=%u NB_MAX=%u) PARAMS2 %08x (K_MAX=%u) STATUS %08x\n", id,
           params, params & 0xff, (params >> 8) & 0xff, (params >> 16) & 0xff, params >> 24, params2,
           params2 & 0xff, d.er(STATUS));
    if (id != ID_VALUE) {
        // On a shell without the engine this range belongs to another peripheral (the DDR4 reset GPIO aliases
        // over 0x4000..0x7FFF in the base design): never write it.
        printf("H0 FAIL: no engine at BAR0+0x%x\n", ENG);
        return 1;
    }
    int bad = 0;
    for (uint32_t v : {0x00000000u, 0xffffffffu, 0xa5a55a5au, 0x12345678u}) {
        d.ew(SCRATCH, v);
        if (d.er(SCRATCH) != v) { fprintf(stderr, "SCRATCH wrote %08x read %08x\n", v, d.er(SCRATCH)); ++bad; }
    }
    // K (docs/m2-kcolumn.md): 1..K_MAX reads back, 0 or above K_MAX reads back 0, an idle CTRL.CLEAR
    // returns it to 1 (M1-protocol hosts never write K).
    const uint32_t kmax = params2 & 0xff;
    if (kmax < 1 || kmax > 8) { fprintf(stderr, "PARAMS2 K_MAX %u out of range\n", kmax); ++bad; }
    for (uint32_t k = 0; k <= kmax + 2; ++k) {
        d.ew(K_REG, k);
        const uint32_t want = (k >= 1 && k <= kmax) ? k : 0;
        if (d.er(K_REG) != want) { fprintf(stderr, "K wrote %u read %u\n", k, d.er(K_REG)); ++bad; }
    }
    d.ew(K_REG, kmax);
    d.ew(CTRL, 4u);
    if (d.er(K_REG) != 1) { fprintf(stderr, "K after CLEAR %u (expected 1)\n", d.er(K_REG)); ++bad; }
    const uint32_t f0 = d.er(FREE_LO);
    usleep(1000);
    const uint32_t f1 = d.er(FREE_LO);
    printf("free-running counter: about %.1f MHz (over a 1 ms sleep), MIG_STATUS %08x\n",
           (double)(uint32_t)(f1 - f0) / 1e3, d.er(MIG_STATUS));
    printf(bad ? "H0 FAIL\n" : "H0 PASS\n");
    return bad ? 1 : 0;
}

// ---------------------------------------------------------------- H1
int mode_refgen(const Dev & d, uint64_t seed) {
    refgen::init(seed);
    std::vector<Job> jobs = refgen::standard_jobs();
    long bad = 0, rows = 0, results = 0;
    uint64_t w_base = 0;
    int i = 0;
    for (const Job & jb : jobs) {
        const int sel = i & 1;
        // 'ovf*' jobs raise ERR_SPECIAL by design (row-reduce overflow from finite partials); everything
        // else must complete with clean status.
        const uint32_t ee = jb.name.rfind("ovf", 0) == 0 ? 0x1u : 0x0u;
        const HwJob h = stage(d, jb, w_base, sel, true, i & 1);
        poison_results(d, h);
        Counters c = run_job(d, h);
        bad += check(d, jb, h, c, "load", nullptr, ee);
        print_counters((jb.name + " load").c_str(), h, c);
        HwJob h2 = h;
        h2.load = false;
        poison_results(d, h2);
        c = run_job(d, h2);
        bad += check(d, jb, h2, c, "resident", nullptr, ee);
        print_counters((jb.name + " resident").c_str(), h2, c);
        rows += 2 * jb.rows_padded();
        results += 2 * jb.rows_padded() * jb.cols;
        w_base += ((uint64_t)h.w_len + 4095) & ~(uint64_t)4095;
        ++i;
    }
    printf("H1 jobs=%zu rows=%ld results=%ld mismatches=%ld %s\n", 2 * jobs.size(), rows, results, bad,
           bad ? "FAIL" : "PASS");
    return bad ? 1 : 0;
}

// ---------------------------------------------------------------- H2
int mode_stress(const Dev & d, int njobs, uint64_t seed) {
    refgen::init(seed);
    auto & rng = refgen::rng();
    struct Resident { bool valid = false; int K = 0; int cols = 0; std::vector<uint8_t> act; } res[2];
    long bad = 0, rows = 0, results = 0;
    uint64_t bytes = 0;
    for (int n = 0; n < njobs; ++n) {
        Job jb;
        jb.name = "stress" + std::to_string(n);
        const int sel = (int)(rng() & 1);
        const bool reuse = res[sel].valid && (rng() % 10) < 3;
        if (reuse) {
            jb.K = res[sel].K;
            jb.cols = 1 + (int)(rng() % (uint64_t)res[sel].cols);  // resident columns cover up to the load
            const int nb = jb.K / refgen::QK;
            jb.act.assign((size_t)jb.cols * nb * refgen::Q8K_BYTES, 0);
            std::memcpy(jb.act.data(), res[sel].act.data(), jb.act.size());
        } else {
            jb.K = refgen::QK * (int)(1 + rng() % 128);
            refgen::quant_acts_multi(jb, 1 + (int)(rng() % 4), (rng() % 4 == 0) ? 1e-3f : 1.0f);
        }
        jb.rows = 1 + (int)(rng() % 64);
        if (rng() % 2) refgen::quant_weights(jb);
        else refgen::raw_weights(jb, 1, 18);
        refgen::pad_rows(jb);
        const uint64_t w_len = (uint64_t)jb.groups() * 4 * jb.nb() * refgen::IQ4XS_BYTES;
        const uint64_t slots = (W_REGION_END - w_len) / 4096;
        const uint64_t w_base = (rng() % slots) * 4096;
        const HwJob h = stage(d, jb, w_base, sel, !reuse, (int)(rng() & 1));
        poison_results(d, h);
        const Counters c = run_job(d, h);
        const long b = check(d, jb, h, c, reuse ? "resident" : "load");
        if (b) print_counters(jb.name.c_str(), h, c);
        bad += b;
        rows += jb.rows_padded();
        results += (long)jb.rows_padded() * jb.cols;
        bytes += w_len;
        if (!reuse) {
            res[sel].valid = true;
            res[sel].K = jb.K;
            res[sel].cols = jb.cols;
            res[sel].act = jb.act;
        }
        if ((n + 1) % 100 == 0) printf("  %d jobs, %ld rows, %ld results, %ld mismatches\n", n + 1, rows,
                                       results, bad);
    }
    printf("H2 jobs=%d rows=%ld results=%ld weight_bytes=%" PRIu64 " mismatches=%ld %s\n", njobs, rows,
           results, bytes, bad, bad ? "FAIL" : "PASS");
    return bad ? 1 : 0;
}

// ---------------------------------------------------------------- H4
int mode_bw(const Dev & d, int mib, int calls) {
    refgen::init(4242);
    long bad = 0;
    // One large job: K = 17408 (68 super-blocks), raw random blocks, as many groups as fit the size.
    {
        Job jb;
        jb.name = "large";
        jb.K = 17408;
        const uint64_t per_group = 4ull * jb.nb() * refgen::IQ4XS_BYTES;
        jb.rows = 4 * (int)std::min<uint64_t>(65535, std::max<uint64_t>(1, ((uint64_t)mib << 20) / per_group));
        if ((uint64_t)jb.rows_padded() * 4 > RES_SLOT_BYTES * 2) {
            fprintf(stderr, "too many rows: %d MiB needs %d result rows, at most %" PRIu64 " fit\n", mib,
                    jb.rows_padded(), RES_SLOT_BYTES * 2 / 4);
            return 1;
        }
        std::vector<float> x(jb.K);
        for (auto & v : x) v = refgen::gauss();
        refgen::quant_acts(jb, x);
        printf("generating %d rows x K=%d (%.1f MiB)...\n", jb.rows, jb.K, jb.rows / 4 * per_group / 1048576.0);
        refgen::raw_weights(jb, 1, 18);
        std::vector<uint32_t> exp(jb.rows_padded());
        for (int r = 0; r < jb.rows_padded(); ++r) exp[r] = refgen::dot_cpu(jb, r);
        HwJob h = stage(d, jb, 0, 0, true, 0, RES_SLOT_BYTES * 2);  // 'large' spans both result slots
        h.res_base = RES_SLOT[0];
        for (int rep = 0; rep < 3; ++rep) {
            h.load = rep == 0;
            poison_results(d, h);
            const Counters c = run_job(d, h);
            bad += check(d, jb, h, c, "large", &exp);
            print_counters("large", h, c);
            print_mig_diag("large", c);
        }
    }
    // FFN slice shapes (13% of the 27B's ffn_up and ffn_down): per-call wall time, single-column and
    // K-column (one weight stream serves cols activation columns). The activation is re-uploaded (H2C) and
    // LOAD_ACT set on every call, so the engine medians include the K-times-larger activation copy, not
    // just the per-column pipelines.
    const struct { const char * name; int K, rows, cols; } shapes[] = {
        {"ffn_up", 5120, 2264, 1}, {"ffn_up-k2", 5120, 2264, 2}, {"ffn_up-k4", 5120, 2264, 4},
        {"ffn_down", 17408, 668, 1}};
    uint64_t w_base = 0x40000000;
    int sel = 0;
    for (auto & s : shapes) {
        Job jb;
        jb.name = s.name;
        jb.K = s.K;
        jb.rows = s.rows;
        refgen::quant_acts_multi(jb, s.cols);
        refgen::raw_weights(jb, 1, 18);
        refgen::pad_rows(jb);
        std::vector<uint32_t> exp((size_t)jb.rows_padded() * jb.cols);
        for (int r = 0; r < jb.rows_padded(); ++r)
            for (int c = 0; c < jb.cols; ++c) exp[(size_t)r * jb.cols + c] = refgen::dot_cpu(jb, r, c);
        HwJob h = stage(d, jb, w_base, sel, true, 1);
        const std::vector<uint8_t> region = refgen::act_region(jb);
        Stats wall, eng, call;
        AlignedBuf out(((size_t)jb.rows_padded() * jb.cols * 4 + 31) & ~(size_t)31);
        for (int i = 0; i < calls; ++i) {
            poison_results(d, h);  // untimed
            // one call as the engine hook would make it: activation H2C, job with LOAD_ACT, results C2H
            const double t0 = now_us();
            d.h2c(h.act_base, region.data(), region.size());
            h.load = true;
            const Counters c = run_job(d, h);
            d.c2h(h.res_base, out.p, out.n);
            call.add(now_us() - t0);
            wall.add(c.wall_us);
            eng.add(c.total / CLK_HZ * 1e6);
            bad += check(d, jb, h, c, "slice", &exp);
            if (i == 0) print_counters(s.name, h, c);
        }
        printf("  %-9s %d calls: call median %.1f us p99 %.1f us | START..DONE median %.1f us | engine median %.1f us"
               " | host overhead median %.1f us\n",
               s.name, calls, call.pct(0.5), call.pct(0.99), wall.pct(0.5), eng.pct(0.5),
               call.pct(0.5) - eng.pct(0.5));
        w_base += ((uint64_t)h.w_len + 4095) & ~(uint64_t)4095;
        sel ^= 1;
    }
    printf("H4 mismatches=%ld %s\n", bad, bad ? "FAIL" : "PASS");
    return bad ? 1 : 0;
}

// ---------------------------------------------------------------- H5
// DDR4 map for the queue test: weights from 0, the batch staging area (descriptors, then activation blobs,
// written with one H2C) and the result arena (one 4 KiB-aligned region per job, read back with one C2H).
constexpr uint64_t QW_END = 0x7E000000;
constexpr uint64_t QSTAGE = 0x7E000000;   // descriptors + activations, up to 16 MiB
constexpr uint64_t QSTAGE_END = 0x7F000000;
constexpr uint64_t QRES = 0x7F000000;     // results, up to 15 MiB (the H0-H4 slots above stay free)
constexpr uint64_t QRES_END = 0x7FF00000;

struct QJob {
    Job jb;          // rows, K (= the job's NB), cols, weights, activation (the job's own view)
    HwJob h;
    int bad_desc = 0;  // 1: refused descriptor (NB = 0), expect ERR_CFG and no results
    std::vector<uint32_t> exp;
};

void put_desc(uint8_t * p, const HwJob & h, uint32_t seq, bool refuse) {
    uint32_t w[8] = {};
    w[0] = (uint32_t)h.w_base;
    w[1] = h.w_len;
    w[2] = (uint32_t)h.act_base;
    w[3] = (uint32_t)h.res_base;
    w[4] = (refuse ? 0u : h.nb) | (h.act_nb << 8) | ((uint32_t)h.cols << 16) | ((uint32_t)h.sel << 24) |
           ((uint32_t)(h.load ? 1 : 0) << 25);
    w[5] = h.groups;
    w[6] = seq;
    memcpy(p, w, sizeof w);
}

size_t res_bytes(const Job & jb) { return ((size_t)jb.rows_padded() * jb.cols * 4 + 31) & ~(size_t)31; }

// A staged batch: the descriptors and activations in one buffer, the results arena range, and per-job data.
struct QBatch {
    std::vector<QJob> jobs;
    std::vector<uint8_t> stage;   // descriptors (n * 32 bytes) then the activation blobs
    uint64_t res_end = QRES;
    uint64_t w_bytes = 0;         // weight bytes streamed by the batch's accepted jobs
    uint32_t first_seq = 0;
};

// Lay out a batch: weights (H2C now, untimed), activation blobs after the descriptors, result regions. Shared
// mode: job 0 loads `shared` into half `sel0` and every other job runs resident on it (its own NB and K view).
void layout(const Dev & d, QBatch & b, uint64_t & w_base, int sel0) {
    const size_t n = b.jobs.size();
    size_t off = ((n * 32) + 31) & ~(size_t)31;
    uint64_t res = QRES;
    b.w_bytes = 0;
    for (size_t i = 0; i < n; ++i) {
        QJob & q = b.jobs[i];
        const std::vector<uint8_t> stream = refgen::weight_stream(q.jb);
        w_base = (w_base + 4095) & ~(uint64_t)4095;
        if (w_base + stream.size() > QW_END) w_base = 0;   // wrap: older weights are no longer needed
        d.h2c(w_base, stream.data(), stream.size());
        q.h.w_base = w_base;
        q.h.w_len = (uint32_t)stream.size();
        q.h.nb = (uint32_t)q.jb.nb();
        q.h.groups = (uint32_t)q.jb.groups();
        q.h.cols = q.jb.cols;
        w_base += stream.size();
        if (q.h.load) {
            const std::vector<uint8_t> region = refgen::act_region(q.jb);
            q.h.act_base = QSTAGE + off;
            q.h.act_nb = q.h.nb;
            b.stage.resize(off + region.size());
            memcpy(b.stage.data() + off, region.data(), region.size());
            off += (region.size() + 31) & ~(size_t)31;
        }
        q.h.res_base = res;
        res += (res_bytes(q.jb) + 4095) & ~(uint64_t)4095;
        if (!q.bad_desc) b.w_bytes += q.h.w_len;
    }
    (void)sel0;
    b.stage.resize(std::max(b.stage.size(), off));
    if (QSTAGE + b.stage.size() > QSTAGE_END || res > QRES_END) {
        fprintf(stderr, "queue batch does not fit: stage %zu bytes, results %" PRIu64 " bytes\n", b.stage.size(),
                res - QRES);
        exit(1);
    }
    b.res_end = res;
    b.first_seq = g_seq;
    for (size_t i = 0; i < n; ++i) put_desc(b.stage.data() + 32 * i, b.jobs[i].h, g_seq + (uint32_t)i, b.jobs[i].bad_desc);
    g_seq += (uint32_t)n;
    for (auto & q : b.jobs) {
        if (q.bad_desc) continue;
        q.exp.resize((size_t)q.jb.rows_padded() * q.jb.cols);
        for (int r = 0; r < q.jb.rows_padded(); ++r)
            for (int c = 0; c < q.jb.cols; ++c) q.exp[(size_t)r * q.jb.cols + c] = refgen::dot_cpu(q.jb, r, c);
    }
}

// Start a staged batch (one H2C, three register writes) and wait for it: STATUS shows DONE with the batch's
// last sequence number once every record is written. Returns Q_STATUS.
uint32_t q_run(const Dev & d, const QBatch & b, bool stage_h2c = true) {
    const uint32_t n = (uint32_t)b.jobs.size();
    const uint32_t last = b.first_seq + n - 1;
    if (stage_h2c) d.h2c(QSTAGE, b.stage.data(), b.stage.size());
    d.ew(Q_BASE, (uint32_t)QSTAGE);
    d.ew(Q_COUNT, n);
    const double t0 = now_us();
    d.ew(Q_CTRL, 1u);
    for (;;) {
        const uint32_t st = d.er(STATUS);
        if ((st & 2) && !(st & 1) && (st >> 16) == (last & 0xffff)) break;
        if (now_us() - t0 > 5e6) {
            fprintf(stderr, "queue timeout: STATUS %08x Q_STATUS %08x (expected seq %u)\n", st, d.er(Q_STATUS),
                    last & 0xffff);
            exit(1);
        }
    }
    return d.er(Q_STATUS);
}

// Compare every job's results and record; returns mismatches (results plus record errors).
long q_check(const Dev & d, const QBatch & b, uint32_t qst, const char * tag) {
    long bad = 0;
    const uint32_t n = (uint32_t)b.jobs.size();
    if ((qst >> 16) != n || (qst & 8)) {
        fprintf(stderr, "  %s: Q_STATUS %08x, expected %u records and no fetch error\n", tag, qst, n);
        ++bad;
    }
    AlignedBuf out(b.res_end - QRES);
    d.c2h(QRES, out.p, out.n);
    bool any_err = false;
    for (uint32_t i = 0; i < n; ++i) {
        const QJob & q = b.jobs[i];
        const uint32_t rec = d.er(Q_REC + 4 * i);
        const uint32_t want_err = q.bad_desc ? 0x10u : 0u;   // ERR_CFG in the [7:2] field
        any_err |= want_err != 0;
        if ((rec >> 16) != ((b.first_seq + i) & 0xffff) || !(rec & 2) || ((rec >> 2) & 0x3f) != want_err) {
            fprintf(stderr, "  %s job %u: record %08x (seq %u, errors %02x expected)\n", tag, i, rec,
                    (b.first_seq + i) & 0xffff, want_err);
            ++bad;
        }
        const uint8_t * r = out.p + (q.h.res_base - QRES);
        if (q.bad_desc) {
            for (size_t k = 0; k < res_bytes(q.jb); ++k) if (r[k] != 0xff) { ++bad; fprintf(stderr, "  %s job %u: refused job wrote results\n", tag, i); break; }
            continue;
        }
        long jb_bad = 0;
        for (size_t k = 0; k < q.exp.size(); ++k) {
            uint32_t got;
            memcpy(&got, r + 4 * k, 4);
            if (got != q.exp[k]) {
                if (jb_bad < 3)
                    fprintf(stderr, "  %s job %u (rows %d nb %d K %d): float %zu got %08x expected %08x\n", tag, i,
                            q.jb.rows, q.jb.nb(), q.jb.cols, k, got, q.exp[k]);
                ++jb_bad;
            }
        }
        bad += jb_bad;
    }
    if (((qst >> 2) & 1) != (any_err ? 1u : 0u)) { fprintf(stderr, "  %s: Q_STATUS.ERR %u\n", tag, (qst >> 2) & 1); ++bad; }
    return bad;
}

void poison_arena(const Dev & d, uint64_t end) {
    std::vector<uint8_t> poison(end - QRES, 0xff);
    d.h2c(QRES, poison.data(), poison.size());
}

// An expert-shaped job viewing `act` (cols columns of nb_a super-blocks): its own NB <= nb_a and K <= cols.
Job expert_job(const std::string & name, int rows, int nb, int cols, const Job * act_src) {
    Job jb;
    jb.name = name;
    jb.K = nb * refgen::QK;
    jb.rows = rows;
    if (act_src) {
        jb.cols = cols;
        const int nb_a = act_src->nb();
        jb.act.resize((size_t)cols * nb * refgen::Q8K_BYTES);
        for (int c = 0; c < cols; ++c)
            memcpy(jb.act.data() + (size_t)c * nb * refgen::Q8K_BYTES,
                   act_src->act.data() + (size_t)c * nb_a * refgen::Q8K_BYTES, (size_t)nb * refgen::Q8K_BYTES);
    } else {
        refgen::quant_acts_multi(jb, cols);
    }
    refgen::raw_weights(jb, 1, 18);
    refgen::pad_rows(jb);
    return jb;
}

int mode_queue(const Dev & d, int batches, uint64_t seed, int reps) {
    const uint32_t qp = d.er(Q_PARAMS);
    printf("Q_PARAMS %08x (QDEPTH %u, descriptor v%u)\n", qp, qp & 0xffff, (qp >> 16) & 0xff);
    if ((qp & 0xffff) == 0) { printf("H5 FAIL: bitstream without the descriptor queue\n"); return 1; }
    const int qdepth = (int)(qp & 0xffff);
    refgen::init(seed);
    auto & rng = refgen::rng();
    long bad = 0, results = 0, njobs = 0;
    uint64_t w_base = 0, wbytes = 0;
    int sel = 0;
    // ---- H5a: random batches
    for (int bi = 0; bi < batches; ++bi) {
        QBatch b;
        const int n = 1 + (int)(rng() % (uint64_t)std::min(qdepth, 64));
        const bool shared = rng() % 2;
        Job act;   // shared activation: NB 8..20, 1..4 columns
        act.K = refgen::QK * (8 + (int)(rng() % 13));
        refgen::quant_acts_multi(act, 1 + (int)(rng() % 4));
        for (int i = 0; i < n; ++i) {
            QJob q;
            const int rows = 512 + (int)(rng() % 1537);
            if (shared) {
                const int nb = (i == 0) ? act.nb() : 8 + (int)(rng() % (uint64_t)(act.nb() - 7));
                const int cols = (i == 0) ? act.cols : 1 + (int)(rng() % (uint64_t)act.cols);
                q.jb = expert_job("s" + std::to_string(i), rows, nb, cols, &act);
                q.h.load = (i == 0);
                q.h.sel = sel;
            } else {
                q.jb = expert_job("o" + std::to_string(i), rows, 8 + (int)(rng() % 13), 1 + (int)(rng() % 4), nullptr);
                q.h.load = true;
                q.h.sel = (sel + i) & 1;
            }
            // a refused descriptor mid-queue (never the shared load every later job depends on)
            q.bad_desc = (i > 0 && rng() % 16 == 0) ? 1 : 0;
            b.jobs.push_back(std::move(q));
        }
        layout(d, b, w_base, sel);
        poison_arena(d, b.res_end);
        const uint32_t qst = q_run(d, b);
        const long bb = q_check(d, b, qst, ("batch" + std::to_string(bi)).c_str());
        bad += bb;
        for (auto & q : b.jobs) if (!q.bad_desc) results += (long)q.exp.size();
        njobs += n;
        wbytes += b.w_bytes;
        printf("  batch %3d: %2d jobs %s, %.1f MB of weights, mismatches %ld\n", bi, n, shared ? "shared" : "own   ",
               b.w_bytes / 1e6, bb);
        sel ^= 1;
    }
    printf("H5a batches=%d jobs=%ld results=%ld weight_bytes=%" PRIu64 " mismatches=%ld %s\n", batches, njobs,
           results, wbytes, bad, bad ? "FAIL" : "PASS");

    // ---- H5b: queued against one at a time, expert-shaped batches. One-at-a-time is the CSR path as the hook
    // uses it: per job its register writes, START, STATUS polling and a C2H of its results (shared: the
    // activation is uploaded once; own: per job). Queued: one H2C (descriptors + activations), Q_CTRL.START,
    // STATUS polling, one C2H of the result arena. Results are compared after the timed part.
    const struct { const char * name; int rows, nb, n; bool shared; } shapes[] = {
        {"512x8 shared", 512, 8, 16, true},    {"512x8 shared", 512, 8, 64, true},
        {"1024x8 shared", 1024, 8, 16, true},  {"2048x8 shared", 2048, 8, 16, true},
        {"2048x16 shared", 2048, 16, 16, true}, {"768x20 shared", 768, 20, 16, true},
        {"512x8 own", 512, 8, 16, false},      {"2048x8 own", 2048, 8, 8, false},
    };
    printf("H5b %d reps each (median); GB/s = weight bytes / wall time\n", reps);
    long bad_b = 0;
    for (auto & s : shapes) {
        QBatch b;
        Job act;
        act.K = s.nb * refgen::QK;
        refgen::quant_acts_multi(act, 1);
        for (int i = 0; i < s.n; ++i) {
            QJob q;
            q.jb = expert_job(s.name, s.rows, s.nb, 1, s.shared ? &act : nullptr);
            q.h.load = s.shared ? (i == 0) : true;
            q.h.sel = s.shared ? 0 : (i & 1);
            b.jobs.push_back(std::move(q));
        }
        layout(d, b, w_base, 0);
        Stats one, que, eng;
        AlignedBuf out(b.res_end - QRES);
        for (int rep = 0; rep < reps; ++rep) {
            // one at a time
            poison_arena(d, b.res_end);
            double t0 = now_us();
            for (int i = 0; i < s.n; ++i) {
                const QJob & q = b.jobs[i];
                if (q.h.load) d.h2c(q.h.act_base, b.stage.data() + (q.h.act_base - QSTAGE), refgen::act_region(q.jb).size());
                (void)run_job(d, q.h);
                d.c2h(q.h.res_base, out.p + (q.h.res_base - QRES), res_bytes(q.jb));
            }
            one.add(now_us() - t0);
            for (int i = 0; i < s.n; ++i) {
                const QJob & q = b.jobs[i];
                for (size_t k = 0; k < q.exp.size(); ++k) {
                    uint32_t got;
                    memcpy(&got, out.p + (q.h.res_base - QRES) + 4 * k, 4);
                    if (got != q.exp[k]) { ++bad_b; break; }
                }
            }
            // queued
            poison_arena(d, b.res_end);
            b.first_seq = g_seq;
            for (int i = 0; i < s.n; ++i) put_desc(b.stage.data() + 32 * i, b.jobs[i].h, g_seq + (uint32_t)i, false);
            g_seq += (uint32_t)s.n;
            t0 = now_us();
            const uint32_t qst = q_run(d, b);
            d.c2h(QRES, out.p, out.n);
            que.add(now_us() - t0);
            eng.add(d.er(CYC_TOTAL) / CLK_HZ * 1e6);
            bad_b += q_check(d, b, qst, s.name);
        }
        const double gb = (double)b.w_bytes;
        printf("  %-15s n=%2d  one-at-a-time %8.1f us (%6.0f jobs/s, %5.2f GB/s) | queued %8.1f us (%6.0f jobs/s,"
               " %5.2f GB/s) | engine %8.1f us (%5.2f GB/s) | speedup %.2fx\n",
               s.name, s.n, one.pct(0.5), s.n / one.pct(0.5) * 1e6, gb / one.pct(0.5) / 1e3, que.pct(0.5),
               s.n / que.pct(0.5) * 1e6, gb / que.pct(0.5) / 1e3, eng.pct(0.5), gb / eng.pct(0.5) / 1e3,
               one.pct(0.5) / que.pct(0.5));
    }
    printf("H5b mismatches=%ld %s\n", bad_b, bad_b ? "FAIL" : "PASS");
    return (bad || bad_b) ? 1 : 0;
}

void usage(const char * p) {
    fprintf(stderr,
            "usage: %s [-d /dev/xdma0] probe [iters] | id | refgen [seed] | stress [jobs] [seed] | bw [MiB] [calls] |"
            " queue [batches] [seed] [reps]\n",
            p);
    exit(2);
}

}  // namespace

int main(int argc, char ** argv) {
    std::string pfx = "/dev/xdma0";
    int a = 1;
    if (a + 1 < argc && !strcmp(argv[a], "-d")) { pfx = argv[a + 1]; a += 2; }
    if (a >= argc) usage(argv[0]);
    const std::string mode = argv[a++];
    auto arg = [&](int i, long long def) { return a + i < argc ? strtoll(argv[a + i], nullptr, 0) : def; };

    Dev d;
    d.open_all(pfx);
    if (mode == "probe") return mode_probe(d, (int)arg(0, 1000));  // no engine registers touched
    arm_restore_k(d.bar);
    if (mode == "id") return mode_id(d);
    if (!engine_present(d)) return 1;
    // start the sequence after the last echoed one, so a DONE left from an earlier run can never match
    g_seq = (d.er(STATUS) >> 16) + 1;
    int rc = 1;
    if (mode == "refgen") rc = mode_refgen(d, (uint64_t)arg(0, 12345));
    else if (mode == "stress") rc = mode_stress(d, (int)arg(0, 1000), (uint64_t)arg(1, 1));
    else if (mode == "bw") rc = mode_bw(d, (int)arg(0, 1024), (int)arg(1, 100));
    else if (mode == "queue") rc = mode_queue(d, (int)arg(0, 50), (uint64_t)arg(1, 7), (int)arg(2, 20));
    else usage(argv[0]);
    return rc;  // restore_k (atexit) leaves K at 1
}
