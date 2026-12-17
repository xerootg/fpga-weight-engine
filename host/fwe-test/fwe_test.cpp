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
    return c;
}

void print_counters(const char * tag, const HwJob & j, const Counters & c) {
    const double gbs = c.cyc_w ? (double)j.w_len / (c.cyc_w / CLK_HZ) / 1e9 : 0;
    printf("  %-14s nb=%3u groups=%5u load=%d sel=%d  W %.2f GB/s  beats/cyc %.3f  stall_ddr %u stall_out %u "
           "rd_lat %u outst %u act %u drain %u total %u cyc  wall %.1f us\n",
           tag, j.nb, j.groups, j.load, j.sel, gbs, c.cyc_w ? (double)c.beats / c.cyc_w : 0.0, c.stall_ddr,
           c.stall_out, c.rd_lat, c.outst, c.act, c.drain, c.total, c.wall_us);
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
    printf("free-running counter: about %.1f MHz (over a 1 ms sleep)\n", (double)(uint32_t)(f1 - f0) / 1e3);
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

void usage(const char * p) {
    fprintf(stderr,
            "usage: %s [-d /dev/xdma0] probe [iters] | id | refgen [seed] | stress [jobs] [seed] | bw [MiB] [calls]\n",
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
    else usage(argv[0]);
    return rc;  // restore_k (atexit) leaves K at 1
}
