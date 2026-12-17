// SPDX-License-Identifier: GPL-3.0-only
//
// fwe_hook: FPGA row split for llama.cpp's CPU matmuls. See fwe_hook.h and docs/m1-step5.md.
//
// Device access follows host/fwe-test (docs/m1-hw-integration.md sections 3, 4 and 8): registers through an mmap of
// <dev>_user, DDR4 writes with pwrite on <dev>_h2c_0, reads with pread on <dev>_c2h_0. Never readv/preadv on the
// XDMA nodes: the driver's read_iter returns -EIOCBQUEUED for synchronous I/O and the kernel panics
// (docs/hw-library/board.md). Load the driver with poll_mode=1: in interrupt mode each H2C/C2H costs about 60 us
// and has millisecond tails under load (docs/m1-step5.md).
//
// Threads: everything runs on ggml's thread 0, with no extra thread. The box runs at its 65 W package limit (PL1)
// during decode, so an extra busy thread slows every other op (a helper-thread version measured that: commit
// acc07b6), while ggml's idle threads spin at the barrier anyway. Thread 0 starts the job (blob, H2C, START), then
// computes CPU chunks like the other threads and, between its chunks, checks for DONE once the job should be done;
// it collects the rows (C2H) there while the others keep taking chunks. Whatever is left is done after its chunks.

#include "fwe_hook.h"

#include <fcntl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#include <algorithm>
#include <cinttypes>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <mutex>
#include <string>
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
    K = 0x038, BEATS_W = 0x04C, ROWS_WR = 0x060,
};
constexpr uint32_t ID_VALUE = 0x46574531;  // "FWE1"
constexpr double CLK_HZ = 333.25e6;

// Host DDR4 map (docs/m1-hw-integration.md 3.3)
constexpr uint64_t W_REGION_END = 0x7FF00000;
constexpr uint64_t ACT_SLOT = 0x7FF00000;
constexpr uint64_t RES_SLOT = 0x7FF80000;
constexpr uint64_t RES_SLOT_BYTES = 0x40000;

// Thread 0 starts checking for DONE between its chunks once this fraction of the job's expected engine time has
// passed (FWE_ENGINE_GBPS; CYC_TOTAL on 27B slices gives 7.6 GB/s), so the first few checks find DONE.
constexpr double POLL_AT = 0.95;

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

// Per-call times in ns. Points in time are relative to t0 = thread 0 entering fwe_hook_start (after ggml's Q8_K
// barrier); the rest are durations.
//   pre      start: activation blob, H2C (only when the engine does not already hold the activation), registers
//   h2c      the H2C part of pre
//   engine   CYC_TOTAL: START to DONE as counted by the engine
//   done     point: thread 0 sees DONE
//   post     error checks and the C2H of the result rows into dst
//   rows     point: the FPGA rows are in dst
//   cpu      point: thread 0 has finished its chunk loop
//   wait     time thread 0 spends after its chunk loop until the rows are in dst: the critical-path cost
//   polls    STATUS reads
struct Call {
    uint64_t pre, h2c, engine, done, post, rows, cpu, wait, polls;
};

struct RoleStats {
    uint64_t calls = 0, act_loads = 0, rows_fpga = 0, rows_total = 0, bytes_fpga = 0, n_tensors = 0, in_loop = 0;
    Call sum{};
};

struct TraceRow {
    uint32_t slice, load, in_loop;
    Call c;
};

}  // namespace

struct fwe_slice {
    std::string name;
    const void * data = nullptr;
    int64_t ne[4] = {0, 0, 0, 0};  // registered layout: fwe_hook_find matches it exactly
    size_t nb_[4] = {0, 0, 0, 0};
    Role role = GATE;
    int64_t ne00 = 0, ne01 = 0, cpu_rows = 0, n_fpga = 0;
    uint64_t row_bytes = 0;
    int nb = 0;
    uint64_t w_base = 0, w_len = 0;
    uint64_t expect_ns = 0;  // when to start checking for DONE, after START
    uint64_t fp = 0;         // fingerprint of the FPGA rows' host bytes at upload
    uint32_t index = 0;
    uint64_t calls = 0, reloads = 0, seen_graph = 0;  // seen_graph: last graph (g.graphs) that used this weight
};

namespace {

struct State {
    std::once_flag once;  // init runs exactly once, before any thread reads g.enabled or touches the mutex
    bool enabled = false, device = false, verify = false, quiet = false;
    double share[N_ROLES] = {0, 0, 0};
    double engine_gbps = 7.6;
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
    size_t act_last_bytes = 0;     // the engine's activation half 0 holds act_blob[0, act_last_bytes)
    uint8_t * act_new = nullptr;
    uint8_t * res = nullptr;       // C2H bounce buffer
    uint8_t * stream = nullptr;    // weight repack staging
    size_t stream_bytes = 0;
    RoleStats st[N_ROLES];
    uint64_t upload_ns = 0, upload_bytes = 0, verify_rows = 0, verify_bad = 0;
    uint64_t fp_checks = 0, fp_ns = 0, fp_reloads = 0, graphs = 0;
    std::vector<TraceRow> trace;
    bool trace_started = false;  // the trace file exists with its header (flush_trace appends from then on)
    std::mutex mu;  // held from fwe_hook_graph_begin to fwe_hook_graph_end: one CPU graph at a time

    // the call in flight (thread 0 only)
    fwe_slice * cur = nullptr;
    float * cur_dst = nullptr;
    const void * cur_act = nullptr;
    bool cur_load = false, collected = false, in_loop = false;
    uint64_t t0 = 0, t_started = 0;
    Call call{};
};

State g;

void summary();

void cfg(uint32_t r, uint32_t v) {
    if (g.shadow_valid && g.shadow[r / 4] == v) return;
    g.dev.ew(r, v);
    g.shadow[r / 4] = v;
}

bool job_done(uint32_t st) { return (st & 2) && !(st & 1) && (st >> 16) == (g.seq & 0xffff); }

// FNV-1a (64-bit) over 8-byte words of [p, p + n), four independent lanes so the multiply chains overlap; n % 8 == 0.
uint64_t fnv64_words(const uint8_t * p, size_t n) {
    constexpr uint64_t PRIME = 0x100000001b3ull;
    uint64_t h[4] = {0xcbf29ce484222325ull, 0x84222325cbf29ce4ull, 0xcbf29ce484222326ull, 0x84222325cbf29ce5ull};
    size_t i = 0;
    for (; i + 32 <= n; i += 32)
        for (int l = 0; l < 4; ++l) {
            uint64_t w;
            memcpy(&w, p + i + 8 * l, 8);
            h[l] = (h[l] ^ w) * PRIME;
        }
    for (; i + 8 <= n; i += 8) {
        uint64_t w;
        memcpy(&w, p + i, 8);
        h[0] = (h[0] ^ w) * PRIME;
    }
    return ((h[0] * PRIME ^ h[1]) * PRIME ^ h[2]) * PRIME ^ h[3];
}

// Fingerprint of the FPGA rows of a slice: three 4 KiB windows (start, middle, end) of the contiguous row range
// [cpu_rows, ne01), or the whole range if it is smaller than 12 KiB. Cheap, sampled: it catches a weight rewritten
// in place, not a change confined to the unsampled bytes.
uint64_t fingerprint(const fwe_slice * s) {
    constexpr size_t WIN = 4096;
    const uint8_t * rows = (const uint8_t *)s->data + (uint64_t)s->cpu_rows * s->row_bytes;
    const size_t len = (size_t)s->n_fpga * s->row_bytes;
    if (len <= 3 * WIN) return fnv64_words(rows, len & ~(size_t)7);
    const size_t mid = (len / 2) & ~(size_t)7;
    const uint64_t a = fnv64_words(rows, WIN), b = fnv64_words(rows + mid, WIN), c = fnv64_words(rows + len - WIN, WIN);
    return (a * 0x100000001b3ull ^ b) * 0x100000001b3ull ^ c;
}

// Repack the FPGA rows of s from the host and write them to the card at s->w_base; records the fingerprint.
void upload(fwe_slice * s) {
    if (s->w_len > g.stream_bytes) {
        free(g.stream);
        g.stream_bytes = s->w_len;
        g.stream = (uint8_t *)aligned(g.stream_bytes);
    }
    const uint64_t t0 = now_ns();
    fwe_hook_repack((const uint8_t *)s->data + (uint64_t)s->cpu_rows * s->row_bytes, s->row_bytes, s->nb,
                    (int)s->n_fpga, g.stream);
    g.dev.h2c(s->w_base, g.stream, s->w_len);
    g.upload_ns += now_ns() - t0;
    g.upload_bytes += s->w_len;
    s->fp = fingerprint(s);
}

// graph_begin: a slice this graph uses whose host bytes no longer match its fingerprint is uploaded again.
void recheck(fwe_slice * s) {
    if (s->n_fpga == 0 || s->seen_graph == g.graphs) return;
    s->seen_graph = g.graphs;
    ++g.fp_checks;
    if (fingerprint(s) != s->fp) {
        if (g.fp_reloads == 0)
            fprintf(stderr, "fwe_hook: %s changed in place (fingerprint mismatch): repacking and uploading again "
                            "(further reloads are counted in the summary)\n", s->name.c_str());
        ++g.fp_reloads;
        ++s->reloads;
        upload(s);
    }
}

// DONE has been seen with STATUS st: check the job and copy its rows into dst.
void collect(uint32_t st, bool in_loop) {
    fwe_slice * s = g.cur;
    const Dev & d = g.dev;
    Call & c = g.call;
    const uint64_t t = now_ns();
    c.done = t - g.t0;
    const uint32_t errs = (st >> 2) & 0x3f;  // ERR_SPECIAL, ERR_ALIGN, ERR_INTERNAL, ERR_AXI, ERR_CFG, ERR_STRAY
    const uint32_t cyc = d.er(CYC_TOTAL), rows_wr = d.er(ROWS_WR), beats = d.er(BEATS_W);
    if (errs || rows_wr != (uint32_t)s->n_fpga || beats != s->w_len / 32)
        fail("%s: job %u STATUS %08x (error bits %02x) ROWS_WR %u (expected %" PRId64 ") BEATS_W %u (expected %" PRIu64 ")",
             s->name.c_str(), g.seq, st, errs, rows_wr, s->n_fpga, beats, s->w_len / 32);
    ++g.seq;
    c.engine = (uint64_t)(cyc / CLK_HZ * 1e9);
    const size_t nbytes = ((size_t)s->n_fpga * 4 + 31) & ~(size_t)31;
    d.c2h(RES_SLOT, g.res, nbytes);
    memcpy(g.cur_dst + s->cpu_rows, g.res, (size_t)s->n_fpga * 4);
    const uint64_t tr = now_ns();
    c.post = tr - t;
    c.rows = tr - g.t0;
    g.collected = true;
    g.in_loop = in_loop;
}

void init() {
    const char * en = getenv("FWE_ENABLE");
    g.enabled = en && atoi(en) == 1;
    if (!g.enabled) return;
    const double s = env_f("FWE_SHARE", 0.08);
    g.share[GATE] = env_f("FWE_SHARE_GATE", s);
    g.share[UP] = env_f("FWE_SHARE_UP", s);
    g.share[DOWN] = env_f("FWE_SHARE_DOWN", s);
    for (double v : g.share) if (v < 0 || v > 0.9) fail("FWE_SHARE* must be in [0, 0.9]");
    g.engine_gbps = env_f("FWE_ENGINE_GBPS", g.engine_gbps);
    if (const char * d = getenv("FWE_DEV")) g.dev_path = d;
    if (const char * t = getenv("FWE_TRACE")) g.trace_path = t;
    g.verify = env_f("FWE_VERIFY", 0) != 0;
    g.quiet = env_f("FWE_QUIET", 0) != 0;
    g.act_blob = (uint8_t *)aligned(65536);
    g.act_new = (uint8_t *)aligned(65536);
    g.res = (uint8_t *)aligned(RES_SLOT_BYTES);
    atexit(summary);
    fprintf(stderr, "fwe_hook: enabled, share gate %.4f up %.4f down %.4f, engine %.2f GB/s for polling, verify %d\n",
            g.share[GATE], g.share[UP], g.share[DOWN], g.engine_gbps, (int)g.verify);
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
    FILE * pm = fopen("/sys/module/xdma/parameters/poll_mode", "r");
    int poll = -1;
    if (pm) { if (fscanf(pm, "%d", &poll) != 1) poll = -1; fclose(pm); }
    if (poll != 1) fprintf(stderr, "fwe_hook: WARNING: xdma poll_mode is %d; every H2C/C2H costs about 60 us more\n", poll);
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

void flush_trace();

void reset_all() {
    fprintf(stderr, "fwe_hook: weights moved (model reloaded): dropping %zu slices and reloading\n", g.slices.size());
    flush_trace();  // trace rows index the slices about to be deleted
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
    const auto known = g.by_data.find(w->data);
    if (known != g.by_data.end()) { recheck(known->second); return; }
    if (g.by_name.count(w->name)) reset_all();
    if (w->ne[2] != 1 || w->ne[3] != 1 || w->ne[0] % QK || w->ne[0] / QK > NB_MAX) return;
    if (!w->buffer || !ggml_backend_buffer_is_host(w->buffer)) return;
    if (w->nb[1] != (size_t)(w->ne[0] / QK) * IQ4XS_BYTES) return;

    auto * s = new fwe_slice;
    s->name = w->name;
    s->data = w->data;
    for (int i = 0; i < 4; ++i) { s->ne[i] = w->ne[i]; s->nb_[i] = w->nb[i]; }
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
        s->expect_ns = (uint64_t)(POLL_AT * (double)s->w_len / g.engine_gbps);
        s->w_base = g.ddr_next;
        if (s->w_base + s->w_len > W_REGION_END)
            fail("%s: DDR4 weight region full (%.1f MiB used, %.1f MiB more needed)", w->name, g.ddr_next / 1048576.0,
                 s->w_len / 1048576.0);
        g.ddr_next = (s->w_base + s->w_len + 4095) & ~(uint64_t)4095;
        upload(s);
    }
    g.st[role].n_tensors++;
    g.slices.push_back(s);
    g.by_data[w->data] = s;
    g.by_name[s->name] = s;
    s->seen_graph = g.graphs;  // just uploaded: no recheck in this graph
}

// Writes the trace rows collected so far (they index g.slices, so this must run before reset_all drops the slices)
// and clears them. The first call creates the file with its header; later calls append.
void flush_trace() {
    if (g.trace_path.empty()) return;
    if (g.trace.empty() && g.trace_started) return;  // nothing new; the file already holds this run's header
    FILE * f = fopen(g.trace_path.c_str(), g.trace_started ? "a" : "w");
    if (f) {
        if (!g.trace_started)
            fprintf(f, "slice,name,rows_fpga,rows_total,load_act,in_loop,pre_ns,h2c_ns,engine_ns,done_ns,post_ns,"
                       "rows_ns,cpu_ns,wait_ns,polls\n");
        g.trace_started = true;
        {
            for (const auto & t : g.trace) {
                const fwe_slice * s = g.slices[t.slice];
                fprintf(f, "%u,%s,%" PRId64 ",%" PRId64 ",%u,%u,%" PRIu64 ",%" PRIu64 ",%" PRIu64 ",%" PRIu64 ",%" PRIu64
                           ",%" PRIu64 ",%" PRIu64 ",%" PRIu64 ",%" PRIu64 "\n",
                        t.slice, s->name.c_str(), s->n_fpga, s->ne01, t.load, t.in_loop, t.c.pre, t.c.h2c, t.c.engine,
                        t.c.done, t.c.post, t.c.rows, t.c.cpu, t.c.wait, t.c.polls);
            }
        }
        fclose(f);
    }
    g.trace.clear();
}

void summary() {
    if (!g.enabled) return;
    flush_trace();
    if (g.quiet) return;
    uint64_t tokens = 0;
    for (auto * s : g.slices) tokens = std::max(tokens, s->calls);
    fprintf(stderr, "fwe_hook summary: %zu weights, %.1f MiB of DDR4 used, upload %.1f MiB in %.2f s, "
                    "decode calls per weight (= tokens) %" PRIu64 "\n",
            g.slices.size(), g.ddr_next / 1048576.0, g.upload_bytes / 1048576.0, g.upload_ns / 1e9, tokens);
    fprintf(stderr, "  graphs %" PRIu64 ", fingerprint checks %" PRIu64 ", graph_begin %.1f us per graph, in-place reloads %" PRIu64 "\n",
            g.graphs, g.fp_checks, g.graphs ? g.fp_ns / 1e3 / (double)g.graphs : 0.0, g.fp_reloads);
    fprintf(stderr, "  %-8s %3s %7s %6s %6s | %7s %7s %7s %7s %7s %7s | %7s %7s %6s %7s\n", "role", "n", "calls",
            "share", "acts", "pre", "h2c", "engine", "done", "post", "rows", "cpu", "wait", "polls", "in_loop");
    for (int r = 0; r < N_ROLES; ++r) {
        const RoleStats & x = g.st[r];
        if (!x.calls) continue;
        const double c = (double)x.calls * 1e3;
        const Call & s = x.sum;
        fprintf(stderr, "  %-8s %3" PRIu64 " %7" PRIu64 " %6.4f %6" PRIu64 " | %7.1f %7.1f %7.1f %7.1f %7.1f %7.1f | "
                        "%7.1f %7.1f %6.2f %6.1f%%\n",
                ROLE_NAME[r], x.n_tensors, x.calls, (double)x.rows_fpga / (double)x.rows_total, x.act_loads,
                s.pre / c, s.h2c / c, s.engine / c, s.done / c, s.post / c, s.rows / c, s.cpu / c, s.wait / c,
                s.polls / (double)x.calls, 100.0 * x.in_loop / x.calls);
    }
    fprintf(stderr, "  (us per call; done, rows and cpu are times since the call started; wait = thread 0's wait for "
                    "the FPGA rows after its chunks; in_loop = calls whose rows were collected between chunks)\n");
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
    std::call_once(g.once, init);
    if (!g.enabled) return;
    g.mu.lock();
    ++g.graphs;
    const uint64_t t0 = now_ns();
    const int n = ggml_graph_n_nodes(graph);
    for (int i = 0; i < n; ++i) {
        const ggml_tensor * t = ggml_graph_node(graph, i);
        if (t->op == GGML_OP_MUL_MAT && t->src[0]) consider(t->src[0]);
    }
    g.fp_ns += now_ns() - t0;
}

// Called by the thread that called fwe_hook_graph_begin for this graph, so it is the holder of the mutex.
void fwe_hook_graph_end(struct ggml_cgraph * graph) {
    (void)graph;
    if (!g.enabled) return;
    g.mu.unlock();
}

const struct fwe_slice * fwe_hook_find(const struct ggml_tensor * src0) {
    if (!g.enabled || src0->type != GGML_TYPE_IQ4_XS) return nullptr;
    const auto it = g.by_data.find(src0->data);
    if (it == g.by_data.end()) return nullptr;
    const fwe_slice * s = it->second;
    // a view or a differently shaped tensor over the same bytes keeps its registered split: stay on the CPU
    for (int i = 0; i < 4; ++i)
        if (src0->ne[i] != s->ne[i] || src0->nb[i] != s->nb_[i]) return nullptr;
    return s;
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
    g.collected = s->n_fpga == 0;
    g.in_loop = false;
    if (s->n_fpga == 0) return;
    const Dev & d = g.dev;
    // gate and up share their input: upload only when the bytes differ from what the engine holds
    const size_t bytes = fwe_hook_act_blob(act_q8k, s->nb, g.act_new);
    g.cur_load = bytes != g.act_last_bytes || memcmp(g.act_new, g.act_blob, bytes) != 0;
    const uint64_t th = now_ns();
    if (g.cur_load) {
        std::swap(g.act_new, g.act_blob);
        g.act_last_bytes = bytes;
        d.h2c(ACT_SLOT, g.act_blob, bytes);
    }
    g.call.h2c = now_ns() - th;
    cfg(W_BASE, (uint32_t)s->w_base);
    cfg(W_LEN, (uint32_t)s->w_len);
    cfg(NB, (uint32_t)s->nb);
    cfg(GROUPS, (uint32_t)(s->n_fpga / R));
    cfg(ACT_SEL, 0);
    cfg(ACT_BASE, (uint32_t)ACT_SLOT);
    cfg(ACT_NB, (uint32_t)s->nb);
    cfg(RES_BASE, (uint32_t)RES_SLOT);
    // M2 bitstreams keep K (activation columns per job) across jobs and processes, so another host can
    // leave it above 1. Write it on every job, past the shadow cache; on an M1 bitstream 0x038 is unmapped
    // and the write is ignored.
    d.ew(K, 1u);
    d.ew(JOB_SEQ, g.seq);
    d.ew(CTRL, g.cur_load ? 3u : 1u);
    g.shadow_valid = true;
    g.t_started = now_ns();
    g.call.pre = g.t_started - g.t0;
}

void fwe_hook_poll(const struct fwe_slice * cs) {
    (void)cs;
    if (g.collected || now_ns() - g.t_started < g.cur->expect_ns) return;
    const uint32_t st = g.dev.er(STATUS);
    ++g.call.polls;
    if (job_done(st)) collect(st, true);
}

void fwe_hook_finish(const struct fwe_slice * cs) {
    fwe_slice * s = const_cast<fwe_slice *>(cs);
    const uint64_t t2 = now_ns();
    Call & c = g.call;
    c.cpu = t2 - g.t0;
    if (!g.collected) {
        uint32_t st;
        for (;;) {
            st = g.dev.er(STATUS);
            ++c.polls;
            if (job_done(st)) break;
            if (now_ns() - t2 > 2000000000ull)
                fail("%s: job %u timed out, STATUS %08x. The engine may be hung: recover by reprogramming over JTAG "
                     "(docs/m1-hw-integration.md section 4), not with the DDR4 reset.", s->name.c_str(), g.seq, st);
        }
        collect(st, false);
        c.wait = now_ns() - t2;
    }
    if (s->n_fpga > 0 && g.verify) {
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
    RoleStats & x = g.st[s->role];
    x.calls++;
    s->calls++;
    x.act_loads += g.cur_load;
    x.rows_fpga += (uint64_t)s->n_fpga;
    x.rows_total += (uint64_t)s->ne01;
    x.bytes_fpga += s->w_len;
    x.in_loop += g.in_loop;
    x.sum.pre += c.pre; x.sum.h2c += c.h2c; x.sum.engine += c.engine; x.sum.done += c.done; x.sum.post += c.post;
    x.sum.rows += c.rows; x.sum.cpu += c.cpu; x.sum.wait += c.wait; x.sum.polls += c.polls;
    if (!g.trace_path.empty() && g.trace.size() < 2000000)
        g.trace.push_back({s->index, (uint32_t)g.cur_load, (uint32_t)g.in_loop, c});
}

}  // extern "C"
