// SPDX-License-Identifier: GPL-3.0-only
//
// fwe_hook: FPGA row split for llama.cpp's CPU matmuls. See fwe_hook.h and docs/m1-step5.md.
//
// Device access follows host/fwe-test (docs/m1-hw-integration.md sections 3, 4 and 8): registers through an mmap of
// <dev>_user, DDR4 writes with pwrite on <dev>_h2c_0, reads with pread on <dev>_c2h_0. Never readv/preadv on the
// XDMA nodes: the driver's read_iter returns -EIOCBQUEUED for synchronous I/O and the kernel panics
// (docs/hw-library/board.md).
//
// Threads: ggml's thread 0 builds the activation blob and hands the call to a helper thread, then computes CPU rows
// like every other thread. The helper uploads the activation, starts the engine, polls for DONE, checks it and
// copies the result rows into dst. Thread 0 waits for the helper only after its CPU rows, so the H2C, the engine
// and the C2H all overlap the CPU's work.

#include "fwe_hook.h"

#include <fcntl.h>
#include <pthread.h>
#include <sched.h>
#include <immintrin.h>
#include <linux/futex.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cinttypes>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

#include "ggml-backend.h"
#include "ggml.h"

extern "C" void ggml_vec_dot_iq4_xs_q8_K(int n, float * s, size_t bs, const void * vx, size_t bx, const void * vy,
                                         size_t by, int nrc);

namespace {

constexpr int QK = 256;
constexpr int IQ4XS_BYTES = 136;
constexpr int Q8K_BYTES = 292;  // block_q8_K: float d, int8 qs[256], int16 bsums[16]
constexpr int R = 4;
constexpr int NB_MAX = 128;

constexpr uint32_t ENG = 0x6000;
enum Reg : uint32_t {
    ID = 0x000, CTRL = 0x008, STATUS = 0x00C, W_BASE = 0x010, W_LEN = 0x014, NB = 0x018, GROUPS = 0x01C,
    ACT_SEL = 0x020, ACT_BASE = 0x024, ACT_NB = 0x028, RES_BASE = 0x02C, JOB_SEQ = 0x030, CYC_TOTAL = 0x040,
    BEATS_W = 0x04C, ROWS_WR = 0x060,
};
constexpr uint32_t ID_VALUE = 0x46574531;  // "FWE1"
constexpr double CLK_HZ = 333.25e6;

// Host DDR4 map (docs/m1-hw-integration.md 3.3)
constexpr uint64_t W_REGION_END = 0x7FF00000;
constexpr uint64_t ACT_SLOT = 0x7FF00000;
constexpr uint64_t RES_SLOT = 0x7FF80000;
constexpr uint64_t RES_SLOT_BYTES = 0x40000;

// The helper spins this long (FWE_SPIN_MS) for the next call before it sleeps on a futex. A sleeping helper costs the
// next call a futex wake-up on an idle core, measured at up to about 1 ms, so the default spans a whole token.
constexpr double HELPER_SPIN_MS_DEFAULT = 200;

[[noreturn]] void fail(const char * fmt, ...) __attribute__((format(printf, 1, 2)));
void fail(const char * fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "fwe_hook: FATAL: ");
    vfprintf(stderr, fmt, ap);
    fprintf(stderr, "\n");
    va_end(ap);
    abort();
}

uint64_t now_ns() {
    timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

double env_f(const char * name, double def) {
    const char * v = getenv(name);
    return v && *v ? atof(v) : def;
}

void * aligned(size_t n) {
    void * p = aligned_alloc(4096, (n + 4095) & ~(size_t)4095);
    if (!p) fail("out of memory (%zu bytes)", n);
    return p;
}

struct Dev {
    int fu = -1, fh = -1, fc = -1;
    volatile uint32_t * bar = nullptr;

    void open_all(const std::string & pfx) {
        fu = open((pfx + "_user").c_str(), O_RDWR | O_SYNC);
        fh = open((pfx + "_h2c_0").c_str(), O_WRONLY);
        fc = open((pfx + "_c2h_0").c_str(), O_RDONLY);
        if (fu < 0 || fh < 0 || fc < 0) fail("cannot open %s_{user,h2c_0,c2h_0} (root needed?)", pfx.c_str());
        void * m = mmap(nullptr, 32768, PROT_READ | PROT_WRITE, MAP_SHARED, fu, 0);
        if (m == MAP_FAILED) fail("mmap of %s_user failed", pfx.c_str());
        bar = (volatile uint32_t *)m;
    }
    uint32_t er(uint32_t r) const { return bar[(ENG + r) / 4]; }
    void ew(uint32_t r, uint32_t v) const { bar[(ENG + r) / 4] = v; }
    void h2c(uint64_t addr, const void * buf, size_t n) const {
        const uint8_t * p = (const uint8_t *)buf;
        while (n) {
            const size_t c = std::min(n, (size_t)0x40000000);
            const ssize_t r = pwrite(fh, p, c, (off_t)addr);
            if (r != (ssize_t)c) fail("h2c %zu bytes at 0x%" PRIx64 " returned %zd", c, addr, r);
            p += c; addr += c; n -= c;
        }
    }
    void c2h(uint64_t addr, void * buf, size_t n) const {
        const ssize_t r = pread(fc, buf, n, (off_t)addr);
        if (r != (ssize_t)n) fail("c2h %zu bytes at 0x%" PRIx64 " returned %zd", n, addr, r);
    }
};

enum Role { GATE = 0, UP = 1, DOWN = 2, N_ROLES = 3 };
const char * const ROLE_NAME[N_ROLES] = {"ffn_gate", "ffn_up", "ffn_down"};

// Per-call times, all relative to t0 = thread 0 entering fwe_hook_start (after ggml's Q8_K barrier):
//   handoff  t0 -> helper picks the call up
//   h2c      activation upload (0 when the engine already holds the same activation)
//   start    register writes and START, plus one STATUS read that cannot pass the posted writes
//   engine   CYC_TOTAL (START to DONE, measured by the engine)
//   done     helper sees DONE (t_done)
//   post     error checks and the C2H of the result rows into dst (t_rows)
//   cpu      thread 0 finishes its CPU rows (t_cpu)
//   wait     thread 0 waits for the helper after its CPU rows: the critical-path cost of the FPGA
struct Call {
    uint64_t handoff, h2c, start, engine, done, post, rows, cpu, wait;
};

struct RoleStats {
    uint64_t calls = 0, act_loads = 0, rows_fpga = 0, rows_total = 0, bytes_fpga = 0, n_tensors = 0, waited = 0;
    Call sum{};
};

struct TraceRow {
    uint32_t slice, load;
    Call c;
};

}  // namespace

struct fwe_slice {
    std::string name;
    const void * data = nullptr;
    Role role = GATE;
    int64_t ne00 = 0, ne01 = 0, cpu_rows = 0, n_fpga = 0;
    uint64_t row_bytes = 0;
    int nb = 0;
    uint64_t w_base = 0, w_len = 0;
    uint32_t index = 0;
    uint64_t calls = 0;
};

namespace {

struct State {
    bool init = false, enabled = false, device = false, verify = false, quiet = false;
    double share[N_ROLES] = {0, 0, 0};
    std::string dev_path = "/dev/xdma0", trace_path;
    Dev dev;
    uint32_t seq = 1;
    uint32_t shadow[0x40 / 4] = {};  // last value written to each config register
    bool shadow_valid = false;
    uint64_t ddr_next = 0;
    std::unordered_map<const void *, fwe_slice *> by_data;
    std::map<std::string, fwe_slice *> by_name;
    std::vector<fwe_slice *> slices;
    uint8_t * act_blob = nullptr;  // activation in the DDR4 layout of m1-hw-integration 3.1
    uint8_t * act_last = nullptr;  // copy of what the engine's activation half 0 holds
    size_t act_last_bytes = 0;
    uint8_t * res = nullptr;       // C2H bounce buffer
    uint8_t * stream = nullptr;    // weight repack staging
    size_t stream_bytes = 0;
    RoleStats st[N_ROLES];
    uint64_t upload_ns = 0, upload_bytes = 0, verify_rows = 0, verify_bad = 0, helper_sleeps = 0;
    uint64_t spin_ns = 0;
    int helper_cpu = -1;
    int diag = 0;
    bool diag_loaded[2] = {false, false};  // FWE_DIAG: 1 nodma, 2 noengine, 3 nopoll (timing diagnostics; results are wrong)
    std::vector<TraceRow> trace;

    // the call in flight (written by thread 0 before req is bumped, read by the helper after)
    fwe_slice * cur = nullptr;
    float * cur_dst = nullptr;
    const void * cur_act = nullptr;
    size_t cur_bytes = 0;
    bool cur_load = false;
    uint64_t t0 = 0;
    Call call{};  // filled by the helper (before done is bumped) and thread 0
    std::atomic<uint32_t> req{0}, done{0}, sleeping{0};
};

State g;

void summary();

void cfg(uint32_t r, uint32_t v) {
    if (g.shadow_valid && g.shadow[r / 4] == v) return;
    g.dev.ew(r, v);
    g.shadow[r / 4] = v;
}

long futex(std::atomic<uint32_t> * w, int op, uint32_t v) {
    return syscall(SYS_futex, reinterpret_cast<uint32_t *>(w), op, v, nullptr, nullptr, 0);
}

// One FPGA call, on the helper thread.
void run_call() {
    fwe_slice * s = g.cur;
    const Dev & d = g.dev;
    Call & c = g.call;
    uint64_t t = now_ns();
    c.handoff = t - g.t0;
    // nodma keeps one resident activation per size in its own half, loaded once
    const int sel = g.diag == 1 ? (s->nb > NB_MAX / 2 ? 1 : 0) : 0;
    const uint64_t act_base = ACT_SLOT + (uint64_t)sel * 0x10000;
    bool load = g.cur_load;
    if (g.diag == 1) { load = !g.diag_loaded[sel]; g.diag_loaded[sel] = true; }
    if (load) d.h2c(act_base, g.act_blob, g.cur_bytes);
    const uint64_t th = now_ns();
    c.h2c = th - t;
    if (g.diag == 2) {  // noengine: DMA only
        c.start = 0;
        t = now_ns();
        c.done = t - g.t0;
        const size_t nb2 = ((size_t)s->n_fpga * 4 + 31) & ~(size_t)31;
        d.c2h(RES_SLOT, g.res, nb2);
        memcpy(g.cur_dst + s->cpu_rows, g.res, (size_t)s->n_fpga * 4);
        const uint64_t tr2 = now_ns();
        c.post = tr2 - t;
        c.rows = tr2 - g.t0;
        return;
    }
    cfg(W_BASE, (uint32_t)s->w_base);
    cfg(W_LEN, (uint32_t)s->w_len);
    cfg(NB, (uint32_t)s->nb);
    cfg(GROUPS, (uint32_t)(s->n_fpga / R));
    cfg(ACT_SEL, (uint32_t)sel);
    cfg(ACT_BASE, (uint32_t)act_base);
    cfg(ACT_NB, (uint32_t)s->nb);
    cfg(RES_BASE, (uint32_t)RES_SLOT);
    d.ew(JOB_SEQ, g.seq);
    d.ew(CTRL, load ? 3u : 1u);
    g.shadow_valid = true;
    uint32_t st = d.er(STATUS);  // a read does not pass posted writes: returns once START has reached the card
    const uint64_t ts = now_ns();
    c.start = ts - th;
    if (g.diag == 3) {  // nopoll: wait out the expected engine time on the CPU clock first
        const uint64_t until = ts + (uint64_t)(s->w_len / 7.0) + 30000;
        while (now_ns() < until) _mm_pause();
        st = d.er(STATUS);
    }
    for (;;) {
        if ((st & 2) && !(st & 1) && (st >> 16) == (g.seq & 0xffff)) break;
        if (now_ns() - ts > 2000000000ull)
            fail("%s: job %u timed out, STATUS %08x. The engine may be hung: recover by reprogramming over JTAG "
                 "(docs/m1-hw-integration.md section 4), not with the DDR4 reset.", s->name.c_str(), g.seq, st);
        _mm_pause();
        st = d.er(STATUS);
    }
    t = now_ns();
    c.done = t - g.t0;
    const uint32_t errs = (st >> 2) & 0x3f;  // ERR_SPECIAL, ERR_ALIGN, ERR_INTERNAL, ERR_AXI, ERR_CFG, ERR_STRAY
    const uint32_t cyc = d.er(CYC_TOTAL), rows_wr = d.er(ROWS_WR), beats = d.er(BEATS_W);
    if (errs || rows_wr != (uint32_t)s->n_fpga || beats != s->w_len / 32)
        fail("%s: job %u STATUS %08x (error bits %02x) ROWS_WR %u (expected %" PRId64 ") BEATS_W %u (expected %" PRIu64 ")",
             s->name.c_str(), g.seq, st, errs, rows_wr, s->n_fpga, beats, s->w_len / 32);
    ++g.seq;
    c.engine = (uint64_t)(cyc / CLK_HZ * 1e9);
    if (g.diag != 1) {
        const size_t nbytes = ((size_t)s->n_fpga * 4 + 31) & ~(size_t)31;
        d.c2h(RES_SLOT, g.res, nbytes);
        memcpy(g.cur_dst + s->cpu_rows, g.res, (size_t)s->n_fpga * 4);
    }
    const uint64_t tr = now_ns();
    c.post = tr - t;
    c.rows = tr - g.t0;
}

void helper_main() {
    if (g.helper_cpu >= 0) {
        cpu_set_t set;
        CPU_ZERO(&set);
        CPU_SET(g.helper_cpu, &set);
        if (pthread_setaffinity_np(pthread_self(), sizeof(set), &set) != 0) fail("cannot pin the helper to CPU %d", g.helper_cpu);
    }
    uint32_t seen = 0;
    for (;;) {
        uint64_t t = now_ns();
        uint32_t r;
        while ((r = g.req.load(std::memory_order_acquire)) == seen) {
            if (now_ns() - t < g.spin_ns) { _mm_pause(); continue; }
            g.sleeping.store(1, std::memory_order_seq_cst);
            if (g.req.load(std::memory_order_seq_cst) == seen) {
                ++g.helper_sleeps;
                futex(&g.req, FUTEX_WAIT_PRIVATE, seen);
            }
            g.sleeping.store(0, std::memory_order_relaxed);
            t = now_ns();  // woken (by a call or by a starting graph): spin again
        }
        seen = r;
        run_call();
        g.done.store(seen, std::memory_order_release);
    }
}

void init_once() {
    if (g.init) return;
    g.init = true;
    const char * en = getenv("FWE_ENABLE");
    g.enabled = en && atoi(en) == 1;
    if (!g.enabled) return;
    const double s = env_f("FWE_SHARE", 0.11);
    g.share[GATE] = env_f("FWE_SHARE_GATE", s);
    g.share[UP] = env_f("FWE_SHARE_UP", s);
    g.share[DOWN] = env_f("FWE_SHARE_DOWN", s);
    for (double v : g.share) if (v < 0 || v > 0.9) fail("FWE_SHARE* must be in [0, 0.9]");
    if (const char * d = getenv("FWE_DEV")) g.dev_path = d;
    if (const char * t = getenv("FWE_TRACE")) g.trace_path = t;
    g.verify = env_f("FWE_VERIFY", 0) != 0;
    g.quiet = env_f("FWE_QUIET", 0) != 0;
    g.spin_ns = (uint64_t)(env_f("FWE_SPIN_MS", HELPER_SPIN_MS_DEFAULT) * 1e6);
    g.helper_cpu = (int)env_f("FWE_HELPER_CPU", -1);
    if (const char * dg = getenv("FWE_DIAG")) {
        g.diag = !strcmp(dg, "nodma") ? 1 : !strcmp(dg, "noengine") ? 2 : !strcmp(dg, "nopoll") ? 3 : 0;
        if (!g.diag) fail("FWE_DIAG must be nodma, noengine or nopoll");
        fprintf(stderr, "fwe_hook: DIAGNOSTIC MODE %s: FPGA rows are NOT valid, outputs will differ\n", dg);
    }
    g.act_blob = (uint8_t *)aligned(65536);
    g.act_last = (uint8_t *)aligned(65536);
    g.res = (uint8_t *)aligned(RES_SLOT_BYTES);
    atexit(summary);
    fprintf(stderr, "fwe_hook: enabled, share gate %.4f up %.4f down %.4f, verify %d, helper spin %.0f ms, helper cpu %d\n",
            g.share[GATE], g.share[UP], g.share[DOWN], (int)g.verify, g.spin_ns / 1e6, g.helper_cpu);
}

void open_device() {
    if (g.device) return;
    g.dev.open_all(g.dev_path);
    const uint32_t id = g.dev.er(ID);
    if (id != ID_VALUE) fail("engine ID at BAR0+0x%x is %08x, expected %08x", ENG, id, ID_VALUE);
    const uint32_t st = g.dev.er(STATUS);
    if (st & 1) fail("engine busy at open (STATUS %08x)", st);
    g.seq = (st >> 16) + 1;  // never match a DONE left from an earlier run
    g.shadow_valid = false;
    g.device = true;
    std::thread(helper_main).detach();
}

bool role_of(const char * name, Role & role) {
    // blk.<n>.ffn_{gate,up,down}.weight
    if (strncmp(name, "blk.", 4) != 0) return false;
    const char * p = name + 4;
    if (*p < '0' || *p > '9') return false;
    while (*p >= '0' && *p <= '9') ++p;
    if (!strcmp(p, ".ffn_gate.weight")) { role = GATE; return true; }
    if (!strcmp(p, ".ffn_up.weight")) { role = UP; return true; }
    if (!strcmp(p, ".ffn_down.weight")) { role = DOWN; return true; }
    return false;
}

void reset_all() {
    fprintf(stderr, "fwe_hook: weights moved (model reloaded): dropping %zu slices and reloading\n", g.slices.size());
    for (auto * s : g.slices) delete s;
    g.slices.clear();
    g.by_data.clear();
    g.by_name.clear();
    g.ddr_next = 0;
    g.act_last_bytes = 0;
}

void consider(const ggml_tensor * w) {
    if (w->type != GGML_TYPE_IQ4_XS) return;
    Role role;
    if (!role_of(w->name, role)) return;
    if (g.by_data.count(w->data)) return;
    if (g.by_name.count(w->name)) reset_all();
    if (w->ne[2] != 1 || w->ne[3] != 1 || w->ne[0] % QK || w->ne[0] / QK > NB_MAX) return;
    if (!w->buffer || !ggml_backend_buffer_is_host(w->buffer)) return;
    if (w->nb[1] != (size_t)(w->ne[0] / QK) * IQ4XS_BYTES) return;

    auto * s = new fwe_slice;
    s->name = w->name;
    s->data = w->data;
    s->role = role;
    s->ne00 = w->ne[0];
    s->ne01 = w->ne[1];
    s->nb = (int)(w->ne[0] / QK);
    s->row_bytes = w->nb[1];
    s->n_fpga = ((int64_t)(g.share[role] * (double)s->ne01) / R) * R;
    s->cpu_rows = s->ne01 - s->n_fpga;
    s->index = (uint32_t)g.slices.size();
    if (s->n_fpga > 0) {
        open_device();
        if ((uint64_t)s->n_fpga * 4 > RES_SLOT_BYTES) fail("%s: %" PRId64 " rows do not fit the result slot", w->name, s->n_fpga);
        s->w_len = (uint64_t)(s->n_fpga / R) * R * s->nb * IQ4XS_BYTES;
        s->w_base = g.ddr_next;
        if (s->w_base + s->w_len > W_REGION_END)
            fail("%s: DDR4 weight region full (%.1f MiB used, %.1f MiB more needed)", w->name, g.ddr_next / 1048576.0,
                 s->w_len / 1048576.0);
        g.ddr_next = (s->w_base + s->w_len + 4095) & ~(uint64_t)4095;
        if (s->w_len > g.stream_bytes) {
            free(g.stream);
            g.stream_bytes = s->w_len;
            g.stream = (uint8_t *)aligned(g.stream_bytes);
        }
        const uint64_t t0 = now_ns();
        fwe_hook_repack((const uint8_t *)w->data + (uint64_t)s->cpu_rows * s->row_bytes, s->row_bytes, s->nb,
                        (int)s->n_fpga, g.stream);
        g.dev.h2c(s->w_base, g.stream, s->w_len);
        g.upload_ns += now_ns() - t0;
        g.upload_bytes += s->w_len;
    }
    g.st[role].n_tensors++;
    g.slices.push_back(s);
    g.by_data[w->data] = s;
    g.by_name[s->name] = s;
}

void summary() {
    if (!g.enabled) return;
    if (!g.trace_path.empty()) {
        FILE * f = fopen(g.trace_path.c_str(), "w");
        if (f) {
            fprintf(f, "slice,name,rows_fpga,rows_total,load_act,handoff_ns,h2c_ns,start_ns,engine_ns,done_ns,post_ns,"
                       "rows_ns,cpu_ns,wait_ns\n");
            for (const auto & t : g.trace) {
                const fwe_slice * s = g.slices[t.slice];
                fprintf(f, "%u,%s,%" PRId64 ",%" PRId64 ",%u,%" PRIu64 ",%" PRIu64 ",%" PRIu64 ",%" PRIu64 ",%" PRIu64
                           ",%" PRIu64 ",%" PRIu64 ",%" PRIu64 ",%" PRIu64 "\n",
                        t.slice, s->name.c_str(), s->n_fpga, s->ne01, t.load, t.c.handoff, t.c.h2c, t.c.start,
                        t.c.engine, t.c.done, t.c.post, t.c.rows, t.c.cpu, t.c.wait);
            }
            fclose(f);
        }
    }
    if (g.quiet) return;
    uint64_t tokens = 0;
    for (auto * s : g.slices) tokens = std::max(tokens, s->calls);
    fprintf(stderr, "fwe_hook summary: %zu weights, %.1f MiB of DDR4 used, upload %.1f MiB in %.2f s, "
                    "decode calls per weight (= tokens) %" PRIu64 ", helper sleeps %" PRIu64 "\n",
            g.slices.size(), g.ddr_next / 1048576.0, g.upload_bytes / 1048576.0, g.upload_ns / 1e9, tokens,
            g.helper_sleeps);
    fprintf(stderr, "  %-8s %3s %7s %6s %6s | %8s %8s %8s %8s %8s %8s %8s | %8s %8s %7s\n", "role", "n", "calls",
            "share", "acts", "handoff", "h2c", "start", "engine", "done", "post", "rows", "cpu", "wait", "waited");
    for (int r = 0; r < N_ROLES; ++r) {
        const RoleStats & x = g.st[r];
        if (!x.calls) continue;
        const double c = (double)x.calls * 1e3;
        const Call & s = x.sum;
        fprintf(stderr, "  %-8s %3" PRIu64 " %7" PRIu64 " %6.4f %6" PRIu64 " | %8.1f %8.1f %8.1f %8.1f %8.1f %8.1f %8.1f | "
                        "%8.1f %8.1f %6.1f%%\n",
                ROLE_NAME[r], x.n_tensors, x.calls, (double)x.rows_fpga / (double)x.rows_total, x.act_loads,
                s.handoff / c, s.h2c / c, s.start / c, s.engine / c, s.done / c, s.post / c, s.rows / c, s.cpu / c,
                s.wait / c, 100.0 * x.waited / x.calls);
    }
    fprintf(stderr, "  (us per call from thread 0's start; done/rows/cpu are times since start, wait is thread 0's "
                    "wait for the FPGA rows after its CPU rows; waited = calls with wait > 2 us)\n");
    if (g.verify) fprintf(stderr, "  verify: %" PRIu64 " rows compared, %" PRIu64 " mismatches\n", g.verify_rows, g.verify_bad);
}

}  // namespace

extern "C" {

void fwe_hook_repack(const uint8_t * rows, uint64_t row_bytes, int nb, int n_rows, uint8_t * out) {
    for (int grp = 0; grp < n_rows / R; ++grp)
        for (int j = 0; j < nb; ++j)
            for (int r = 0; r < R; ++r) {
                memcpy(out, rows + (uint64_t)(grp * R + r) * row_bytes + (uint64_t)j * IQ4XS_BYTES, IQ4XS_BYTES);
                out += IQ4XS_BYTES;
            }
}

size_t fwe_hook_act_blob(const void * act_q8k, int nb, uint8_t * out) {
    const uint8_t * a = (const uint8_t *)act_q8k;
    const size_t bytes = ((size_t)8 * nb + (nb + 7) / 8) * 32;
    memset(out + (size_t)256 * nb, 0, bytes - (size_t)256 * nb);
    for (int j = 0; j < nb; ++j) {
        memcpy(out + (size_t)256 * j, a + (size_t)j * Q8K_BYTES + 4, 256);
        memcpy(out + (size_t)256 * nb + 4 * j, a + (size_t)j * Q8K_BYTES, 4);
    }
    return bytes;
}

void fwe_hook_graph_begin(struct ggml_cgraph * graph) {
    init_once();
    if (!g.enabled) return;
    // a CPU graph is starting: get a sleeping helper spinning again before its first FPGA call
    if (g.device && g.sleeping.load(std::memory_order_seq_cst)) futex(&g.req, FUTEX_WAKE_PRIVATE, 1);
    const int n = ggml_graph_n_nodes(graph);
    for (int i = 0; i < n; ++i) {
        const ggml_tensor * t = ggml_graph_node(graph, i);
        if (t->op == GGML_OP_MUL_MAT && t->src[0]) consider(t->src[0]);
    }
}

const struct fwe_slice * fwe_hook_find(const struct ggml_tensor * src0) {
    if (!g.enabled || src0->type != GGML_TYPE_IQ4_XS) return nullptr;
    const auto it = g.by_data.find(src0->data);
    return it == g.by_data.end() ? nullptr : it->second;
}

int64_t fwe_hook_cpu_rows(const struct fwe_slice * s) { return s->cpu_rows; }

void fwe_hook_start(const struct fwe_slice * cs, const void * act_q8k, float * dst) {
    fwe_slice * s = const_cast<fwe_slice *>(cs);
    g.t0 = now_ns();
    g.call = Call{};
    g.cur = s;
    g.cur_dst = dst;
    g.cur_act = act_q8k;
    g.cur_load = false;
    if (s->n_fpga == 0) return;
    g.cur_bytes = fwe_hook_act_blob(act_q8k, s->nb, g.act_blob);
    // gate and up share their input: reload only when the bytes differ from what the engine holds
    g.cur_load = g.cur_bytes != g.act_last_bytes || memcmp(g.act_blob, g.act_last, g.cur_bytes) != 0;
    if (g.cur_load) {
        memcpy(g.act_last, g.act_blob, g.cur_bytes);
        g.act_last_bytes = g.cur_bytes;
    }
    const uint32_t r = g.req.load(std::memory_order_relaxed) + 1;
    g.req.store(r, std::memory_order_seq_cst);
    if (g.sleeping.load(std::memory_order_seq_cst)) futex(&g.req, FUTEX_WAKE_PRIVATE, 1);
}

void fwe_hook_finish(const struct fwe_slice * cs) {
    fwe_slice * s = const_cast<fwe_slice *>(cs);
    const uint64_t t2 = now_ns();
    Call & c = g.call;
    c.cpu = t2 - g.t0;
    if (s->n_fpga > 0) {
        const uint32_t r = g.req.load(std::memory_order_relaxed);
        while (g.done.load(std::memory_order_acquire) != r) _mm_pause();
        c.wait = now_ns() - t2;
        if (g.verify) {
            for (int64_t i = 0; i < s->n_fpga; ++i) {
                float ref;
                ggml_vec_dot_iq4_xs_q8_K((int)s->ne00, &ref, 0,
                                         (const uint8_t *)s->data + (uint64_t)(s->cpu_rows + i) * s->row_bytes, 0,
                                         g.cur_act, 0, 1);
                uint32_t a, b;
                memcpy(&a, &ref, 4);
                memcpy(&b, g.cur_dst + s->cpu_rows + i, 4);
                ++g.verify_rows;
                if (a != b) {
                    if (g.verify_bad < 10)
                        fprintf(stderr, "fwe_hook: VERIFY %s row %" PRId64 ": fpga %08x cpu %08x\n", s->name.c_str(),
                                s->cpu_rows + i, b, a);
                    ++g.verify_bad;
                }
            }
        }
    }
    RoleStats & x = g.st[s->role];
    x.calls++;
    s->calls++;
    x.act_loads += g.cur_load;
    x.rows_fpga += (uint64_t)s->n_fpga;
    x.rows_total += (uint64_t)s->ne01;
    x.bytes_fpga += s->w_len;
    x.waited += c.wait > 2000;
    x.sum.handoff += c.handoff; x.sum.h2c += c.h2c; x.sum.start += c.start; x.sum.engine += c.engine;
    x.sum.done += c.done; x.sum.post += c.post; x.sum.rows += c.rows; x.sum.cpu += c.cpu; x.sum.wait += c.wait;
    if (!g.trace_path.empty() && g.trace.size() < 2000000) g.trace.push_back({s->index, (uint32_t)g.cur_load, c});
}

}  // extern "C"
