// SPDX-License-Identifier: GPL-3.0-only
//
// Host-only unit test for fwe_hook's data formats against refgen (the code that produced every bit-exact hardware
// test): the weight repack must equal refgen::weight_stream and the activation blob refgen::act_blob, for every
// refgen shape including ffn_down's K = 17408. Also checks that a slice taken from the end of a larger matrix
// (the hook's row range [cpu_rows, ne01)) repacks to the stream of those rows alone. No device access.

#include <cstdio>
#include <cstring>
#include <vector>

#include "fwe_hook.h"
#include "refgen_core.h"

int main() {
    refgen::init(2026);
    long bad = 0;
    for (const refgen::Job & jb : refgen::standard_jobs()) {
        const size_t row_bytes = (size_t)jb.nb() * refgen::IQ4XS_BYTES;
        std::vector<uint8_t> w(jb.w.size());
        fwe_hook_repack(jb.w.data(), row_bytes, jb.nb(), jb.rows_padded(), w.data());
        const bool w_ok = w == refgen::weight_stream(jb);
        std::vector<uint8_t> a(65536);
        const size_t n = fwe_hook_act_blob(jb.act.data(), jb.nb(), a.data());
        const std::vector<uint8_t> ref = refgen::act_blob(jb);
        const bool a_ok = n == ref.size() && !memcmp(a.data(), ref.data(), n);
        printf("%-8s K=%5d rows=%3d  weights %s  activation %s\n", jb.name.c_str(), jb.K, jb.rows_padded(),
               w_ok ? "ok" : "DIFFERENT", a_ok ? "ok" : "DIFFERENT");
        bad += !w_ok + !a_ok;
    }
    // tail slice: rows [12, 40) of a 40-row K = 5120 matrix
    refgen::Job big;
    big.name = "big";
    big.K = 5120;
    big.rows = 40;
    refgen::quant_weights(big);
    refgen::Job tail = big;
    const size_t row_bytes = (size_t)big.nb() * refgen::IQ4XS_BYTES;
    tail.rows = 28;
    tail.w.assign(big.w.begin() + 12 * row_bytes, big.w.end());
    std::vector<uint8_t> w(tail.w.size());
    fwe_hook_repack(big.w.data() + 12 * row_bytes, row_bytes, big.nb(), 28, w.data());
    const bool t_ok = w == refgen::weight_stream(tail);
    printf("tail slice rows [12, 40) of 40: %s\n", t_ok ? "ok" : "DIFFERENT");
    bad += !t_ok;
    printf(bad ? "test_hook FAIL\n" : "test_hook PASS\n");
    return bad ? 1 : 0;
}
