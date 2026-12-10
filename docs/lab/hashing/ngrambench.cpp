// ngrambench: cost of n-gram draft lookup on the CPU as context grows.
// Reads real token ids (int32) and tiles them to the target length with a per-copy offset so that
// tiled copies do not match each other (worst case for a scan: no early hit).
// Methods: (a) llama.cpp ngram-simple style backward linear scan, (b) rolling-hash table
// (n-gram hash -> last position), incremental insert per token. GPL-3.0-only.
#include <chrono>
#include <cstdio>
#include <cstdint>
#include <cstdlib>
#include <unordered_map>
#include <vector>

using clk = std::chrono::steady_clock;

static size_t scan(const std::vector<int32_t> & t, size_t cur, int n) {
    // pattern = t[cur-n .. cur), search backwards from cur-n-1
    for (size_t j = cur - n - 1; j > 0; --j) {
        bool m = true;
        for (int k = 0; k < n; ++k) if (t[j + k] != t[cur - n + k]) { m = false; break; }
        if (m) return j;
    }
    return 0;
}

static inline uint64_t hng(const int32_t * p, int n) {
    uint64_t h = 1469598103934665603ull;
    for (int k = 0; k < n; ++k) { h ^= (uint32_t) p[k]; h *= 1099511628211ull; }
    return h;
}

int main(int argc, char ** argv) {
    if (argc < 2) { fprintf(stderr, "usage: ngrambench tokens.i32\n"); return 1; }
    FILE * f = fopen(argv[1], "rb");
    std::vector<int32_t> base;
    int32_t x;
    while (fread(&x, 4, 1, f) == 1) base.push_back(x);
    fclose(f);
    const int n = 4;
    printf("ctx,scan_hit_us,scan_miss_us,hash_insert_ns,hash_lookup_ns,hit_rate\n");
    for (size_t L : {8192ul, 32768ul, 131072ul, 524288ul, 2097152ul}) {
        std::vector<int32_t> t(L);
        for (size_t i = 0; i < L; ++i) t[i] = base[i % base.size()] + (int32_t) (i / base.size()) * 1000003;
        // (a) scan: 200 query points near the end; time hits and misses separately
        double hit_us = 0, miss_us = 0; int nh = 0, nm = 0;
        for (int q = 0; q < 200; ++q) {
            size_t cur = L - 1 - q * 37;
            auto t0 = clk::now();
            size_t r = scan(t, cur, n);
            double us = std::chrono::duration<double, std::micro>(clk::now() - t0).count();
            if (r) { hit_us += us; nh++; } else { miss_us += us; nm++; }
        }
        // (b) hash table built incrementally
        std::unordered_map<uint64_t, uint32_t> hm; hm.reserve(L * 2);
        auto t0 = clk::now();
        for (size_t i = n; i <= L; ++i) hm[hng(&t[i - n], n)] = (uint32_t) i;
        double ins_ns = std::chrono::duration<double, std::nano>(clk::now() - t0).count() / (L - n);
        size_t hits = 0; volatile uint32_t sink = 0;
        t0 = clk::now();
        const int Q = 100000;
        for (int q = 0; q < Q; ++q) {
            size_t cur = n + (size_t) (((uint64_t) q * 2654435761u) % (L - n));
            auto it = hm.find(hng(&t[cur - n], n));
            if (it != hm.end() && it->second != cur) { hits++; sink += it->second; }
        }
        double lk_ns = std::chrono::duration<double, std::nano>(clk::now() - t0).count() / Q;
        printf("%zu,%.2f,%.2f,%.1f,%.1f,%.3f\n", L, nh ? hit_us / nh : 0.0, nm ? miss_us / nm : 0.0, ins_ns, lk_ns,
               (double) hits / Q);
        fflush(stdout);
    }
    return 0;
}
